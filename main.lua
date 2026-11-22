-- Clock: time with seconds and a sweeping bar at 20 Hz. Small enough to live
-- in an overlay corner.
local ui    = require "tb.ui"
local timer = require "tb.timer"
local media = require "tb.media"

ticks, suspends, resumes = 0, 0, 0

local win = ui.window{
  title = "Clock",
  ui.column{
    ui.text{ "--:--:--", id = "time", style = "display" },
    ui.text{ "", id = "sweep", style = "mono" },
  },
}
local t, sweep = win:find("time"), win:find("sweep")

timer.every(50, function()
  ticks = ticks + 1
  t:set_text(os.date("%H:%M:%S"))
  local n = ticks % 20
  sweep:set_text(string.rep(".", n) .. "o" .. string.rep(".", 19 - n))
end)

function on_suspend() suspends = suspends + 1 end
function on_resume() resumes = resumes + 1 end

function on_command(id)
  if id == "alert" then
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
  end
end
