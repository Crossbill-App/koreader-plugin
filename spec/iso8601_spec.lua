local Iso8601 = require("modules/iso8601")

describe("Iso8601", function()
	describe("toEpoch", function()
		it("reads a UTC timestamp ending in Z", function()
			assert.are.equal(1796018400, Iso8601.toEpoch("2026-11-30T06:00:00Z"))
		end)

		it("reads the epoch itself", function()
			assert.are.equal(0, Iso8601.toEpoch("1970-01-01T00:00:00Z"))
		end)

		it("drops fractional seconds", function()
			assert.are.equal(1796018400, Iso8601.toEpoch("2026-11-30T06:00:00.123456Z"))
		end)

		it("reads a +00:00 offset as UTC", function()
			assert.are.equal(1796018400, Iso8601.toEpoch("2026-11-30T06:00:00+00:00"))
		end)

		it("applies a positive and a negative offset", function()
			assert.are.equal(1796018400, Iso8601.toEpoch("2026-11-30T08:00:00+02:00"))
			assert.are.equal(1796018400, Iso8601.toEpoch("2026-11-30T00:30:00-05:30"))
		end)

		it("reads fractions and an offset together", function()
			assert.are.equal(1796018400, Iso8601.toEpoch("2026-11-30T07:00:00.5+01:00"))
		end)

		it("reads a timestamp with no zone as UTC", function()
			assert.are.equal(1796018400, Iso8601.toEpoch("2026-11-30T06:00:00"))
		end)

		it("counts a leap day", function()
			assert.are.equal(Iso8601.toEpoch("2028-02-28T00:00:00Z") + 86400, Iso8601.toEpoch("2028-02-29T00:00:00Z"))
			assert.are.equal(Iso8601.toEpoch("2028-02-29T00:00:00Z") + 86400, Iso8601.toEpoch("2028-03-01T00:00:00Z"))
		end)

		it("crosses a century that is a leap year", function()
			assert.are.equal(951868800, Iso8601.toEpoch("2000-03-01T00:00:00Z"))
		end)

		it("answers nil for what is not a timestamp", function()
			assert.is_nil(Iso8601.toEpoch(nil))
			assert.is_nil(Iso8601.toEpoch(42))
			assert.is_nil(Iso8601.toEpoch(""))
			assert.is_nil(Iso8601.toEpoch("tomorrow"))
			assert.is_nil(Iso8601.toEpoch("2026-13-01T00:00:00Z"))
			assert.is_nil(Iso8601.toEpoch("2026-11-30T24:00:00Z"))
			assert.is_nil(Iso8601.toEpoch("2026-11-30T06:00:00 CET"))
		end)

		it("answers nil for a JSON null sentinel", function()
			local sentinel = setmetatable({}, {
				__tostring = function()
					return "null"
				end,
			})
			assert.is_nil(Iso8601.toEpoch(sentinel))
		end)
	end)

	describe("fromEpoch", function()
		it("writes UTC with a Z", function()
			assert.are.equal("2026-11-30T06:00:00Z", Iso8601.fromEpoch(1796018400))
		end)

		it("round-trips through toEpoch", function()
			assert.are.equal(1796018400, Iso8601.toEpoch(Iso8601.fromEpoch(1796018400)))
		end)

		it("answers nil for a non-number", function()
			assert.is_nil(Iso8601.fromEpoch(nil))
			assert.is_nil(Iso8601.fromEpoch("soon"))
		end)
	end)
end)
