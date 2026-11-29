--[[
API Client Module for Crossbill Sync

Provides a clean interface for communicating with the Crossbill server API.
Handles highlight uploads, and other API operations.

Every public method answers the same way: `code, data, error`, where `code` is
the HTTP status the server replied with, nil when nothing answered at all, and
success is `code == 200`. The GETs and the POSTs used to disagree about that --
the POSTs handed back a boolean -- which left every caller remembering which
kind of call it was making.

The status alone says whether the call succeeded. The data is whatever the
server sent with it, which is nil when it sent nothing -- some endpoints answer
with a status only -- so a caller that needs a body is the one that checks for
one. A 200 whose body would not decode is not a success with a complaint
attached but no usable answer at all, and is reported the way a request that
never arrived is: no status, and an error saying which call it was.
]]

local AuthFailed = require("modules/auth_failed")
local Network = require("modules/network")
local UpgradeRequired = require("modules/upgrade_required")
local Log = require("modules/log")
local log = Log.forModule("ApiClient")

-- Handle empty array JSON serialization
local JSON = require("json")
-- The most reliable way to get the marker for an empty array is to decode one
local empty_array = JSON.decode("[]") or {}

--- Fetch JSON, refusing to answer when the server turns this plugin away
-- These three wrappers are this module's only route to the network, so the
-- refusal is recognised in one place and a call added later inherits it. It is
-- raised rather than returned, which is what makes that inheritance real: a
-- returned refusal is only inherited by a caller that remembers to look for it
-- in the error slot, while a raised one travels past every step that does not
-- mention it to the one place that catches it.
-- @param url string The URL to fetch
-- @param token string|nil Bearer token for authorization
-- @return number|nil HTTP status code
-- @return table|nil Parsed JSON response
-- @return any Error message
local function getJson(url, token)
	local code, response_data, err = Network.getJson(url, token)
	UpgradeRequired.raiseIfRefused(code, response_data)
	return code, response_data, err
end

--- Post JSON, refusing to answer when the server turns this plugin away
-- @param url string The URL to post to
-- @param payload table The data to send
-- @param token string|nil Bearer token for authorization
-- @return number|nil HTTP status code
-- @return table|nil Parsed JSON response
-- @return any Error message
local function postJson(url, payload, token)
	local code, response_data, err = Network.postJson(url, payload, token)
	UpgradeRequired.raiseIfRefused(code, response_data)
	return code, response_data, err
end

--- Post a multipart body, refusing to answer when the server turns us away
-- @param url string The URL to post to
-- @param parts table Array of file and field parts
-- @param token string|nil Bearer token for authorization
-- @return number|nil HTTP status code
-- @return table|nil Parsed JSON response
-- @return any Error message
local function postMultipart(url, parts, token)
	local code, response_data, err = Network.postMultipart(url, parts, token)
	UpgradeRequired.raiseIfRefused(code, response_data)
	return code, response_data, err
end

--- The server's own message for a failure when it sent one, else the status
-- @param code number HTTP status code
-- @param response_data table|nil Decoded response body
-- @return string
local function serverReason(code, response_data)
	if type(response_data) == "table" and type(response_data.message) == "string" then
		return response_data.message
	end
	return tostring(code)
end

local ApiClient = {}
ApiClient.__index = ApiClient

--- Create a new ApiClient instance
-- @param settings Settings instance
-- @param auth Auth instance
-- @return ApiClient instance
function ApiClient:new(settings, auth)
	local instance = setmetatable({}, ApiClient)
	instance.settings = settings
	instance.auth = auth
	return instance
end

--- Send a request carrying a bearer token, once more if the token is refused
-- A token the server revoked before its recorded expiry stays cached until that
-- expiry passes, so without this every later call fails with a 401 the reader
-- can do nothing about. Forgetting the tokens sends the retry through a fresh
-- login; a second 401 is the server's answer, and is reported as one.
-- @param what string What the request carries, for the log lines
-- @param send function Called with a bearer token; returns code, body, error
-- @return number|nil HTTP status code
-- @return table|string|nil Response body
-- @return any Error message
function ApiClient:_sendAuthorized(what, send)
	--- Send once with a freshly fetched token, saying so when nothing answered
	-- @return number|nil, table|string|nil, any The status, body and error
	local function attempt()
		local token, auth_err = self.auth:getValidToken()
		if not token then
			-- No request goes out, so there is no status to report: this arrives
			-- at the wrappers below on their `not code` path, which hands the
			-- error on as it is. An auth failure that came with nothing to say is
			-- still typed, so the caller can still tell what kind it was.
			return nil, nil, auth_err or AuthFailed.new("Authentication failed")
		end

		local code, body, err = send(token)
		if not code then
			log.err("Network error for", what, err)
		end
		return code, body, err
	end

	local code, body, err = attempt()
	if code ~= 401 then
		return code, body, err
	end

	log.info("Token refused for", what, "- logging in again")
	self.auth:clearTokens()

	return attempt()
