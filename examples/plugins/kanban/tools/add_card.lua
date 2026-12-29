-- Body of the add_card tool. A package tool may only read the project, never write it, so this returns
-- the whole new document as JSON and the bot saves it with save_plugin.
local data = args.data
if type(data) ~= "string" or data == "" then data = "{}" end
local doc = teia.json.decode(data)
-- A top-level array is a table too; reject it so the document stays an object.
if type(doc) ~= "table" or getmetatable(doc) == getmetatable(teia.json.array()) then
  error("data must be a JSON object", 0)
end

local text = args.text
if type(text) ~= "string" or not text:match("%S") then error("text must be a non-empty string", 0) end

local column = args.column or "backlog"
if column ~= "backlog" and column ~= "doing" and column ~= "done" then
  error("column must be backlog, doing or done", 0)
end

local cards = doc.cards
if cards == nil then
  cards = teia.json.array()
  doc.cards = cards
end
if type(cards) ~= "table" then error("cards must be a list", 0) end

-- Deterministic id: the highest c<N> already used, plus one.
local max = 0
for _, card in ipairs(cards) do
  local n = type(card) == "table" and type(card.id) == "string" and card.id:match("^c(%d+)$")
  if n and tonumber(n) > max then max = tonumber(n) end
end
cards[#cards + 1] = { id = "c" .. (max + 1), text = text, column = column }

if type(doc.title) ~= "string" then doc.title = "Kanban" end

local out, err = teia.json.encode(doc)
if not out then error("cannot encode the board: " .. tostring(err), 0) end
return out
