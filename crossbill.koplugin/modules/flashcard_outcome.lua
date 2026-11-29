--[[
What a flashcard review can record on the device: one of the four ratings the
server's FSRS takes, in the order the buttons show them, or a suspend.

Public API:
  FlashcardOutcome.RATINGS           -> { "again", "hard", "good", "easy" }
  FlashcardOutcome.SUSPEND           -> "suspend"
  FlashcardOutcome.isRating(outcome) -> boolean
]]

local FlashcardOutcome = {}

FlashcardOutcome.RATINGS = { "again", "hard", "good", "easy" }
FlashcardOutcome.SUSPEND = "suspend"

local IS_RATING = {}
for _, rating in ipairs(FlashcardOutcome.RATINGS) do
	IS_RATING[rating] = true
end

--- Whether the outcome is one of the four ratings.
function FlashcardOutcome.isRating(outcome)
	return IS_RATING[outcome] == true
end

return FlashcardOutcome