end

--- Fetch a JSON resource with the caller's bearer token
-- Every GET the plugin makes answers the same three ways: a 200, 404 for a book
-- the server has never been told about, and anything else a failure carrying its
-- status. A 200 is a success whether or not a body came with it: reading an
-- empty one as a failure handed the caller a 200 and an error at the same time,
-- which every caller that goes by the status read as success anyway.
-- @param path string Path below the API root, starting with a slash
-- @param what string What is being fetched, for the log lines
-- @return number|nil HTTP status code, nil when there was no usable answer
-- @return table|nil Response data, nil when the server sent no body
-- @return any Error message, nil on success
function ApiClient:_authorizedGet(path, what)
	local api_url = self.settings:getApiUrl() .. path

	local code, response_data, err = self:_sendAuthorized(what, function(token)
		log.dbg("Fetching", what, "from", api_url)
		return getJson(api_url, token)
	end)

	if not code then
		return nil, nil, err or "Network error"
	end

	if code == 200 then
		if err then
			-- Network only reports an error alongside a status for a body it could
			-- not decode. Nothing about that answer is usable, so it is reported
			-- without one rather than as a 200 the caller has to disbelieve.
			log.warn("Fetching", what, "answered 200 with a body that would not decode")
			return nil, nil, what .. ": the server answered 200 with a body that would not decode"
		end

		log.dbg("Fetched", what)
		return code, response_data, nil
	end

	if code == 404 then
		log.dbg("Book not found (404) fetching", what)
		return code, nil, nil
	end

	log.warn("Fetching", what, "failed with code:", code)
	return code, nil, "Fetch failed: " .. tostring(code)
end

--- Post with the caller's bearer token and judge the answer
-- Every POST the plugin makes answers the same two ways: a 200, or a failure
-- carrying its status. As with a fetch, the body is not part of that verdict: a
-- caller that acts on what the server sent back -- the counts of a highlight
-- push, the book an upload returns -- checks for it and says what its absence
-- cost, which the status could never say for it.
-- @param path string Path below the API root, starting with a slash
-- @param what string What is being sent, for the log lines
-- @param failure string|nil What to call a failure, "Upload failed" by default
-- @param post function Called with the URL and a token; returns code, body, error
-- @return number|nil HTTP status code, nil when there was no usable answer
-- @return table|nil Response data, nil when the server sent no body
-- @return any Error message, nil on success
function ApiClient:_authorizedSend(path, what, failure, post)
	local api_url = self.settings:getApiUrl() .. path

	local code, response_data, err = self:_sendAuthorized(what, function(token)
		log.dbg("Sending", what, "to", api_url)
		return post(api_url, token)
	end)

	if not code then
		return nil, nil, err or "Network error"
	end

	if code == 200 then
		if err then
			-- As in a fetch: a body that would not decode leaves no usable answer,
			-- so there is no status to report either.
			log.warn("Sending", what, "answered 200 with a body that would not decode")
			return nil, nil, what .. ": the server answered 200 with a body that would not decode"
		end

		log.info("Uploaded", what)
		return code, response_data, nil
	end

	log.warn("Uploading", what, "failed with code:", code)
	return code, nil, (failure or "Upload failed") .. ": " .. serverReason(code, response_data)
end

--- Post a JSON payload with the caller's bearer token
-- @param path string Path below the API root, starting with a slash
-- @param payload table The data to send
-- @param what string What is being sent, for the log lines
-- @param failure string|nil What to call a failure, "Upload failed" by default
-- @return number|nil, table|nil, any The status, response data and error
function ApiClient:_authorizedPost(path, payload, what, failure)
	return self:_authorizedSend(path, what, failure, function(api_url, token)
		return postJson(api_url, payload, token)
	end)
