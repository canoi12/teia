-- The files of the page. They live outside the binary, in two trees with the same layout:
--   <config dir>/runtime/teia/ui/   what the user changed or added; wins file by file
--   <original>/teia/ui/             what teia ships, in core.runtime
-- "Safe" answers ignore the first tree, so a broken change never locks the user out.
local config = require("teia.config")
local core = require("teia.core")
local prefs = require("teia.prefs")
local ui_overrides = require("teia.service.ui_overrides")
local util = require("teia.util")

local M = {}
local MAX_ICON, MAX_ICONS = 64 * 1024, 500
-- The root of inheritance owns the identity icons and is the ultimate fallback; DEFAULT is the theme of
-- whoever never chose.
local ROOT, DEFAULT, MAX_DEPTH = "base", "teia", 8
local NAME = "^([%w_][%w_%-]*)"
-- The allowed names, types and trees are one definition, shared with the tools that edit the page.
M.TYPES = ui_overrides.TYPES
local trees = ui_overrides.trees

-- The content of a file of the page and its Content-Type, or nil.
function M.read(path, safe)
  local body, kind = ui_overrides.read(path, safe)
  if body then return body, kind end
  -- In the source tree, third-party code is not under runtime/.
  if path == "vendor/preact.js" then return util.runtime_file("preact.js"), M.TYPES.js end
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

-- What goes into the style sheet is checked here, so theme.json cannot carry rules: a theme that needs
-- them has a style.css.
local COLOR_FUNCTIONS = { rgb = true, rgba = true, hsl = true, hsla = true, hwb = true, lab = true, lch = true, oklab = true, oklch = true }
local function css_color(v)
  return type(v) == "string" and #v <= 200 and (v:match("^#%x%x%x%x?$") or v:match("^#%x%x%x%x%x%x$")
    or v:match("^#%x%x%x%x%x%x%x%x$") or v:match("^%a+$") or COLOR_FUNCTIONS[v:match("^(%l+)%([%w%s.,%%/-]+%)$") or ""]) and true
end
local function css_font(v) return type(v) == "string" and #v <= 200 and v:match("^[%w%s,'\"-]+$") and true end

-- Problems are for who writes the theme; the rest of it still counts.
local function clean_theme(id, t, is_color)
  local out = { id = id, name = id, scheme = "dark", colors = {}, fonts = {}, code = false, problems = core.json_array() }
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
  if t.extends ~= nil then
    if is_color then problem("a colors file cannot declare extends")
    elseif type(t.extends) == "string" and #t.extends <= 64 and t.extends:match(NAME .. "$") then out.extends = t.extends
    else problem("extends must be the name of a scene") end
  end
  if type(t.bot) == "string" and #t.bot <= 64 and t.bot:match(NAME .. "$") then out.bot = t.bot
  elseif t.bot ~= nil then problem("bot must be the name of a file of bots/, without .js") end
  table.sort(out.problems)
  return out
end

-- The decoded theme.json of a directory. The parents of a chain are read through here; is_scene alone
-- decides whether a directory is one.
local function read_meta(dir, safe)
  local body = M.read("themes/" .. dir .. "/theme.json", safe)
  if not body then return nil end
  return clean_theme(dir, core.json_decode(body), false)
end

-- A directory of themes/ with code, or with an extends, is a scene: it draws the canvas in its own way,
-- and its colors/ holds more themes for it. One with neither is one more theme of the default scene.
local CODE_DIRS = { "", "/bots", "/nodes" }
local function is_scene(id, safe)
  if id == ROOT or id == DEFAULT then return true end
  for _, dir in ipairs(CODE_DIRS) do
    if names_in("themes/" .. id .. dir, "^(.+)%.js$", safe)[1] then return true end
  end
  local meta = read_meta(id, safe)
  return meta ~= nil and meta.extends ~= nil
end

-- Whether the user has code in a scene: choosing it runs that code in the page.
local function has_code(id)
  for _, dir in ipairs(CODE_DIRS) do
    for _, e in ipairs(core.scandir(trees()[1] .. "/themes/" .. id .. dir) or {}) do
      if e.name:match("%.js$") then return true end
    end
  end
  return false
end

