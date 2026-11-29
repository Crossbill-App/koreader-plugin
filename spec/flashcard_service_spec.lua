local Iso8601 = require("modules/iso8601")
local UpgradeRequired = require("modules/upgrade_required")
local FakeFlashcardStore = require("fake_flashcard_store")
local FakeNetwork = require("fake_network")

-- Seeded before the require so the service never reaches a socket; see
-- spec/digest_service_spec.lua.
local network = FakeNetwork:new()

local real_network = package.loaded["modules/network"]
package.loaded["modules/network"] = network
local FlashcardService = require("modules/flashcard_service")
package.loaded["modules/network"] = real_network

local BOOK = "b9c1"
local OTHER_BOOK = "a7f3"
local FETCHED_AT = "2026-11-30T06:00:00Z"
local FETCHED_AT_EPOCH = 1796018400
local HOUR = 3600
local DAY = 24 * HOUR

-- KOReader's JSON decodes null to a function sentinel rather than nil.
local JSON_NULL = function() end

local function previews()
	return {
		again = Iso8601.fromEpoch(FETCHED_AT_EPOCH + 8 * HOUR),
		hard = Iso8601.fromEpoch(FETCHED_AT_EPOCH + DAY),
		good = Iso8601.fromEpoch(FETCHED_AT_EPOCH + 2 * DAY),
		easy = Iso8601.fromEpoch(FETCHED_AT_EPOCH + 4 * DAY),
	}
end

local function card(id, due, fields)
	local flashcard = {
		id = id,
		question = "Question " .. tostring(id),
		answer = "Answer " .. tostring(id),
		chapter_name = "Chapter " .. tostring(id),
		due = due,
		previews = previews(),
	}
	for key, value in pairs(fields or {}) do
		flashcard[key] = value
	end
	return flashcard
end

local function response(flashcards, review_at_session_start)
	return {
		review_at_session_start = review_at_session_start ~= false,
		fetched_at = FETCHED_AT,
		flashcards = flashcards,
	}
end

