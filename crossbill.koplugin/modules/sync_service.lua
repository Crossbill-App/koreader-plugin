--[[
Sync Service Module for Crossbill Sync

Orchestrates the complete sync workflow including:
- Highlight extraction and upload
- Pulling the server's highlights back into the book
- Reading session upload
- Flashcard review upload and the book's flashcard refresh
- Creating the book from its EPUB when the server has none

Extracted from main.lua to improve separation of concerns.
The main plugin handles lifecycle events and UI, while this
module handles the sync business logic.
]]

local Log = require("modules/log")
local log = Log.forModule("SyncService")
local BookIdentity = require("modules/book_identity")
local BookMetadata = require("modules/book_metadata")
local DeviceIdentity = require("modules/device_identity")
local HighlightExtractor = require("modules/highlight_extractor")
local HighlightImporter = require("modules/highlight_importer")
local NoteEdits = require("modules/note_edits")
local UpgradeRequired = require("modules/upgrade_required")

local SyncService = {}
SyncService.__index = SyncService

--- Read a whole file, the default behind the injected reader
-- @param path string The file to read
-- @return string|nil The file's bytes, nil when it could not be read
-- @return string|nil Why it could not be read
local function readWholeFile(path)
	local file, open_err = io.open(path, "rb")
	if not file then
		return nil, open_err or "Failed to open file"
	end

	local data = file:read("*all")
	file:close()
	return data
end

--- Create a new SyncService instance
-- Collaborators come in a table rather than positionally: a caller that wants
-- only some of them (a test, or a sync path that skips the digest refresh) can
-- name those instead of counting nils.
-- @param deps table Collaborators, all optional except api_client:
--   api_client ApiClient instance for server communication
--   session_tracker SessionTracker instance for reading sessions
--   settings Settings instance for configuration
--   digest_service DigestService instance for digest refresh
--   flashcard_service FlashcardService instance for the review queue and cache
--   highlight_importer HighlightImporter instance for the pull
--   highlight_snapshot HighlightSnapshot ledger of the last applied pull
--   read_file function(path) -> data|nil, err, the one thing this service does
--     to the filesystem, injectable so a spec can hand it an EPUB without
--     putting one on disk. Called as a plain function, not a method.
-- @return SyncService instance
function SyncService:new(deps)
	local instance = setmetatable({}, SyncService)
	instance.api_client = deps.api_client
	instance.read_file = deps.read_file or readWholeFile
	instance.session_tracker = deps.session_tracker
	instance.settings = deps.settings
	instance.digest_service = deps.digest_service
	instance.flashcard_service = deps.flashcard_service
	instance.highlight_importer = deps.highlight_importer
	instance.highlight_snapshot = deps.highlight_snapshot
	return instance
end

--- Sync result structure
-- @field success boolean Whether sync completed successfully
-- @field highlights_created number Number of new highlights synced
-- @field highlights_skipped number Number of duplicate highlights skipped
-- @field highlights_removed number Number of highlights withdrawn from devices
-- @field sessions_synced number Number of reading sessions synced
-- @field pull table|nil Importer result of the pull that followed the push
-- @field pull_error string|nil Why the pull did not happen
-- @field error string|nil Error message if sync failed
-- @field upgrade_required table|nil The server's refusal to serve this plugin
--   version, which the sync has already handed to opts.on_upgrade_required

--- Hand the refusal to whoever can put it in front of the reader
-- Reported from within the sync because an autosync's return value has nobody
-- watching it, and through the caller's callback because this service knows
-- nothing about screens. A sync with nobody to tell still stops, quietly.
-- @param err table The refusal
-- @param opts table|nil Sync options; see syncBook
function SyncService:_reportRefusal(err, opts)
	local report = opts and opts.on_upgrade_required
	if not report then
		log.dbg("Nobody to tell that the server refuses this plugin version")
		return
	end

	local ok, report_err = pcall(report, err)
	if not ok then
		log.warn("Reporting the refusal failed:", report_err)
	end
end

