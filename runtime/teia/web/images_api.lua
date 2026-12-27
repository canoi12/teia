-- Images from the page. A request is small (core.max_request), so one comes in pieces.
local core = require("teia.core")
local images = require("teia.images")
local store = require("teia.store")
local util = require("teia.util")

local MAX_OPEN, OPEN_MS = 12, 120000
local open, count = {}, 0 -- upload -> { parts, size, at }

local M = {}

local function drop(id)
  if open[id] then open[id], count = nil, count - 1 end
end

function M.start()
  local now = core.hrtime()
  for id, u in pairs(open) do if now - u.at > OPEN_MS then drop(id) end end
  if count >= MAX_OPEN then util.raise(409, "too many images at once") end
  local id = util.random_hex()
  open[id], count = { parts = {}, size = 0, at = now }, count + 1
  return { upload = id }
end

-- The next piece of the base64. The last one returns the id of the image.
function M.add(id, data, last)
  local u = open[id] or util.raise(404, "no such upload")
  if type(data) ~= "string" then util.raise(400, "data must be a string") end
  u.size, u.at = u.size + #data, core.hrtime()
  if u.size > images.MAX_BYTES then
    drop(id)
    util.raise(400, "the image is too big")
  end
  u.parts[#u.parts + 1] = data
  if last ~= true then return {} end
  drop(id)
  return { id = images.save(table.concat(u.parts)) }
end

function M.read(id)
  local image = store.image(id) or util.raise(404, "no such image")
  return { url = images.url(image) }
end

return M
