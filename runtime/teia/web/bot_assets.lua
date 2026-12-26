-- UI-only bot assets (avatar, sketches, widgets) for `teia ui`.
-- Core modules must never require this module.
local bots = require("teia.bots")
local core = require("teia.core")
local tools = require("teia.tools")
local util = require("teia.util")

local M = {}
M.max_avatar = 128 * 1024
local MAX_SKETCH_ELEMENTS = 200
local SKETCH_TYPES = { box = true, text = true, arrow = true }

function M.valid_avatar_url(url)
  if type(url) ~= "string" or #url > M.max_avatar then return false end
  local mime, b64 = url:match("^data:image/([a-z]+);base64,([A-Za-z0-9+/=]+)$")
  return (mime == "png" or mime == "jpeg" or mime == "webp") and b64 ~= nil
end

function M.read_avatar(bot)
  local path = bots.dir(bot) .. "/avatar.data"
  if not core.stat(path) then return nil end
  local data = util.read_file(path, M.max_avatar)
  return M.valid_avatar_url(data) and data or nil
end

function M.write_avatar(bot, data_url)
  if not M.valid_avatar_url(data_url) then
    error("avatar image must be a PNG, JPEG or WebP data URL up to 128 KB", 0)
  end
  assert(core.mkdir(bots.dir(bot)))
  local base = bots.dir(bot)
  if util.is_link(base, "avatar.data") then error("avatar.data is a link", 0) end
  util.write_file(base .. "/avatar.data", data_url)
end

function M.remove_avatar(bot)
  local path = bots.dir(bot) .. "/avatar.data"
  if core.stat(path) then os.remove(path) end
end

local function is_finite(n)
  return type(n) == "number" and n == n and n > -math.huge and n < math.huge
end

local function sketch_title(doc, fallback_slug)
  if type(doc) == "table" and type(doc.title) == "string" then
    local t = util.oneline(doc.title, 120):match("^%s*(.-)%s*$")
    if t ~= "" then return t end
  end
  local fb = tostring(fallback_slug or "sketch"):gsub("-", " "):match("^%s*(.-)%s*$")
  return fb ~= "" and fb or "sketch"
end

local function validate_sketch(slug, data)
  if type(data) ~= "table" then error("sketch data must be an object", 0) end
  if data.title ~= nil and type(data.title) ~= "string" then error("sketch title must be a string", 0) end
  if type(data.elements) ~= "table" then error("sketch elements must be an array", 0) end
  local n, count = #data.elements, 0
  for _ in pairs(data.elements) do count = count + 1 end
  if count ~= n then error("sketch elements must be an array", 0) end
  if n > MAX_SKETCH_ELEMENTS then error(("sketch can have up to %d elements"):format(MAX_SKETCH_ELEMENTS), 0) end

  local clean = {}
  for i, el in ipairs(data.elements) do
    if type(el) ~= "table" then error("each sketch element must be an object", 0) end
    if type(el.id) ~= "string" or not el.id:match("%S") then
      error("each sketch element must have a string id", 0)
    end
    if type(el.type) ~= "string" or not SKETCH_TYPES[el.type] then
      error("invalid sketch element type: must be box, text, or arrow", 0)
    end
    if el.color ~= nil and type(el.color) ~= "string" then
      error("sketch element color must be a string", 0)
    end
    if el.label ~= nil and type(el.label) ~= "string" then
      error("sketch element label must be a string", 0)
    end
    local item = { id = util.utf8(el.id), type = el.type }
    if el.color and el.color ~= "" then item.color = util.utf8(el.color) end
    if el.type == "arrow" then
      if type(el.from) ~= "string" or not el.from:match("%S") or type(el.to) ~= "string" or not el.to:match("%S") then
        error("arrow element must have from and to ids", 0)
      end
      item.from = util.utf8(el.from)
      item.to = util.utf8(el.to)
      if el.label ~= nil and el.label ~= "" then item.label = util.utf8(el.label) end
    else
      if not is_finite(el.x) or not is_finite(el.y) then
        error(el.type .. " element must have numeric x and y", 0)
      end
      item.x = el.x
      item.y = el.y
      if el.w ~= nil then
        if not is_finite(el.w) or el.w <= 0 then error("invalid element dimensions", 0) end
        item.w = el.w
      elseif el.type == "box" then
        item.w = 180
      end
      if el.h ~= nil then
        if not is_finite(el.h) or el.h <= 0 then error("invalid element dimensions", 0) end
        item.h = el.h
      elseif el.type == "box" then
        item.h = 96
      end
      if el.label ~= nil then
        item.label = util.utf8(el.label)
      elseif el.type == "text" and type(el.text) == "string" then
        item.label = util.utf8(el.text)
      end
    end
    clean[i] = item
  end
  local title = sketch_title(data, slug)
  return { version = 1, title = title, elements = core.json_array(clean) }, title