--- Execute the complete sync workflow for a book
-- The server's refusal to serve this plugin version is raised by the api client
-- rather than returned, and caught here, once, for the whole attempt: the first
-- refusal ends the sync where it stands, because the remaining calls would only
-- collect the same answer and half a sync is worse than none. Catching it in one
-- place is what lets the steps below read as the plain sequence they are.
-- @param ui table The KOReader UI context
-- @param opts table|nil Options for this sync:
--   confirm_removal function(count) -> boolean, asked before every highlight of
--     a book is withdrawn from the reader's devices. Absent means nobody can be
--     asked, and the mass removal is skipped.
--   on_upgrade_required function(err), called at most once per attempt with the
--     server's refusal to serve this plugin version. Absent means the refusal is
--     only reported in the result.
-- @return table SyncResult with success status and counts
function SyncService:syncBook(ui, opts)
	local result = {
		success = true,
		highlights_created = 0,
		highlights_skipped = 0,
		highlights_removed = 0,
		sessions_synced = 0,
		error = nil,
	}

	local ok, err = pcall(function()
		self:_runSyncSteps(result, ui, opts)
	end)
	if ok then
		return result
	end

	if not UpgradeRequired.is(err) then
		-- Every other error is the caller's to report as it always was: main.lua
		-- wraps the sync in a pcall of its own, and this one must not swallow
		-- what that one exists to catch.
		error(err, 0)
	end

	log.warn("The server refuses this plugin version, abandoning the sync")
	self:_reportRefusal(err, opts)
	result.success = false
	result.upgrade_required = err
	result.error = UpgradeRequired.message(err)
	return result
end

--- Walk the sync's steps in order, filling in the result as they succeed
-- Nothing here watches for the server's refusal: it is raised out of whichever
-- call meets it and caught by syncBook.
-- @param result table The sync result to fill in
-- @param ui table The KOReader UI context
-- @param opts table|nil Sync options; see syncBook
function SyncService:_runSyncSteps(result, ui, opts)
	-- Extract book metadata
	local book_metadata = BookMetadata:new(ui)
	local book_data = book_metadata:extractBookData()
	local doc_path = book_metadata:getDocPath()

	local server_metadata, metadata_err = self:_getServerBookMetadata(book_data.client_book_id)
	if metadata_err then
		-- A fetch that failed for any reason other than "no such book" says
		-- nothing about whether the book is there, so uploading it would only
		-- meet the same failure a step later and report it from further away.
		result.success = false
		result.error = metadata_err
		return
	end

	if not server_metadata then
		local upload_err = self:_uploadBook(book_data, doc_path)
		if upload_err then
			result.success = false
			result.error = upload_err
			return
		end
	end

	-- Stamp notes edited since the last sync, before they are extracted
	self:_stampNoteEdits(ui)

	-- Extract and upload highlights, together with what was deleted here
	local highlight_result = self:_syncHighlights(ui, book_data.client_book_id, doc_path, opts)
	if not highlight_result.success then
		result.success = false
		result.error = highlight_result.error
		return
	end
	result.highlights_created = highlight_result.created
	result.highlights_skipped = highlight_result.skipped
	result.highlights_removed = highlight_result.removed

	-- Bring the server's copy back (best-effort; never fails the sync). The push
	-- above already carried the removals, so this replace confirms them instead
	-- of handing the deleted highlights back to the device.
	self:_applyPull(result, ui, book_data.client_book_id, doc_path)

	-- Upload reading sessions
	local session_result = self:_syncReadingSessions(ui, book_data.client_book_id, doc_path)
	result.sessions_synced = session_result.synced

	self:_syncFlashcards(book_data.client_book_id)

	-- Refresh cached digests (best-effort; never fails the sync)
	self:_refreshDigest(book_data.client_book_id)
end

--- Run a step whose failure is not worth failing the sync over
-- The push has already succeeded by the time most of these run, and an autosync
-- runs while the book is being torn down, so bookkeeping that blows up is logged
-- and forgotten. The one exception is the server's refusal to serve this plugin
-- version: that is not about the step at all, and swallowing it here would leave
-- the reader syncing into a server that answers nothing. Stated once, so no
-- individual pcall has to remember it.
-- @param label string What went wrong, for the log line the failure gets
-- @param fn function The work to attempt, raising whatever went wrong
-- @param default any What to answer with when it failed
-- @return any The work's return value, or `default` when it failed
-- @return string|nil What it failed with, nil when it did not fail
function SyncService:_bookkeeping(label, fn, default)
	local ok, value = pcall(fn)
	if ok then
		return value, nil
	end

	if UpgradeRequired.is(value) then
		error(value, 0)
	end

	log.warn(label .. ":", value)
	return default, tostring(value)
end

--- Stamp the highlights whose note was edited since the last sync
-- Extraction reads the in-memory annotations, so the stamps have to be in place
-- before the highlights are collected for upload.
-- @param ui table The KOReader UI context
function SyncService:_stampNoteEdits(ui)
	if not ui.annotation or not ui.annotation.annotations then
		return
	end

	local stamped = NoteEdits.stamp(ui.annotation.annotations)
	if stamped > 0 then
		log.info("Stamped", stamped, "edited notes")
	end
