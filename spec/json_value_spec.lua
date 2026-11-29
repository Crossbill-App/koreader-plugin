local JsonValue = require("modules/json_value")

-- KOReader's JSON decodes null to a function sentinel rather than nil.
local JSON_NULL = function() end

describe("JsonValue", function()
	describe("asText", function()
		it("keeps a string, the empty one included", function()
			assert.are.equal("Chapter 1", JsonValue.asText("Chapter 1"))
			assert.are.equal("", JsonValue.asText(""))
		end)

		it("reads JSON null as absent", function()
			assert.is_nil(JsonValue.asText(JSON_NULL))
		end)

		it("reads a missing field as absent", function()
			assert.is_nil(JsonValue.asText(nil))
		end)

		it("reads a number, a boolean or a table as absent", function()
			assert.is_nil(JsonValue.asText(42))
			assert.is_nil(JsonValue.asText(false))
			assert.is_nil(JsonValue.asText({ "text" }))
		end)
	end)
end)
