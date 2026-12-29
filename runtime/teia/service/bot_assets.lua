-- Bot assets that only the editor has: avatar, sketches and widgets.
-- Core modules must never require this module.
local bots = require("teia.bots")
local block_types = require("teia.service.block_types")
local core = require("teia.core")
local edit = require("teia.edit")
local files = require("teia.files")
local tools = require("teia.tools")
local util = require("teia.util")
require("teia.service.canvas_tools")

local M = {}
M.max_avatar = 128 * 1024
local MAX_SKETCH_ELEMENTS = 200
local MAX_READ = 24000 -- a read_widget result, unless the model's context asks for less
local SKETCH_TYPES = { box = true, text = true, arrow = true }

-- The artifact types this module owns, listed for the page: the doc pattern and the tools are here.
block_types.register({
  id = "widget", title = "Widget", modal = "widget", icon = "widget",
  description = "Small interactive HTML documents a bot builds and shows.",
  doc = "docs/widgets/<slug>.html",
  tools = { "list_widgets", "read_widget", "save_widget", "edit_widget" },
  max_bytes = bots.max_file, builtin = true,
  trust = "native", group = "widgets", skill = "widgets/SKILL.md", plugin = "widgets",
})
block_types.register({
  id = "sketch", title = "Sketch", modal = "sketch", icon = "sketch",
  description = "Simple diagrams a bot draws with boxes, text and arrows.",
  doc = "docs/sketches/<slug>.sketch.json",
  tools = { "list_sketches", "read_sketch", "save_sketch" },
  max_bytes = bots.max_file, builtin = true,
  trust = "native", group = "sketches", skill = "sketches/SKILL.md", plugin = "sketches",
})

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
    util.raise(400, "avatar image must be a PNG, JPEG or WebP data URL up to 128 KB")
  end
  assert(core.mkdir(bots.dir(bot)))
  local base = bots.dir(bot)
  if util.is_link(base, "avatar.data") then util.raise(403, "avatar.data is a link") end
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
  if type(data) ~= "table" then util.raise(400, "sketch data must be an object") end
  if data.title ~= nil and type(data.title) ~= "string" then util.raise(400, "sketch title must be a string") end
  if type(data.elements) ~= "table" then util.raise(400, "sketch elements must be an array") end
  local n, count = #data.elements, 0
  for _ in pairs(data.elements) do count = count + 1 end
  if count ~= n then util.raise(400, "sketch elements must be an array") end
  if n > MAX_SKETCH_ELEMENTS then util.raise(400, ("sketch can have up to %d elements"):format(MAX_SKETCH_ELEMENTS)) end

  local clean = {}
  for i, el in ipairs(data.elements) do
    if type(el) ~= "table" then util.raise(400, "each sketch element must be an object") end
    if type(el.id) ~= "string" or not el.id:match("%S") then
      util.raise(400, "each sketch element must have a string id")
    end
    if type(el.type) ~= "string" or not SKETCH_TYPES[el.type] then
      util.raise(400, "invalid sketch element type: must be box, text, or arrow")
    end
    if el.color ~= nil and type(el.color) ~= "string" then
      util.raise(400, "sketch element color must be a string")
    end
    if el.label ~= nil and type(el.label) ~= "string" then
      util.raise(400, "sketch element label must be a string")
    end
    local item = { id = util.utf8(el.id), type = el.type }
    if el.color and el.color ~= "" then item.color = util.utf8(el.color) end
    if el.type == "arrow" then
      if type(el.from) ~= "string" or not el.from:match("%S") or type(el.to) ~= "string" or not el.to:match("%S") then
        util.raise(400, "arrow element must have from and to ids")
      end
      item.from = util.utf8(el.from)
      item.to = util.utf8(el.to)
      if el.label ~= nil and el.label ~= "" then item.label = util.utf8(el.label) end
    else
      if not is_finite(el.x) or not is_finite(el.y) then
        util.raise(400, el.type .. " element must have numeric x and y")
      end
      item.x = el.x
      item.y = el.y
      if el.w ~= nil then
        if not is_finite(el.w) or el.w <= 0 then util.raise(400, "invalid element dimensions") end
        item.w = el.w
      elseif el.type == "box" then
        item.w = 180
      end
      if el.h ~= nil then
        if not is_finite(el.h) or el.h <= 0 then util.raise(400, "invalid element dimensions") end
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

