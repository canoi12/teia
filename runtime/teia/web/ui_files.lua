-- The files of the page. They live outside the binary, in two trees with the same layout:
--   <config dir>/runtime/teia/ui/   what the user changed or added; wins file by file
--   <original>/teia/ui/             what teia ships: $TEIA_RUNTIME, or runtime/ beside the binary
-- "Safe" answers ignore the first tree, so a broken change never locks the user out.
local config = require("teia.config")
local core = require("teia.core")
local util = require("teia.util")

local M = {}
local MAX_FILE = 8 * 1024 * 1024
local MAX_ICON, MAX_ICONS = 64 * 1024, 500
local DEFAULT = "teia"
local BOTS = "themes/teia/bots"
M.TYPES = {
  html = "text/html; charset=utf-8", js = "text/javascript; charset=utf-8", css = "text/css; charset=utf-8",
  json = "application/json; charset=utf-8", png = "image/png", jpg = "image/jpeg", webp = "image/webp", svg = "image/svg+xml",
  woff2 = "font/woff2", woff = "font/woff", ttf = "font/ttf",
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

-- The names in a directory of all the trees that fit a pattern, sorted.
local function names_in(dir, pattern, safe)
  local seen, names = {}, core.json_array()
  for _, tree in ipairs(trees(safe)) do
    for _, e in ipairs(core.scandir(tree .. "/" .. dir) or {}) do
      local name = #e.name <= 64 and e.name:match(pattern)
      if name and not seen[name] then seen[name], names[#names + 1] = true, name end
    end
  end
  table.sort(names)
  return names
end

-- The bot looks there are: one file each.
function M.bot_styles(safe) return names_in(BOTS, "^([%w_][%w_%-]*)%.js$", safe) end

function M.has_bot_style(name)
  for _, n in ipairs(M.bot_styles()) do if n == name then return true end end
  return false
end

-- What goes into the style sheet is checked here, so theme.json cannot carry rules: a theme that needs
-- them has a style.css.
local COLOR_FUNCTIONS = { rgb = true, rgba = true, hsl = true, hsla = true, hwb = true, lab = true, lch = true, oklab = true, oklch = true }
local function css_color(v)
  return type(v) == "string" and #v <= 200 and (v:match("^#%x%x%x%x?$") or v:match("^#%x%x%x%x%x%x$")
    or v:match("^#%x%x%x%x%x%x%x%x$") or v:match("^%a+$") or COLOR_FUNCTIONS[v:match("^(%l+)%([%w%s.,%%/-]+%)$") or ""]) and true
end
local function css_font(v) return type(v) == "string" and #v <= 200 and v:match("^[%w%s,'\"-]+$") and true end

-- Problems are for who writes the theme; the rest of it still counts.
local function clean_theme(id, t)
  local out = { id = id, name = id, scheme = "dark", colors = {}, fonts = {}, problems = core.json_array() }
  local function problem(s, ...)
    out.problems[#out.problems + 1] = util.utf8(util.cut(util.printable(s:format(...)), 200))
  end
  if type(t) ~= "table" then problem("theme.json is not a JSON object"); return out end
  if type(t.name) == "string" and t.name ~= "" then out.name = util.oneline(util.utf8(util.printable(t.name)), 60) end
  if t.scheme == "light" then out.scheme = "light"
  elseif t.scheme ~= nil and t.scheme ~= "dark" then problem('scheme must be "dark" or "light"') end
  local function section(key, to, ok, what)
    if t[key] == nil then return end
    if type(t[key]) ~= "table" then return problem("%s must be an object", key) end
    for k, v in pairs(t[key]) do
      if type(k) == "string" and #k <= 40 and k:match("^%l[%l%d-]*$") and ok(v) then to[k] = v
      else problem("%s.%s is not %s", key, tostring(k), what) end
    end
  end
  section("colors", out.colors, css_color, 'a color like "#5aa9ff"')
  section("fonts", out.fonts, css_font, "a list of font names")
  table.sort(out.problems)
  return out
end

local function read_theme(id, safe)
  local body = plain(id) and M.read("themes/" .. id .. "/theme.json", safe)
  return body and clean_theme(id, core.json_decode(body)) or nil
end

-- The theme with this id, or the default one, completed with the base colors of the default.
local function theme(id, safe)
  local shipped = read_theme(DEFAULT, true) or clean_theme(DEFAULT, {})
  local base = read_theme(DEFAULT, safe) or shipped -- the user may have changed the default one too
  local t = id and id ~= DEFAULT and read_theme(id, safe) or base
  for _, from in ipairs({ base, shipped }) do
    for k, v in pairs(from.colors) do if t.colors[k] == nil then t.colors[k] = v end end
  end
  return t
end

function M.has_theme(id) return read_theme(id) ~= nil end

function M.themes(safe)
  local out = core.json_array()
  for _, id in ipairs(names_in("themes", "^([%w_][%w_%-]*)$", safe)) do
    if read_theme(id, safe) then out[#out + 1] = theme(id, safe) end
  end
  return out
end

-- The style sheet of a theme: its base colors, over which shades.css builds the rest, and its style.css.
function M.theme_css(id, safe)
  local t, out = theme(id, safe), {}
  local function set(prefix, values)
    local names = {}
    for k in pairs(values) do names[#names + 1] = k end
    table.sort(names)
    for _, k in ipairs(names) do out[#out + 1] = ("  --%s%s:%s;"):format(prefix, k, values[k]) end
  end
  set("", t.colors)
  set("font-", t.fonts)
  local style = "themes/" .. t.id .. "/style.css"
  return (M.read(style, safe) and ('@import url("%s");\n'):format(style) or "")
    .. ":root {\n  color-scheme:" .. t.scheme .. ";\n" .. table.concat(out, "\n") .. "\n}\n"
end

-- name -> SVG source: those of the default theme, and over them those of the active one.
function M.theme_icons(id, safe)
  local icons, n = {}, 0
  for _, name in ipairs({ DEFAULT, theme(id, safe).id }) do
    local dir = "themes/" .. name .. "/icons"
    for _, icon in ipairs(names_in(dir, "^([%w_][%w_%-]*)%.svg$", safe)) do
      local body = M.read(dir .. "/" .. icon .. ".svg", safe)
      if body and #body <= MAX_ICON and (icons[icon] or n < MAX_ICONS) then
        if not icons[icon] then n = n + 1 end
        icons[icon] = util.utf8(body)
      end
    end
  end
  return icons
end

-- Everything the page needs of the theme, besides its style sheet.
function M.theme_state(id, safe)
  return { active = theme(id, safe).id, themes = M.themes(safe), icons = M.theme_icons(id, safe) }
end

-- Fails with an explanation when the shipped files are missing, instead of a blank page.
function M.check()
  if M.read("index.html", true) then return end
  error(("the files of the page are not in %s: keep the runtime directory of the build beside the teia binary, "
    .. "or set TEIA_RUNTIME to the runtime directory of the source"):format(original()), 0)
end

return M
