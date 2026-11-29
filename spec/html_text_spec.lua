local HtmlText = require("modules/html_text")

describe("HtmlText", function()
	describe("escape", function()
		it("escapes the characters that would open or break markup", function()
			assert.are.equal("a &lt;b&gt; &amp; c", HtmlText.escape("a <b> & c"))
		end)

		it("escapes an ampersand only once", function()
			assert.are.equal("&amp;lt;", HtmlText.escape("&lt;"))
		end)

		it("leaves quotes and plain text alone", function()
			assert.are.equal([["Plain" 'text']], HtmlText.escape([["Plain" 'text']]))
		end)

		it("writes a number as its text", function()
			assert.are.equal("42", HtmlText.escape(42))
		end)
	end)
end)
