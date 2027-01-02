-- Listing, formatting, and validation for terminal session selection.
local core = require("teia.core")
local store = require("teia.store")
local util = require("teia.util")
local width = require("teia.term.width")

local M = {}

local function pad(s, target)
  local w = width.width(s)
  if w >= target then return s end
  return s .. string.rep(" ", target - w)
end

-- Mirrors short(json) in service/webchat.lua (service layer cannot be required by term/).
function M.title(first_json)
  if type(first_json) ~= "string" or first_json == "" then return "(empty)" end
  local ok, msg = pcall(core.json_decode, first_json)
  if not ok or type(msg) ~= "table" then return "(empty)" end
  local text
  if type(msg.content) == "string" then
    text = util.oneline(msg.content, 60)
  elseif type(msg.content) == "table" then
    local parts, has_img = {}, false
    for _, p in ipairs(msg.content) do
      if type(p) == "table" then
        if p.type == "text" and type(p.text) == "string" then
          parts[#parts + 1] = p.text
        elseif p.type == "image" or p.type == "image_url" then
          has_img = true
        end
      end
    end
    text = util.oneline(table.concat(parts, " "), 60)
    if text == "" and has_img then return "[image]" end
  end
  if text and text ~= "" then return text end
  if type(msg.teia_images) == "table" and #msg.teia_images > 0 then return "[image]" end
  return "(empty)"
end

function M.when(updated_at)
  if type(updated_at) ~= "number" or updated_at <= 0 then return "" end
  return os.date("%Y-%m-%d %H:%M", math.floor(updated_at / 1000))
end

function M.rows(cwd, limit)
  local out = {}
  for _, row in ipairs(store.recent_chats(cwd, limit)) do
    out[#out + 1] = {
      id = row.id,
      title = M.title(row.first),
      when = M.when(row.updated_at),
      model = row.model or "",
      messages = row.messages or 0,
      cwd = row.cwd,
      here = (cwd ~= nil and cwd ~= false and row.cwd == cwd),
    }
  end
  return out
end

function M.line(row, _is_utf)
  local mark = row.here and "* " or "  "
  local id_col = pad("#" .. tostring(row.id or ""), 5)
  local when_col = pad(row.when or "", 16)
  local title_col = pad('"' .. util.printable(row.title or "(empty)") .. '"', 32)
  local model_col = pad(util.printable(row.model or ""), 20)
  local n = row.messages or 0
  local count_col = (n == 1) and "1 msg" or (tostring(n) .. " msgs")
  return mark .. id_col .. "  " .. when_col .. "  " .. title_col .. "  " .. model_col .. "  " .. count_col
end

function M.validate(id)
  local n = tonumber(id)
  if type(n) == "number" and n > 0 and n == math.floor(n) and n < math.huge then
    return n
  end
  return nil
end

return M