end

function M.sketches(bot, files_list)
  local out = {}
  for _, f in ipairs(files_list or bots.files(bot)) do
    local slug = f.path:match("^docs/sketches/([%w_-]+)%.sketch%.json$")
    if slug and #slug <= 60 then
      local full = bots.dir(bot) .. "/" .. f.path
      local st = core.stat(full)
      local raw = util.read_file(full, bots.max_file)
      local ok, doc = pcall(core.json_decode, raw or "")
      doc = ok and type(doc) == "table" and doc or nil
      out[#out + 1] = {
        slug = slug,
        path = f.path,
        title = sketch_title(doc, slug),
        size = (st and st.size) or f.size or 0,
        count = doc and type(doc.elements) == "table" and #doc.elements or 0,
        mtime = (st and st.mtime) or 0,
      }
    end
  end
  table.sort(out, function(a, b)
    if a.mtime ~= b.mtime then return a.mtime > b.mtime end
    return a.slug < b.slug
  end)
  return out
end

function M.unique_sketch_slug(bot, text)
  return bots.unique_doc_slug(bot, "sketches", ".sketch.json", "sketch", text)
end

function M.read_sketch(bot, slug)
  bots.check_doc_slug(slug, "sketch")
  bots.check_doc_links(bot, "sketches", ".sketch.json", slug)
  local rel = "docs/sketches/" .. slug .. ".sketch.json"
  local full = bots.dir(bot) .. "/" .. rel
  if not core.stat(full) then
    local title = sketch_title(nil, slug)
    return {
      slug = slug,
      path = rel,
      title = title,
      data = { version = 1, title = title, elements = core.json_array() },
      exists = false,
    }
  end
  local raw = util.read_file(full, bots.max_file) or error("cannot use " .. rel .. " (not a file, or too large)", 0)
  local doc, err = core.json_decode(raw)
  if type(doc) ~= "table" then error("invalid sketch JSON: " .. tostring(err or "expected object"), 0) end
  local title = sketch_title(doc, slug)
  local elements = type(doc.elements) == "table" and doc.elements or {}
  return {
    slug = slug,
    path = rel,
    title = title,
    data = {
      version = type(doc.version) == "number" and doc.version or 1,
      title = title,
      elements = core.json_array(elements),
    },
    exists = true,
  }
end

function M.save_sketch(bot, slug, data)
  bots.check_doc_slug(slug, "sketch")
  local out_data, title = validate_sketch(slug, data)
  local raw = assert(core.json_encode(out_data, true)) .. "\n"
  if #raw > bots.max_file then error(("a file can have up to %d bytes"):format(bots.max_file), 0) end
  assert(core.mkdir(bots.dir(bot)))
  bots.check_doc_links(bot, "sketches", ".sketch.json", slug)
  local rel = "docs/sketches/" .. slug .. ".sketch.json"
  bots.save_doc(bot, rel, raw)
  return { slug = slug, path = rel, title = title }
end

function M.remove_sketch(bot, slug)
  bots.check_doc_slug(slug, "sketch")
  bots.check_doc_links(bot, "sketches", ".sketch.json", slug)
  local full = bots.file(bot, "docs/sketches/" .. slug .. ".sketch.json")
  assert(os.remove(full))
  return true
end

