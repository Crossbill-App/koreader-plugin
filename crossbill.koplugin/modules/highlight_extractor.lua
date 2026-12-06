--[[
Highlight Extractor Module for Crossbill Sync

Extracts highlights from KOReader documents, from ReaderAnnotation's memory or
from the sidecar on disk.
]]

local DocSettings = require("docsettings")
local Log = require("modules/log")
local log = Log.forModule("HighlightExtractor")

local HighlightExtractor = {}
HighlightExtractor.__index = HighlightExtractor

--- Create a new HighlightExtractor instance
-- @param annotation table|nil KOReader's ReaderAnnotation module (ui.annotation)
-- @return HighlightExtractor instance
function HighlightExtractor:new(annotation)
	local instance = setmetatable({}, HighlightExtractor)
	instance.annotation = annotation
	return instance
end

--- Tell highlights apart from page bookmarks
-- KOReader keeps both in the same annotations array; page bookmarks have no
-- drawer and carry a generated "in <chapter>" text, which would otherwise be
-- uploaded as a highlight.
-- @param annotation table One item from ReaderAnnotation's annotations
-- @return boolean True for highlights (with or without a note)
local function isHighlight(annotation)
	return annotation.drawer ~= nil
end

-- Positions are xpointer strings for reflowable documents, but tables of
-- coordinates for fixed-layout ones, which the server has no use for.
local function asXpoint(position)
	if type(position) == "string" then
		return position
	end
	return nil
end

--- Convert a raw annotation to our standard highlight format
-- @param annotation table The raw annotation object
-- @return table Formatted highlight object
local function formatHighlight(annotation)
	return {
		text = annotation.text or "",
		note = annotation.note or nil,
		datetime = annotation.datetime or "",
		datetime_updated = annotation.datetime_updated,
		page = annotation.pageno or annotation.page,
		start_xpoint = asXpoint(annotation.pos0),
		end_xpoint = asXpoint(annotation.pos1),
		color = annotation.color or nil,
		drawer = annotation.drawer or nil,
	}
end

--- Get highlights directly from ReaderAnnotation's memory
-- This is preferred as it captures annotations not yet flushed to disk. An
-- existing but empty annotations array is authoritative and yields an empty
-- list: the stale sidecar must not resurrect highlights deleted in memory.
-- @return table|nil Array of highlights, or nil when ReaderAnnotation is absent
function HighlightExtractor:getHighlightsFromMemory()
	if not self.annotation then
		log.dbg("ReaderAnnotation module not available")
		return nil
	end

	local annotations = self.annotation.annotations
	if not annotations then
		log.dbg("No annotations in memory")
		return nil
	end

	log.dbg("Found", #annotations, "annotations in memory")
	local results = {}

	for _, annotation in ipairs(annotations) do
		if isHighlight(annotation) then
			table.insert(results, formatHighlight(annotation))
		end
	end

	log.dbg("Converted", #results, "annotations to highlights")
	return results
end

--- Get highlights from document settings file (disk)
-- Only the annotations format is read. KOReader migrates a pre-ReaderAnnotation
-- sidecar the moment it opens the book (2024.04), and this plugin needs that
-- same ReaderAnnotation API, so a sidecar still holding the legacy `highlight`
-- table cannot reach us.
-- @param doc_path string Path to the document
-- @return table|nil Array of highlights, or nil if none found
function HighlightExtractor:getHighlightsFromDisk(doc_path)
	local doc_settings = DocSettings:open(doc_path)
	local annotations = doc_settings:readSetting("annotations")
	if not annotations then
		log.dbg("No highlights found in settings")
		return nil
	end

	local results = {}
	for _, annotation in ipairs(annotations) do
		if isHighlight(annotation) then
			table.insert(results, formatHighlight(annotation))
		end
	end

	log.dbg("Found", #results, "highlights on disk")
	return results
end

--- Get all highlights, trying memory first then falling back to disk
-- @param doc_path string Path to the document
-- @return table|nil Array of highlights
function HighlightExtractor:getHighlights(doc_path)
	return self:getHighlightsFromMemory() or self:getHighlightsFromDisk(doc_path)
end

return HighlightExtractor
