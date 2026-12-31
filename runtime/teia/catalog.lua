-- What a command or a request told about the models. The last answer is kept in a file beside the
-- database, for whoever needs it before asking again.
local core = require("teia.core")
local util = require("teia.util")

local M = {}

local MAX = 4 * 1024 * 1024
local memory = {}

-- kind: "efforts" or "prices". source: the agent, or "provider-<name>".
local function file_of(kind, source)
  local db = require("teia.store").path()
  local dir = db ~= ":memory:" and db:match("^(.*)[/\\]") or nil
  return dir and source:match("^[%w_-]+$") and ("%s/%s-%s.json"):format(dir, kind, source) or nil
end

local function kept(kind)
  memory[kind] = memory[kind] or {}
  return memory[kind]
end

function M.remember(kind, source, models)
  kept(kind)[source] = models
  local file = file_of(kind, source)
  local text = file and core.json_encode(models)
  if text and #text <= MAX then pcall(util.write_file, file, text) end -- only a cache
end

function M.mtime(kind, source)
  local file = file_of(kind, source)
  local st = file and core.stat(file)
  return st and st.mtime or nil
end

-- { model = entry }. read(entry) checks one of the file, and gives nil for one that is not valid.
function M.remembered(kind, source, read)
  local known = kept(kind)
  if known[source] then return known[source] end
  local out = {}
  local ok, text = pcall(util.read_file, file_of(kind, source) or "", MAX)
  local d = ok and text and core.json_decode(text)
  for model, e in pairs(type(d) == "table" and d or {}) do
    if type(model) == "string" and e ~= nil then out[model] = read(e) end
  end
  known[source] = out
  return out
end

function M.forget(kind) memory[kind] = nil end

return M
