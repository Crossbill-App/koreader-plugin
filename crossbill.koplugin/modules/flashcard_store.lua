--[[
Flashcard Store for Crossbill Sync

The SQLite half of `modules/flashcard_service`: each book's cached flashcards in
the server's order with each rating's interval, when the device last fetched
them and whether the book reviews at session start, the queue of ratings and suspends made on the device, and when
a review last opened by itself for each book.

The service takes this store as a dependency, so its spec runs against
`spec/support/fake_flashcard_store.lua` instead of the reader's SQLite binding.
]]

local Log = require("modules/log")
local log = Log.forModule("FlashcardStore")
local PluginIdentity = require("modules/plugin_identity")
local SqliteStore = require("modules/sqlite_store")

local FlashcardStore = {}
FlashcardStore.__index = FlashcardStore

local DB_FILENAME = PluginIdentity.namespace .. "_flashcards.sqlite3"

local SCHEMA = [[
CREATE TABLE IF NOT EXISTS flashcard (
    client_book_id TEXT NOT NULL,
    position       INTEGER NOT NULL,
    flashcard_id   INTEGER NOT NULL,
    question       TEXT NOT NULL,
    answer         TEXT NOT NULL,
    chapter_name   TEXT,
    due_at         INTEGER,
    again_seconds  INTEGER,
    hard_seconds   INTEGER,
    good_seconds   INTEGER,
    easy_seconds   INTEGER,
    PRIMARY KEY (client_book_id, position)
);

CREATE TABLE IF NOT EXISTS flashcard_fetch_meta (
    client_book_id          TEXT PRIMARY KEY,
    fetched_at              INTEGER NOT NULL,
    review_at_session_start INTEGER NOT NULL
);

CREATE TABLE IF NOT EXISTS flashcard_review_queue (
    seq            INTEGER PRIMARY KEY AUTOINCREMENT,
    client_book_id TEXT NOT NULL,
    flashcard_id   INTEGER NOT NULL,
    outcome        TEXT NOT NULL,
    reviewed_at    TEXT NOT NULL,
    uploaded       INTEGER NOT NULL DEFAULT 0
);

CREATE INDEX IF NOT EXISTS idx_flashcard_review_queue_book ON flashcard_review_queue(client_book_id);

CREATE TABLE IF NOT EXISTS flashcard_review_shown (
    client_book_id TEXT PRIMARY KEY,
    shown_at       INTEGER NOT NULL
);
]]

local DELETE_BOOK_CARDS = "DELETE FROM flashcard WHERE client_book_id = ?"

local DELETE_BOOK_UPLOADED_ENTRIES = "DELETE FROM flashcard_review_queue WHERE client_book_id = ? AND uploaded = 1"

local INSERT_CARD = [[
INSERT INTO flashcard (
    client_book_id, position, flashcard_id, question, answer, chapter_name,
    due_at, again_seconds, hard_seconds, good_seconds, easy_seconds
) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
]]

local UPSERT_FETCH_META = [[
INSERT OR REPLACE INTO flashcard_fetch_meta (
    client_book_id, fetched_at, review_at_session_start
) VALUES (?, ?, ?)
]]

local SELECT_BOOK_CARDS = [[
SELECT flashcard_id, question, answer, chapter_name,
       due_at, again_seconds, hard_seconds, good_seconds, easy_seconds
FROM flashcard
WHERE client_book_id = ?
ORDER BY position ASC
]]

local SELECT_FETCH_META = [[
SELECT fetched_at, review_at_session_start
FROM flashcard_fetch_meta
WHERE client_book_id = ?
LIMIT 1
]]

local INSERT_ENTRY = [[
INSERT INTO flashcard_review_queue (
    client_book_id, flashcard_id, outcome, reviewed_at
) VALUES (?, ?, ?, ?)
]]

local SELECT_PENDING_ENTRIES = [[
SELECT seq, flashcard_id, outcome, reviewed_at
FROM flashcard_review_queue
WHERE uploaded = 0
ORDER BY seq ASC
LIMIT ?
]]

-- A chunk is the oldest pending entries, so "up to its last seq" is exactly that
-- chunk, without one placeholder per entry.
local MARK_UPLOADED_THROUGH = "UPDATE flashcard_review_queue SET uploaded = 1 WHERE uploaded = 0 AND seq <= ?"

local SELECT_BOOK_ENTRY_CARD_IDS = "SELECT DISTINCT flashcard_id FROM flashcard_review_queue WHERE client_book_id = ?"

local SELECT_SHOWN_AT = "SELECT shown_at FROM flashcard_review_shown WHERE client_book_id = ? LIMIT 1"

local UPSERT_SHOWN_AT = "INSERT OR REPLACE INTO flashcard_review_shown (client_book_id, shown_at) VALUES (?, ?)"

--- Create a store over the flashcard database.
function FlashcardStore:new()
	local instance = setmetatable({}, FlashcardStore)
	instance.store = SqliteStore:new("FlashcardStore")
	return instance
