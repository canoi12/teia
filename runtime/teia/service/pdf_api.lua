-- PDF files the page shows with the browser's own viewer. Display only: nothing here reaches the model.
local core = require("teia.core")
local files_api = require("teia.service.files_api")
local util = require("teia.util")

-- Lua policy, not a hard limit: it can be raised up to core.max_stream. It was 16 MB while serve.c sent the
-- whole exchange inside one string and one timeout; the body now streams with Range, so memory no longer grows.
local MAX_BYTES = 512 * 1024 * 1024
local MAX_ENTRIES, TTL_MS = 32, 60000
local MAGIC = "%PDF-"

local open = {} -- id -> { root, full, rel, expires }

local M = {}

local function purge()
  local now = core.hrtime()
  for id, e in pairs(open) do if now > e.expires then open[id] = nil end end
end

local function count()
  local n = 0
  for _ in pairs(open) do n = n + 1 end
  return n
end

local function head(path, n)
  local f = io.open(path, "rb")
  if not f then return nil end
  local s = f:read(n)
  f:close()
  return s
end

function M.open(scope, id, cwd, rel)
  if type(rel) ~= "string" or rel == "" then util.raise(400, "path is required") end
  if rel:lower():sub(-4) ~= ".pdf" then util.raise(400, "only a .pdf file can be shown") end
  local full, clean_rel, root, st = files_api.resolve_read(scope, id, cwd, rel)
  if st.type ~= "file" then util.raise(400, "not a regular file") end
  if st.size > MAX_BYTES then util.raise(400, "the PDF is too large to show") end
  if head(full, #MAGIC) ~= MAGIC then util.raise(400, "the file is not a PDF") end

  purge()
  if count() >= MAX_ENTRIES then
    local oldest_id, oldest
    for key, e in pairs(open) do
      if not oldest or e.expires < oldest then oldest_id, oldest = key, e.expires end
    end
    if oldest_id then open[oldest_id] = nil end
  end
  local pid = util.random_hex(16)
  open[pid] = { root = root, full = full, rel = clean_rel, expires = core.hrtime() + TTL_MS }
  return { url = "/pdf/" .. pid, name = util.basename(clean_rel), size = st.size, path = clean_rel }
end

function M.resolve(hex)
  purge()
  local e = open[hex] or util.raise(404, "no such PDF")
  local real = core.realpath(e.full)
  if not real then util.raise(404, "file not found") end
  if not files_api.inside(e.root, real) then util.raise(403, "path escapes root") end
  local st = core.stat(e.full)
  if not st or st.type ~= "file" or st.size > MAX_BYTES then util.raise(400, "the PDF is no longer available") end
  if head(e.full, #MAGIC) ~= MAGIC then util.raise(400, "the file is no longer a PDF") end
  e.expires = core.hrtime() + TTL_MS -- used again: the window slides while the viewer reads it
  return { full = real, size = st.size, mtime = st.mtime, name = util.basename(e.rel) }
end

return M
