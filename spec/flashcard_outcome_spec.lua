local FlashcardOutcome = require("modules/flashcard_outcome")

describe("FlashcardOutcome", function()
	it("lists the four ratings in the order the buttons show them", function()
		assert.are.same({ "again", "hard", "good", "easy" }, FlashcardOutcome.RATINGS)
	end)

	it("knows each rating as one", function()
		for _, rating in ipairs(FlashcardOutcome.RATINGS) do
			assert.is_true(FlashcardOutcome.isRating(rating))
		end
	end)

	it("does not take a suspend, an unknown name or nothing for a rating", function()
		assert.is_false(FlashcardOutcome.isRating(FlashcardOutcome.SUSPEND))
		assert.is_false(FlashcardOutcome.isRating("great"))
		assert.is_false(FlashcardOutcome.isRating(nil))
	end)
end)