function M.sketches(bot, files_list, cache)
  return bots.scan_docs(bot, files_list, "^docs/sketches/([%w_-]+)%.sketch%.json$", function(full, f, slug, st)
    local raw = util.read_file(full, bots.max_file)
    local ok, doc = pcall(core.json_decode, raw or "")
    doc = ok and type(doc) == "table" and doc or nil
    return {
      slug = slug,
      path = f.path,
      title = sketch_title(doc, slug),
      size = (st and st.size) or f.size or 0,
      count = doc and type(doc.elements) == "table" and #doc.elements or 0,
      mtime = (st and st.mtime) or 0,
    }
  end, cache)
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
  local raw = util.read_file(full, bots.max_file) or util.raise(409, "cannot use " .. rel .. " (not a file, or too large)")
  local doc, err = core.json_decode(raw)
  if type(doc) ~= "table" then util.raise(409, "invalid sketch JSON: " .. tostring(err or "expected object")) end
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
  if #raw > bots.max_file then util.raise(400, ("a file can have up to %d bytes"):format(bots.max_file)) end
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

function M.widgets(bot, files_list, cache)
  return bots.scan_docs(bot, files_list, "^docs/widgets/([%w_-]+)%.html$", function(full, f, slug, st)
    local raw = util.utf8(util.read_file(full, bots.max_file) or "")
    return {
      slug = slug,
      path = f.path,
      title = M.widget_title(raw, slug),
      size = (st and st.size) or f.size or 0,
      mtime = (st and st.mtime) or 0,
    }
  end, cache)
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
  local html = util.utf8(util.read_file(full, bots.max_file) or util.raise(409, "cannot use " .. rel .. " (not a file, or too large)"))
  return { slug = slug, path = rel, title = M.widget_title(html, slug), html = html, exists = true }
end

function M.save_widget(bot, slug, html)
  bots.check_doc_slug(slug, "widget")
  if type(html) ~= "string" then util.raise(400, "widget html must be a string") end
  local utf8_html = util.utf8(html)
  if #utf8_html > bots.max_file then util.raise(400, ("a file can have up to %d bytes"):format(bots.max_file)) end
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

