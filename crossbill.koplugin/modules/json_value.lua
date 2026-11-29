--[[
Reading a field of a decoded server response that may be null.

KOReader's JSON decodes null to a sentinel that is not nil, and binding one in
SQLite raises, so a nullable field goes through here before it is used.

Public API:
  JsonValue.asText(value) -> string|nil
]]

local JsonValue = {}

--- The value when it is a string, nil for null, absence or anything else.
function JsonValue.asText(value)
	if type(value) == "string" then
		return value
	end
	return nil
end

return JsonValue