function M.widget_title(html, fallback_slug)
  local s = tostring(html or "")
  local raw = s:match("<[Tt][Ii][Tt][Ll][Ee]%f[%s>][^>]*>(.-)</[Tt][Ii][Tt][Ll][Ee]%s*>")
  if raw then
    local trimmed = raw:gsub("%s+", " "):match("^%s*(.-)%s*$")
    if trimmed ~= "" then
      local t = util.oneline(trimmed, 117):match("^%s*(.-)%s*$")
      if t ~= "" then return t end
    end
  end
  local fb = tostring(fallback_slug or "widget"):gsub("[-_]", " "):match("^%s*(.-)%s*$")
  return fb ~= "" and fb or "widget"
end

function M.widgets(bot, files_list)
  local out = {}
  for _, f in ipairs(files_list or bots.files(bot)) do
    local slug = f.path:match("^docs/widgets/([%w_-]+)%.html$")
    if slug and #slug <= 60 then
      local full = bots.dir(bot) .. "/" .. f.path
      local st = core.stat(full)
      local raw = util.utf8(util.read_file(full, bots.max_file) or "")
      out[#out + 1] = {
        slug = slug,
        path = f.path,
        title = M.widget_title(raw, slug),
        size = (st and st.size) or f.size or 0,
        mtime = (st and st.mtime) or 0,
      }
    end
  end
  table.sort(out, function(a, b)
    if a.mtime ~= b.mtime then return a.mtime > b.mtime end
    return a.slug < b.slug
  end)
  return out
end

function M.unique_widget_slug(bot, text)
  return bots.unique_doc_slug(bot, "widgets", ".html", "widget", text)
end

function M.read_widget(bot, slug)
  bots.check_doc_slug(slug, "widget")
  bots.check_doc_links(bot, "widgets", ".html", slug)
  local rel = "docs/widgets/" .. slug .. ".html"
  local full = bots.dir(bot) .. "/" .. rel
  if not core.stat(full) then
    return { slug = slug, path = rel, title = M.widget_title("", slug), html = "", exists = false }
  end
  local html = util.utf8(util.read_file(full, bots.max_file) or error("cannot use " .. rel .. " (not a file, or too large)", 0))
  return { slug = slug, path = rel, title = M.widget_title(html, slug), html = html, exists = true }
end

function M.save_widget(bot, slug, html)
  bots.check_doc_slug(slug, "widget")
  if type(html) ~= "string" then error("widget html must be a string", 0) end
  local utf8_html = util.utf8(html)
  if #utf8_html > bots.max_file then error(("a file can have up to %d bytes"):format(bots.max_file), 0) end
  assert(core.mkdir(bots.dir(bot)))
  bots.check_doc_links(bot, "widgets", ".html", slug)
  local rel = "docs/widgets/" .. slug .. ".html"
  bots.save_doc(bot, rel, utf8_html)
  return { slug = slug, path = rel, title = M.widget_title(utf8_html, slug) }
end

function M.remove_widget(bot, slug)
  bots.check_doc_slug(slug, "widget")
  bots.check_doc_links(bot, "widgets", ".html", slug)
  local full = bots.file(bot, "docs/widgets/" .. slug .. ".html")
  assert(os.remove(full))
  return true
end

bots.register_prompt_hook("web_assets", function()
  return table.concat({
    "Canvas tools available in this Web IDE:",
    "- Widgets: use list_widgets / read_widget to inspect existing widgets, and ALWAYS call save_widget(slug, html) to create or update a widget — never just paste raw HTML in your reply. Read @skills/widgets/SKILL.md before building a widget.",
    "- Sketches: use list_sketches / read_sketch to inspect existing sketches, and ALWAYS call save_sketch(slug, title, elements) to create or update a sketch. Read @skills/sketches/SKILL.md before editing sketches.",
    "- Canvas blocks: use list_blocks / save_block to inspect or spawn dynamic cards, notes, links, or checklists on the canvas.",
  }, "\n")
end)

tools.register({
  name = "list_sketches", bot = true,
  description = "Lists your existing wireframe/diagram sketches in @me/docs/sketches/ (slug, title, path).",
  parameters = {},
  run = function(_, ctx)
    if not ctx.bot then error("list_sketches is only available to bots", 0) end
    local list = M.sketches(ctx.bot)
    if #list == 0 then return "(no sketches yet)" end
    local out = {}
    for i, sk in ipairs(list) do
      out[i] = ("- %s: %s (@me/%s)"):format(sk.slug, sk.title, sk.path)
    end
    return table.concat(out, "\n")
  end,
})