bots.register_prompt_hook("web_assets", function(_, allowed)
  local function has(name) return allowed == nil or allowed.names[name] == true end
  local lines = {}
  if has("save_widget") then
    lines[#lines + 1] = "- Widgets: use list_widgets / read_widget to inspect existing widgets. ALWAYS change one with edit_widget(slug, old_text, new_text), or create or rewrite it with save_widget(slug, html) — never just paste raw HTML in your reply. Read @skills/widgets/SKILL.md before building a widget."
  end
  if has("save_sketch") then
    lines[#lines + 1] = "- Sketches: use list_sketches / read_sketch to inspect existing sketches, and ALWAYS call save_sketch(slug, title, elements) to create or update a sketch. Read @skills/sketches/SKILL.md before editing sketches."
  end
  if has("save_block") then
    lines[#lines + 1] = "- Canvas blocks: use list_blocks / save_block to inspect or spawn dynamic cards, notes, links, or checklists on the canvas, and show_pdf to put a PDF there."
  end
  if #lines == 0 then return end
  return "Canvas tools available in this Web IDE:\n" .. table.concat(lines, "\n")
end)

tools.register({
  name = "list_sketches", access = "read", bot = true, web = true,
  description = "Lists your sketches (slug, title, path).",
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
  name = "read_sketch", access = "read", bot = true, web = true,
  description = "Reads the JSON of a sketch.",
  parameters = {
    slug = { type = "string" },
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
  name = "save_sketch", access = "write", bot = true, web = true,
  description = "REQUIRED to create or update a wireframe or diagram on the canvas (@me/docs/sketches/<slug>.sketch.json), instead of pasting JSON in chat.",
  parameters = {
    slug = { type = "string", description = "Short kebab-case name, e.g. \"auth-flow\"" },
    title = { type = "string" },
    elements = {
      type = "array",
      items = { type = "object" },
      description = "Each one: { id, type: 'box'|'text'|'arrow', x, y, w, h, label, color, from, to }",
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
  name = "list_widgets", access = "read", bot = true, web = true,
  description = "Lists your widgets (slug, title, path).",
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
  name = "read_widget", access = "read", bot = true, web = true,
  description = "Reads the HTML of a widget as numbered lines.",
  parameters = {
    slug = { type = "string" },
    offset = { type = "integer", description = "First line (default 1)" },
    limit = { type = "integer", description = "Number of lines (default: what fits)" },
  },
  required = { "slug" },
  run = function(a, ctx)
    if not ctx.bot then error("read_widget is only available to bots", 0) end
    local w = M.read_widget(ctx.bot, a.slug)
    if not w.exists then error("widget not found: " .. a.slug, 0) end
    local max = ctx.max_output or MAX_READ
    -- Widgets often have very long lines: cut one only when it alone does not fit.
    return files.numbered(w.html, a.offset, a.limit, max, max)
  end,
})

tools.register({
  name = "save_widget", access = "write", bot = true, web = true,
  description = "REQUIRED to create or rewrite an interactive widget on the canvas (@me/docs/widgets/<slug>.html), instead of pasting HTML in chat.",
  parameters = {
    slug = { type = "string", description = "Short kebab-case name, e.g. \"metrics-dashboard\"" },
    html = { type = "string", description = "The whole standalone HTML, with its CSS and JS" },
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

-- The widget an edit is about and its new HTML; writes nothing.
local function edited_widget(a, ctx)
  if not ctx.bot then error("edit_widget is only available to bots", 0) end
  if a.old_text == "" then error("old_text cannot be empty", 0) end
  if a.old_text == a.new_text then error("new_text is identical to old_text", 0) end
  if not a.slug:match("[a-zA-Z0-9]") then error("invalid widget slug: provide a non-empty kebab-case name", 0) end
  -- The name as given may be a file save_widget would not have chosen; else as save_widget names it.
  local w = a.slug:match("^[%w_-]+$") and M.read_widget(ctx.bot, a.slug)
  if not (w and w.exists) then w = M.read_widget(ctx.bot, bots.slugify(a.slug, "widget")) end
  if not w.exists then
    local slugs = {}
    for i, other in ipairs(M.widgets(ctx.bot)) do
      if i > 5 then break end
      slugs[i] = other.slug
    end
    error("widget not found: " .. a.slug .. (#slugs > 0 and "; existing widgets: " .. table.concat(slugs, ", ") or "")
      .. "; create a new one with save_widget", 0)
  end
  local html, n = edit.replace(w.html, a.old_text, a.new_text, a.replace_all, "@me/" .. w.path, true)
  if #html > bots.max_file then util.raise(400, ("a file can have up to %d bytes"):format(bots.max_file)) end
  return w.slug, html, n
end

tools.register({
  name = "edit_widget", access = "write", bot = true, web = true,
  advice = "read the widget again (read_widget) and copy old_text exactly, with fewer lines, or rewrite it with save_widget",
  description = "Replaces exact literal text in a widget, without sending the whole HTML again.",
  parameters = {
    slug = { type = "string" },
    old_text = { type = "string", description = "Exact literal text to find and replace" },
    new_text = { type = "string", description = "Replacement text" },
    replace_all = { type = "boolean", description = "Replace every occurrence instead of requiring a unique match" },
  },
  required = { "slug", "old_text", "new_text" },
  -- Run before asking the user, so that an edit that cannot work is not put to them.
  preflight = function(a, ctx) return (edited_widget(a, ctx)) end,
  run = function(a, ctx)
    local slug, html, n = edited_widget(a, ctx)
    M.save_widget(ctx.bot, slug, html)
    return ("edited widget @me/docs/widgets/%s.html (%d replacement%s)"):format(slug, n, n == 1 and "" or "s")
  end,
})

return M
