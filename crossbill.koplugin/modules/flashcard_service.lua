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
  FlashcardService:uploadPending() -> ok, uploaded_count
  FlashcardService:refreshBook(client_book_id) -> ok
  FlashcardService:refreshIfOnline(client_book_id) -> ok
  FlashcardService:dueCards(client_book_id) -> cards
  FlashcardService:recordRating(client_book_id, flashcard_id, rating) -> ok
  FlashcardService:recordSuspend(client_book_id, flashcard_id) -> ok
  FlashcardService:shownRecently(client_book_id) -> boolean
  FlashcardService:autoShowCards(client_book_id) -> cards|nil
  FlashcardService:markShown(client_book_id)
]]

local Iso8601 = require("modules/iso8601")
local Log = require("modules/log")
local log = Log.forModule("FlashcardService")
local Network = require("modules/network")

local FlashcardService = {}
FlashcardService.__index = FlashcardService

local MAX_ENTRIES_PER_UPLOAD = 1000
local AUTO_SHOW_INTERVAL_SECONDS = 8 * 3600
-- The book-open refresh runs on the UI thread, so a server that hangs must not
-- hold the page for the sync's 15 and 60 seconds.
local REFRESH_BLOCK_TIMEOUT = 5
local REFRESH_TOTAL_TIMEOUT = 10
local RATINGS = { "again", "hard", "good", "easy" }
local SUSPEND = "suspend"

local function isRating(value)
	for _, rating in ipairs(RATINGS) do
		if rating == value then
			return true
		end
	end
	return false
end

--- Create a service over a flashcard store, an api client and a clock (os.time by default).
function FlashcardService:new(deps)
	local instance = setmetatable({}, FlashcardService)
	instance.store = deps.store
	instance.api_client = deps.api_client
	instance.now = deps.now or os.time
	return instance
end

-- KOReader's JSON decodes null to a sentinel that is not nil, and binding one
-- in SQLite raises, so every nullable field passes through a type check.
local function asText(value)
	if type(value) == "string" then
		return value
	end
	return nil
end

local function previewEpochs(previews)
	local epochs = {}
	if type(previews) ~= "table" then
		return epochs
	end
	for _, rating in ipairs(RATINGS) do
		epochs[rating] = Iso8601.toEpoch(previews[rating])
	end
	return epochs
end

local function cardFromResponse(card)
	if type(card) ~= "table" then
		return nil
	end
	local id = tonumber(card.id)
	local question = asText(card.question)
	local answer = asText(card.answer)
	if not id or not question or not answer then
		return nil
	end
	return {
		id = id,
		question = question,
		answer = answer,
		chapter_name = asText(card.chapter_name),
		due_at = Iso8601.toEpoch(card.due),
		previews = previewEpochs(card.previews),
	}
end

local function cardsFromResponse(flashcards)
	local cards = {}
	if type(flashcards) ~= "table" then
		return cards
	end
	for _, flashcard in ipairs(flashcards) do
		local card = cardFromResponse(flashcard)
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
	if code == 404 then
		log.info("The server has no flashcard review endpoint yet; keeping", #entries, "entries queued")
		return false
	end
	if code ~= 200 then
		log.warn("Flashcard review upload failed:", err or tostring(code))
		return false
	end
	return self.store:markUploadedThrough(entries[#entries].seq)
end

--- Upload every queued entry from every book, oldest first, in chunks the server accepts.
function FlashcardService:uploadPending()
	local uploaded = 0
	while true do
		local entries = self.store:pendingEntries(MAX_ENTRIES_PER_UPLOAD)
		if #entries == 0 then
			return true, uploaded
		end
		if not self:_uploadChunk(entries) then
			return false, uploaded
		end
		uploaded = uploaded + #entries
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

	return self.store:replaceBook(client_book_id, cardsFromResponse(data.flashcards), {
		fetched_at = Iso8601.toEpoch(data.fetched_at) or self.now(),
		review_at_session_start = data.review_at_session_start == true,
	})
end

--- Upload the queue and refresh a book only when already online; any failure leaves the cache.
function FlashcardService:refreshIfOnline(client_book_id)
	if not Network.isConnected() then
		return false
	end

	-- Called from a KOReader event handler with nothing around it to catch a
	-- raise, the server's refusal included; the next sync reports that one.
	local ok, refreshed = pcall(Network.withTimeouts, REFRESH_BLOCK_TIMEOUT, REFRESH_TOTAL_TIMEOUT, function()
		self:uploadPending()
		return self:refreshBook(client_book_id)
	end)
	if not ok then
		log.warn("Flashcard refresh failed:", tostring(refreshed))
		return false
	end
	return refreshed
end

local function isDue(card, now)
	return card.due_at == nil or card.due_at <= now
end

local function intervalsFrom(previews, fetched_at)
	local intervals = {}
	for _, rating in ipairs(RATINGS) do
		if previews[rating] and fetched_at then
			intervals[rating] = previews[rating] - fetched_at
		end
	end
	return intervals
end

--- The book's new or due cards not reviewed here, in the server's order, each with `intervals` in seconds.
function FlashcardService:dueCards(client_book_id)
	local now = self.now()
	local meta = self.store:getFetchMeta(client_book_id)
	local fetched_at = meta and meta.fetched_at
	local reviewed = self.store:reviewedCardIds(client_book_id)

	local due = {}
	for _, card in ipairs(self.store:getBook(client_book_id)) do
		if not reviewed[card.id] and isDue(card, now) then
			card.intervals = intervalsFrom(card.previews or {}, fetched_at)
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
	if not isRating(rating) then
		log.warn("Refusing to queue an unknown rating:", tostring(rating))
		return false
	end
	return self:_queue(client_book_id, flashcard_id, rating)
end

--- Queue a suspend made on the device.
function FlashcardService:recordSuspend(client_book_id, flashcard_id)
	return self:_queue(client_book_id, flashcard_id, SUSPEND)
end

--- Whether a review opened by itself for the book in the last 8 hours.
function FlashcardService:shownRecently(client_book_id)
	local shown_at = self.store:getShownAt(client_book_id)
	if not shown_at then
		return false
	end
	-- A clock set back before the last show must not hold the review off until
	-- it catches up again.
	local elapsed = self.now() - shown_at
	return elapsed >= 0 and elapsed < AUTO_SHOW_INTERVAL_SECONDS
end

--- The due cards when a review should open by itself (switch on, none shown for 8 hours), else nil.
function FlashcardService:autoShowCards(client_book_id)
	local meta = self.store:getFetchMeta(client_book_id)
	if not meta or not meta.review_at_session_start or self:shownRecently(client_book_id) then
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
	return self.store:setShownAt(client_book_id, self.now())
end

return FlashcardService
