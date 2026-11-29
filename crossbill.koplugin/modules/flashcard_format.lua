--[[
Flashcard Format Module for Crossbill Sync

The strings the flashcard review shows: its title, a card's HTML, the button
labels with their interval previews, and the notices around it. Pure string
work kept apart from `modules/flashcard_viewer`, so it is tested on its own.

Public API:
  FlashcardFormat.RATINGS                     -> { "again", "hard", "good", "easy" }
  FlashcardFormat.title(position, total)      -> string
  FlashcardFormat.html(card, revealed)        -> string
  FlashcardFormat.interval(seconds)           -> string|nil
  FlashcardFormat.ratingLabel(rating, seconds) -> string
  FlashcardFormat.reviewedNotice(count)       -> string
  FlashcardFormat.SHOW_ANSWER, SUSPEND, NOTHING_DUE
]]

local _ = require("gettext")

local FlashcardFormat = {}

FlashcardFormat.RATINGS = { "again", "hard", "good", "easy" }

FlashcardFormat.SHOW_ANSWER = _("Show answer")
FlashcardFormat.SUSPEND = _("Suspend")
FlashcardFormat.NOTHING_DUE = _("No flashcards due")

local RATING_NAMES = {
	again = _("Again"),
	hard = _("Hard"),
	good = _("Good"),
	easy = _("Easy"),
}

local MINUTE = 60
local HOUR = 60 * MINUTE
local DAY = 24 * HOUR

local function escapeHtml(text)
	local result = tostring(text)
	result = result:gsub("&", "&amp;")
	result = result:gsub("<", "&lt;")
	result = result:gsub(">", "&gt;")
	return result
end

local function paragraph(class, text)
	local body = escapeHtml(text):gsub("\r?\n", "<br/>")
	return '<p class="' .. class .. '">' .. body .. "</p>"
end

local function round(value)
	return math.floor(value + 0.5)
end

--- The popup title, e.g. "Review · 3 of 12".
function FlashcardFormat.title(position, total)
	return string.format(_("Review · %d of %d"), position, total)
end

--- A card's body: its chapter when it has one, the question, and the answer once revealed.
function FlashcardFormat.html(card, revealed)
	local parts = {}
	if type(card.chapter_name) == "string" and card.chapter_name ~= "" then
		table.insert(parts, paragraph("chapter", card.chapter_name))
	end
	table.insert(parts, paragraph("question", card.question))
	if revealed then
		table.insert(parts, "<hr/>")
		table.insert(parts, paragraph("answer", card.answer))
	end
	return table.concat(parts, "\n")
end

--- An interval in seconds as the web review writes it ("8m", "8h", "2d", "3mo", "1.5y"), nil for none.
function FlashcardFormat.interval(seconds)
	if type(seconds) ~= "number" then
		return nil
	end
	local minutes = math.max(1, round(seconds / MINUTE))
	if minutes < 60 then
		return minutes .. "m"
	end
	local hours = round(seconds / HOUR)
	if hours < 24 then
		return hours .. "h"
	end
	local days = round(seconds / DAY)
	if days < 30 then
		return days .. "d"
	end
	local months = round(seconds / (30 * DAY))
	if months < 12 then
		return months .. "mo"
	end
	return tostring(round(seconds / (36.5 * DAY)) / 10) .. "y"
end

--- A rating button's label with its interval, e.g. "Good · 2d", or the name alone without one.
function FlashcardFormat.ratingLabel(rating, seconds)
	local name = RATING_NAMES[rating] or tostring(rating)
	local interval = FlashcardFormat.interval(seconds)
	if not interval then
		return name
	end
	return name .. " · " .. interval
end

--- The notice after the last card.
function FlashcardFormat.reviewedNotice(count)
	if count == 1 then
		return _("Reviewed 1 flashcard")
	end
	return string.format(_("Reviewed %d flashcards"), count)
end

return FlashcardFormat