--- Build an api client answering the fetch with queued tuples and recording uploads
-- @param fetches table|nil Array of { code, data, err }, the last standing for the rest
-- @param uploads table|nil Array of upload codes, the last standing for the rest
local function apiAnswering(fetches, uploads)
	fetches = fetches or { { 200, response({}) } }
	uploads = uploads or { 200 }
	return {
		fetched = {},
		uploaded = {},
		getBookFlashcards = function(self, client_book_id)
			table.insert(self.fetched, client_book_id)
			local answer = fetches[math.min(#self.fetched, #fetches)]
			return answer[1], answer[2], answer[3]
		end,
		uploadFlashcardReviews = function(self, entries)
			table.insert(self.uploaded, entries)
			local code = uploads[math.min(#self.uploaded, #uploads)]
			return code, code == 200 and { applied = #entries, ignored = 0 } or nil, nil
		end,
	}
end

describe("FlashcardService", function()
	local store, clock

	local function serviceWith(api)
		return FlashcardService:new({
			store = store,
			api_client = api,
			now = function()
				return clock
			end,
		})
	end

	local function idsOf(cards)
		local ids = {}
		for _, due in ipairs(cards) do
			table.insert(ids, due.id)
		end
		return ids
	end

	local function outcomesOf(entries)
		local outcomes = {}
		for _, entry in ipairs(entries) do
			table.insert(outcomes, entry.flashcard_id .. ":" .. entry.outcome)
		end
		return outcomes
	end

	before_each(function()
		store = FakeFlashcardStore:new()
		clock = FETCHED_AT_EPOCH + HOUR
		network.reset()
	end)

	describe("refreshBook", function()
		it("caches the book's cards in the order the server sent them", function()
			local service = serviceWith(apiAnswering({ { 200, response({ card(3), card(1), card(2) }) } }))

			assert.is_true(service:refreshBook(BOOK))

			assert.are.same({ 3, 1, 2 }, idsOf(store:getBook(BOOK)))
		end)

		it("keeps the book's review switch, and when the device clock says it was fetched", function()
			local service = serviceWith(apiAnswering({ { 200, response({}, true) } }))

			service:refreshBook(BOOK)

			assert.are.same({ fetched_at = clock, review_at_session_start = true }, store:getFetchMeta(BOOK))
		end)

		it("reads the due time as an epoch and each preview as seconds from the server's fetch time", function()
			local service =
				serviceWith(apiAnswering({ { 200, response({ card(1, "2026-11-29T21:04:00.250000+00:00") }) } }))

			service:refreshBook(BOOK)

			local cached = store:getBook(BOOK)[1]
			assert.are.equal(FETCHED_AT_EPOCH - 8 * HOUR - 56 * 60, cached.due_at)
			assert.are.same({ again = 8 * HOUR, hard = DAY, good = 2 * DAY, easy = 4 * DAY }, cached.intervals)
		end)

		it("reads a JSON null due and chapter name as absent", function()
			local service = serviceWith(apiAnswering({
				{ 200, response({ card(1, JSON_NULL, { chapter_name = JSON_NULL }) }) },
			}))

			assert.is_true(service:refreshBook(BOOK))

			local cached = store:getBook(BOOK)[1]
			assert.is_nil(cached.due_at)
			assert.is_nil(cached.chapter_name)
		end)

		it("measures the previews from the device clock for a JSON null fetch time", function()
			local fetched = response({ card(1) })
			fetched.fetched_at = JSON_NULL
			local service = serviceWith(apiAnswering({ { 200, fetched } }))

			assert.is_true(service:refreshBook(BOOK))

			assert.are.equal(FETCHED_AT_EPOCH + 8 * HOUR - clock, store:getBook(BOOK)[1].intervals.again)
		end)

		it("reads a JSON null review switch as off", function()
			local fetched = response({ card(1) })
			fetched.review_at_session_start = JSON_NULL
			local service = serviceWith(apiAnswering({ { 200, fetched } }))

			assert.is_true(service:refreshBook(BOOK))

			assert.is_false(store:getFetchMeta(BOOK).review_at_session_start)
		end)

		it("caches no cards for a JSON null card list", function()
			local service = serviceWith(apiAnswering({ { 200, response(JSON_NULL) } }))

			assert.is_true(service:refreshBook(BOOK))

			assert.are.same({}, store:getBook(BOOK))
		end)

		it("reads JSON null previews as no intervals", function()
			local service = serviceWith(apiAnswering({ { 200, response({ card(1, nil, { previews = JSON_NULL }) }) } }))

			assert.is_true(service:refreshBook(BOOK))

			assert.are.same({}, store:getBook(BOOK)[1].intervals)
		end)

		it("reads one JSON null preview as absent and keeps the others", function()
			local some_previews = previews()
			some_previews.good = JSON_NULL
			local service =
				serviceWith(apiAnswering({ { 200, response({ card(1, nil, { previews = some_previews }) }) } }))

			assert.is_true(service:refreshBook(BOOK))

			local cached = store:getBook(BOOK)[1].intervals
			assert.is_nil(cached.good)
			assert.are.equal(DAY, cached.hard)
		end)

		it("skips a card with no id, question or answer and keeps the rest", function()
			local service = serviceWith(apiAnswering({
				{ 200, response({ card(1), card(JSON_NULL), card(3, nil, { question = JSON_NULL }), card(4) }) },
			}))

			service:refreshBook(BOOK)

			assert.are.same({ 1, 4 }, idsOf(store:getBook(BOOK)))
		end)

		it("caches an unknown book, or a server without the endpoint, as no cards with the switch off", function()
			store:replaceBook(BOOK, { { id = 9, question = "q", answer = "a", intervals = {} } }, {
				review_at_session_start = true,
			})
			local service = serviceWith(apiAnswering({ { 404, nil, nil } }))

			assert.is_true(service:refreshBook(BOOK))

			assert.are.same({}, store:getBook(BOOK))
			assert.is_false(store:getFetchMeta(BOOK).review_at_session_start)
		end)

		it("leaves the cache alone when the fetch fails", function()
			store:replaceBook(BOOK, { { id = 9, question = "q", answer = "a", intervals = {} } }, {
				review_at_session_start = true,
			})
			local service = serviceWith(apiAnswering({ { 500, nil, "Fetch failed: 500" } }))

			assert.is_false(service:refreshBook(BOOK))

			assert.are.same({ 9 }, idsOf(store:getBook(BOOK)))
		end)

		it("drops the book's uploaded entries and keeps its pending ones and other books'", function()
			local service = serviceWith(apiAnswering())
			service:recordRating(BOOK, 1, "good")
			service:recordRating(OTHER_BOOK, 2, "good")
			service:uploadPending()
			service:recordRating(BOOK, 3, "hard")

			service:refreshBook(BOOK)

			assert.are.same({ "2:good", "3:hard" }, outcomesOf(store.entries))
			assert.are.same({ "3:hard" }, outcomesOf(store:pendingEntries(1000)))
		end)

		it("lets the server's refusal out", function()
			local refusal = UpgradeRequired.new()
			local service = serviceWith({
				getBookFlashcards = function()
					error(refusal, 0)
				end,
			})

			local ok, err = pcall(service.refreshBook, service, BOOK)

			assert.is_false(ok)
			assert.are.equal(refusal, err)
		end)
	end)

	describe("uploadPending", function()
		it("sends nothing when nothing is queued", function()
			local api = apiAnswering()

			assert.is_true(serviceWith(api):uploadPending())

			assert.are.same({}, api.uploaded)
		end)

		it("sends every book's entries oldest first and keeps them, marked uploaded", function()
			local api = apiAnswering()
			local service = serviceWith(api)
			service:recordRating(BOOK, 1, "good")
			service:recordSuspend(OTHER_BOOK, 2)
			service:recordRating(BOOK, 3, "again")

			assert.is_true(service:uploadPending())

			assert.are.same({ "1:good", "2:suspend", "3:again" }, outcomesOf(api.uploaded[1]))
			assert.are.equal(3, #store.entries)
			assert.are.same({}, store:pendingEntries(1000))
		end)

		it("sends at most 1000 entries a request", function()
			local api = apiAnswering()
			local service = serviceWith(api)
			for id = 1, 2500 do
				service:recordRating(BOOK, id, "good")
			end

			service:uploadPending()

			assert.are.same({ 1000, 1000, 500 }, { #api.uploaded[1], #api.uploaded[2], #api.uploaded[3] })
			assert.are.equal(1, api.uploaded[1][1].flashcard_id)
			assert.are.equal(1001, api.uploaded[2][1].flashcard_id)
			assert.are.equal(2500, api.uploaded[3][500].flashcard_id)
		end)

		it("keeps the entries queued for a server that has no such endpoint yet", function()
			local service = serviceWith(apiAnswering(nil, { 404 }))
			service:recordRating(BOOK, 1, "good")

			assert.is_false(service:uploadPending())

			assert.are.same({ "1:good" }, outcomesOf(store:pendingEntries(1000)))
		end)

		it("stops at a chunk the store would not mark uploaded, rather than send it again", function()
			store.fails_at = "markUploadedThrough"
			-- The 500 ends the loop a resend would otherwise never leave.
			local api = apiAnswering(nil, { 200, 500 })
			local service = serviceWith(api)
			service:recordRating(BOOK, 1, "good")

			assert.is_false(service:uploadPending())

			assert.are.equal(1, #api.uploaded)
		end)

		it("keeps the chunks after a failed one queued", function()
			local api = apiAnswering(nil, { 200, 500 })
			local service = serviceWith(api)
			for id = 1, 1500 do
				service:recordRating(BOOK, id, "good")
			end

			assert.is_false(service:uploadPending())

			assert.are.equal(500, #store:pendingEntries(1000))
			assert.are.equal(1001, store:pendingEntries(1)[1].flashcard_id)
		end)
	end)

	local function apiRecordingSteps(steps)
		return {
			uploadFlashcardReviews = function()
				table.insert(steps, { step = "upload", timeouts = network.timeouts })
				return 200, { applied = 1, ignored = 0 }
			end,
			getBookFlashcards = function()
				table.insert(steps, { step = "fetch", timeouts = network.timeouts })
				return 200, response({ card(1) })
			end,
		}
	end

	describe("syncBook", function()
		it("uploads the queue before it fetches the book", function()
			local steps = {}
			local service = serviceWith(apiRecordingSteps(steps))
			service:recordRating(OTHER_BOOK, 5, "easy")

			assert.is_true(service:syncBook(BOOK))

			assert.are.same({ { step = "upload" }, { step = "fetch" } }, steps)
			assert.are.same({ 1 }, idsOf(store:getBook(BOOK)))
		end)

		it("still refreshes the book when the upload failed", function()
			local api = apiAnswering({ { 200, response({ card(1) }) } }, { 500 })
			local service = serviceWith(api)
			service:recordRating(BOOK, 2, "good")

			assert.is_true(service:syncBook(BOOK))

			assert.are.same({ BOOK }, api.fetched)
		end)
	end)

	describe("refreshIfOnline", function()
		it("does nothing offline", function()
			local api = apiAnswering()
			local service = serviceWith(api)
			service:recordRating(BOOK, 1, "good")

			service:refreshIfOnline(BOOK)

			assert.are.same({}, api.uploaded)
			assert.are.same({}, api.fetched)
		end)

		it("syncs the book online, every request under the short timeouts", function()
			network.connected = true
			local steps = {}
			local service = serviceWith(apiRecordingSteps(steps))
			service:recordRating(BOOK, 1, "good")

			service:refreshIfOnline(BOOK)

			local short = { block = 5, total = 10 }
			assert.are.same({ { step = "upload", timeouts = short }, { step = "fetch", timeouts = short } }, steps)
			assert.is_nil(network.timeouts)
		end)

		it("swallows whatever the refresh raised and keeps the cache", function()
			network.connected = true
			store:replaceBook(BOOK, { { id = 9, question = "q", answer = "a", intervals = {} } }, {
				review_at_session_start = true,
			})
			local service = serviceWith({
				getBookFlashcards = function()
					error(UpgradeRequired.new(), 0)
				end,
			})

			assert.has_no.errors(function()
				service:refreshIfOnline(BOOK)
			end)

			assert.are.same({ 9 }, idsOf(store:getBook(BOOK)))
		end)
	end)

	describe("dueCards", function()
		local function cached(flashcards)
			serviceWith(apiAnswering({ { 200, response(flashcards) } })):refreshBook(BOOK)
		end

		it("keeps new cards and cards due by the device clock, in the cached order", function()
			cached({
				card(1, Iso8601.fromEpoch(FETCHED_AT_EPOCH - DAY)),
				card(2, Iso8601.fromEpoch(FETCHED_AT_EPOCH + 30 * 60)),
				card(3, Iso8601.fromEpoch(FETCHED_AT_EPOCH + HOUR)),
				card(4, Iso8601.fromEpoch(FETCHED_AT_EPOCH + 2 * HOUR)),
				card(5, nil),
			})

			assert.are.same({ 1, 2, 3, 5 }, idsOf(serviceWith(apiAnswering()):dueCards(BOOK)))
		end)

		it("hides a card rated or suspended on the device until the next fetch", function()
			cached({ card(1), card(2), card(3) })
			local service = serviceWith(apiAnswering({ { 200, response({ card(1), card(2), card(3) }) } }))

			service:recordRating(BOOK, 1, "good")
			service:recordSuspend(BOOK, 3)

			assert.are.same({ 2 }, idsOf(service:dueCards(BOOK)))

			service:uploadPending()
			assert.are.same({ 2 }, idsOf(service:dueCards(BOOK)))

			service:refreshBook(BOOK)
			assert.are.same({ 1, 2, 3 }, idsOf(service:dueCards(BOOK)))
		end)

		it("keeps hiding a card whose rating was not uploaded, whatever the fetch says", function()
			cached({ card(1), card(2) })
			local service = serviceWith(apiAnswering({ { 200, response({ card(1), card(2) }) } }, { 500 }))
			service:recordRating(BOOK, 1, "again")
			service:uploadPending()

			service:refreshBook(BOOK)

			assert.are.same({ 2 }, idsOf(service:dueCards(BOOK)))
		end)

		it("does not hide a card for a rating of the same id in another book", function()
			cached({ card(1) })
			local service = serviceWith(apiAnswering())

			service:recordRating(OTHER_BOOK, 1, "good")

			assert.are.same({ 1 }, idsOf(service:dueCards(BOOK)))
		end)

		it("gives each card its intervals from the fetch to each rating's preview", function()
			cached({ card(1) })

			local due = serviceWith(apiAnswering()):dueCards(BOOK)[1]

			assert.are.same({ again = 8 * HOUR, hard = DAY, good = 2 * DAY, easy = 4 * DAY }, due.intervals)
		end)

		it("answers nothing for a book never fetched", function()
			assert.are.same({}, serviceWith(apiAnswering()):dueCards(BOOK))
		end)
	end)

	describe("recording", function()
		it("queues a rating with the device time in UTC", function()
			assert.is_true(serviceWith(apiAnswering()):recordRating(BOOK, 41, "hard"))

			assert.are.same({
				client_book_id = BOOK,
				flashcard_id = 41,
				outcome = "hard",
				reviewed_at = "2026-11-30T07:00:00Z",
				seq = 1,
				uploaded = false,
			}, store.entries[1])
		end)

		it("queues a suspend", function()
			serviceWith(apiAnswering()):recordSuspend(BOOK, 42)

			assert.are.same({ "42:suspend" }, outcomesOf(store.entries))
		end)

		it("refuses a rating the server does not know", function()
			assert.is_false(serviceWith(apiAnswering()):recordRating(BOOK, 41, "suspend"))

			assert.are.same({}, store.entries)
		end)

		it("checkpoints the store when asked, not on each entry", function()
			local service = serviceWith(apiAnswering())
			service:recordRating(BOOK, 41, "hard")
			service:recordSuspend(BOOK, 42)

			service:checkpoint()

			assert.are.equal(1, store.checkpoints)
		end)

		it("reports a store that would not queue the entry", function()
			store.fails_at = "addEntry"

			assert.is_false(serviceWith(apiAnswering()):recordRating(BOOK, 41, "good"))
		end)
	end)

	describe("autoShowCards", function()
		local function cachedWithSwitch(review_at_session_start, flashcards)
			serviceWith(apiAnswering({ { 200, response(flashcards or { card(1) }, review_at_session_start) } })):refreshBook(
				BOOK
			)
		end

		it("hands over the due cards for a book with the switch on", function()
			cachedWithSwitch(true)

			assert.are.same({ 1 }, idsOf(serviceWith(apiAnswering()):autoShowCards(BOOK)))
		end)

		it("never opens for a book with the switch off", function()
			cachedWithSwitch(false)

			assert.is_nil(serviceWith(apiAnswering()):autoShowCards(BOOK))
		end)

		it("does not open with nothing due", function()
			cachedWithSwitch(true, { card(1, Iso8601.fromEpoch(FETCHED_AT_EPOCH + DAY)) })

			assert.is_nil(serviceWith(apiAnswering()):autoShowCards(BOOK))
		end)

		it("does not open for a book never fetched", function()
			assert.is_nil(serviceWith(apiAnswering()):autoShowCards(BOOK))
		end)

		it("waits 8 hours after a review opened by itself", function()
			cachedWithSwitch(true)
			local service = serviceWith(apiAnswering())
			service:markShown(BOOK)

			clock = clock + 8 * HOUR - 1
			assert.is_nil(service:autoShowCards(BOOK))

			clock = clock + 1
			assert.are.same({ 1 }, idsOf(service:autoShowCards(BOOK)))
		end)

		it("refreshes a book never fetched first when asked, and decides on what came back", function()
			network.connected = true
			local api = apiAnswering({ { 200, response({ card(1) }) } })

			assert.are.same({ 1 }, idsOf(serviceWith(api):autoShowCards(BOOK, { refresh = true })))

			assert.are.same({ BOOK }, api.fetched)
		end)

		it("decides from the cache alone when not asked to refresh", function()
			network.connected = true
			cachedWithSwitch(true)
			local api = apiAnswering()

			assert.are.same({ 1 }, idsOf(serviceWith(api):autoShowCards(BOOK)))

			assert.are.same({}, api.fetched)
		end)

		it("skips the refresh within 8 hours of a review it opened", function()
			network.connected = true
			cachedWithSwitch(true)
			clock = clock + 8 * HOUR
			local api = apiAnswering()
			local service = serviceWith(api)
			service:markShown(BOOK)

			assert.is_nil(service:autoShowCards(BOOK, { refresh = true }))

			assert.are.same({}, api.fetched)
		end)

		it("skips the refresh within 8 hours of the book's last fetch", function()
			network.connected = true
			cachedWithSwitch(true)
			clock = clock + 8 * HOUR - 1
			local api = apiAnswering()

			local cards = serviceWith(api):autoShowCards(BOOK, { refresh = true })

			assert.are.same({}, api.fetched)
			assert.are.same({ 1 }, idsOf(cards))
		end)

		it("refreshes a book last fetched 8 hours ago or more", function()
			network.connected = true
			cachedWithSwitch(true)
			clock = clock + 8 * HOUR
			local api = apiAnswering({ { 200, response({ card(1) }) } })

			serviceWith(api):autoShowCards(BOOK, { refresh = true })

			assert.are.same({ BOOK }, api.fetched)
		end)

		it("refreshes once the clock has been set back before the last fetch", function()
			network.connected = true
			cachedWithSwitch(true)
			clock = clock - DAY
			local api = apiAnswering({ { 200, response({ card(1) }) } })

			serviceWith(api):autoShowCards(BOOK, { refresh = true })

			assert.are.same({ BOOK }, api.fetched)
		end)

		it("keeps each book's 8 hours apart", function()
			cachedWithSwitch(true)
			local service = serviceWith(apiAnswering())

			service:markShown(OTHER_BOOK)

			assert.are.same({ 1 }, idsOf(service:autoShowCards(BOOK)))
		end)

		it("opens again once the clock has been set back before the last show", function()
			cachedWithSwitch(true)
			local service = serviceWith(apiAnswering())
			service:markShown(BOOK)

			clock = clock - DAY

			assert.are.same({ 1 }, idsOf(service:autoShowCards(BOOK)))
		end)
	end)
end)
