local SQ3 = require("lua-ljsqlite3/init")
local SqliteStore = require("modules/sqlite_store")

--- Build a database connection that raises on chosen statements
-- What the binding does with a statement SQLite cannot prepare, such as a
-- DROP COLUMN for a column that is already gone.
-- @param refused table Set of SQL strings exec raises on
-- @return table The connection stand-in, with `executed` listing what ran
local function connectionRefusing(refused)
	local connection = { executed = {} }
	function connection.exec(self, sql)
		table.insert(self.executed, sql)
		if refused[sql] then
			error("no such column")
		end
	end
	function connection.close() end
	return connection
end

describe("SqliteStore", function()
	describe("open", function()
		local opened

		after_each(function()
			if opened then
				opened:revert()
				opened = nil
			end
		end)

		it("opens and runs every later migration when one fails", function()
			local connection = connectionRefusing({ ["ALTER TABLE t DROP COLUMN gone"] = true })
			opened = stub(SQ3, "open").returns(connection)
			local store = SqliteStore:new("Spec")

			local ok = store:open("/settings/spec.sqlite3", "CREATE TABLE IF NOT EXISTS t (id INTEGER)", {
				"ALTER TABLE t DROP COLUMN gone",
				"ALTER TABLE t DROP COLUMN still_there",
			})

			assert.is_true(ok)
			assert.is_true(store:isOpen())
			assert.are.same({
				"PRAGMA journal_mode=WAL;",
				"CREATE TABLE IF NOT EXISTS t (id INTEGER)",
				"ALTER TABLE t DROP COLUMN gone",
				"ALTER TABLE t DROP COLUMN still_there",
			}, connection.executed)
		end)

		it("opens when every migration fails, as on a database that already has them all", function()
			local connection = connectionRefusing({
				["ALTER TABLE t DROP COLUMN a"] = true,
				["ALTER TABLE t DROP COLUMN b"] = true,
			})
			opened = stub(SQ3, "open").returns(connection)
			local store = SqliteStore:new("Spec")

			assert.is_true(store:open("/settings/spec.sqlite3", "CREATE TABLE IF NOT EXISTS t (id INTEGER)", {
				"ALTER TABLE t DROP COLUMN a",
				"ALTER TABLE t DROP COLUMN b",
			}))
			assert.is_true(store:isOpen())
		end)

		it("refuses to open when the schema itself fails", function()
			local schema = "CREATE TABLE IF NOT EXISTS t (id INTEGER)"
			opened = stub(SQ3, "open").returns(connectionRefusing({ [schema] = true }))
			local store = SqliteStore:new("Spec")

			assert.is_false(store:open("/settings/spec.sqlite3", schema, {}))
			assert.is_false(store:isOpen())
		end)
	end)
end)
