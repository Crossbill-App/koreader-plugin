--[[
Stub for the SQLite binding KOReader bundles as `lua-ljsqlite3/init`.

`modules/sqlite_store` holds a reference to it, and the stores built on it reach
it that way, so requiring any of them, or main.lua, needs it to exist. None of
them touches it until a store is opened: the modules above those stores take
one as a dependency and specs hand them an in-memory stand-in instead
(`spec/support/fake_session_store.lua`, `spec/support/fake_snapshot_store.lua`,
`spec/support/fake_flashcard_store.lua`). `spec/sqlite_store_spec.lua` stubs
`open` per test with busted to reach SqliteStore's own error paths.

So this refuses loudly rather than pretending to be a database. Reaching the
error means a spec has started exercising code that really does talk to SQLite;
give it a real binding then, do not widen the stub.
]]

local SQ3 = {}

--- Open a database
-- @param path string Where the database lives
function SQ3.open(path)
	error("lua-ljsqlite3 stub: opening a database is not implemented, asked for: " .. tostring(path))
end

return SQ3