end

--- Open the database in KOReader's settings directory, creating it when needed.
function FlashcardStore:open(data_dir)
	return self.store:open(data_dir .. "/" .. DB_FILENAME, SCHEMA)
end

--- Close the database connection.
function FlashcardStore:close()
	self.store:close()
end

local function insertCard(db, client_book_id, position, card)
	local intervals = card.intervals or {}
	return db:exec(
		INSERT_CARD,
		SqliteStore.binds(
			client_book_id,
			position,
			card.id,
			card.question,
			card.answer,
			card.chapter_name,
			card.due_at,
			intervals.again,
			intervals.hard,
			intervals.good,
			intervals.easy
		)
	)
end

--- Replace a book's cards and fetch meta, and drop its uploaded queue entries, in one transaction.
function FlashcardStore:replaceBook(client_book_id, cards, fetch_meta)
	local replaced = self.store:transaction(function(db)
		if not db:exec(DELETE_BOOK_CARDS, SqliteStore.binds(client_book_id)) then
			return false
		end
		for position, card in ipairs(cards) do
			if not insertCard(db, client_book_id, position, card) then
				return false
			end
		end
		if not db:exec(DELETE_BOOK_UPLOADED_ENTRIES, SqliteStore.binds(client_book_id)) then
			return false
		end
		return db:exec(
			UPSERT_FETCH_META,
			SqliteStore.binds(client_book_id, fetch_meta.fetched_at, fetch_meta.review_at_session_start and 1 or 0)
		)
	end)

	if replaced then
		self.store:checkpoint()
		log.dbg("Cached", #cards, "flashcards for", client_book_id)
	end
	return replaced
end

-- SQLite answers integers as int64 cdata, a different table key from the same
-- Lua number and no JSON value, so every integer column goes through tonumber.
local function cardFromRow(row)
	return {
		id = tonumber(row[1]),
		question = row[2],
		answer = row[3],
		chapter_name = row[4],
		due_at = tonumber(row[5]),
		intervals = {
			again = tonumber(row[6]),
			hard = tonumber(row[7]),
			good = tonumber(row[8]),
			easy = tonumber(row[9]),
		},
	}
end

--- A book's cached cards in the order the server sent them.
function FlashcardStore:getBook(client_book_id)
	return self.store:query(SELECT_BOOK_CARDS, SqliteStore.binds(client_book_id), cardFromRow) or {}
end

--- When the device last fetched a book and whether it reviews at session start, nil if never fetched.
function FlashcardStore:getFetchMeta(client_book_id)
	local rows = self.store:query(SELECT_FETCH_META, SqliteStore.binds(client_book_id), function(row)
		return { fetched_at = tonumber(row[1]), review_at_session_start = tonumber(row[2]) == 1 }
	end)
	return rows and rows[1] or nil
end

--- Queue one rating or suspend made on the device.
function FlashcardStore:addEntry(entry)
	return self.store:exec(
		INSERT_ENTRY,
		SqliteStore.binds(entry.client_book_id, entry.flashcard_id, entry.outcome, entry.reviewed_at)
	)
end

--- Flush the write-ahead log into the database file.
function FlashcardStore:checkpoint()
	self.store:checkpoint()
end

--- Up to `limit` entries not yet uploaded, from every book, oldest first.
function FlashcardStore:pendingEntries(limit)
	local rows = self.store:query(SELECT_PENDING_ENTRIES, SqliteStore.binds(limit), function(row)
		return {
			seq = tonumber(row[1]),
			flashcard_id = tonumber(row[2]),
			outcome = row[3],
			reviewed_at = row[4],
		}
	end)
	return rows or {}
end

--- Mark every pending entry up to and including `last_seq` as delivered to the server.
function FlashcardStore:markUploadedThrough(last_seq)
	return self.store:exec(MARK_UPLOADED_THROUGH, SqliteStore.binds(last_seq))
end

--- The ids of a book's cards that have a queued entry, uploaded or not, as a set.
function FlashcardStore:reviewedCardIds(client_book_id)
	local ids = {}
	self.store:query(SELECT_BOOK_ENTRY_CARD_IDS, SqliteStore.binds(client_book_id), function(row)
		ids[tonumber(row[1])] = true
		return true
	end)
	return ids
end

--- When a review last opened by itself for a book, nil if never.
function FlashcardStore:getShownAt(client_book_id)
	local rows = self.store:query(SELECT_SHOWN_AT, SqliteStore.binds(client_book_id), function(row)
		return tonumber(row[1])
	end)
	return rows and rows[1] or nil
end

--- Record when a review opened by itself for a book.
function FlashcardStore:setShownAt(client_book_id, shown_at)
	return self.store:exec(UPSERT_SHOWN_AT, SqliteStore.binds(client_book_id, shown_at))
end

return FlashcardStore
