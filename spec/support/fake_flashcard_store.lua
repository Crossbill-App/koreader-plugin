--[[
In-memory stand-in for `modules/flashcard_store`.

The service takes its store as a dependency, so specs hand it this one instead
of the reader's SQLite binding. It keeps the same contract: a book's cards come
back in the order they were cached, a replace drops that book's uploaded queue
entries and keeps its pending ones, pending entries come back oldest first from
every book, and the ids of a book's queued entries hide its cards.

Follows `spec/support/fake_session_store.lua`, down to `fails_at` for the tests
that need a store to misbehave.
]]

local FakeFlashcardStore = {}
FakeFlashcardStore.__index = FakeFlashcardStore

--- Create a store that keeps its rows in tables
function FakeFlashcardStore:new()
	return setmetatable({
		cards = {},
		meta = {},
		entries = {},
		shown = {},
		checkpoints = 0,
		next_seq = 1,
		-- Set to "addEntry" or "markUploadedThrough" to make that call fail.
		fails_at = nil,
	}, FakeFlashcardStore)
end

local function copy(value)
	if type(value) ~= "table" then
		return value
	end
	local copied = {}
	for key, field in pairs(value) do
		copied[key] = copy(field)
	end
	return copied
end

--- Replace a book's cards and fetch meta, dropping its uploaded entries
function FakeFlashcardStore:replaceBook(client_book_id, cards, fetch_meta)
	self.cards[client_book_id] = copy(cards)
	self.meta[client_book_id] = copy(fetch_meta)
	local kept = {}
	for _, entry in ipairs(self.entries) do
		if not (entry.client_book_id == client_book_id and entry.uploaded) then
			table.insert(kept, entry)
		end
	end
	self.entries = kept
	return true
end

--- A book's cached cards in the order they were cached
function FakeFlashcardStore:getBook(client_book_id)
	return copy(self.cards[client_book_id] or {})
end

--- A book's fetch meta, nil if never fetched
function FakeFlashcardStore:getFetchMeta(client_book_id)
	return copy(self.meta[client_book_id])
end

--- Queue one entry
function FakeFlashcardStore:addEntry(entry)
	if self.fails_at == "addEntry" then
		return false
	end
	local stored = copy(entry)
	stored.seq = self.next_seq
	stored.uploaded = false
	self.next_seq = self.next_seq + 1
	table.insert(self.entries, stored)
	return true
end

function FakeFlashcardStore:checkpoint()
	self.checkpoints = self.checkpoints + 1
end

--- Up to `limit` entries not yet uploaded, oldest first
function FakeFlashcardStore:pendingEntries(limit)
	local pending = {}
	for _, entry in ipairs(self.entries) do
		if #pending >= limit then
			break
		end
		if not entry.uploaded then
			table.insert(pending, {
				seq = entry.seq,
				flashcard_id = entry.flashcard_id,
				outcome = entry.outcome,
				reviewed_at = entry.reviewed_at,
			})
		end
	end
	return pending
end

--- Mark every pending entry up to `last_seq` uploaded
function FakeFlashcardStore:markUploadedThrough(last_seq)
	if self.fails_at == "markUploadedThrough" then
		return false
	end
	for _, entry in ipairs(self.entries) do
		if entry.seq <= last_seq then
			entry.uploaded = true
		end
	end
	return true
end

--- The ids of a book's queued cards, as a set
function FakeFlashcardStore:reviewedCardIds(client_book_id)
	local ids = {}
	for _, entry in ipairs(self.entries) do
		if entry.client_book_id == client_book_id then
			ids[entry.flashcard_id] = true
		end
	end
	return ids
end

--- When a review last opened by itself for a book
function FakeFlashcardStore:getShownAt(client_book_id)
	return self.shown[client_book_id]
end

--- Record when a review opened by itself for a book
function FakeFlashcardStore:setShownAt(client_book_id, shown_at)
	self.shown[client_book_id] = shown_at
	return true
end

return FakeFlashcardStore