end

--- Fetch the server's highlights and write them into the open book
-- @param ui table The KOReader UI context
-- @param client_book_id string The client book ID
-- @return table|nil Importer result, or nil when nothing was pulled
-- @return string|nil Error message
function SyncService:_pullHighlights(ui, client_book_id)
	if not self.highlight_importer then
		return nil, "No highlight importer available"
	end

	local code, items, err = self.api_client:getHighlights(client_book_id)
	if code ~= 200 or not items then
		if code == 404 then
			return nil, "Book not found on Crossbill"
		end
		return nil, err or ("Fetch failed: " .. tostring(code))
	end

	return self.highlight_importer:replaceHighlights(ui, items)
end

--- Record the pull's outcome on the sync result
-- A failed pull is reported but never fails the sync: the push already
-- succeeded, and an autosync runs while the book is being torn down.
-- @param result table The sync result to fill in
-- @param ui table The KOReader UI context
-- @param client_book_id string The client book ID
-- @param doc_path string|nil Document file path, which the snapshot is recorded
--   against so the next sync knows whose diff it may trust
function SyncService:_applyPull(result, ui, client_book_id, doc_path)
	if not HighlightImporter.isSupportedBook(ui) then
		-- A book the importer cannot place highlights into is not a failure, so
		-- it is not worth reporting to the user.
		log.dbg("No highlight pull for a fixed-layout book")
		return
	end

	local pull_result, pull_err = self:_bookkeeping("Highlight pull failed", function()
		local pulled, failed = self:_pullHighlights(ui, client_book_id)
		if not pulled then
			-- A pull that came back with a reason and one that blew up are the
			-- same news, so the reason is raised too and both leave by the one
			-- door the refusal cannot be swallowed behind.
			error(failed or "Highlight pull failed", 0)
		end
		return pulled
	end)

	if not pull_result then
		result.pull_error = pull_err
		return
	end

	result.pull = pull_result
	self:_recordSnapshot(client_book_id, pull_result.placed, BookIdentity.fileHash(doc_path))
end

--- Remember the highlights the pull just placed in the book
-- Only a pull that reached the book gets recorded, so an aborted one leaves the
-- previous snapshot describing the state the device is actually in. Like the
-- digest refresh, this is bookkeeping: it never fails a sync whose push already
-- succeeded.
-- @param client_book_id string The client book ID
-- @param placed table|nil Array of {server_id, text} the importer reported
-- @param book_file_hash string|nil Hash of the file the pull went into, which
--   takes ownership of the snapshot from whichever copy held it before
function SyncService:_recordSnapshot(client_book_id, placed, book_file_hash)
	if not self.highlight_snapshot or not placed then
		return
	end

	self:_bookkeeping("Failed to record the highlight snapshot", function()
		self.highlight_snapshot:recordPlaced(client_book_id, placed, book_file_hash)
	end)
end

--- Refresh a book's cached digests after a successful sync
-- Delegates to the digest service. Failures are logged only and never propagate
-- to the sync result, except the server's refusal to serve this plugin version,
-- which the digest service raises and syncBook catches.
-- @param client_book_id string The client book ID
function SyncService:_refreshDigest(client_book_id)
	if not self.digest_service then
		return
	end

	self:_bookkeeping("Error refreshing digests", function()
		local refreshed, err_kind = self.digest_service:refreshBook(client_book_id)
		if not refreshed then
			log.warn("Digest refresh skipped:", err_kind or "unknown")
			return
		end

		log.dbg("Digest refreshed for", client_book_id)
	end)
end

function SyncService:_syncFlashcards(client_book_id)
	if not self.flashcard_service then
		return
	end

	self:_bookkeeping("Error syncing flashcards", function()
		if not self.flashcard_service:syncBook(client_book_id) then
			log.warn("Flashcard refresh skipped")
		end
	end)
end

