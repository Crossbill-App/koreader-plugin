--[[
ISO 8601 timestamps to and from Unix time, always in UTC.

Pure arithmetic rather than `os.time(table)`, which reads its table as local
time and so would shift every server timestamp by the device's offset.

Public API:
  Iso8601.toEpoch(text)    -> number|nil
  Iso8601.fromEpoch(epoch) -> string|nil
]]

local Iso8601 = {}

local PATTERN = "^(%d%d%d%d)%-(%d%d)%-(%d%d)[Tt ](%d%d):(%d%d):(%d%d)%.?%d*(.*)$"

local SECONDS_PER_DAY = 86400

local function daysFromCivil(year, month, day)
	if month <= 2 then
		year = year - 1
	end
	local era = math.floor(year / 400)
	local year_of_era = year - era * 400
	local shifted_month = (month + 9) % 12
	local day_of_year = math.floor((153 * shifted_month + 2) / 5) + day - 1
	local day_of_era = year_of_era * 365 + math.floor(year_of_era / 4) - math.floor(year_of_era / 100) + day_of_year
	return era * 146097 + day_of_era - 719468
end

local function offsetSeconds(zone)
	if zone == "" or zone == "Z" or zone == "z" then
		return 0
	end
	local sign, hours, minutes = zone:match("^([+-])(%d%d):?(%d%d)$")
	if not sign then
		return nil
	end
	local offset = tonumber(hours) * 3600 + tonumber(minutes) * 60
	return sign == "-" and -offset or offset
end

local function inRange(value, low, high)
	return value >= low and value <= high
end

--- Unix time of an ISO 8601 timestamp, nil for anything that is not one; fractions are dropped.
function Iso8601.toEpoch(text)
	if type(text) ~= "string" then
		return nil
	end
	local year, month, day, hour, minute, second, zone = text:match(PATTERN)
	if not year then
		return nil
	end
	year, month, day = tonumber(year), tonumber(month), tonumber(day)
	hour, minute, second = tonumber(hour), tonumber(minute), tonumber(second)
	local offset = offsetSeconds(zone)
	if
		not offset
		or not inRange(month, 1, 12)
		or not inRange(day, 1, 31)
		or not inRange(hour, 0, 23)
		or not inRange(minute, 0, 59)
		or not inRange(second, 0, 60)
	then
		return nil
	end
	local seconds_of_day = hour * 3600 + minute * 60 + second
	return daysFromCivil(year, month, day) * SECONDS_PER_DAY + seconds_of_day - offset
end

--- An epoch as a UTC ISO 8601 timestamp ending in Z, nil for a non-number.
function Iso8601.fromEpoch(epoch)
	local seconds = tonumber(epoch)
	if not seconds then
		return nil
	end
	return os.date("!%Y-%m-%dT%H:%M:%SZ", math.floor(seconds))
end

return Iso8601
