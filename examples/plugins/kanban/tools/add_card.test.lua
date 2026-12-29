-- Runs in the sandbox when the plugin is approved; it must call tool(args) and assert.

local out = tool({ data = '{"title":"Board","cards":[]}', text = "First", column = "doing" })
local doc = teia.json.decode(out)
assert(type(doc) == "table", "the result is not a JSON object")
assert(doc.title == "Board", "the title was not kept")
assert(#doc.cards == 1, "expected one card")
assert(doc.cards[1].id == "c1", "expected id c1")
assert(doc.cards[1].text == "First", "the text was not kept")
assert(doc.cards[1].column == "doing", "the column was not kept")

-- Appending to what the first call returned keeps numbering and order.
local out2 = tool({ data = out, text = "Second" })
local doc2 = teia.json.decode(out2)
assert(#doc2.cards == 2, "expected two cards")
assert(doc2.cards[2].id == "c2", "expected id c2")
assert(doc2.cards[2].column == "backlog", "the default column is backlog")

-- A missing document starts an empty board.
local out3 = tool({ data = "{}", text = "Lonely" })
local doc3 = teia.json.decode(out3)
assert(#doc3.cards == 1, "expected one card in a fresh board")
assert(doc3.cards[1].column == "backlog", "a fresh card goes to backlog")
assert(doc3.title == "Kanban", "a fresh board gets a title")

-- Bad input is refused rather than saved.
assert(not pcall(tool, { data = '{"cards":[]}', text = "   " }), "blank text must be refused")
assert(not pcall(tool, { data = '{"cards":[]}', text = "x", column = "later" }), "an unknown column must be refused")
assert(not pcall(tool, { data = "[1,2]", text = "x" }), "a non-object document must be refused")
