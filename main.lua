-- Clock: clock faces, alarms, a countdown timer, a stopwatch and a world
-- clock, drawn on a ui.canvas. In an overlay corner it shows a compact view.
--
-- Pages: Ctrl+1 Clock, Ctrl+2 Alarms, Ctrl+3 Timer, Ctrl+4 Stopwatch, Ctrl+5 World.
-- Alarms and the timer ring while Clock runs: the first one you set asks to
-- let Clock run in the background, and while one is set Clock holds a CPU
-- wake lock so the board doesn't soft-off on battery (alarms can't use the
-- RTC: its interrupt cuts main power, learnings §16).
--
-- Layouts: full screen has tabs with their Ctrl+N hints; a split pane drops
-- the hints, a narrow pane (33%) swaps the tabs for one page button, and an
-- overlay corner shows a compact face. Keyboard shortcuts are window commands
-- (Ctrl+Space, hold Alt); the timer, stopwatch and alarm actions are also
-- buttons, so everything works by touch.
--
-- Drawing: the canvas is redrawn once a second (when the shown second
-- changes); only continuous motion (a smooth second hand, a running
-- stopwatch, a short timer's arc, the ring) runs canvas:animate.
--
-- M5 test hooks kept from the first Clock: the global `ticks` counts 20 Hz
-- ticks, and the commands alert / media / camera exercise the media policy.
local ui    = require "tb.ui"
local timer = require "tb.timer"
local media = require "tb.media"
local kv    = require "tb.kv"
local fs    = require "tb.fs"
local sys   = require "tb.sys"
local power = require "tb.power"
local audio = require "tb.audio"
-- The city table loads on first use (after the window is up): requiring it
-- reads a file, ~40 ms of a launch.
local zones = setmetatable({}, { __index = function(t, k)
  local z = require "zones"
  setmetatable(t, { __index = z })
  return z[k]
end })

local floor, abs, sin, cos, rad, max, min = math.floor, math.abs, math.sin, math.cos, math.rad, math.max, math.min

ticks, suspends, resumes, draws = 0, 0, 0, 0     -- globals: read with `eval` (M5 checks)

local cfg = {
  h24 = kv.get("h24", true),
  face = kv.get("face", "both"),         -- both | analog | digital
  smooth = kv.get("smooth", false),
}
local PAGES = { "clock", "alarms", "timer", "stopwatch", "world" }
local TITLES = { clock = "Clock", alarms = "Alarms", timer = "Timer", stopwatch = "Stopwatch", world = "World" }
local page = kv.get("page", "clock")
local compact = false                     -- overlay corner: the compact face, no tabs
local visible = true                      -- focused or visible: worth drawing
local drawn_key = -1                      -- what the last frame showed (see shown_key)

-- ---- time ---------------------------------------------------------------------------------------

local DAYS = { "Sunday", "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday" }
local SHORT = { "Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat" }
local MONTHS = { "January", "February", "March", "April", "May", "June", "July", "August", "September", "October",
                 "November", "December" }

local function parts(t, utc)
  local s = os.date((utc and "!" or "") .. "%Y %m %d %H %M %S %w", t)
  local Y, mo, d, H, M, S, w = s:match("(%d+) (%d+) (%d+) (%d+) (%d+) (%d+) (%d)")
  return { year = tonumber(Y), month = tonumber(mo), day = tonumber(d), hour = tonumber(H), min = tonumber(M),
           sec = tonumber(S), wday = tonumber(w) }
end

-- Wall clock with a sub-second fraction (from the monotonic clock).
local now = { t = 0, frac = 0, p = nil, ms0 = 0 }
local function tick_time()
  local t = os.time()
  local ms = timer.now()
  if t ~= now.t then
    now.t, now.ms0, now.p = t, ms, parts(t)
  end
  now.frac = min(0.999, (ms - now.ms0) / 1000)
  return now.p
end

-- Local offset from UTC in minutes (follows the time zone set in Settings).
local function local_offset(t)
  local l, u = parts(t), parts(t, true)
  local dl = zones.days(l.year, l.month, l.day) - zones.days(u.year, u.month, u.day)
  return dl * 1440 + (l.hour - u.hour) * 60 + (l.min - u.min)
end

local function fmt_offset(m)
  local s = m < 0 and "-" or "+"
  m = abs(m)
  if m % 60 == 0 then return string.format("UTC%s%d", s, m // 60) end
  return string.format("UTC%s%d:%02d", s, m // 60, m % 60)
end

local function hm(h, m, with_ampm)
  if cfg.h24 then return string.format("%02d:%02d", h, m), "" end
  local ap = h < 12 and "AM" or "PM"
  h = h % 12
  if h == 0 then h = 12 end
  return string.format("%d:%02d", h, m), with_ampm and ap or ""
end

local function dur(ms, cs)
  if ms < 0 then ms = 0 end
  local total = floor(ms / 1000)
  local h, m, s = total // 3600, (total // 60) % 60, total % 60
  local t = h > 0 and string.format("%d:%02d:%02d", h, m, s) or string.format("%02d:%02d", m, s)
  if cs then t = t .. string.format(".%02d", floor(ms / 10) % 100) end
  return t
end

-- ---- wake locks, background ------------------------------------------------------------------------

local cpu_lock, screen_lock
local function hold_cpu(on)
  if on and not cpu_lock then cpu_lock = power.lock("cpu")
  elseif not on and cpu_lock then power.unlock(cpu_lock); cpu_lock = nil end
end
local function hold_screen(on)
  if on and not screen_lock then screen_lock = power.lock("screen")
  elseif not on and screen_lock then power.unlock(screen_lock); screen_lock = nil end
end

local bg_ok = nil
local function want_background()
  if bg_ok == nil then
    bg_ok = sys.permission("background")
    kv.set("bg_granted", bg_ok or nil)
  end
  if not bg_ok then ui.toast("Clock rings only while it is open (background not allowed)", 3000) end
  return bg_ok
end

-- ---- alarms ---------------------------------------------------------------------------------------

-- alarm: { h, m, days (bit d = weekday d, 0 Sunday; 0 = once), on, label }
local alarms = {}
local ALARMS = "data:/alarms.tsv"

local function save_alarms()
  local t = {}
  for _, a in ipairs(alarms) do
    t[#t + 1] = string.format("%d\t%d\t%d\t%d\t%s", a.h, a.m, a.days, a.on and 1 or 0, a.label:gsub("[\t\n]", " "))
  end
  fs.write(ALARMS, table.concat(t, "\n") .. "\n")
end

local function load_alarms()
  local s = fs.read(ALARMS)
  if not s then return end
  for line in s:gmatch("[^\n]+") do
    local h, m, d, on, label = line:match("^(%d+)\t(%d+)\t(%d+)\t(%d)\t?(.*)$")
    if h then
      alarms[#alarms + 1] = { h = tonumber(h), m = tonumber(m), days = tonumber(d), on = on == "1", label = label }
    end
  end
end

local function days_text(d)
  if d == 0 then return "Once" end
  if d == 127 then return "Every day" end
  if d == 62 then return "Weekdays" end
  if d == 65 then return "Weekends" end
  local t = {}
  for i = 0, 6 do if d & (1 << i) ~= 0 then t[#t + 1] = SHORT[i + 1] end end
  return table.concat(t, " ")
end

local DAYNAMES = { sun = 0, mon = 1, tue = 2, wed = 3, thu = 4, fri = 5, sat = 6 }

-- "7:30", "6:45pm weekdays Gym", "07:00 mon-fri", "18:30 daily Dinner", "9 sat,sun"
local function parse_alarm(s)
  s = s:gsub("^%s+", "")
  local hh, mm, rest = s:match("^(%d%d?):(%d%d)%s*(.*)$")
  if not hh then hh, rest = s:match("^(%d%d?)%f[^%d]%s*(.*)$"); mm = "0" end
  if not hh then return nil, "Start with a time, like 7:30 or 6:45pm" end
  local h, m = tonumber(hh), tonumber(mm)
  local ap = rest:match("^([aApP][mM])%f[%A]")
  if ap then
    rest = rest:sub(3):gsub("^%s+", "")
    if h < 1 or h > 12 then return nil, "With am/pm the hour is 1 to 12" end
    h = h % 12 + ((ap:lower() == "pm") and 12 or 0)
  end
  if h > 23 or m > 59 then return nil, "No such time" end
  local days = 0
  local word = rest:match("^(%S+)")
  local function take() rest = rest:sub(#word + 1):gsub("^%s+", "") end
  if word then
    local w = word:lower()
    if w == "daily" or w == "everyday" then days = 127; take()
    elseif w == "weekdays" then days = 62; take()
    elseif w == "weekends" then days = 65; take()
    elseif w == "once" then take()
    else
      local ok, bits = true, 0
      for part in w:gmatch("[^,]+") do
        local a, b = part:match("^(%a%a%a)%a*%-(%a%a%a)%a*$")
        if a and DAYNAMES[a] and DAYNAMES[b] then
          local i = DAYNAMES[a]
          repeat bits = bits | (1 << i); i = (i + 1) % 7 until i == (DAYNAMES[b] + 1) % 7
        elseif DAYNAMES[part:sub(1, 3)] and #part >= 3 and part:match("^%a+$") then
          bits = bits | (1 << DAYNAMES[part:sub(1, 3)])
        else ok = false end
      end
      if ok and bits ~= 0 then days = bits; take() end
    end
  end
  return { h = h, m = m, days = days, on = true, label = rest }
end

-- Minutes from now (p: local parts) to the alarm's next ring.
local function minutes_to(a, p)
  local nowm = p.hour * 60 + p.min
  local am = a.h * 60 + a.m
  for d = 0, 7 do
    local wd = (p.wday + d) % 7
    if (a.days == 0 or a.days & (1 << wd) ~= 0) and (d > 0 or am > nowm) then
      return d * 1440 + am - nowm
    end
  end
  return nil
end

local function next_alarm(p)
  local best, ba
  for _, a in ipairs(alarms) do
    if a.on then
      local m = minutes_to(a, p)
      if m and (not best or m < best) then best, ba = m, a end
    end
  end
  return ba, best
end

local function in_text(mins)
  if mins < 60 then return string.format("in %d min", mins) end
  if mins < 1440 then return string.format("in %d h %d min", mins // 60, mins % 60) end
  return string.format("in %d days", mins // 1440)
end

-- ---- timer and stopwatch -----------------------------------------------------------------------

local tmr = { state = "idle", entry = "", total = kv.get("timer_last", 300000), left = 0, ends = 0 }
local sw = { running = false, t0 = 0, acc = 0, laps = {} }

local function sw_elapsed() return sw.acc + (sw.running and (timer.now() - sw.t0) or 0) end
local function tmr_left()
  if tmr.state == "run" then return tmr.ends - timer.now() end
  if tmr.state == "pause" then return tmr.left end
  return tmr.total
end

-- Entry digits (up to 6, typed like a microwave: 1 3 0 = 1:30) -> ms
local function entry_ms(e)
  e = string.rep("0", 6 - #e) .. e
  local h, m, s = tonumber(e:sub(1, 2)), tonumber(e:sub(3, 4)), tonumber(e:sub(5, 6))
  return ((h * 60 + m) * 60 + s) * 1000
end

-- ---- ringing --------------------------------------------------------------------------------------

local ring = nil         -- { kind = "alarm"|"timer", title, sub, started, alarm }
local ring_timer
local snoozes = {}       -- { at = os time, alarm }

local function update_locks()
  local armed = tmr.state == "run" or #snoozes > 0
  for _, a in ipairs(alarms) do if a.on then armed = true end end
  hold_cpu(armed or ring ~= nil)
  hold_screen(ring ~= nil)
end

local canvas, refresh_alarm_list, win_focus_tab, ring_sound, relayout   -- forward

local function stop_ring()
  if not ring then return end
  ring = nil
  if ring_timer then timer.cancel(ring_timer); ring_timer = nil end
  ring_sound(false)
  update_locks()
  if relayout then relayout() end
  if canvas then canvas:redraw() end
end

-- The ring is one alert stream fed with a 1.2 s pattern (three beeps with
-- 5 ms fades) after 250 ms of silence, so the speaker amp is awake before the
-- first beep and doesn't click between beeps (separate tones each opened a
-- stream: a click, and the first beep lost while the amp woke).
local RATE = 16000
local pattern, ring_stream
local function make_pattern()
  local pack, sinf, pi = string.pack, math.sin, math.pi
  local out, n = {}, 0
  local function silence(ms)
    n = n + 1
    out[n] = string.rep("\0\0", RATE * ms // 1000)
  end
  local function tone(hz, ms)
    local len, fade = RATE * ms // 1000, RATE * 5 // 1000
    local w, t = 2 * pi * hz / RATE, {}
    for i = 0, len - 1 do
      local env = 1
      if i < fade then env = i / fade elseif i > len - fade then env = (len - i) / fade end
      t[i + 1] = pack("<i2", floor(sinf(w * i) * 14000 * env))
    end
    n = n + 1
    out[n] = table.concat(t)
  end
  tone(880, 140); silence(80); tone(880, 140); silence(80); tone(1175, 220); silence(540)
  return table.concat(out)
end

local function feed_ring()
  if not ring_stream then return end
  local ok, space = pcall(ring_stream.space, ring_stream)
  while ok and space >= #pattern do
    ring_stream:write(pattern)
    ok, space = pcall(ring_stream.space, ring_stream)
  end
end

ring_sound = function(on)
  if not on then
    if ring_stream then pcall(ring_stream.close, ring_stream); ring_stream = nil end
    pcall(sys.notify, { led = "auto" })
    return
  end
  pattern = pattern or make_pattern()
  local ok, s = pcall(audio.play, { rate = RATE, channels = 1, buffer_ms = 2500, category = "alert" })
  if not ok or not s then print("CLOCK ring: no audio (" .. tostring(s) .. ")"); return end
  ring_stream = s
  s:write(string.rep("\0\0", RATE // 4))
  feed_ring()
end

local function start_ring(r)
  ring = r
  ring.started = timer.now()
  update_locks()
  pcall(power.wake)
  ui.show()
  if relayout then relayout() end
  if not compact then win_focus_tab() end
  ring_sound(true)
  pcall(ui.notify, { title = (r.kind == "timer" and "Timer done" or "Alarm"), body = r.title or "", led = "#f59e0b" })
  if ring_timer then timer.cancel(ring_timer) end
  ring_timer = timer.every(300, function()
    if not ring then return end
    if timer.now() - ring.started > 180000 then       -- 3 minutes unanswered
      ui.toast((ring.kind == "timer" and "Timer" or "Alarm") .. " stopped after 3 minutes", 4000)
      stop_ring()
      return
    end
    feed_ring()
  end)
  print("CLOCK ring " .. r.kind .. " " .. (r.title or ""))
  if canvas then canvas:redraw() end
end

local function snooze()
  if not ring or ring.kind ~= "alarm" then return end
  snoozes[#snoozes + 1] = { at = os.time() + 540, alarm = ring.alarm }
  ui.toast("Snoozed for 9 minutes")
  stop_ring()
  update_locks()
end

-- ---- drawing ----------------------------------------------------------------------------------------

local static = {}        -- layout key -> cached records

local function cached(c, key, build)
  local s = static[key]
  if not s then
    s = c:record(build)
    static[key] = s
    local n = 0
    for _ in pairs(static) do n = n + 1 end
    if n > 24 then static = { [key] = s } end
  end
  c:replay(s)
end

local function face(c, cx, cy, R, p, frac, opts)
  opts = opts or {}
  cached(c, string.format("face%d,%d,%d,%s", cx, cy, R, opts.numerals == false and "n" or "y"), function(c)
    c:fill_circle(cx, cy, R, "surface")
    for i = 0, 59 do
      local a = rad(i * 6)
      local hour = i % 5 == 0
      local l = hour and R * 0.1 or R * 0.04
      c:line(cx + cos(a) * (R * 0.95 - l), cy + sin(a) * (R * 0.95 - l), cx + cos(a) * R * 0.95,
             cy + sin(a) * R * 0.95, hour and "text" or "border", hour and max(2, R * 0.02) or max(1, R * 0.008))
    end
    if opts.numerals ~= false and R >= 110 then
      local font = R >= 220 and "title" or "small"
      for i = 1, 12 do
        local a = rad(i * 30 - 90)
        c:text(cx + cos(a) * R * 0.74, cy + sin(a) * R * 0.74, tostring(i), "dim", font, "cm")
      end
    end
    c:circle(cx, cy, R, "border", max(2, R * 0.015))
  end)
  local h, m, s = p.hour, p.min, p.sec + (cfg.smooth and frac or 0)
  -- next alarm within 12 h: a marker on the rim
  if opts.alarm then
    local a = rad((opts.alarm.h % 12 + opts.alarm.m / 60) * 30 - 90)
    c:fill_circle(cx + cos(a) * R * 0.88, cy + sin(a) * R * 0.88, max(4, R * 0.03), "warn")
  end
  local ha = rad((h % 12 + m / 60 + s / 3600) * 30 - 90)
  local ma = rad((m + s / 60) * 6 - 90)
  local sa = rad(s * 6 - 90)
  c:line(cx, cy, cx + cos(ha) * R * 0.5, cy + sin(ha) * R * 0.5, "text", max(4, R * 0.05))
  c:line(cx, cy, cx + cos(ma) * R * 0.76, cy + sin(ma) * R * 0.76, "text", max(3, R * 0.035))
  if opts.seconds ~= false then
    c:line(cx - cos(sa) * R * 0.16, cy - sin(sa) * R * 0.16, cx + cos(sa) * R * 0.86, cy + sin(sa) * R * 0.86,
           "accent", max(2, R * 0.012))
  end
  c:fill_circle(cx, cy, max(4, R * 0.045), "accent")
  c:fill_circle(cx, cy, max(2, R * 0.018), "surface")
end

local function hints(c, x, y, text) c:text(x, y, text, "dim", "small", "lb") end

-- A big clock reading: "14:07" in font, then ":35" (and AM/PM) smaller after it.
local function big_time(c, x, y, p, font, small, align, show_sec)
  local t, ap = hm(p.hour, p.min, true)
  c:text(x, y, t, "text", font, align or "lt")
  if show_sec then c:text(6, font == "huge" and -24 or -10, string.format(":%02d", p.sec), "dim", small, "+lb") end
  if ap ~= "" then c:text(10, font == "huge" and -30 or -12, ap, "dim", "title", "+lb") end
end

local function draw_clock(c, w, h)
  local p = now.p
  local m = 24
  local na, nmins = next_alarm(p)
  local alarm_mark = (na and nmins and nmins <= 720) and na or nil
  local style = cfg.face
  if style ~= "digital" and (style == "analog" or w < h * 1.3) then
    local R = floor(min(w, h - (style == "analog" and 80 or 160)) / 2) - m
    if style == "analog" or R < 120 then R = floor(min(w, h - 60) / 2) - m end
    local cx, cy = w // 2, m + R
    face(c, cx, cy, R, p, now.frac, { alarm = alarm_mark })
    local y = cy + R + 14
    if style ~= "analog" and y + 120 < h then
      big_time(c, cx, y, p, "big", "title", "ct", true)
      y = y + 80
    end
    if y + 30 < h then
      c:text(cx, y, string.format("%s %d %s", DAYS[p.wday + 1], p.day, MONTHS[p.month]), "dim", "body", "ct")
    end
    return
  end
  if style == "digital" then
    local cy = h // 2 - 40
    big_time(c, w // 2, cy, p, "huge", "big", "cm", true)
    c:text(w // 2, cy + 110, string.format("%s, %d %s %d", DAYS[p.wday + 1], p.day, MONTHS[p.month], p.year),
           "dim", "body", "cm")
    if na then
      local t = hm(na.h, na.m, true)
      c:text(w // 2, cy + 160, "Next alarm " .. t .. "  ·  " .. in_text(nmins), "warn", "small", "cm")
    end
    return
  end
  -- both: the face on the left, the reading on the right
  local R = floor(min(h - 2 * m, w * 0.5) / 2)
  local cx, cy = m + R, h // 2
  face(c, cx, cy, R, p, now.frac, { alarm = alarm_mark })
  local x0 = cx + R + 3 * m
  local y = m + 10
  c:text(x0, y, DAYS[p.wday + 1], "accent", "title", "lt")
  c:text(x0, y + 44, string.format("%d %s %d", p.day, MONTHS[p.month], p.year), "dim", "body", "lt")
  local big = (w - x0) >= 520 and h >= 460
  big_time(c, x0 - 6, y + (big and 110 or 96), p, big and "huge" or "big", big and "big" or "title", "lt", true)
  y = y + (big and 110 + 180 or 96 + 90)
  local off = local_offset(now.t)
  local zone = os.date("%Z", now.t)
  c:text(x0, y, (zone ~= "" and zone .. "  ·  " or "") .. fmt_offset(off), "dim", "small", "lt")
  y = y + 44
  if na then
    local t = hm(na.h, na.m, true)
    c:fill_circle(x0 + 8, y + 15, 7, "warn")
    c:text(x0 + 26, y, "Alarm " .. t .. (na.label ~= "" and ("  " .. na.label) or "") .. "  ·  " .. in_text(nmins),
           "text", "small", "lt")
    y = y + 36
  end
  if tmr.state == "run" or tmr.state == "pause" then
    c:text(x0, y, "Timer  " .. dur(tmr_left()) .. (tmr.state == "pause" and "  (paused)" or " left"), "text", "small",
           "lt")
    y = y + 36
  end
  if sw.running or sw.acc > 0 then
    c:text(x0, y, "Stopwatch  " .. dur(sw_elapsed()) .. (sw.running and "" or "  (stopped)"), "text", "small", "lt")
  end
end

local function draw_alarms(c, w, h)
  local p = now.p
  local na, mins = next_alarm(p)
  local m = 24
  if na then
    local t, ap = hm(na.h, na.m, true)
    c:text(m, m, (w >= 560 and ("Next alarm  ·  " .. days_text(na.days) .. "  ·  ") or "Next  ·  ") .. in_text(mins),
           "dim", "small", "lt")
    c:text(m, m + 34, t, "warn", h >= 170 and "big" or "title", "lt")
    if ap ~= "" then c:text(8, -10, ap, "dim", "title", "+lb") end
    if na.label ~= "" then c:text(20, -10, na.label, "text", "title", "+lb") end
  else
    c:text(m, m, #alarms == 0 and "No alarms yet" or "All alarms are off", "dim", "title", "lt")
    c:text(m, m + 44, w >= 560 and "Type a time below, like 7:30 or 6:45pm weekdays Gym" or "Type a time below, like 7:30",
           "dim", "small", "lt")
  end
  if bg_ok == false then
    c:text(m, h - 8, "Background not allowed: alarms ring only while Clock is open", "err", "small", "lb")
  elseif cpu_lock and w >= 760 then
    c:text(m, h - 8, "While an alarm is on, Clock keeps running so it can ring", "dim", "small", "lb")
  end
end

local function draw_timer(c, w, h)
  local m = 24
  local left = tmr_left()
  local editing = tmr.state == "idle"
  local R = floor(min(w - 2 * m, h - 2 * m) / 2)
  local cx, cy = w // 2, h // 2
  c:circle(cx, cy, R, "surface2", max(10, R * 0.07))
  local frac = (tmr.total > 0 and not editing) and (left / tmr.total) or 1
  if frac > 0.0005 then
    local col = tmr.state == "pause" and "warn" or "accent"
    c:arc(cx, cy, R, 270, 270 + 360 * max(0, min(1, frac)), col, max(10, R * 0.07), true)
  end
  local font = R >= 200 and "huge" or "big"
  if editing then
    local shown = tmr.entry ~= "" and dur(entry_ms(tmr.entry)) or dur(tmr.total)
    c:text(cx, cy - 10, shown, tmr.entry ~= "" and "accent" or "text", font, "cm")
    c:text(cx, cy + R * 0.42, tmr.entry ~= "" and "Ready" or "00:00", "dim", "small", "cm")
  else
    c:text(cx, cy - 10, dur(left + 999), "text", font, "cm")
    c:text(cx, cy + R * 0.42, (tmr.state == "pause" and "Paused  ·  " or "") .. "of " .. dur(tmr.total), "dim", "small",
           "cm")
  end
end

local function draw_stopwatch(c, w, h)
  local m = 24
  local el = sw_elapsed()
  local wide = w >= h * 1.3
  local R = floor(min(wide and w * 0.5 or w, h - 2 * m - (wide and 0 or 40)) / 2)
  local cx, cy = wide and m + R or w // 2, m + R
  cached(c, string.format("sw%d,%d,%d", cx, cy, R), function(c)
    c:fill_circle(cx, cy, R, "surface")
    for i = 0, 59 do
      local a = rad(i * 6 - 90)
      local major = i % 5 == 0
      local l = major and R * 0.09 or R * 0.04
      c:line(cx + cos(a) * (R * 0.95 - l), cy + sin(a) * (R * 0.95 - l), cx + cos(a) * R * 0.95,
             cy + sin(a) * R * 0.95, major and "text" or "border", major and 3 or 2)
      if major and R >= 150 then
        c:text(cx + cos(a) * R * 0.76, cy + sin(a) * R * 0.76, tostring(i == 0 and 60 or i), "dim", "small", "cm")
      end
    end
    -- minutes sub-dial (30 minutes a turn)
    local r2, y2 = R * 0.22, cy + R * 0.42
    c:circle(cx, y2, r2, "border", 2)
    for i = 0, 29 do
      local a = rad(i * 12 - 90)
      c:line(cx + cos(a) * r2 * 0.8, y2 + sin(a) * r2 * 0.8, cx + cos(a) * r2, y2 + sin(a) * r2,
             i % 5 == 0 and "dim" or "border", 2)
    end
  end)
  local secs = (el / 1000) % 60
  local sa = rad(secs * 6 - 90)
  local mins = (el / 60000) % 30
  local r2, y2 = R * 0.22, cy + R * 0.42
  local ma = rad(mins * 12 - 90)
  c:line(cx, y2, cx + cos(ma) * r2 * 0.85, y2 + sin(ma) * r2 * 0.85, "warn", 3)
  local tm = dur(el, true)
  if not wide then c:text(cx, cy - R * 0.32, tm, "text", R >= 260 and "big" or "title", "cm") end
  c:line(cx - cos(sa) * R * 0.15, cy - sin(sa) * R * 0.15, cx + cos(sa) * R * 0.9, cy + sin(sa) * R * 0.9, "accent", 3)
  c:fill_circle(cx, cy, max(5, R * 0.035), "accent")
  -- laps
  local n = #sw.laps
  if wide then
    local x0 = cx + R + 3 * m
    c:text(x0, m, sw.running and "Running" or (el > 0 and "Stopped" or "Ready"), sw.running and "ok" or "dim",
           "title", "lt")
    c:text(x0, m + 44, tm, "text", "big", "lt")
    local y = m + 140
    if n > 0 then
      local best, worst
      for i = 1, n do
        local d = sw.laps[i] - (sw.laps[i - 1] or 0)
        if not best or d < best then best = d end
        if not worst or d > worst then worst = d end
      end
      local rows = floor((h - y - m) / 34)
      for i = n, max(1, n - rows + 1), -1 do
        local d = sw.laps[i] - (sw.laps[i - 1] or 0)
        local col = (n > 1 and d == best) and "ok" or ((n > 1 and d == worst) and "err" or "text")
        c:text(x0, y, string.format("Lap %d", i), "dim", "small", "lt")
        c:text(x0 + 110, y, dur(d, true), col, "mono", "lt")
        c:text(x0 + 300, y, dur(sw.laps[i], true), "dim", "mono", "lt")
        y = y + 34
      end
    else
      c:text(x0, y, "No laps yet", "dim", "small", "lt")
    end
  else
    if n > 0 then
      c:text(cx, cy + R + 16, string.format("Lap %d  %s", n, dur(sw.laps[n] - (sw.laps[n - 1] or 0), true)), "dim",
             "small", "ct")
    end
  end
end

local cities = {}
local function load_cities()
  local s = kv.get("cities", "London,New York,Tokyo")
  for name in s:gmatch("[^,]+") do
    local c = zones.find(name)
    if c then cities[#cities + 1] = c end
  end
end
local function save_cities()
  local t = {}
  for _, c in ipairs(cities) do t[#t + 1] = c[1] end
  kv.set("cities", table.concat(t, ","))
end
local world_query = ""

local function draw_world(c, w, h)
  local m = 24
  local t = now.t
  local here = now.p
  local loff = local_offset(t)
  local list = { { name = "Here", off = loff, zone = os.date("%Z", t) } }
  for _, city in ipairs(cities) do list[#list + 1] = { name = city[1], off = zones.offset(city, t) } end
  local cw, ch = 380, 150
  local cols = max(1, floor((w - m) / (cw + m)))
  cw = floor((w - m) / cols) - m
  local rows = max(1, floor((h - m - 40) / (ch + m)))
  local herek = zones.days(here.year, here.month, here.day)
  for i, e in ipairs(list) do
    if i > cols * rows then break end
    local col, row = (i - 1) % cols, (i - 1) // cols
    local x, y = m + col * (cw + m), m + row * (ch + m)
    c:fill_rect(x, y, cw, ch, i == 1 and "surface2" or "surface", 4)
    c:rect(x, y, cw, ch, i == 1 and "accent" or "border", 1, 4)
    local p = parts(t + e.off * 60, true)
    local R = 52
    face(c, x + 16 + R, y + ch // 2, R, p, 0, { numerals = false, seconds = false })
    local day = (p.hour >= 6 and p.hour < 18)
    local tx = x + 2 * R + 40
    c:text(tx, y + 16, e.name, "text", (cw - (tx - x) - 44 >= #e.name * 14) and "title" or "body", "lt")
    c:fill_circle(x + cw - 24, y + 30, 9, day and "warn" or "dim")
    if not day then c:fill_circle(x + cw - 20, y + 26, 8, i == 1 and "surface2" or "surface") end
    local tt, ap = hm(p.hour, p.min, true)
    c:text(tx, y + 54, tt, "text", "big", "lt")
    if ap ~= "" then c:text(8, -14, ap, "dim", "small", "+lb") end
    local dd = zones.days(p.year, p.month, p.day) - herek
    local dayword = dd == 0 and "Today" or (dd == 1 and "Tomorrow" or (dd == -1 and "Yesterday" or SHORT[p.wday + 1]))
    local rel
    if i == 1 then rel = fmt_offset(e.off)
    else
      local d = e.off - loff
      rel = d == 0 and "same time" or string.format("%s%d%s h", d > 0 and "+" or "-", abs(d) // 60,
                                                    abs(d) % 60 ~= 0 and string.format(":%02d", abs(d) % 60) or "")
    end
    c:text(tx, y + ch - 14, dayword .. "  ·  " .. rel, "dim", "small", "lb")
  end
  local hidden = #list - cols * rows
  local sugg = world_query ~= "" and zones.matches(world_query, 5) or {}
  if #sugg > 0 then hints(c, m, h - m, "Matches: " .. table.concat(sugg, ", "))
  elseif world_query ~= "" then hints(c, m, h - m, "No city matches “" .. world_query .. "”")
  elseif hidden > 0 then hints(c, m, h - m, string.format("%d more %s: full screen shows them", hidden,
                                                           hidden == 1 and "city" or "cities")) end
end

local function draw_ring(c, w, h)
  local p = now.p
  local pulse = (timer.now() % 1000) / 1000
  local cx, cy = w // 2, h // 2 - 30
  local R = floor(min(w, h) * 0.36)
  c:alpha(0.18 + 0.25 * (1 - pulse)):fill_circle(cx, cy, R * (0.85 + 0.3 * pulse), ring.kind == "timer" and "accent"
                                                                                        or "warn")
  c:alpha(1)
  if ring.kind == "timer" then
    c:text(cx, cy - 20, "Time's up", "text", "title", "cm")
    c:text(cx, cy + 50, "+" .. dur(timer.now() - ring.started), "text", "big", "cm")
  else
    big_time(c, cx, cy - 10, p, R > 150 and "huge" or "big", "big", "cm", false)
    c:text(cx, cy + (R > 150 and 90 or 50), ring.title or "Alarm", "text", "title", "cm")
  end
  c:text(cx, h - 40, ring.kind == "alarm" and "Alarm" or "Timer done", "dim", "body", "cm")
end

local function draw_compact(c, w, h)
  local p = now.p
  if ring then
    c:clear(ring.kind == "timer" and "accent" or "warn")
    c:text(w // 2, h // 2 - 16, ring.kind == "timer" and "Time's up" or hm(p.hour, p.min, true), "bg", "big", "cm")
    c:text(w // 2, h - 20, "Stop", "bg", "small", "cm")
    return
  end
  local R = floor(min(h / 2 - 10, w * 0.2))
  face(c, 10 + R, h // 2, R, p, now.frac, { numerals = false })
  local x0 = 2 * R + 34
  local tt, ap = hm(p.hour, p.min, true)
  if page == "timer" and tmr.state ~= "idle" then
    c:text(x0, 16, "Timer", "dim", "small", "lt")
    c:text(x0, 44, dur(tmr_left() + 999), "text", "big", "lt")
  elseif page == "stopwatch" and (sw.running or sw.acc > 0) then
    c:text(x0, 16, "Stopwatch", "dim", "small", "lt")
    c:text(x0, 44, dur(sw_elapsed()), "text", "big", "lt")
  else
    c:text(x0, h // 2 - 8, tt, "text", "big", "lb")
    local na = next_alarm(p)
    c:text(x0, h // 2 + 8, string.format("%s %d %s%s", SHORT[p.wday + 1], p.day, MONTHS[p.month]:sub(1, 3),
                                         ap ~= "" and "  " .. ap or ""), "dim", "small", "lt")
    if na then c:text(x0, h // 2 + 40, "Alarm " .. hm(na.h, na.m, true), "warn", "small", "lt") end
  end
end

-- Changes once a second: the wall clock, a running timer's or stopwatch's own
-- seconds (they don't tick with the wall clock).
local function shown_key()
  local t, sw_s = (tmr.state == "run") and (tmr.ends - timer.now()) // 1000 or 0, sw.running and sw_elapsed() // 1000 or 0
  return os.time() * 4096 + ((t * 64 + sw_s) % 4096)
end

local function draw(c, w, h)
  draws = draws + 1
  tick_time()
  drawn_key = shown_key()
  c:clear("bg")
  if compact then return draw_compact(c, w, h) end
  if ring then return draw_ring(c, w, h) end
  if page == "clock" then draw_clock(c, w, h)
  elseif page == "alarms" then draw_alarms(c, w, h)
  elseif page == "timer" then draw_timer(c, w, h)
  elseif page == "stopwatch" then draw_stopwatch(c, w, h)
  else draw_world(c, w, h) end
end

-- ---- actions (keys and buttons share these) ----------------------------------------------------

local set_page, sync_actions   -- forward
local afield, alist

local function timer_toggle()
  if tmr.state == "idle" then
    if tmr.entry ~= "" then tmr.total = entry_ms(tmr.entry); tmr.entry = "" end
    if tmr.total <= 0 then return end
    kv.set("timer_last", tmr.total)
    tmr.ends, tmr.state = timer.now() + tmr.total, "run"
    want_background()
  elseif tmr.state == "run" then tmr.left = tmr.ends - timer.now(); tmr.state = "pause"
  else tmr.ends = timer.now() + tmr.left; tmr.state = "run" end
end

local function stopwatch_toggle()
  if sw.running then sw.acc = sw_elapsed(); sw.running = false else sw.t0 = timer.now(); sw.running = true end
end

local function start_stop()
  if ring then stop_ring(); return end
  if page == "timer" then timer_toggle()
  elseif page == "stopwatch" then stopwatch_toggle() end
  update_locks()
  sync_actions()
  canvas:redraw()
end

local function reset()
  if page == "timer" then tmr.state, tmr.entry = "idle", ""
  elseif page == "stopwatch" then
    if sw.running then return end
    sw.acc, sw.laps = 0, {}
  end
  update_locks()
  sync_actions()
  canvas:redraw()
end

local function lap()
  if page == "stopwatch" and sw.running then sw.laps[#sw.laps + 1] = sw_elapsed(); canvas:redraw() end
end

local function plus_minute()
  if ring and ring.kind == "timer" then stop_ring(); tmr.total, tmr.ends, tmr.state = 60000, timer.now() + 60000, "run"
  elseif tmr.state == "run" then tmr.ends = tmr.ends + 60000; tmr.total = tmr.total + 60000
  elseif tmr.state == "pause" then tmr.left = tmr.left + 60000; tmr.total = tmr.total + 60000 end
  update_locks()
  sync_actions()
  canvas:redraw()
end

local function selected_alarm()
  if page ~= "alarms" then return end
  local i = alist:selected()
  return i and alarms[i] and i
end

local function toggle_alarm(i)
  local a = alarms[i]
  if not a then return end
  a.on = not a.on
  save_alarms()
  refresh_alarm_list()
  alist:select(i)
  if a.on then want_background() end
  update_locks()
  canvas:redraw()
end

local function delete_alarm()
  local i = selected_alarm()
  if not i then return end
  table.remove(alarms, i)
  save_alarms()
  refresh_alarm_list()
  update_locks()
  canvas:redraw()
end

local function edit_alarm()
  local i = selected_alarm()
  if not i then return end
  local a = alarms[i]
  local t = string.format("%d:%02d", a.h, a.m)
  local dt = ({ [0] = "", [127] = "daily", [62] = "weekdays", [65] = "weekends" })[a.days]
  if not dt then
    local d = {}
    for k = 0, 6 do if a.days & (1 << k) ~= 0 then d[#d + 1] = SHORT[k + 1]:lower() end end
    dt = table.concat(d, ",")
  end
  afield:set_text((t .. " " .. dt .. " " .. a.label):gsub("%s+", " "):gsub("%s$", ""))
  afield._editing = i
  afield:focus()
end

local function pick_page()
  local opts = {}
  for i, id in ipairs(PAGES) do opts[i] = TITLES[id] .. "\tCtrl+" .. i end
  local k = ui.dialog("Show", nil, opts)
  if k then set_page(PAGES[k]) end
end

-- ---- window ---------------------------------------------------------------------------------------

-- Tabs: with their Ctrl+N hints when there is room (these hold the keys), and
-- a plain set for a split pane. The plain tabs and the timer / stopwatch
-- buttons are built the first time they show (a quicker start).

local function on_canvas_press(c, x, y)
  if ring then stop_ring(); return end
  if page == "timer" then
    if tmr.state ~= "idle" then timer_toggle(); update_locks(); sync_actions() end
  elseif page == "stopwatch" then
    stopwatch_toggle(); update_locks(); sync_actions()
  elseif page == "clock" and not compact then
    cfg.face = ({ both = "analog", analog = "digital", digital = "both" })[cfg.face]
    kv.set("face", cfg.face)
  end
  c:redraw()
end

-- Full screen ≥ 900 px: tabs with hints. Narrower: plain tabs, then (below
-- 700 px) one page button that opens a page picker. An overlay corner (< 360 px tall): no tabs, the
-- compact face.
local width, height = 1280, 690
local function layout()
  local want_compact = height < 360
  if want_compact ~= compact then
    compact = want_compact
    static = {}
  end
  set_page(page)
end

local win = ui.window{
  title = "Clock",
  on_resize = function(w, ww, hh) width, height = ww, hh; layout() end,
  ui.tabs{ id = "tabs", items = { "Clock", "Alarms", "Timer", "Stopwatch", "World" }, value = 1,
           on_change = function(_, i) if PAGES[i] then set_page(PAGES[i]) end end },
  ui.canvas{ id = "cv", grow = 1, on_draw = draw, on_press = on_canvas_press },
  ui.column{ id = "tactions", hidden = true },
  ui.column{ id = "sactions", hidden = true },
  ui.column{ id = "alarms", hidden = true, grow = 1, pad = 8, gap = 10,
    ui.row{ gap = 12,
      ui.text{ id = "anext", "", style = "title", grow = 1, ellipsis = true },
      ui.text{ id = "anote", "", style = "small" },
    },
    ui.field{ id = "afield", placeholder = "New alarm: 7:30 weekdays Gym",
              on_submit = function(f, text)
                local a, err = parse_alarm(text)
                if not a then ui.toast(err, 2500); return end
                if f._editing then table.remove(alarms, f._editing); f._editing = nil end
                alarms[#alarms + 1] = a
                table.sort(alarms, function(x, y) return x.h * 60 + x.m < y.h * 60 + y.m end)
                save_alarms()
                f:set_text("")
                refresh_alarm_list()
                local mins = minutes_to(a, tick_time())
                ui.toast("Alarm set for " .. hm(a.h, a.m, true) .. (mins and (", " .. in_text(mins)) or ""), 2500)
                want_background()
                update_locks()
                canvas:redraw()
              end },
    ui.list{ id = "alist", items = {}, grow = 1, empty = "No alarms yet: type a time above (7:30, 6:45pm weekdays Gym) and press Enter",
             on_activate = function(l, i) toggle_alarm(i) end },
    ui.column{ id = "aactions" },
  },
  ui.field{ id = "wfield", hidden = true, placeholder = "Add a city: Tokyo, Paris, Mumbai…  (-Tokyo removes it)",
            on_change = function(f, text) world_query = text:gsub("^%-", ""); canvas:redraw() end,
            on_submit = function(f, text)
              local remove = text:sub(1, 1) == "-"
              local c = zones.find(remove and text:sub(2) or text)
              if not c then ui.toast("No city called '" .. text .. "' in the list", 2500); return end
              for i, e in ipairs(cities) do
                if e == c then
                  if remove then table.remove(cities, i); save_cities() ; ui.toast("Removed " .. c[1]) end
                  f:set_text(""); world_query = ""; canvas:redraw()
                  return
                end
              end
              if remove then ui.toast(c[1] .. " isn't on the list"); return end
              cities[#cities + 1] = c
              save_cities()
              f:set_text(""); world_query = ""
              canvas:redraw()
            end },
}
canvas = win:find("cv")
local tabs, alarm_box, wfield = win:find("tabs"), win:find("alarms"), win:find("wfield")
afield, alist = win:find("afield"), win:find("alist")

win_focus_tab = function()
  if tabs then tabs:focus() end
end

refresh_alarm_list = function()
  local items = {}
  for _, a in ipairs(alarms) do
    local t = hm(a.h, a.m, true)
    items[#items + 1] = string.format("%s   %s\t%s · %s", t, a.label ~= "" and a.label or "Alarm", days_text(a.days),
                                      a.on and "On" or "Off")
  end
  alist:set_items(items)
  local na, mins = next_alarm(tick_time())
  win:find("anext"):set_text(na and (ui.icon.bell .. "  Next: " .. hm(na.h, na.m, true) ..
    (na.label ~= "" and ("  " .. na.label) or "") .. "  ·  " .. in_text(mins))
    or (#alarms == 0 and (ui.icon.bell .. "  No alarms") or (ui.icon.bell .. "  All alarms are off")))
  win:find("anote"):set_text(bg_ok == false and "Background not allowed: alarms ring only while Clock is open"
    or (cpu_lock and "Clock keeps running so alarms can ring" or ""))
end

local built = {}
local function build_once(box)
  if built[box] then return end
  built[box] = true
  local b = win:find(box)
  if box == "stabs" then
    local specs = {}
    for _, id in ipairs(PAGES) do
      specs[#specs + 1] = ui.button{ TITLES[id], id = "stab_" .. id, hint = "", on_press = function() set_page(id) end }
    end
    b:row(specs)
  elseif box == "pager" then
    b:button{ id = "pagebtn", TITLES[page], hint = "Ctrl+1-5", on_press = pick_page }
  elseif box == "aactions" then
    b:row{ ui.button{ ui.icon.power, hint = "Enter", on_press = function()
             local i = selected_alarm(); if i then toggle_alarm(i) end
           end },
           ui.button{ id = "a_edit", ui.icon.edit, hint = "E", on_press = edit_alarm },
           ui.button{ ui.icon.trash, hint = "D", on_press = delete_alarm } }
  elseif box == "tactions" then
    b:row{ ui.button{ id = "t_go", ui.icon.play, hint = "Space", on_press = start_stop },
           ui.button{ id = "t_reset", ui.icon.undo, hint = "R", on_press = reset },
           ui.button{ id = "t_plus", ui.icon.plus .. " 1m", hint = "+", on_press = plus_minute } }
  else
    b:row{ ui.button{ id = "s_go", ui.icon.play, hint = "Space", on_press = start_stop },
           ui.button{ id = "s_lap", ui.icon.clock .. "  Lap", hint = "L", on_press = lap },
           ui.button{ id = "s_reset", ui.icon.undo, hint = "R", on_press = reset } }
  end
end

-- The start button's label follows the state.
sync_actions = function()
  if page ~= "timer" and page ~= "stopwatch" then return end
  local go = page == "timer" and win:find("t_go") or win:find("s_go")
  if not go then return end
  if page == "timer" then
    go:set_text(tmr.state == "run" and ui.icon.pause or ui.icon.play)
  elseif page == "stopwatch" then
    go:set_text(sw.running and ui.icon.stop or ui.icon.play)
  end
end

set_page = function(id)
  page = id
  kv.set("page", id)
  local show_alarms = page == "alarms" and not compact
  if not compact and (page == "timer" or page == "stopwatch") then build_once(page == "timer" and "tactions" or "sactions") end
  if show_alarms then build_once("aactions") end
  tabs:hide(compact)
  for idx, p in ipairs(PAGES) do if p == id then tabs:set_value(idx); break end end
  if built.tactions then win:find("t_plus"):hide(width < 520) end   -- + still adds a minute
  if built.aactions then win:find("a_edit"):hide(width < 520) end   -- E still edits
  win:find("tactions"):hide(compact or page ~= "timer")
  win:find("sactions"):hide(compact or page ~= "stopwatch")
  alarm_box:hide(not show_alarms or ring ~= nil)
  canvas:hide(show_alarms and not ring)
  if show_alarms then refresh_alarm_list() end
  wfield:hide(not (page == "world" and not compact))
  sync_actions()
  if not compact then
    -- Keep focus off text fields so the page's letter shortcuts work; N / A /
    -- Tab reach the field.
    if show_alarms and #alarms > 0 then alist:focus()
    elseif show_alarms then afield:focus()
    else win_focus_tab() end
  end
  canvas:redraw()
end

relayout = function() set_page(page) end

-- ---- keys -------------------------------------------------------------------------------------------

local function key(k, title, fn) win:command{ id = "k_" .. k, title = title, keys = k, fn = fn, hidden = title == nil } end

key("Space", "Start / stop the timer or stopwatch; stop a ringing alarm", start_stop)
key("r", "Reset the timer or stopwatch", reset)
key("l", "Stopwatch: lap", lap)
key("z", "Snooze a ringing alarm (9 minutes)", snooze)
key("+", "Timer: one more minute", plus_minute)
key("-", "Timer: one minute less", function()
  if tmr.state == "run" then tmr.ends = tmr.ends - min(60000, tmr.ends - timer.now() - 1000)
  elseif tmr.state == "pause" then tmr.left = max(1000, tmr.left - 60000) end
  canvas:redraw()
end)
for d = 0, 9 do
  key(tostring(d), nil, function()
    if page == "alarms" and not compact then        -- typing a time starts a new alarm
      afield:focus(); afield:set_text(afield:text() .. d); return
    end
    if page ~= "timer" or tmr.state ~= "idle" or #tmr.entry >= 6 then return end
    if d == 0 and tmr.entry == "" then return end
    tmr.entry = tmr.entry .. d
    canvas:redraw()
  end)
end
key("Bksp", nil, function()
  if page == "timer" and tmr.state == "idle" and #tmr.entry > 0 then tmr.entry = tmr.entry:sub(1, -2); canvas:redraw() end
end)
key("f", "Clock face: both / analog / digital", function()
  if page ~= "clock" then return end
  cfg.face = ({ both = "analog", analog = "digital", digital = "both" })[cfg.face]
  kv.set("face", cfg.face)
  canvas:redraw()
end)
key("h", "12 / 24 hour clock", function()
  cfg.h24 = not cfg.h24
  kv.set("h24", cfg.h24)
  refresh_alarm_list()
  canvas:redraw()
end)
key("s", "Smooth second hand", function()
  if page ~= "clock" and not compact then return end
  cfg.smooth = not cfg.smooth
  kv.set("smooth", cfg.smooth)
  ui.toast(cfg.smooth and "Smooth second hand" or "Ticking second hand", 1000)
end)
local PRESETS = { 60000, 300000, 600000, 900000, 1500000 }
local preset_idx = 0
key("Ctrl+P", "Timer: cycle quick preset (1/5/10/15/25 min)", function()
  if page ~= "timer" then set_page("timer") end
  preset_idx = preset_idx % #PRESETS + 1
  tmr.total, tmr.entry, tmr.state = PRESETS[preset_idx], "", "idle"
  kv.set("timer_last", tmr.total)
  ui.toast("Timer preset: " .. (tmr.total // 60000) .. " min", 1200)
  update_locks()
  sync_actions()
  canvas:redraw()
end)
key("Ctrl+E", "Stopwatch: export laps to data:/laps.txt", function()
  if #sw.laps == 0 then ui.toast("No laps to export", 1200); return end
  local lines = {}
  local prev = 0
  for i, t in ipairs(sw.laps) do
    local split = t - prev; prev = t
    lines[i] = string.format("Lap %2d   split %02d:%02d.%02d   total %02d:%02d.%02d",
      i, split // 60000, (split // 1000) % 60, (split // 10) % 100,
      t // 60000, (t // 1000) % 60, (t // 10) % 100)
  end
  local ok = fs.write("data:/laps.txt", table.concat(lines, "\n") .. "\n")
  ui.toast(ok and ("Saved " .. #sw.laps .. " laps to data:/laps.txt") or "Save failed", 1800)
end)
key("Esc", nil, function()
  if page == "alarms" and afield._editing then
    afield._editing = nil
    afield:set_text("")
    alist:focus()
  elseif page == "world" and wfield:text() ~= "" then
    wfield:set_text(""); world_query = ""; canvas:redraw()
  elseif not compact then
    win_focus_tab()
  end
end)
for i, id in ipairs(PAGES) do
  key("Ctrl+" .. i, "Show " .. TITLES[id], function() set_page(id) end)
end
key("n", "Alarms: new alarm / World: add a city", function()
  if page == "alarms" then afield:focus() elseif page == "world" then wfield:focus() end
end)
key("d", "Delete the selected alarm", delete_alarm)
key("e", "Edit the selected alarm", edit_alarm)
key("Ctrl+G", "Go to page…", pick_page)

-- ---- loop -------------------------------------------------------------------------------------------

local last_minute_key
local function check_alarms()
  local p = tick_time()
  local key = string.format("%d-%d-%d %d:%d", p.year, p.month, p.day, p.hour, p.min)
  if key ~= last_minute_key then
    last_minute_key = key
    for _, a in ipairs(alarms) do
      if a.on and a.h == p.hour and a.m == p.min and (a.days == 0 or a.days & (1 << p.wday) ~= 0) then
        if a.days == 0 then a.on = false; save_alarms(); refresh_alarm_list() end
        if not ring then start_ring{ kind = "alarm", title = a.label ~= "" and a.label or "Alarm", alarm = a } end
      end
    end
  end
  for i = #snoozes, 1, -1 do
    if os.time() >= snoozes[i].at then
      local s = table.remove(snoozes, i)
      if not ring then start_ring{ kind = "alarm", title = (s.alarm.label ~= "" and s.alarm.label or "Alarm") .. " (snoozed)",
                                   alarm = s.alarm } end
    end
  end
  if tmr.state == "run" and timer.now() >= tmr.ends then
    tmr.state = "idle"
    if not ring then start_ring{ kind = "timer", title = "Timer" } end
    sync_actions()
  end
  update_locks()
end

-- Continuous motion (a smooth second hand, a running stopwatch, a short
-- timer's arc, the ring) is drawn on display frames (canvas:animate: up to
-- 60 Hz, only while on screen). Otherwise the 20 Hz tick only checks whether
-- the shown second changed and redraws once a second; a long timer's arc moves
-- less than 2° a second, so it ticks with the digits.
local function in_motion()
  if not visible then return false end
  if ring then return true end
  if compact then return cfg.smooth end
  if page == "clock" then return cfg.smooth and cfg.face ~= "digital" end
  if page == "stopwatch" then return sw.running end
  if page == "timer" then return tmr.state == "run" and tmr.total <= 180000 end
  return false
end

local function moving() if not in_motion() then return false end end

timer.every(50, function()
  ticks = ticks + 1
  if tmr.state == "run" and timer.now() >= tmr.ends then check_alarms() end
  if not visible then return end
  if in_motion() then
    if not canvas:animating() then canvas:animate(moving) end
  elseif shown_key() ~= drawn_key then
    canvas:redraw()
  end
end)

timer.every(1000, function()
  local cls = sys.app().class
  visible = cls == "focused" or cls == "visible"
  check_alarms()
end)

function on_suspend()
  suspends = suspends + 1
  visible = false
  canvas:animate(nil)
end
function on_resume() resumes = resumes + 1; visible = true; canvas:redraw() end

-- ---- self-check ------------------------------------------------------------------------------------

local function selfcheck()
  local sc = require("tb.selfcheck").new()
  -- alarm entry parsing
  local cases = {
    { "7:30", 7, 30, 0, "" }, { "6:45pm weekdays Gym", 18, 45, 62, "Gym" }, { "9 sat,sun", 9, 0, 65, "" },
    { "12am daily Night", 0, 0, 127, "Night" }, { "07:05 fri-mon", 7, 5, 1 | 2 | 32 | 64, "" },
    { "21:15 Tea time", 21, 15, 0, "Tea time" },
  }
  local bad = {}
  for _, c in ipairs(cases) do
    local a = parse_alarm(c[1])
    if not (a and a.h == c[2] and a.m == c[3] and a.days == c[4] and a.label == c[5]) then
      bad[#bad + 1] = c[1] .. " -> " .. (a and string.format("%d:%02d days=%d '%s'", a.h, a.m, a.days, a.label) or "nil")
    end
  end
  for _, t in ipairs{ "25:00", "13pm", "noon" } do
    if parse_alarm(t) then bad[#bad + 1] = t .. " accepted" end
  end
  sc:check("alarm_parse", #bad == 0, #bad == 0 and (#cases + 3) .. " entries" or table.concat(bad, "; "))
  -- next ring: Saturday 13:00 -> a weekday alarm at 7:30 is Monday, 42 h 30 min away
  local m = minutes_to({ h = 7, m = 30, days = 62, on = true }, { hour = 13, min = 0, wday = 6 })
  local m2 = minutes_to({ h = 13, m = 0, days = 0, on = true }, { hour = 13, min = 0, wday = 6 })
  sc:check("alarm_next", m == 42 * 60 + 30 and m2 == 1440, string.format("weekday alarm in %s min, once at now in %s",
                                                                       tostring(m), tostring(m2)))
  -- daylight saving rules (UTC instants around the 2026 changes)
  local function at(y, mo, d, h, mi) return zones.days(y, mo, d) * 86400 + h * 3600 + (mi or 0) * 60 end
  local dst = {
    { "London", at(2026, 1, 15, 12), 0 }, { "London", at(2026, 3, 29, 0, 59), 0 }, { "London", at(2026, 3, 29, 1), 60 },
    { "London", at(2026, 10, 25, 0, 59), 60 }, { "London", at(2026, 10, 25, 1), 0 },
    { "New York", at(2026, 3, 8, 6, 59), -300 }, { "New York", at(2026, 3, 8, 7), -240 },
    { "New York", at(2026, 11, 1, 5, 59), -240 }, { "New York", at(2026, 11, 1, 6), -300 },
    { "Sydney", at(2026, 1, 15, 0), 660 }, { "Sydney", at(2026, 6, 15, 0), 600 },
    { "Sydney", at(2026, 4, 4, 15, 59), 660 }, { "Sydney", at(2026, 4, 4, 16), 600 },
    { "Auckland", at(2026, 12, 1, 0), 780 }, { "Auckland", at(2026, 7, 1, 0), 720 },
    { "Tokyo", at(2026, 7, 1, 0), 540 }, { "Delhi", at(2026, 7, 1, 0), 330 }, { "Santiago", at(2026, 1, 10, 0), -180 },
  }
  bad = {}
  for _, d in ipairs(dst) do
    local off = zones.offset(zones.find(d[1]), d[2])
    if off ~= d[3] then bad[#bad + 1] = string.format("%s %s: %d, want %d", d[1], os.date("!%Y-%m-%d %H:%M", d[2]),
                                                       off, d[3]) end
  end
  sc:check("world_dst", #bad == 0, #bad == 0 and (#dst .. " instants") or table.concat(bad, "; "))
  sc:check("world_find", zones.find("tok")[1] == "Tokyo" and zones.find("new y")[1] == "New York" and
                         zones.find("nowhere") == nil, "prefix and substring lookup")
  -- a 0.4 s timer rings, and Space-equivalent stop releases everything
  local saved = { tmr.state, tmr.total, tmr.ends }
  tmr.total, tmr.ends, tmr.state = 400, timer.now() + 400, "run"
  update_locks()
  local locked = cpu_lock ~= nil
  local t0 = timer.now()
  while not ring and timer.now() - t0 < 3000 do timer.sleep(50) end
  local rang = ring and ring.kind == "timer"
  local ms = timer.now() - t0
  timer.sleep(300)
  local sound = ring_stream ~= nil and ring_stream:state() == "playing"
  stop_ring()
  tmr.state, tmr.total, tmr.ends = saved[1], saved[2], saved[3]
  update_locks()
  local armed = false
  for _, a in ipairs(alarms) do if a.on then armed = true end end
  sc:check("timer_rings", rang and sound and locked and ring == nil and ring_stream == nil and
                          (cpu_lock ~= nil) == armed and screen_lock == nil,
           string.format("rang after %d ms, sound %s, cpu lock while running, released after (alarms on: %s)", ms,
                         sound and "playing" or "missing", tostring(armed)))
  -- the canvas is drawn
  local w, h = canvas:size()
  local d0 = draws
  timer.sleep(1100)
  sc:check("canvas", w > 0 and h > 0 and draws > d0, string.format("%dx%d, %d draws in 1.1 s (%s)", w, h, draws - d0,
                                                                   compact and "compact" or page))
  sc:done()
end

-- ---- M5 test hooks ------------------------------------------------------------------------------------

function on_command(id)
  if id == "selfcheck" then
    selfcheck()
  elseif id == "alert" then
    local s = media.audio("alert")
    print("CLOCK alert open")
    timer.sleep(2000)
    s:close()
    print("CLOCK alert closed")
  elseif id == "media" then
    player = media.audio("media", function(what) print("CLOCK audio " .. what) end)
    print("CLOCK media open")
  elseif id == "camera" then
    local c, err, who = media.claim("camera")
    print("CLOCK camera " .. (c and "ok" or (err .. " " .. tostring(who))))
    if c then c:release() end
  elseif TITLES[id] then
    set_page(id)
    ui.show()
  end
end

-- ---- start ----------------------------------------------------------------------------------------

-- The window goes up when the main chunk returns: fill it right after.
tick_time()
timer.after(0, function()
  load_alarms()
  load_cities()
  refresh_alarm_list()
  set_page(page)
  -- Asked once, when the first alarm or timer is set; after that the grant is
  -- remembered and this doesn't prompt.
  if kv.get("bg_granted", false) then bg_ok = sys.permission("background") end
  update_locks()
end)