-- The inheritance chain of a scene: itself, then each extends parent, then the root when absent. A cycle,
-- a scene too deep or a parent that is not a scene stops it and is explained. safe hides the user tree.
local function chain(id, safe)
  local explicit, problems = core.json_array(), core.json_array()
  local function problem(s, ...)
    problems[#problems + 1] = util.utf8(util.cut(util.printable(s:format(...)), 200))
  end
  local seen, cur = { [id] = true }, id
  while true do
    explicit[#explicit + 1] = cur
    if cur == ROOT then break end
    local parent = read_meta(cur, safe)
    parent = parent and parent.extends or nil
    if not parent then break end
    if seen[parent] then problem("extends cycle: %s -> %s", cur, parent); break end
    if #explicit >= MAX_DEPTH then problem("extends too deep: at most %d scenes", MAX_DEPTH); break end
    if not is_scene(parent, safe) then problem("extends unknown scene %q", parent); break end
    seen[parent], cur = true, parent
  end
  local full, rooted = {}, false
  for _, name in ipairs(explicit) do
    full[#full + 1] = name
    rooted = rooted or name == ROOT
  end
  if not rooted then full[#full + 1] = ROOT end
  table.sort(problems)
  return explicit, full, problems
end

-- The directories a theme takes from, nearest first: its own when it is not a scene, then the chain of its
-- scene. Inside one directory a file of the child wins over the parent's. with_root adds the ultimate
-- fallback of the root scene, which parts and icons have but a style.css does not.
local function lineage(t, safe, with_root)
  local out, seen = core.json_array(), {}
  local function add(id) if id and not seen[id] then seen[id] = true; out[#out + 1] = id end end
  if not is_scene(t.dir, safe) then add(t.dir) end
  local explicit, full = chain(t.scene, safe)
  for _, id in ipairs(with_root and full or explicit) do add(id) end
  return out
end

-- A theme by its id: "orbit", or "orbit/mars" for colors/mars.json of the scene "orbit". A palette is
-- looked for along the chain of its scene, so a scene may use the palettes of its parents.
local function read_theme(id, safe)
  local dir, colors = id:match("^([^/]+)/([^/]+)$")
  dir = dir or id
  if colors then
    if not is_scene(dir, safe) then return nil end
    local body
    local explicit = chain(dir, safe)
    for _, scene in ipairs(explicit) do
      body = M.read("themes/" .. scene .. "/colors/" .. colors .. ".json", safe)
      if body then break end
    end
    if not body then return nil end
    local t = clean_theme(id, core.json_decode(body), true)
    if t.name == id then t.name = colors end
    t.dir, t.scene = dir, dir
    return t
  end
  local t = read_meta(dir, safe)
  if not t then return nil end
  t.dir, t.scene = dir, is_scene(dir, safe) and dir or DEFAULT
  return t
end

-- What a choice stands for. "paper" was a directory before it became "teia/paper".
local function find_theme(id, safe)
  if not id then return nil end
  return read_theme(id, safe) or not id:find("/", 1, true) and read_theme(DEFAULT .. "/" .. id, safe)
    or read_theme(id:match("^[^/]+"), safe) or nil
end

-- The theme with this id, or the default one. What it leaves out comes from the scenes it extends, and
-- then from the root scene teia ships. bot_owner is the scene whose theme.json gave the look.
local function theme(id, safe)
  local shipped = read_theme(ROOT, true)
  if not shipped then shipped = clean_theme(ROOT, {}, false); shipped.dir, shipped.scene = ROOT, ROOT end
  local base = read_theme(DEFAULT, safe) or shipped -- the user may have changed the default one too
  local t = find_theme(id, safe) or base
  local bot, owner
  local _, full, problems = chain(t.scene, safe)
  for _, problem in ipairs(problems) do t.problems[#t.problems + 1] = problem end
  table.sort(t.problems)
  for _, scene in ipairs(full) do
    local from = read_theme(scene, safe)
    if from then
      if bot == nil and from.bot then bot, owner = from.bot, scene end
      for k, v in pairs(from.colors) do if t.colors[k] == nil then t.colors[k] = v end end
      for k, v in pairs(from.fonts) do if t.fonts[k] == nil then t.fonts[k] = v end end
    end
  end
  if bot == nil and shipped.bot then bot, owner = shipped.bot, ROOT end
  for k, v in pairs(shipped.colors) do if t.colors[k] == nil then t.colors[k] = v end end
  for k, v in pairs(shipped.fonts) do if t.fonts[k] == nil then t.fonts[k] = v end end
  t.bot, t.bot_owner = bot, owner
  return t
end

function M.has_theme(id) return read_theme(id) ~= nil end

-- The scenes, the default one first, each with its themes: its own, those of colors/ and, in the default
-- scene, the directories without code.
function M.scenes(safe)
  local out, by_id = core.json_array(), {}
  local function add_theme(scene, id)
    local t = theme(id, safe)
    scene.themes[#scene.themes + 1] = { id = t.id, name = t.name, scheme = t.scheme, colors = t.colors, problems = t.problems }
    return t
  end
  local function add_scene(id)
    local explicit = chain(id, safe)
    local scene = { id = id, code = false, themes = core.json_array() }
    if not safe then
      for _, s in ipairs(explicit) do
        if s ~= ROOT and s ~= DEFAULT and has_code(s) then scene.code = true; break end
      end
    end
    out[#out + 1], by_id[id] = scene, scene
    scene.name = add_theme(scene, id).name
    -- A file of the child wins by name; a scene shows the palettes of its whole chain.
    local seen = {}
    for _, s in ipairs(explicit) do
      for _, name in ipairs(names_in("themes/" .. s .. "/colors", NAME .. "%.json$", safe)) do
        if not seen[name] then
          seen[name] = true
          add_theme(scene, id .. "/" .. name)
        end
      end
    end
  end
  add_scene(DEFAULT)
  for _, id in ipairs(names_in("themes", NAME .. "$", safe)) do
    if id ~= DEFAULT and read_theme(id, safe) then
      if is_scene(id, safe) then add_scene(id) else add_theme(by_id[DEFAULT], id) end
    end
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
  local style
  for _, dir in ipairs(lineage(t, safe, false)) do
    local at = "themes/" .. dir .. "/style.css"
    if M.read(at, safe) then style = at; break end
  end
  return (style and ('@import url("%s");\n'):format(style) or "")
    .. ":root {\n  color-scheme:" .. t.scheme .. ";\n" .. table.concat(out, "\n") .. "\n}\n"
end

-- Who the program and the agents are does not change with the theme.
local function is_identity(icon) return icon == "app" or icon:find("^agent%-") ~= nil end

-- name -> SVG source: the root first, then each scene over it, the active one last. Only the root owns
-- the identity icons (app and agent-*).
function M.theme_icons(id, safe)
  local icons, n = {}, 0
  local line = lineage(theme(id, safe), safe, true)
  for i = #line, 1, -1 do
    local name = line[i]
    local dir = "themes/" .. name .. "/icons"
    for _, icon in ipairs(names_in(dir, NAME .. "%.svg$", safe)) do
      local body = (name == ROOT or not is_identity(icon)) and M.read(dir .. "/" .. icon .. ".svg", safe)
      if body and #body <= MAX_ICON and (icons[icon] or n < MAX_ICONS) then
        if not icons[icon] then n = n + 1 end
        icons[icon] = util.utf8(body)
      end
    end
  end
  return icons
end

-- The files that draw the canvas: "nodes/task" -> the scenes that have it, the active one first.
function M.theme_parts(id, safe)
  local parts, t = {}, theme(id, safe)
  for _, name in ipairs(lineage(t, safe, true)) do
    local function add(part)
      parts[part] = parts[part] or {}
      table.insert(parts[part], name)
    end
    for _, dir in ipairs({ "bots", "nodes" }) do
      for _, file in ipairs(names_in("themes/" .. name .. "/" .. dir, NAME .. "%.js$", safe)) do add(dir .. "/" .. file) end
    end
    for _, file in ipairs(names_in("themes/" .. name, NAME .. "%.js$", safe)) do
      if file == "links" or file == "background" or file == "scene" then add(file) end
    end
  end
  return parts
end

function M.active_theme() return prefs.get("appearance").theme end

function M.has_bot_style(name) return M.theme_parts(M.active_theme())["bots/" .. name] ~= nil end

-- A scene with looks of its own ("bot" in theme.json) keeps its own choice for each bot; the others share
-- the one of the default theme. Stored together: "spider;orbit=planet".
local function look_scope()
  local t = theme(M.active_theme())
  return t.bot_owner ~= nil and t.bot_owner ~= DEFAULT and t.bot_owner or nil
end

function M.bot_look(stored)
  local scope = look_scope()
  for part in (stored or ""):gmatch("[^;]+") do
    local scene, look = part:match("^(.-)=(.+)$")
    if scene == scope then return look or part end
  end
end

function M.with_bot_look(stored, look)
  local scope, out = look_scope(), {}
  for part in (stored or ""):gmatch("[^;]+") do
    if part:match("^(.-)=") ~= scope then out[#out + 1] = part end
  end
  if look then table.insert(out, scope and #out + 1 or 1, (scope and scope .. "=" or "") .. look) end
  return out[1] and table.concat(out, ";") or nil
end

-- Everything the page needs of the theme, besides its style sheet.
function M.theme_state(id, safe)
  local t = theme(id, safe)
  local shipped = core.json_array()
  local _, full = chain(t.scene, safe)
  for _, scene in ipairs(full) do if read_meta(scene, true) then shipped[#shipped + 1] = scene end end
  return {
    scene = t.scene, active = t.id, bot = t.bot, scenes = M.scenes(safe), icons = M.theme_icons(id, safe), parts = M.theme_parts(id, safe),
    shipped = shipped,
    dir = not safe and trees()[1] .. "/themes" or nil, -- where the user adds more
  }
end

-- Fails with an explanation when the shipped files are missing, instead of a blank page.
function M.check()
  if M.read("index.html", true) then return end
  error(("the files of the page are not in %s: keep the runtime directory of the build beside the teia binary, "
    .. "or set TEIA_RUNTIME to the runtime directory of the source"):format(ORIGINAL), 0)
end

return M
