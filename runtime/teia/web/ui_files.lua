-- The files of the page. They live outside the binary, in two trees with the same layout:
--   <config dir>/runtime/teia/ui/   what the user changed or added; wins file by file
--   <original>/teia/ui/             what teia ships: $TEIA_RUNTIME, or runtime/ beside the binary
-- "Safe" answers ignore the first tree, so a broken change never locks the user out.
local config = require("teia.config")
local core = require("teia.core")
local util = require("teia.util")

local M = {}
local MAX_FILE = 8 * 1024 * 1024
local BOTS = "themes/teia/bots"
M.TYPES = {
  html = "text/html; charset=utf-8", js = "text/javascript; charset=utf-8", css = "text/css; charset=utf-8",
  json = "application/json; charset=utf-8", png = "image/png", jpg = "image/jpeg", webp = "image/webp",
}

local function original()
  for _, name in ipairs({ "TEIA_RUNTIME", "MICO_RUNTIME" }) do
    local dir = os.getenv(name)
    if dir and dir ~= "" then return dir .. "/teia/ui" end
  end
  return (assert(core.exepath()):match("^(.*)[/\\]") or ".") .. "/runtime/teia/ui"
end

local function trees(safe)
  if safe then return { original() } end
  return { config.dir() .. "/runtime/teia/ui", original() }
end

-- Only plain names: no "..", no hidden files, nothing a platform would read in another way.
local function plain(path)
  for part in (path .. "/"):gmatch("([^/]*)/") do
    if not part:match("^[%w_][%w_%-%.]*$") then return false end
  end
  return true
end

-- A link may not lead out of the tree: these files are served without a token.
local function read_in(tree, path)
  local root, real = core.realpath(tree), core.realpath(tree .. "/" .. path)
  if not root or not real or not util.inside(real, root) then return nil end
  return util.read_file(real, MAX_FILE)
end

-- The content of a file of the page and its Content-Type, or nil.
function M.read(path, safe)
  local kind = M.TYPES[path:match("%.(%w+)$") or ""]
  if not kind or not plain(path) then return nil end
  for _, tree in ipairs(trees(safe)) do
    local body = read_in(tree, path)
    if body then return body, kind end
  end
  -- Third-party code stays in the binary: in the source tree it is not under runtime/.
  if path == "vendor/preact.js" then return core.asset("preact.js"), kind end
end

-- The names of the bot looks there are, sorted: one file each.
function M.bot_styles(safe)
  local seen, names = {}, core.json_array()
  for _, tree in ipairs(trees(safe)) do
    for _, e in ipairs(core.scandir(tree .. "/" .. BOTS) or {}) do
      local name = #e.name <= 64 and e.name:match("^([%w_][%w_%-]*)%.js$")
      if name and not seen[name] and (e.type == "file" or e.type == "link") then
        seen[name], names[#names + 1] = true, name
      end
    end
  end
  table.sort(names)
  return names
end

function M.has_bot_style(name)
  for _, n in ipairs(M.bot_styles()) do if n == name then return true end end
  return false
end

-- Fails with an explanation when the shipped files are missing, instead of a blank page.
function M.check()
  if M.read("index.html", true) then return end
  error(("the files of the page are not in %s: keep the runtime directory of the build beside the teia binary, "
    .. "or set TEIA_RUNTIME to the runtime directory of the source"):format(original()), 0)
end

return M
