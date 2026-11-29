local FlashcardFormat = require("modules/flashcard_format")

local MINUTE = 60
local HOUR = 60 * MINUTE
local DAY = 24 * HOUR

describe("FlashcardFormat", function()
	describe("title", function()
		it("counts the card against the number due when the review opened", function()
			assert.are.equal("Review · 3 of 12", FlashcardFormat.title(3, 12))
		end)
	end)

	describe("html", function()
		local CARD = { question = "What is attention?", answer = "A choice.", chapter_name = "On Attention" }

		it("shows the chapter above the question and hides the answer", function()
			assert.are.equal(
				'<p class="chapter">On Attention</p>\n<p class="question">What is attention?</p>',
				FlashcardFormat.html(CARD, false)
			)
		end)

		it("adds the answer below the question once revealed", function()
			assert.are.equal(
				'<p class="chapter">On Attention</p>\n<p class="question">What is attention?</p>\n<hr/>\n<p class="answer">A choice.</p>',
				FlashcardFormat.html(CARD, true)
			)
		end)

		it("leaves the chapter line out of a card without one", function()
			assert.are.equal('<p class="question">Q</p>', FlashcardFormat.html({ question = "Q", answer = "A" }, false))
			assert.are.equal(
				'<p class="question">Q</p>',
				FlashcardFormat.html({ question = "Q", answer = "A", chapter_name = "" }, false)
			)
		end)

		it("escapes markup in the card's text", function()
			local html = FlashcardFormat.html({
				question = "Is 1 < 2 & 3 > 2?",
				answer = "<b>yes</b>",
				chapter_name = "R&D",
			}, true)

			assert.is_truthy(html:find("R&amp;D", 1, true))
			assert.is_truthy(html:find("Is 1 &lt; 2 &amp; 3 &gt; 2?", 1, true))
			assert.is_truthy(html:find("&lt;b&gt;yes&lt;/b&gt;", 1, true))
			assert.is_falsy(html:find("<b>", 1, true))
		end)

		it("keeps the card's line breaks", function()
			assert.are.equal(
				'<p class="question">one<br/>two<br/>three</p>',
				FlashcardFormat.html({ question = "one\ntwo\r\nthree", answer = "" }, false)
			)
		end)
	end)

	describe("interval", function()
		it("never shows less than a minute", function()
			assert.are.equal("1m", FlashcardFormat.interval(0))
			assert.are.equal("1m", FlashcardFormat.interval(89))
			assert.are.equal("2m", FlashcardFormat.interval(90))
		end)

		it("turns 59.5 minutes into an hour", function()
			assert.are.equal("59m", FlashcardFormat.interval(59 * MINUTE + 29))
			assert.are.equal("1h", FlashcardFormat.interval(59 * MINUTE + 30))
		end)

		it("turns 23.5 hours into a day", function()
			assert.are.equal("8h", FlashcardFormat.interval(8 * HOUR))
			assert.are.equal("23h", FlashcardFormat.interval(23 * HOUR + 29 * MINUTE))
			assert.are.equal("1d", FlashcardFormat.interval(23 * HOUR + 30 * MINUTE))
		end)

		it("turns 29.5 days into a month", function()
			assert.are.equal("4d", FlashcardFormat.interval(4 * DAY))
			assert.are.equal("29d", FlashcardFormat.interval(29 * DAY + 11 * HOUR))
			assert.are.equal("1mo", FlashcardFormat.interval(29 * DAY + 12 * HOUR))
		end)

		it("turns 11.5 months into years, as the web review does", function()
			assert.are.equal("11mo", FlashcardFormat.interval(11 * 30 * DAY + 14 * DAY))
			assert.are.equal("0.9y", FlashcardFormat.interval(11 * 30 * DAY + 15 * DAY))
		end)

		it("keeps one decimal of a year and drops a trailing zero", function()
			assert.are.equal("1y", FlashcardFormat.interval(365 * DAY))
			assert.are.equal("1.5y", FlashcardFormat.interval(547.5 * DAY))
		end)

		it("answers nil for no interval", function()
			assert.is_nil(FlashcardFormat.interval(nil))
		end)
	end)

	describe("ratingLabel", function()
		it("names the rating and its interval", function()
			assert.are.equal("Again · 8h", FlashcardFormat.ratingLabel("again", 8 * HOUR))
			assert.are.equal("Hard · 1d", FlashcardFormat.ratingLabel("hard", DAY))
			assert.are.equal("Good · 2d", FlashcardFormat.ratingLabel("good", 2 * DAY))
			assert.are.equal("Easy · 4d", FlashcardFormat.ratingLabel("easy", 4 * DAY))
		end)

		it("names the rating alone when there is no preview", function()
			assert.are.equal("Good", FlashcardFormat.ratingLabel("good", nil))
		end)
	end)

	describe("reviewedNotice", function()
		it("counts the cards rated or suspended", function()
			assert.are.equal("Reviewed 12 flashcards", FlashcardFormat.reviewedNotice(12))
			assert.are.equal("Reviewed 1 flashcard", FlashcardFormat.reviewedNotice(1))
		end)
	end)
end)
