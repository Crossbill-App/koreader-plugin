--[[
Flashcard Viewer Module for Crossbill Sync

The review popup: one card at a time, its question first and its answer after
"Show answer", then a rating or a suspend that moves on to the next card. Built
like `modules/digest_viewer` from a TitleBar, a ScrollHtmlWidget body and a
ButtonTable, and closed by the title bar's X, the Back key or a tap outside.

Constructor options:
  cards          table     The due cards, each with id, question, answer,
                           chapter_name and intervals
  on_rate        function  Called with (card, rating) when a rating is pressed
  on_suspend     function  Called with (card) when Suspend is pressed
  close_callback function  Called with (reviewed_count, finished) once closed

It has no spec by design, like DigestViewer: what it shows is decided in
`modules/flashcard_format.lua`, and what is left is widget composition.
]]

local Blitbuffer = require("ffi/blitbuffer")
local ButtonTable = require("ui/widget/buttontable")
local CenterContainer = require("ui/widget/container/centercontainer")
local Device = require("device")
local FlashcardFormat = require("modules/flashcard_format")
local FlashcardOutcome = require("modules/flashcard_outcome")
local FrameContainer = require("ui/widget/container/framecontainer")
local Geom = require("ui/geometry")
local GestureRange = require("ui/gesturerange")
local InputContainer = require("ui/widget/container/inputcontainer")
local MovableContainer = require("ui/widget/container/movablecontainer")
local ScrollHtmlWidget = require("ui/widget/scrollhtmlwidget")
local Size = require("ui/size")
local TitleBar = require("ui/widget/titlebar")
local UIManager = require("ui/uimanager")
local VerticalGroup = require("ui/widget/verticalgroup")
local WidgetContainer = require("ui/widget/container/widgetcontainer")
local Screen = Device.screen

local FONT_SIZE = Screen:scaleBySize(20)

local CSS = [[
	@page {
		margin: 0;
	}
	body {
		margin: 0;
		line-height: 1.3;
	}
	p.chapter {
		font-size: 0.8em;
		font-style: italic;
		margin: 0 0 0.8em 0;
	}
	p.question, p.answer {
		margin: 0;
	}
	hr {
		margin: 1em 0;
	}
]]

local FlashcardViewer = InputContainer:extend({
	cards = nil,
	on_rate = nil,
	on_suspend = nil,
	close_callback = nil,
	width = nil,
	height = nil,
	text_padding = Size.padding.large,
	text_margin = Size.margin.small,
	button_padding = Size.padding.default,
})

function FlashcardViewer:init()
	local screen_w = Screen:getWidth()
	local screen_h = Screen:getHeight()

	self.align = "center"
	self.region = Geom:new({ w = screen_w, h = screen_h })
	self.width = self.width or screen_w - Screen:scaleBySize(30)
	self.height = self.height or screen_h - Screen:scaleBySize(30)

	self.position = 1
	self.revealed = false
	self.reviewed = 0
	self.finished = false

	if Device:hasKeys() then
		self.key_events.Close = { { Device.input.group.Back } }
	end

	if Device:isTouchDevice() then
		self.ges_events = {
			TapClose = {
				GestureRange:new({ ges = "tap", range = self.region }),
			},
		}
	end

	self:_build()
end

function FlashcardViewer:_currentCard()
	return self.cards[self.position]
end

function FlashcardViewer:_answerWith(record)
	record(self:_currentCard())
	self.reviewed = self.reviewed + 1
	if self.position >= #self.cards then
		self.finished = true
		self:onClose()
		return
	end
	self.position = self.position + 1
	self.revealed = false
	self:_rebuild()
end

function FlashcardViewer:_reveal()
	self.revealed = true
	self:_rebuild()
end

function FlashcardViewer:_ratingRow(card)
	local row = {}
	for _, rating in ipairs(FlashcardOutcome.RATINGS) do
		table.insert(row, {
			text = FlashcardFormat.ratingLabel(rating, card.intervals and card.intervals[rating]),
			callback = function()
				self:_answerWith(function(answered)
					self.on_rate(answered, rating)
				end)
			end,
		})
	end
	return row
end

function FlashcardViewer:_buttonRows(card)
	if not self.revealed then
		return {
			{
				{
					text = FlashcardFormat.SHOW_ANSWER,
					callback = function()
						self:_reveal()
					end,
				},
			},
		}
	end
	return {
		self:_ratingRow(card),
		{
			{
				text = FlashcardFormat.SUSPEND,
				callback = function()
					self:_answerWith(self.on_suspend)
				end,
			},
		},
	}
end

function FlashcardViewer:_build()
	local card = self:_currentCard()

	self.titlebar = TitleBar:new({
		width = self.width,
		align = "left",
		with_bottom_line = true,
		title = FlashcardFormat.title(self.position, #self.cards),
		close_callback = function()
			self:onClose()
		end,
		show_parent = self,
	})

	self.button_table = ButtonTable:new({
		width = self.width - 2 * self.button_padding,
		buttons = self:_buttonRows(card),
		zero_sep = true,
		show_parent = self,
	})

	local body_height = self.height - self.titlebar:getHeight() - self.button_table:getSize().h
	self.scroll_widget = ScrollHtmlWidget:new({
		html_body = FlashcardFormat.html(card, self.revealed),
		css = CSS,
		default_font_size = FONT_SIZE,
		width = self.width - 2 * self.text_padding - 2 * self.text_margin,
		height = body_height - 2 * self.text_padding - 2 * self.text_margin,
		dialog = self,
	})
	local body = FrameContainer:new({
		padding = self.text_padding,
		margin = self.text_margin,
		bordersize = 0,
		self.scroll_widget,
	})

	self.frame = FrameContainer:new({
		radius = Size.radius.window,
		padding = 0,
		margin = 0,
		background = Blitbuffer.COLOR_WHITE,
		VerticalGroup:new({
			self.titlebar,
			CenterContainer:new({
				dimen = Geom:new({ w = self.width, h = body:getSize().h }),
				body,
			}),
			CenterContainer:new({
				dimen = Geom:new({ w = self.width, h = self.button_table:getSize().h }),
				self.button_table,
			}),
		}),
	})
	self.movable = MovableContainer:new({
		anchor = self.anchor,
		self.frame,
	})
	self[1] = WidgetContainer:new({
		align = self.align,
		dimen = self.region,
		self.movable,
	})
end

-- The old HTML body holds a MuPDF document that dropping the widget does not
-- release; the rest of the old tree is plain Lua and goes to the collector.
function FlashcardViewer:_rebuild()
	local old_dimen = self.frame.dimen
	local offset = self.movable and self.movable:getMovedOffset()
	self.scroll_widget:free()
	self:_build()
	if offset then
		self.movable:setMovedOffset(offset)
	end
	UIManager:setDirty(self, function()
		return "partial", Geom.boundingBox({ self.frame.dimen, old_dimen })
	end)
end

function FlashcardViewer:onCloseWidget()
	UIManager:setDirty(nil, function()
		return "partial", self.frame.dimen
	end)
end

function FlashcardViewer:onShow()
	UIManager:setDirty(self, function()
		return "partial", self.frame.dimen
	end)
	return true
end

function FlashcardViewer:onTapClose(arg, ges_ev)
	if ges_ev.pos:notIntersectWith(self.frame.dimen) then
		self:onClose()
	end
	return true
end

function FlashcardViewer:onClose()
	if self.closed then
		return true
	end
	self.closed = true
	UIManager:close(self)
	if self.close_callback then
		self.close_callback(self.reviewed, self.finished)
	end
	return true
end

return FlashcardViewer
