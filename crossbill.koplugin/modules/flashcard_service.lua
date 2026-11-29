--[[
Flashcard Service for Crossbill Sync

UI-free logic behind the session-start review: uploading the ratings and
suspends queued on the device, caching each book's flashcards, deciding which
of them are due by the device clock, and whether a review should open by
itself.

Only the server runs FSRS, so a card rated or suspended here stays hidden until
the next fetch of its book replaces the cache with due times that know about it.

Public API:
  FlashcardService:new({ store, api_client, now })
  FlashcardService:uploadPending() -> ok
  FlashcardService:refreshBook(client_book_id) -> ok
  FlashcardService:syncBook(client_book_id) -> ok
  FlashcardService:refreshIfOnline(client_book_id)
  FlashcardService:dueCards(client_book_id) -> cards
  FlashcardService:recordRating(client_book_id, flashcard_id, rating) -> ok
  FlashcardService:recordSuspend(client_book_id, flashcard_id) -> ok
  FlashcardService:checkpoint()
  FlashcardService:autoShowCards(client_book_id, { refresh }) -> cards|nil
  FlashcardService:markShown(client_book_id)
]]

local FlashcardOutcome = require("modules/flashcard_outcome")
local Iso8601 = require("modules/iso8601")
local JsonValue = require("modules/json_value")
local Log = require("modules/log")
local log = Log.forModule("FlashcardService")
local Network = require("modules/network")

local FlashcardService = {}
FlashcardService.__index = FlashcardService

local MAX_ENTRIES_PER_UPLOAD = 1000
local RECENT_SECONDS = 8 * 3600
-- The book-open refresh runs on the UI thread, so a server that hangs must not
-- hold the page for the sync's 15 and 60 seconds.
local REFRESH_BLOCK_TIMEOUT = 5
local REFRESH_TOTAL_TIMEOUT = 10
local RATINGS = FlashcardOutcome.RATINGS

--- Create a service over a flashcard store, an api client and a clock (os.time by default).
function FlashcardService:new(deps)
	local instance = setmetatable({}, FlashcardService)
	instance.store = deps.store
	instance.api_client = deps.api_client
	instance.now = deps.now or os.time
	return instance
end

local function intervalsFrom(previews, fetched_at)
	local intervals = {}
	if type(previews) ~= "table" then
		return intervals
	end
	for _, rating in ipairs(RATINGS) do
		local preview = Iso8601.toEpoch(previews[rating])
		if preview then
			intervals[rating] = preview - fetched_at
		end
	end
	return intervals
end

local function cardFromResponse(card, fetched_at)
	if type(card) ~= "table" then
		return nil
	end
	local id = tonumber(card.id)
	local question = JsonValue.asText(card.question)
	local answer = JsonValue.asText(card.answer)
	if not id or not question or not answer then
		return nil
	end
	return {
		id = id,
		question = question,
		answer = answer,
		chapter_name = JsonValue.asText(card.chapter_name),
		due_at = Iso8601.toEpoch(card.due),
		intervals = intervalsFrom(card.previews, fetched_at),
	}
end

local function cardsFromResponse(flashcards, fetched_at)
	local cards = {}
	if type(flashcards) ~= "table" then
		return cards
	end
	for _, flashcard in ipairs(flashcards) do
		local card = cardFromResponse(flashcard, fetched_at)
		if card then
			table.insert(cards, card)
		else
			log.warn("Skipping a flashcard the server sent without an id, question or answer")
		end
	end
	return cards
end