end

--- Post a multipart body with the caller's bearer token
-- @param path string Path below the API root, starting with a slash
-- @param parts table Array of file and field parts
-- @param what string What is being sent, for the log lines
-- @param failure string|nil What to call a failure, "Upload failed" by default
-- @return number|nil, table|nil, any The status, response data and error
function ApiClient:_authorizedMultipart(path, parts, what, failure)
	return self:_authorizedSend(path, what, failure, function(api_url, token)
		return postMultipart(api_url, parts, token)
	end)
end

--- Upload highlights to the server
-- Removals ride inside the upload rather than in a call of their own: one round
-- trip on an e-reader's WiFi, and one server transaction, so a sync cannot die
-- between the two halves. The field is left out entirely when there is nothing
-- to remove, which is the payload every older plugin sent.
-- @param client_book_id string The client-side book ID (hash of title|author)
-- @param highlights table Array of highlights; one the device made since its
--   last pull carries is_new, which lets the server revive a copy it had
--   removed or deleted under the same text
-- @param device_id string|nil Identifier of the device the highlights came from
-- @param removed_ids table|nil Server ids of highlights deleted on this device
-- @return number|nil HTTP status code, 200 on success
-- @return table|nil Response data containing book_id, highlights_created,
--   highlights_skipped, highlights_removed
-- @return any Error message, nil on success
function ApiClient:uploadHighlights(client_book_id, highlights, device_id, removed_ids)
	local payload = {
		client_book_id = client_book_id,
		-- An empty Lua table encodes as a JSON object, which the server rejects
		-- where it expects a list. A removal-only push carries no highlights, so
		-- the empty case has to be the decoder's array marker.
		highlights = (#highlights > 0) and highlights or empty_array,
		device_id = device_id,
		removed_ids = (removed_ids and #removed_ids > 0) and removed_ids or nil,
	}

	return self:_authorizedPost("/highlights/sync", payload, "highlights")
end

--- Get book metadata from server by client_book_id
-- @param client_book_id string The client-side book ID (hash of title|author)
-- @return number|nil HTTP status code
-- @return table|nil Response data containing book_id, bookname, author, has_ebook
-- @return any Error message, nil on success
function ApiClient:getBookMetadata(client_book_id)
	return self:_authorizedGet("/ereader/books/" .. client_book_id, "book metadata")
end

--- Get a book's chapter digests from the server by client_book_id
-- @param client_book_id string The client-side book ID (hash of title|author)
-- @return number|nil HTTP status code
-- @return table|nil Response data containing an "items" array of chapter digests
-- @return any Error message, nil on success
function ApiClient:getBookDigest(client_book_id)
	return self:_authorizedGet("/ereader/books/" .. client_book_id .. "/digest", "book digests")
end

--- Get a book's highlights from the server by client_book_id
-- The server is the master copy: this returns every live highlight of the book,
-- including ones made on other devices.
-- @param client_book_id string The client-side book ID (hash of title|author)
-- @return number|nil HTTP status code
-- @return table|nil Array of highlight items, empty when the book has none
-- @return any Error message, nil on success
function ApiClient:getHighlights(client_book_id)
	local code, response_data, err =
		self:_authorizedGet("/ereader/books/" .. client_book_id .. "/highlights", "highlights")
	if code ~= 200 then
		return code, nil, err
	end

	-- An empty list decodes to the JSON library's array marker rather than a
	-- plain table, so copy the items into one. A 200 that carried no body at all
	-- is a book with no highlights and answers with the same empty array this
	-- method promises: handing back nil instead would have the pull report a
	-- fetch failure over an answer that succeeded.
	local items = {}
	if response_data and type(response_data.items) == "table" then
		for _, item in ipairs(response_data.items) do
			table.insert(items, item)
		end
	end

	log.dbg("Fetched", #items, "highlights")
	return code, items, nil
end

--- The form parts of a book upload, page_count left out when unknown
-- @param client_book_id string The client-side book ID (hash of title|author)
-- @param page_count number|nil KOReader's page count for the book
-- @param epub_data string The EPUB file binary data
-- @param filename string The EPUB's file name
-- @return table Array of multipart parts
local function bookUploadParts(client_book_id, page_count, epub_data, filename)
	local parts = {
		{ name = "epub", filename = filename, content_type = "application/epub+zip", data = epub_data },
		{ name = "client_book_id", data = client_book_id },
	}
	if page_count then
		table.insert(parts, { name = "page_count", data = tostring(page_count) })
	end
	return parts
end

--- Create a book on the server from its EPUB, a no-op for a book it already has
-- @param client_book_id string The client-side book ID (hash of title|author)
-- @param page_count number|nil KOReader's page count for the book
-- @param epub_data string The EPUB file binary data
-- @param filename string The EPUB's file name
-- @return number|nil HTTP status code, 200 on success
-- @return table|nil Book metadata, the shape getBookMetadata returns
-- @return any Error message, nil on success
function ApiClient:uploadBook(client_book_id, page_count, epub_data, filename)
	local parts = bookUploadParts(client_book_id, page_count, epub_data, filename)
	return self:_authorizedMultipart("/ereader/books", parts, "the book", "Book upload failed")
end

--- Get every active flashcard of a book, with the review switch and the fetch time.
function ApiClient:getBookFlashcards(client_book_id)
	return self:_authorizedGet("/ereader/books/" .. client_book_id .. "/flashcards", "book flashcards")
end

local function reviewEntryPayload(entry)
	if entry.outcome == "suspend" then
		return { flashcard_id = entry.flashcard_id, action = "suspend" }
	end
	return { flashcard_id = entry.flashcard_id, rating = entry.outcome, reviewed_at = entry.reviewed_at }
end

--- Upload queued ratings and suspends, each `{flashcard_id, outcome, reviewed_at}`, oldest first.
function ApiClient:uploadFlashcardReviews(entries)
	local reviews = {}
	for _, entry in ipairs(entries) do
		table.insert(reviews, reviewEntryPayload(entry))
	end
	return self:_authorizedPost("/ereader/flashcard_reviews", { reviews = reviews }, "flashcard reviews")
end

local function unixToISO8601(timestamp)
	if not timestamp then
		return nil
	end
	-- Convert to number (handles LuaJIT cdata int64 from SQLite)
	local ts = tonumber(timestamp)
	if not ts then
		return nil
	end
	return os.date("!%Y-%m-%dT%H:%M:%SZ", ts)
end

--- Upload reading sessions to the server for a single book
-- @param client_book_id string The client-side book ID (hash of title|author)
-- @param sessions table Array of session records from SessionTracker
-- @return number|nil HTTP status code, 200 on success
-- @return table|nil Response data (success, message, created_count, skipped_duplicate_count)
-- @return any Error message, nil on success
function ApiClient:uploadReadingSessions(client_book_id, sessions)
	-- Transform sessions to API format
	local api_sessions = {}
	for _, session in ipairs(sessions) do
		local api_session = {
			start_time = unixToISO8601(session.start_time),
			end_time = unixToISO8601(session.end_time),
			device_id = session.device_id,
			start_page = session.start_page and tonumber(session.start_page) or 0,
			end_page = session.end_page and tonumber(session.end_page) or 0,
		}

		-- Map position data based on type
		if session.position_type == "xpointer" then
			api_session.start_xpoint = session.start_position
			api_session.end_xpoint = session.end_position
		else
			api_session.start_xpoint = ""
			api_session.end_xpoint = ""
		end

		-- Left out when there are none: an empty table would encode as an
		-- object, and the server reads a missing list as an empty one.
		if session.page_views and #session.page_views > 0 then
			api_session.page_views = {}
			for i, page_view in ipairs(session.page_views) do
				api_session.page_views[i] = {
					start_xpoint = page_view.start_xpoint,
					end_xpoint = page_view.end_xpoint,
					shown_at = unixToISO8601(page_view.shown_at),
					-- tonumber, as for the times: SQLite hands back cdata int64
					duration_seconds = tonumber(page_view.duration_seconds),
				}
			end
		end

		table.insert(api_sessions, api_session)
	end

	log.info("Prepared", #api_sessions, "sessions for upload")

	local payload = {
		client_book_id = client_book_id,
		sessions = (#api_sessions > 0) and api_sessions or empty_array,
	}

	return self:_authorizedPost("/reading_sessions/sync", payload, "reading sessions")
end

return ApiClient
