--[[
Plain text made safe to place inside the HTML the digest and flashcard
popups render.

Public API:
  HtmlText.escape(text) -> string
]]

local HtmlText = {}

--- The text with &, < and > escaped; anything that is not a string goes through tostring first.
function HtmlText.escape(text)
	local result = tostring(text)
	-- The ampersand first, or the entities written for < and > would be escaped again.
	result = result:gsub("&", "&amp;")
	result = result:gsub("<", "&lt;")
	result = result:gsub(">", "&gt;")
	return result
end

return HtmlText