--- Sync highlights for the current book
-- @param ui table The KOReader UI context
-- @param client_book_id string The client book ID
-- @param doc_path string Document file path
-- @param opts table|nil Sync options; see syncBook
-- @return table Result with success, created, skipped, removed, error
function SyncService:_syncHighlights(ui, client_book_id, doc_path, opts)
	local result = { success = true, created = 0, skipped = 0, removed = 0, error = nil }

	-- Extract highlights
	local highlight_extractor = HighlightExtractor:new(ui)
	local highlights = highlight_extractor:getHighlights(doc_path) or {}

	log.dbg("Found", #highlights, "highlights")

	if #highlights > 0 then
		-- Add chapter numbers to highlights
		highlight_extractor:addChapterNumbers(highlights)
	end

	-- The ledger is shared by every copy of the book, but only this file's own
	-- snapshot says anything about what this file has lost or gained.
	local book_file_hash = BookIdentity.fileHash(doc_path)

	-- Whatever the ledger remembers but the book no longer holds was deleted here
	local removed_ids = self:_removedHighlightIds(client_book_id, highlights, book_file_hash, opts)

	if #highlights == 0 and #removed_ids == 0 then
		log.dbg("Nothing to push")
		return result
	end

	-- Whatever the book holds that the ledger never pulled was made here
	self:_flagNewHighlights(client_book_id, highlights, book_file_hash)

	-- Upload highlights to server
	local upload_code, response, err =
		self.api_client:uploadHighlights(client_book_id, highlights, DeviceIdentity.getDeviceId(), removed_ids)

	if upload_code ~= 200 then
		-- The removals stay unsent, and the snapshot only moves on after a
		-- successful pull, so the next sync diffs them out again.
		result.success = false
		result.error = err
		return result
	end

	if response then
		result.created = response.highlights_created or 0
		result.skipped = response.highlights_skipped or 0
		result.removed = response.highlights_removed or 0
	end

	return result
end

--- Mark the highlights this device made itself before they are pushed
-- A flagged highlight tells the server the reader highlighted the passage
-- deliberately, so a copy it had removed or deleted is revived rather than
-- swallowed as a stale echo. Like the diff, this leans on the ledger: a book
-- that has never pulled, or whose snapshot another copy of it recorded, flags
-- nothing and pushes exactly as it did before.
-- @param client_book_id string The client book ID
-- @param highlights table The highlights about to be pushed, flagged in place
-- @param book_file_hash string|nil Hash of the file being synced
function SyncService:_flagNewHighlights(client_book_id, highlights, book_file_hash)
	if not self.highlight_snapshot then
		return
	end

	-- Unflagged highlights are the old behaviour, which is worth more than a sync
	-- that fails over bookkeeping.
	local flagged = self:_bookkeeping("Failed to flag new highlights", function()
		return self.highlight_snapshot:flagNew(client_book_id, highlights, book_file_hash)
	end, 0)

	if flagged > 0 then
		log.info("Flagging", flagged, "highlights as new on this device")
	end
end

--- Work out which of the book's server highlights were deleted on this device
-- The answer comes from this file's own snapshot, so a book with none of its
-- own -- a first sync, a fixed-layout book, or a second copy of a book another
-- file has pulled -- reports nothing and behaves exactly as it did before
-- removals existed. The pull at the end of this sync gives it one.
-- @param client_book_id string The client book ID
-- @param highlights table The highlights currently in the book
-- @param book_file_hash string|nil Hash of the file being synced
-- @param opts table|nil Sync options; see syncBook
-- @return table Array of server ids to remove, empty when there are none
function SyncService:_removedHighlightIds(client_book_id, highlights, book_file_hash, opts)
	if not self.highlight_snapshot then
		return {}
	end

	-- A diff that blew up removes nothing, which is what a book with no snapshot
	-- of its own does anyway.
	local removed = self:_bookkeeping("Failed to diff the highlight snapshot", function()
		return self.highlight_snapshot:findRemoved(client_book_id, highlights, book_file_hash)
	end)

	if not removed or #removed.ids == 0 then
		return {}
	end

	if removed.mass_removal and not self:_confirmMassRemoval(#removed.ids, opts) then
		log.info("Keeping", #removed.ids, "highlights the device no longer has")
		return {}
	end

	log.info("Removing", #removed.ids, "highlights deleted on this device")
	return removed.ids
end

--- Ask the reader before every highlight of a book leaves their devices
-- A book that lost its whole recorded set at once looks the same whether the
-- reader cleared it out or the file's sidecar was lost or rebuilt underneath it
-- -- which is the case ownership cannot catch, the file being its snapshot's
-- rightful owner either way. Nobody to ask -- an autosync during shutdown --
-- means the server's copy is kept.
-- @param count number How many highlights the removal would cover
-- @param opts table|nil Sync options; see syncBook
-- @return boolean True when the removal may go ahead
function SyncService:_confirmMassRemoval(count, opts)
	local confirm = opts and opts.confirm_removal
	if not confirm then
		log.info("No way to confirm a mass removal, skipping it")
		return false
	end

	local ok, confirmed = pcall(confirm, count)
	if not ok then
		log.warn("Removal confirmation failed:", confirmed)
		return false
	end

	return confirmed == true
end

--- Sync reading sessions for the current book
-- @param ui table The KOReader UI context
-- @param client_book_id client book ide
-- @param doc_path string Document file path
-- @return table Result with success, synced, error
function SyncService:_syncReadingSessions(ui, client_book_id, doc_path)
	local result = { success = true, synced = 0, error = nil }

	if not self.session_tracker or not self.settings:isSessionTrackingEnabled() then
		log.dbg("Session tracking not enabled")
		return result
	end

	if not doc_path then
		log.warn("Cannot get document path for session sync")
		return result
	end

	local book_file_hash = BookIdentity.fileHash(doc_path)

	-- Get unsynced sessions for this book only
	local sessions = self.session_tracker:getUnsyncedSessionsForBook(book_file_hash)
	if #sessions == 0 then
		log.dbg("No reading sessions to sync for current book")
		return result
	end

	log.info("Found", #sessions, "unsynced reading sessions")

	local code, response, err = self.api_client:uploadReadingSessions(client_book_id, sessions)
	-- The endpoint is all-or-nothing, and its answer is what says how it went, so
	-- a 200 that arrived without one is not taken as confirmation: the sessions
	-- stay unsynced and the next sync offers them again, which costs a duplicate
	-- the server discards rather than a reading history nobody kept.
	if code == 200 and response then
		-- Mark all sessions as synced (all-or-nothing API)
		local session_ids = {}
		for _, session in ipairs(sessions) do
			table.insert(session_ids, session.id)
		end
		self.session_tracker:markSessionsSynced(session_ids)

		-- Page Views stay on the device after their sessions sync unless the
		-- reader turned pruning on. Nothing sends them again: they are kept
		-- because they cost little (a few MB a year), and the hidden setting
		-- is there for a reader who would rather have the space.
		if self.settings:shouldPruneSyncedPageViews() then
			self.session_tracker:deletePageViews(session_ids)
		end

		-- A refused session is marked synced too: sending it again changes nothing.
		log.info(
			"Synced",
			#sessions,
			"reading sessions:",
			tostring(response.created_count),
			"created,",
			tostring(response.skipped_duplicate_count),
			"already there,",
			tostring(response.refused_count),
			"refused"
		)
		result.synced = #sessions
	else
		-- On failure, sessions remain unsynced for retry
		log.warn("Failed to sync reading sessions:", err)
		result.success = false
		result.error = err
	end

	return result
end

--- Upload the EPUB so the server creates the book from it
-- @param book_data table The book's client_book_id and page_count
-- @param doc_path string The EPUB's path
-- @return any|nil The error the read or the upload failed with
function SyncService:_uploadBook(book_data, doc_path)
	local epub_data, read_err = self.read_file(doc_path)
	if not epub_data or epub_data == "" then
		log.err("Failed to read EPUB data:", read_err)
		return read_err or "Failed to read EPUB data"
	end

	local filename = BookMetadata.getFilename(doc_path)
	log.info("Book not found on server, uploading", filename, "size:", #epub_data, "bytes")

	local code, metadata, err =
		self.api_client:uploadBook(book_data.client_book_id, book_data.page_count, epub_data, filename)
	if code ~= 200 or not metadata then
		return err or "Book upload failed: the server sent no book back"
	end

	return nil
end

--- Fetch book metadata from the server
-- A book the server has never heard of is not an error: it is uploaded next.
-- Everything else that went wrong is handed back for the sync to end on, since
-- a fetch that failed for another reason says nothing about whether the book is
-- there.
-- @param client_book_id string The client book ID (hash of title|author)
-- @return table|nil Server metadata, or nil if not found
-- @return any|nil The error the fetch failed with
function SyncService:_getServerBookMetadata(client_book_id)
	local code, metadata, err = self.api_client:getBookMetadata(client_book_id)

	if code == 404 then
		log.dbg("Book not found on server")
		return nil, nil
	end

	if not metadata then
		log.warn("No usable book metadata from server:", err)
		-- Never a bare nil: that is how a book the server does not have is
		-- reported, and a failure read as one would upload the book again. The
		-- fallback covers the one answer that is not a failure but is still no
		-- metadata: a 200 the server sent no body with.
		return nil, err or "The server sent no book metadata back"
	end

	return metadata, nil
end

return SyncService
