-- World clock cities: standard offset from UTC (minutes) and daylight-saving
-- rule. Rules are the ones in force in 2026; a city whose rules change needs
-- an update here (tab5os has no tz database).
--   eu: last Sunday of March 01:00 UTC to last Sunday of October 01:00 UTC
--   us: second Sunday of March 02:00 local to first Sunday of November 02:00 local
--   au: first Sunday of October 02:00 local to first Sunday of April 03:00 local
--   nz: last Sunday of September 02:00 local to first Sunday of April 03:00 local
--   cl: first Sunday of September 04:00 UTC to first Sunday of April 03:00 UTC (Santiago)
local M = {}

M.cities = {
  { "Honolulu", -600 }, { "Anchorage", -540, "us" }, { "Los Angeles", -480, "us" }, { "San Francisco", -480, "us" },
  { "Seattle", -480, "us" }, { "Vancouver", -480, "us" }, { "Denver", -420, "us" }, { "Phoenix", -420 },
  { "Chicago", -360, "us" }, { "Mexico City", -360 }, { "New York", -300, "us" }, { "Toronto", -300, "us" },
  { "Boston", -300, "us" }, { "Miami", -300, "us" }, { "Bogota", -300 }, { "Lima", -300 },
  { "Santiago", -240, "cl" }, { "Halifax", -240, "us" }, { "Sao Paulo", -180 }, { "Buenos Aires", -180 },
  { "Reykjavik", 0 }, { "London", 0, "eu" }, { "Dublin", 0, "eu" }, { "Lisbon", 0, "eu" }, { "Accra", 0 },
  { "Lagos", 60 }, { "Paris", 60, "eu" }, { "Berlin", 60, "eu" }, { "Madrid", 60, "eu" }, { "Rome", 60, "eu" },
  { "Amsterdam", 60, "eu" }, { "Zurich", 60, "eu" }, { "Stockholm", 60, "eu" }, { "Oslo", 60, "eu" },
  { "Warsaw", 60, "eu" }, { "Prague", 60, "eu" }, { "Vienna", 60, "eu" }, { "Athens", 120, "eu" },
  { "Helsinki", 120, "eu" }, { "Kyiv", 120, "eu" }, { "Bucharest", 120, "eu" }, { "Johannesburg", 120 },
  { "Istanbul", 180 }, { "Moscow", 180 }, { "Nairobi", 180 }, { "Riyadh", 180 }, { "Doha", 180 },
  { "Tehran", 210 }, { "Dubai", 240 }, { "Karachi", 300 }, { "Tashkent", 300 }, { "Delhi", 330 },
  { "Mumbai", 330 }, { "Bengaluru", 330 }, { "Kolkata", 330 }, { "Chennai", 330 }, { "Colombo", 330 },
  { "Kathmandu", 345 }, { "Dhaka", 360 }, { "Yangon", 390 }, { "Bangkok", 420 }, { "Jakarta", 420 },
  { "Hanoi", 420 }, { "Singapore", 480 }, { "Kuala Lumpur", 480 }, { "Beijing", 480 }, { "Shanghai", 480 },
  { "Hong Kong", 480 }, { "Taipei", 480 }, { "Manila", 480 }, { "Perth", 480 }, { "Seoul", 540 },
  { "Tokyo", 540 }, { "Brisbane", 600 }, { "Sydney", 600, "au" }, { "Melbourne", 600, "au" },
  { "Canberra", 600, "au" }, { "Hobart", 600, "au" }, { "Adelaide", 570, "au" }, { "Darwin", 570 },
  { "Auckland", 720, "nz" }, { "Wellington", 720, "nz" },
}

-- Days since 1970-01-01 of a civil date (proleptic Gregorian).
local function days(y, m, d)
  if m <= 2 then y = y - 1 end
  local era = (y >= 0 and y or y - 399) // 400
  local yoe = y - era * 400
  local mp = (m + 9) % 12
  local doy = (153 * mp + 2) // 5 + d - 1
  local doe = yoe * 365 + yoe // 4 - yoe // 100 + doy
  return era * 146097 + doe - 719468
end
M.days = days

local function wday(dn) return (dn + 4) % 7 end      -- 0 = Sunday

-- Day number of the n-th Sunday of a month (n = -1: the last one).
local function sunday(y, m, n)
  if n > 0 then
    local first = days(y, m, 1)
    return first + (7 - wday(first)) % 7 + (n - 1) * 7
  end
  local last = days(m == 12 and y + 1 or y, m == 12 and 1 or m + 1, 1) - 1
  return last - wday(last)
end

-- UTC seconds of a day number plus a local wall time at a given offset (min).
local function at(dn, hour, off) return dn * 86400 + hour * 3600 - off * 60 end

-- Is daylight time in force at UTC time t for (std offset, rule)?
function M.dst(t, std, rule)
  if not rule then return false end
  local y = tonumber(os.date("!%Y", t))
  local a, b
  if rule == "eu" then
    a, b = sunday(y, 3, -1) * 86400 + 3600, sunday(y, 10, -1) * 86400 + 3600
  elseif rule == "us" then
    a, b = at(sunday(y, 3, 2), 2, std), at(sunday(y, 11, 1), 2, std + 60)
  elseif rule == "au" then         -- southern: in force from October to April
    a, b = at(sunday(y, 10, 1), 2, std), at(sunday(y, 4, 1), 3, std + 60)
    return t >= a or t < b
  elseif rule == "nz" then
    a, b = at(sunday(y, 9, -1), 2, std), at(sunday(y, 4, 1), 3, std + 60)
    return t >= a or t < b
  elseif rule == "cl" then
    a, b = sunday(y, 9, 1) * 86400 + 4 * 3600, sunday(y, 4, 1) * 86400 + 3 * 3600
    return t >= a or t < b
  else
    return false
  end
  return t >= a and t < b
end

-- Offset from UTC in minutes for a city entry at UTC time t.
function M.offset(city, t)
  return city[2] + (M.dst(t, city[2], city[3]) and 60 or 0)
end

function M.find(name)
  local q = name:lower():gsub("^%s+", ""):gsub("%s+$", "")
  if q == "" then return nil end
  for _, c in ipairs(M.cities) do if c[1]:lower() == q then return c end end
  for _, c in ipairs(M.cities) do if c[1]:lower():sub(1, #q) == q then return c end end
  for _, c in ipairs(M.cities) do if c[1]:lower():find(q, 1, true) then return c end end
  return nil
end

function M.matches(prefix, max)
  local q, out = prefix:lower(), {}
  if q == "" then return out end
  for _, c in ipairs(M.cities) do
    if c[1]:lower():find(q, 1, true) then
      out[#out + 1] = c[1]
      if #out >= (max or 6) then break end
    end
  end
  return out
end

return M