tools.register({
  name = "read_sketch", bot = true,
  description = "Reads the JSON content of a sketch in @me/docs/sketches/<slug>.sketch.json.",
  parameters = {
    slug = { type = "string", description = "Sketch slug, e.g. \"auth-flow\"" },
  },
  required = { "slug" },
  run = function(a, ctx)
    if not ctx.bot then error("read_sketch is only available to bots", 0) end
    local sk = M.read_sketch(ctx.bot, a.slug)
    if not sk.exists then error("sketch not found: " .. a.slug, 0) end
    return assert(core.json_encode(sk.data, true))
  end,
})

tools.register({
  name = "save_sketch", bot = true,
  description = "REQUIRED to create or update a JSON wireframe/diagram sketch on the canvas (@me/docs/sketches/<slug>.sketch.json). Always call this tool instead of pasting JSON in chat.",
  parameters = {
    slug = { type = "string", description = "Short kebab-case name, e.g. \"auth-flow\"" },
    title = { type = "string", description = "Human-readable sketch title" },
    elements = {
      type = "array",
      items = { type = "object" },
      description = "Array of elements: { id, type: 'box'|'text'|'arrow', x, y, w, h, label, color, from, to }",
    },
  },
  required = { "slug", "elements" },
  run = function(a, ctx)
    if not ctx.bot then error("save_sketch is only available to bots", 0) end
    if type(a.slug) ~= "string" or not a.slug:match("[a-zA-Z0-9]") then
      error("invalid sketch slug: provide a non-empty kebab-case name", 0)
    end
    local slug = bots.slugify(a.slug, "sketch")
    M.save_sketch(ctx.bot, slug, {
      version = 1,
      title = a.title or a.slug,
      elements = a.elements,
    })
    return "saved sketch @me/docs/sketches/" .. slug .. ".sketch.json"
  end,
})

tools.register({
  name = "list_widgets", bot = true,
  description = "Lists your existing HTML/CSS/JS widgets in @me/docs/widgets/ (slug, title, path).",
  parameters = {},
  run = function(_, ctx)
    if not ctx.bot then error("list_widgets is only available to bots", 0) end
    local list = M.widgets(ctx.bot)
    if #list == 0 then return "(no widgets yet)" end
    local out = {}
    for i, w in ipairs(list) do
      out[i] = ("- %s: %s (@me/%s)"):format(w.slug, w.title, w.path)
    end
    return table.concat(out, "\n")
  end,
})

tools.register({
  name = "read_widget", bot = true,
  description = "Reads the HTML content of a widget in @me/docs/widgets/<slug>.html.",
  parameters = {
    slug = { type = "string", description = "Widget slug, e.g. \"metrics-dashboard\"" },
  },
  required = { "slug" },
  run = function(a, ctx)
    if not ctx.bot then error("read_widget is only available to bots", 0) end
    local w = M.read_widget(ctx.bot, a.slug)
    if not w.exists then error("widget not found: " .. a.slug, 0) end
    return w.html
  end,
})

tools.register({
  name = "save_widget", bot = true,
  description = "REQUIRED to create or update an interactive HTML/CSS/JS widget on the canvas (@me/docs/widgets/<slug>.html). Always call this tool with the complete standalone HTML instead of pasting HTML in chat.",
  parameters = {
    slug = { type = "string", description = "Short kebab-case name, e.g. \"metrics-dashboard\"" },
    html = { type = "string", description = "Full standalone HTML/CSS/JS content of the widget" },
  },
  required = { "slug", "html" },
  run = function(a, ctx)
    if not ctx.bot then error("save_widget is only available to bots", 0) end
    if type(a.slug) ~= "string" or not a.slug:match("[a-zA-Z0-9]") then
      error("invalid widget slug: provide a non-empty kebab-case name", 0)
    end
    local slug = bots.slugify(a.slug, "widget")
    M.save_widget(ctx.bot, slug, a.html)
    return "saved widget @me/docs/widgets/" .. slug .. ".html"
  end,
})

return M