function FlashcardService:_uploadChunk(entries)
	local code, _, err = self.api_client:uploadFlashcardReviews(entries)
	if code ~= 200 then
		log.warn("Flashcard review upload answered", tostring(code), "- keeping", #entries, "entries queued", err)
		return false
	end
	return self.store:markUploadedThrough(entries[#entries].seq)
end

--- Upload every queued entry from every book, oldest first, in chunks the server accepts.
function FlashcardService:uploadPending()
	while true do
		local entries = self.store:pendingEntries(MAX_ENTRIES_PER_UPLOAD)
		if #entries == 0 then
			return true
		end
		if not self:_uploadChunk(entries) then
			return false
		end
	end
end

--- Fetch a book's flashcards and replace its cache; a 404 caches no cards with the switch off.
function FlashcardService:refreshBook(client_book_id)
	local code, data, err = self.api_client:getBookFlashcards(client_book_id)

	if code == 404 then
		log.dbg("No flashcards for this book on the server (404)")
		return self.store:replaceBook(client_book_id, {}, {
			fetched_at = self.now(),
			review_at_session_start = false,
		})
	end

	if code ~= 200 or type(data) ~= "table" then
		log.warn("Failed to fetch flashcards:", err or tostring(code))
		return false
	end

	local fetched_at = Iso8601.toEpoch(data.fetched_at) or self.now()
	return self.store:replaceBook(client_book_id, cardsFromResponse(data.flashcards, fetched_at), {
		fetched_at = self.now(),
		review_at_session_start = data.review_at_session_start == true,
	})
end

--- Upload the queue, then refresh the book, so the due times it brings back already reflect the queue.
function FlashcardService:syncBook(client_book_id)
	self:uploadPending()
	return self:refreshBook(client_book_id)
end

--- Sync the book only when already online, under short timeouts; any failure leaves the cache.
function FlashcardService:refreshIfOnline(client_book_id)
	if not Network.isConnected() then
		return
	end

	-- Called from a KOReader event handler with nothing around it to catch a
	-- raise, the server's refusal included; the next sync reports that one.
	local ok, err = pcall(Network.withTimeouts, REFRESH_BLOCK_TIMEOUT, REFRESH_TOTAL_TIMEOUT, function()
		self:syncBook(client_book_id)
	end)
	if not ok then
		log.warn("Flashcard refresh failed:", tostring(err))
	end
end

local function isDue(card, now)
	return card.due_at == nil or card.due_at <= now
end

--- The book's new or due cards not reviewed here, in the server's order, each with `intervals` in seconds.
function FlashcardService:dueCards(client_book_id)
	local now = self.now()
	local reviewed = self.store:reviewedCardIds(client_book_id)
	local due = {}
	for _, card in ipairs(self.store:getBook(client_book_id)) do
		if not reviewed[card.id] and isDue(card, now) then
			table.insert(due, card)
		end
	end
	return due
end

function FlashcardService:_queue(client_book_id, flashcard_id, outcome)
	local added = self.store:addEntry({
		client_book_id = client_book_id,
		flashcard_id = flashcard_id,
		outcome = outcome,
		reviewed_at = Iso8601.fromEpoch(self.now()),
	})
	if not added then
		log.err("Failed to queue a", outcome, "for flashcard", tostring(flashcard_id))
	end
	return added
end

--- Queue a rating ("again", "hard", "good" or "easy") made on the device.
function FlashcardService:recordRating(client_book_id, flashcard_id, rating)
	if not FlashcardOutcome.isRating(rating) then
		log.warn("Refusing to queue an unknown rating:", tostring(rating))
		return false
	end
	return self:_queue(client_book_id, flashcard_id, rating)
end

--- Queue a suspend made on the device.
function FlashcardService:recordSuspend(client_book_id, flashcard_id)
	return self:_queue(client_book_id, flashcard_id, FlashcardOutcome.SUSPEND)
end

--- Move the review's queued entries from the write-ahead log into the database file.
function FlashcardService:checkpoint()
	self.store:checkpoint()
end

function FlashcardService:_isRecent(since)
	if not since then
		return false
	end
	-- A clock set back before `since` must not hold anything off until it
	-- catches up again.
	local elapsed = self.now() - since
	return elapsed >= 0 and elapsed < RECENT_SECONDS
end

function FlashcardService:_shownRecently(client_book_id)
	return self:_isRecent(self.store:getShownAt(client_book_id))
end

-- The book-open refresh runs on the UI thread, and a recent sync or refresh
-- already brought what it would.
function FlashcardService:_fetchedRecently(client_book_id)
	local meta = self.store:getFetchMeta(client_book_id)
	return self:_isRecent(meta and meta.fetched_at)
end

--- The due cards when a review should open by itself, refreshing the book first if asked, else nil.
function FlashcardService:autoShowCards(client_book_id, opts)
	if self:_shownRecently(client_book_id) then
		return nil
	end
	if opts and opts.refresh and not self:_fetchedRecently(client_book_id) then
		self:refreshIfOnline(client_book_id)
	end
	local meta = self.store:getFetchMeta(client_book_id)
	if not meta or not meta.review_at_session_start then
		return nil
	end
	local cards = self:dueCards(client_book_id)
	if #cards == 0 then
		return nil
	end
	return cards
end

--- Record that a review opened by itself for the book now.
function FlashcardService:markShown(client_book_id)
	self.store:setShownAt(client_book_id, self.now())
end

return FlashcardService
