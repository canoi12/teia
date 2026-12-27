-- Images of the messages: kept in the database in base64, as everyone who gets one wants it. A message holds the ids.
local store = require("teia.store")
local util = require("teia.util")

local M = {}
M.MAX_BYTES = 4 * 1024 * 1024 -- of base64: some providers refuse 5 MB
M.MAX_PER_MESSAGE = 6
-- What one counts for in the estimates of the context, in bytes of text: about 1500 tokens, a big one.
M.COST = 4500
-- The message when there is only an image: some models and agents refuse one without text.
M.ALONE = "[image]"

local START = { ["image/png"] = "^iVBORw0KGgo", ["image/jpeg"] = "^/9j/" } -- the first bytes, in base64

-- The type is what the content says. Returns the id.
function M.save(data)
  local mime
  for m, start in pairs(START) do if data:find(start) then mime = m end end
  if not mime then util.raise(400, "only PNG and JPEG images") end
  if #data > M.MAX_BYTES then util.raise(400, "the image is too big") end
  if #data % 4 ~= 0 or not data:find("^[A-Za-z0-9+/]+=?=?$") then util.raise(400, "the image is not valid base64") end
  local id = util.random_hex()
  store.add_image(id, mime, data)
  return id
end

-- { { id, mime, data } } of a list of ids from outside, or a refusal.
function M.load(ids)
  if type(ids) ~= "table" or #ids > M.MAX_PER_MESSAGE then util.raise(400, ("up to %d images in a message"):format(M.MAX_PER_MESSAGE)) end
  local out = {}
  for i, id in ipairs(ids) do
    out[i] = type(id) == "string" and store.image(id) or util.raise(400, "an image is gone; add it again")
  end
  return out
end

function M.url(image) return "data:" .. image.mime .. ";base64," .. image.data end

return M
