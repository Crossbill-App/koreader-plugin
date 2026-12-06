local HighlightExtractor = require("modules/highlight_extractor")
local DocSettings = require("docsettings")

local DOC_PATH = "/mnt/books/dune.epub"

--- Build a HighlightExtractor over a minimal fake of KOReader's UI context
-- @param ui table|nil Overrides for the UI context (annotation)
-- @return HighlightExtractor instance
local function extractorFor(ui)
	ui = ui or {}
	return HighlightExtractor:new({ annotation = ui.annotation })
end

--- Wrap an array of annotations the way ReaderAnnotation holds them
-- @param annotations table Array of raw annotations
-- @return table A stand-in for `ui.annotation`
local function annotationModule(annotations)
	return { annotations = annotations }
end

describe("HighlightExtractor", function()
	before_each(function()
		DocSettings.reset()
	end)

	describe("getHighlightsFromMemory", function()
		it("returns nil when ReaderAnnotation is not loaded", function()
			assert.is_nil(extractorFor():getHighlightsFromMemory())
		end)

		it("returns an empty list when the book has no annotations", function()
			-- An empty in-memory array is an answer, not an absence: falling
			-- back to the sidecar here would re-upload highlights the user
			-- deleted but had not yet flushed to disk.
			assert.are.same({}, extractorFor({ annotation = annotationModule({}) }):getHighlightsFromMemory())
		end)

		it("keeps annotations that have a drawer", function()
			local extractor = extractorFor({
				annotation = annotationModule({
					{ drawer = "lighten", text = "the spice must flow" },
				}),
			})

			local highlights = extractor:getHighlightsFromMemory()

			assert.are.equal(1, #highlights)
			assert.are.equal("the spice must flow", highlights[1].text)
		end)

		it("drops page bookmarks, which carry no drawer", function()
			local extractor = extractorFor({
				annotation = annotationModule({
					{ drawer = "lighten", text = "a highlight" },
					{ text = "in Chapter 2" },
				}),
			})

			local highlights = extractor:getHighlightsFromMemory()

			assert.are.equal(1, #highlights)
			assert.are.equal("a highlight", highlights[1].text)
		end)

		it("returns an empty list when every annotation is a bookmark", function()
			local extractor = extractorFor({
				annotation = annotationModule({ { text = "in Chapter 2" } }),
			})

			assert.are.same({}, extractor:getHighlightsFromMemory())
		end)

		it("maps an annotation onto the highlight without its chapter title", function()
			local extractor = extractorFor({
				annotation = annotationModule({
					{
						drawer = "underscore",
						text = "the spice must flow",
						note = "remember this",
						datetime = "2024-05-01 12:00:00",
						pageno = 42,
						pos0 = "/body/DocFragment[3]/p[1]/text()[0]",
						pos1 = "/body/DocFragment[3]/p[1]/text()[19]",
						chapter = "Book One",
						color = "yellow",
					},
				}),
			})

			assert.are.same({
				text = "the spice must flow",
				note = "remember this",
				datetime = "2024-05-01 12:00:00",
				page = 42,
				start_xpoint = "/body/DocFragment[3]/p[1]/text()[0]",
				end_xpoint = "/body/DocFragment[3]/p[1]/text()[19]",
				color = "yellow",
				drawer = "underscore",
			}, extractor:getHighlightsFromMemory()[1])
		end)

		it("drops fixed-layout positions, which are coordinate tables", function()
			local extractor = extractorFor({
				annotation = annotationModule({
					{
						drawer = "lighten",
						text = "the spice must flow",
						pos0 = { x = 10, y = 20, page = 3 },
						pos1 = { x = 90, y = 20, page = 3 },
					},
				}),
			})

			local highlight = extractor:getHighlightsFromMemory()[1]

			assert.is_nil(highlight.start_xpoint)
			assert.is_nil(highlight.end_xpoint)
		end)

		it("carries datetime_updated through when the annotation has one", function()
			local extractor = extractorFor({
				annotation = annotationModule({
					{ drawer = "lighten", datetime_updated = "2024-05-02 09:30:00" },
				}),
			})

			assert.are.equal("2024-05-02 09:30:00", extractor:getHighlightsFromMemory()[1].datetime_updated)
		end)

		it("falls back to `page` when the annotation has no `pageno`", function()
			local extractor = extractorFor({
				annotation = annotationModule({ { drawer = "lighten", page = 7 } }),
			})

			assert.are.equal(7, extractor:getHighlightsFromMemory()[1].page)
		end)

		it("defaults missing text and datetime to empty strings", function()
			local extractor = extractorFor({
				annotation = annotationModule({ { drawer = "lighten" } }),
			})

			local highlight = extractor:getHighlightsFromMemory()[1]

			assert.are.equal("", highlight.text)
			assert.are.equal("", highlight.datetime)
		end)
	end)

	describe("getHighlightsFromDisk", function()
		it("returns nil when the sidecar holds nothing", function()
			assert.is_nil(extractorFor():getHighlightsFromDisk(DOC_PATH))
		end)

		it("reads the annotations the sidecar holds", function()
			DocSettings.setFixture(DOC_PATH, {
				annotations = {
					{ drawer = "lighten", text = "a highlight", pageno = 3 },
					{ text = "a bookmark" },
				},
			})

			local highlights = extractorFor():getHighlightsFromDisk(DOC_PATH)

			assert.are.equal(1, #highlights)
			assert.are.equal("a highlight", highlights[1].text)
			assert.are.equal(3, highlights[1].page)
		end)

		it("ignores a pre-ReaderAnnotation sidecar", function()
			-- KOReader migrates one on open, so a sidecar that still holds only
			-- the legacy `highlight` table belongs to a reader too old to run
			-- this plugin at all.
			DocSettings.setFixture(DOC_PATH, {
				highlight = { [1] = { { text = "legacy", datetime = "2024-01-01 10:00:00" } } },
			})

			assert.is_nil(extractorFor():getHighlightsFromDisk(DOC_PATH))
		end)
	end)

	describe("getHighlights", function()
		it("prefers memory over disk, so unflushed highlights are not missed", function()
			DocSettings.setFixture(DOC_PATH, {
				annotations = { { drawer = "lighten", text = "stale disk copy" } },
			})
			local extractor = extractorFor({
				annotation = annotationModule({ { drawer = "lighten", text = "fresh in memory" } }),
			})

			assert.are.equal("fresh in memory", extractor:getHighlights(DOC_PATH)[1].text)
		end)

		it("falls back to disk when nothing is in memory", function()
			DocSettings.setFixture(DOC_PATH, {
				annotations = { { drawer = "lighten", text = "from disk" } },
			})

			assert.are.equal("from disk", extractorFor():getHighlights(DOC_PATH)[1].text)
		end)
	end)
end)
