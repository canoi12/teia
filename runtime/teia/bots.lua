-- Bots: orchestrators with a soul and a memory of their own, connected to some projects.
-- <config>/bots/<dir>/ is the directory of the bot, for the user to read and edit too:
--   soul.md, memory.md   in every request to the model
--   skills/              instructions of its own; only their names and descriptions are in every request
--   docs/                what it writes down; history/ old notes of the memory. Read when needed.
-- The rest is in the store.
local changes = require("teia.changes")
local config = require("teia.config")
local core = require("teia.core")
local skills_mod = require("teia.skills")
local store = require("teia.store")
local tools = require("teia.tools")
local util = require("teia.util")

local M = {}
M.max_text = 16000 -- both go in every request to the model
M.max_avatar = 128 * 1024
local MAX_FILE, MAX_NOTE = 64000, 1000
local MAX_FILES, LONG_MEMORY, MAX_SKETCH_ELEMENTS = 500, 6000, 200
local SKETCH_TYPES = { box = true, text = true, arrow = true }

function M.dir(bot) return config.dir() .. "/bots/" .. bot.dir end

-- what: "soul" or "memory"
function M.read(bot, what)
  local path = M.dir(bot) .. "/" .. what .. ".md"
  if not core.stat(path) then return "" end
  return util.utf8(util.read_file(path, MAX_FILE) or error("cannot use " .. path .. " (not a file, or too large)", 0))
end

function M.write(bot, what, text)
  if #text > M.max_text then error(("the %s can have up to %d bytes"):format(what, M.max_text), 0) end
  assert(core.mkdir(M.dir(bot)))
  local path = M.dir(bot) .. "/" .. what .. ".md"
  util.write_file(core.realpath(path) or path, text)
end

function M.valid_avatar_url(url)
  if type(url) ~= "string" or #url > M.max_avatar then return false end
  local mime, b64 = url:match("^data:image/([a-z]+);base64,([A-Za-z0-9+/=]+)$")
  return (mime == "png" or mime == "jpeg" or mime == "webp") and b64 ~= nil
end

function M.read_avatar(bot)
  local path = M.dir(bot) .. "/avatar.data"
  if not core.stat(path) then return nil end
  local data = util.read_file(path, M.max_avatar)
  return M.valid_avatar_url(data) and data or nil
end

function M.write_avatar(bot, data_url)
  if not M.valid_avatar_url(data_url) then
    error("avatar image must be a PNG, JPEG or WebP data URL up to 128 KB", 0)
  end
  assert(core.mkdir(M.dir(bot)))
  local base = M.dir(bot)
  for _, e in ipairs(core.scandir(base) or {}) do
    if e.name == "avatar.data" and e.type == "link" then error("avatar.data is a link", 0) end
  end
  util.write_file(base .. "/avatar.data", data_url)
end

function M.remove_avatar(bot)
  local path = M.dir(bot) .. "/avatar.data"
  if core.stat(path) then os.remove(path) end
end

function M.create(workspace, name)
  local base = name:lower():gsub("[^a-z0-9]+", "-"):gsub("^%-", ""):sub(1, 40):gsub("%-$", "")
  if base == "" then base = "bot" end
  local dir, n = base, 1
  while store.bot_dir_used(dir) or core.stat(M.dir({ dir = dir })) do
    n = n + 1
    dir = base .. "-" .. n
  end
  assert(core.mkdir(M.dir({ dir = dir })))
  return store.create_bot(workspace, name, dir)
end

-- Files of its directory besides soul and memory, as { path, size } with relative paths. Links are not followed.
function M.files(bot)
  local out = {}
  local function go(rel, depth)
    local list = core.scandir(M.dir(bot) .. "/" .. rel) or {}
    table.sort(list, function(a, b) return a.name < b.name end)
    for _, e in ipairs(list) do
      local path = rel .. e.name
      if #out >= MAX_FILES then return end
      if e.name:sub(1, 1) == "." then -- not for the bot
      elseif e.type == "dir" and depth < 5 then go(path .. "/", depth + 1)
      elseif e.type == "file" and path ~= "soul.md" and path ~= "memory.md" and path ~= "avatar.data" then
        local st = core.stat(M.dir(bot) .. "/" .. path)
        out[#out + 1] = { path = path, size = st and st.size or 0 }
      end
    end
  end
  go("", 1)
  return out
end

-- Real path of one of those files.
function M.file(bot, path)
  path = path:gsub("^@me/", "")
  for _, f in ipairs(M.files(bot)) do
    if f.path == path then return M.dir(bot) .. "/" .. path, path end
  end
  error("no such file in the directory of the bot: " .. path, 0)
end

-- path is relative, already checked. Creates the directories.
local function save(bot, path, text)
  local home, dir = assert(core.realpath(M.dir(bot))), M.dir(bot) .. "/" .. path:match("^(.*)/")
  local at = home
  for part in path:match("^(.*)/"):gmatch("[^/]+") do -- a link must not take the write elsewhere
    at = at .. "/" .. part
    local real = core.realpath(at)
    if real and real ~= at then error(dir .. " is a link; the bot does not write through links", 0) end
  end
  assert(core.mkdir(dir))
  util.write_file(home .. "/" .. path, text)
end

local function check_doc_slug(slug, kind)
  if type(slug) ~= "string" or #slug < 1 or #slug > 60 or not slug:match("^[%w_-]+$") then
    error("invalid " .. kind .. " slug", 0)
  end
end

local function is_link(dir, name)
  for _, e in ipairs(core.scandir(dir) or {}) do
    if e.name == name then return e.type == "link" end
  end
  return false
end

local function check_doc_links(bot, subroot, ext, slug)
  local base = M.dir(bot)
  if is_link(base, "docs") then error("docs is a link", 0) end
  if is_link(base .. "/docs", subroot) then error("docs/" .. subroot .. " is a link", 0) end
  if slug and is_link(base .. "/docs/" .. subroot, slug .. ext) then
    error("docs/" .. subroot .. "/" .. slug .. ext .. " is a link", 0)
  end
  local home = core.realpath(base)
  if not home then return end
  local dir_rel = "docs/" .. subroot
  local checks = slug and { "docs", dir_rel, dir_rel .. "/" .. slug .. ext } or { "docs", dir_rel }
  for _, sub in ipairs(checks) do
    local full = base .. "/" .. sub
    if core.stat(full) and core.realpath(full) ~= home .. "/" .. sub then
      error(sub .. " is a link", 0)
    end
  end
end

function M.slugify(text, fallback)
  local s = tostring(text or ""):lower():gsub("[^a-z0-9]+", "-"):gsub("^%-+", ""):sub(1, 50):gsub("%-+$", "")
  return s ~= "" and s or (fallback or "plan")
end

local function unique_doc_slug(bot, subroot, ext, fallback, text)
  local base = M.slugify(text, fallback)
  local dir = M.dir(bot) .. "/docs/" .. subroot
  local existing = {}
  for _, e in ipairs(core.scandir(dir) or {}) do existing[e.name] = true end
  local slug, n = base, 1
  while existing[slug .. ext] or core.stat(dir .. "/" .. slug .. ext) do
    n = n + 1
    slug = base .. "-" .. n
  end
  return slug
end

function M.plan_title(text, fallback_slug)
  local h = ("\n" .. tostring(text or "")):match("\n[ \t]*#[ \t]+([^\r\n]+)")
  if h then
    h = util.oneline(h, 120):match("^%s*(.-)%s*$")
    if h ~= "" then return h end
  end
  local fb = tostring(fallback_slug or "plan"):gsub("-", " "):match("^%s*(.-)%s*$")
  return fb ~= "" and fb or "plan"
end

function M.plan_progress(text)
  local total, done = 0, 0
  local section, current_section = nil, nil
  local fence_char, fence_len = nil, 0
  for raw_line in (tostring(text or "") .. "\n"):gmatch("([^\n]*)\n") do
    local line = raw_line:gsub("\r$", "")
    if fence_char then
      local close = line:match("^%s*([" .. fence_char .. "]+)%s*$")
      if close and #close >= fence_len then
        fence_char, fence_len = nil, 0
      end
    else
      local fm = line:match("^%s*(```+)") or line:match("^%s*(~~~+)")
      if fm then
        fence_char, fence_len = fm:sub(1, 1), #fm
      else
        local hm = line:match("^##%s+(.-)%s*$")
        if hm and hm ~= "" then
          section = hm
        else
          local mark = line:match("^%s*[-*+]%s+%[([ xX])%]%s+")
          if mark then
            total = total + 1
            if mark == "x" or mark == "X" then
              done = done + 1
            elseif not current_section and section then
              current_section = section
            end
          end
        end
      end
    end
  end
  return { total = total, done = done, current_section = current_section }
end

function M.plans(bot)
  local out = {}
  for _, f in ipairs(M.files(bot)) do
    local slug = f.path:match("^docs/plans/([%w_-]+)%.md$")
    if slug and #slug <= 60 then
      local full = M.dir(bot) .. "/" .. f.path
      local st = core.stat(full)
      local text = util.utf8(util.read_file(full, MAX_FILE) or "")
      out[#out + 1] = {
        slug = slug,
        path = f.path,
        title = M.plan_title(text, slug),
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

function M.unique_plan_slug(bot, text)
  return unique_doc_slug(bot, "plans", ".md", "plan", text)
end

function M.read_plan(bot, slug)
  check_doc_slug(slug, "plan")
  check_doc_links(bot, "plans", ".md", slug)
  local rel = "docs/plans/" .. slug .. ".md"
  local full = M.dir(bot) .. "/" .. rel
  if not core.stat(full) then
    return { slug = slug, path = rel, title = M.plan_title("", slug), text = "", exists = false }
  end
  local text = util.utf8(util.read_file(full, MAX_FILE) or error("cannot use " .. rel .. " (not a file, or too large)", 0))
  return { slug = slug, path = rel, title = M.plan_title(text, slug), text = text, exists = true }
end

function M.save_plan(bot, slug, text)
  check_doc_slug(slug, "plan")
  if type(text) ~= "string" then error("plan content must be text", 0) end
  local utf8_text = util.utf8(text)
  if #utf8_text > MAX_FILE then error(("a file can have up to %d bytes"):format(MAX_FILE), 0) end
  assert(core.mkdir(M.dir(bot)))
  check_doc_links(bot, "plans", ".md", slug)
  local rel = "docs/plans/" .. slug .. ".md"
  save(bot, rel, utf8_text)
  return { slug = slug, path = rel, title = M.plan_title(utf8_text, slug) }
end

function M.remove_plan(bot, slug)
  check_doc_slug(slug, "plan")
  check_doc_links(bot, "plans", ".md", slug)
  local full = M.file(bot, "docs/plans/" .. slug .. ".md")
  assert(os.remove(full))
  return true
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

function M.sketches(bot)
  local out = {}
  for _, f in ipairs(M.files(bot)) do
    local slug = f.path:match("^docs/sketches/([%w_-]+)%.sketch%.json$")
    if slug and #slug <= 60 then
      local full = M.dir(bot) .. "/" .. f.path
      local st = core.stat(full)
      local raw = util.read_file(full, MAX_FILE)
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
  return unique_doc_slug(bot, "sketches", ".sketch.json", "sketch", text)
end

function M.read_sketch(bot, slug)
  check_doc_slug(slug, "sketch")
  check_doc_links(bot, "sketches", ".sketch.json", slug)
  local rel = "docs/sketches/" .. slug .. ".sketch.json"
  local full = M.dir(bot) .. "/" .. rel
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
  local raw = util.read_file(full, MAX_FILE) or error("cannot use " .. rel .. " (not a file, or too large)", 0)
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
  check_doc_slug(slug, "sketch")
  local out_data, title = validate_sketch(slug, data)
  local raw = assert(core.json_encode(out_data, true)) .. "\n"
  if #raw > MAX_FILE then error(("a file can have up to %d bytes"):format(MAX_FILE), 0) end
  assert(core.mkdir(M.dir(bot)))
  check_doc_links(bot, "sketches", ".sketch.json", slug)
  local rel = "docs/sketches/" .. slug .. ".sketch.json"
  save(bot, rel, raw)
  return { slug = slug, path = rel, title = title }
end

function M.remove_sketch(bot, slug)
  check_doc_slug(slug, "sketch")
  check_doc_links(bot, "sketches", ".sketch.json", slug)
  local full = M.file(bot, "docs/sketches/" .. slug .. ".sketch.json")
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

function M.widgets(bot)
  local out = {}
  for _, f in ipairs(M.files(bot)) do
    local slug = f.path:match("^docs/widgets/([%w_-]+)%.html$")
    if slug and #slug <= 60 then
      local full = M.dir(bot) .. "/" .. f.path
      local st = core.stat(full)
      local raw = util.utf8(util.read_file(full, MAX_FILE) or "")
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
  return unique_doc_slug(bot, "widgets", ".html", "widget", text)
end

function M.read_widget(bot, slug)
  check_doc_slug(slug, "widget")
  check_doc_links(bot, "widgets", ".html", slug)
  local rel = "docs/widgets/" .. slug .. ".html"
  local full = M.dir(bot) .. "/" .. rel
  if not core.stat(full) then
    return { slug = slug, path = rel, title = M.widget_title("", slug), html = "", exists = false }
  end
  local html = util.utf8(util.read_file(full, MAX_FILE) or error("cannot use " .. rel .. " (not a file, or too large)", 0))
  return { slug = slug, path = rel, title = M.widget_title(html, slug), html = html, exists = true }
end

function M.save_widget(bot, slug, html)
  check_doc_slug(slug, "widget")
  if type(html) ~= "string" then error("widget html must be a string", 0) end
  local utf8_html = util.utf8(html)
  if #utf8_html > MAX_FILE then error(("a file can have up to %d bytes"):format(MAX_FILE), 0) end
  assert(core.mkdir(M.dir(bot)))
  check_doc_links(bot, "widgets", ".html", slug)
  local rel = "docs/widgets/" .. slug .. ".html"
  save(bot, rel, utf8_html)
  return { slug = slug, path = rel, title = M.widget_title(utf8_html, slug) }
end

function M.remove_widget(bot, slug)
  check_doc_slug(slug, "widget")
  check_doc_links(bot, "widgets", ".html", slug)
  local full = M.file(bot, "docs/widgets/" .. slug .. ".html")
  assert(os.remove(full))
  return true
end

-- Name and description of each skill: skills/<name>.md or skills/<name>/SKILL.md.
local function skills(bot, prefix)
  prefix = prefix or "@me/"
  local out = {}
  for _, f in ipairs(M.files(bot)) do
    if f.path:match("^skills/[^/]+%.md$") or f.path:match("^skills/[^/]+/SKILL%.md$") then
      local text = util.utf8(util.read_file(M.dir(bot) .. "/" .. f.path, MAX_FILE) or "")
      local about = text:match("\ndescription:%s*([^\n]+)") or text:match("%S[^\n]*") or ""
      out[#out + 1] = ("- %s%s: %s"):format(prefix, util.oneline(f.path, 100), util.oneline(about:gsub("^#+%s*", ""), 200))
      if #out == 50 then break end
    end
  end
  return out
end

local DEFAULT_SKILLS = {
  ["skills/bot-memory/SKILL.md"] = [[---
name: bot-memory
description: Maintain memory.md and archive older notes to history/YYYY-MM.md when requested.
---

# Bot Memory

`memory.md` in the bot's directory holds concise persistent notes across conversations (one bullet `- ...` per note).

## Rules

1. **Only edit on explicit request**: Only modify `memory.md` or archive entries when the user explicitly asks you to remember, forget, or archive something.
2. **Always confirm first**: Before editing `memory.md` or writing to `history/`, ask the user for confirmation showing the exact lines to add, remove, or move.
3. **Keep it concise and under 16 KB**: Keep `memory.md` within 16,000 bytes. When it grows long, suggest archiving outdated notes.
4. **Archiving**: When archiving, append older entries to `history/YYYY-MM.md` (under a `## Archived on YYYY-MM-DD` heading) first, then remove them from `memory.md`.
5. **Never write through symlinks**: Verify that `memory.md`, `history/`, and target files are regular files or directories inside the bot's own directory, never symlinks.
]],
  ["skills/bot-soul/SKILL.md"] = [[---
name: bot-soul
description: Follow soul.md across conversations and update it only with explicit user confirmation.
---

# Bot Soul

`soul.md` in the bot's directory defines the bot's identity, tone, principles, and working style.

## Rules

1. **Follow it consistently**: Apply the instructions in `soul.md` throughout every conversation.
2. **Only edit on explicit request**: Only modify `soul.md` when the user explicitly asks to change the bot's identity, tone, or instructions.
3. **Always confirm first**: Before writing `soul.md`, ask the user for confirmation showing the exact proposed text, and keep it within 16,000 bytes.
4. **Never write through symlinks**: Only write if `soul.md` is a regular or new file inside the bot's own directory, never through a symlink.
]],
}

local DEFAULT_SKILL_ORDER = { "skills/bot-memory/SKILL.md", "skills/bot-soul/SKILL.md" }

function M.ensure_default_skills(bot)
  assert(core.mkdir(M.dir(bot)))
  for _, path in ipairs(DEFAULT_SKILL_ORDER) do
    if not core.stat(M.dir(bot) .. "/" .. path) then
      save(bot, path, DEFAULT_SKILLS[path])
    end
  end
end

local function unique_root(base, used)
  local name, n = base, 1
  while used[name] do n = n + 1; name = base .. "-" .. n end
  used[name] = true
  return name
end

-- What the bot reaches: { { name, path, worktree?, branch? } }. Asked again on every use, so cutting a line takes effect at once.
function M.roots(bot)
  local out, used, seen_paths = {}, {}, {}
  for _, p in ipairs(store.bot_projects(bot.id)) do
    local base = p.path:match("[^/]+$") or "root"
    local name = unique_root(base, used)
    out[#out + 1] = { name = name, path = p.path }
    seen_paths[core.realpath(p.path) or p.path] = true
    local ok, wts = pcall(changes.worktrees_for, p.path)
    if ok and type(wts) == "table" then
      for _, wt in ipairs(wts) do
        if type(wt.path) == "string" and wt.path ~= "" then
          local real = core.realpath(wt.path) or wt.path
          if not seen_paths[real] and core.stat(wt.path) then
            seen_paths[real] = true
            local suffix = wt.branch and wt.branch:gsub("[^%w._-]+", "-") or (wt.path:match("[^/]+$") or "wt")
            if suffix == "" then suffix = "wt" end
            local wt_name = unique_root(base .. "@" .. suffix, used)
            out[#out + 1] = { name = wt_name, path = wt.path, worktree = true, branch = wt.branch }
          end
        end
      end
    end
  end
  return out
end

-- The part of the system prompt that makes this bot different from the others.
function M.prompt(bot)
  local projects = {}
  for i, r in ipairs(M.roots(bot)) do projects[i] = ("- %s: %s"):format(r.name, r.path) end
  local soul, memory = M.read(bot, "soul"), M.read(bot, "memory")
  local cut
  local long = #memory > LONG_MEMORY
  memory, cut = util.cut(memory, M.max_text)
  local known = skills(bot)
  return table.concat({
    "Your name is " .. bot.name .. ".",
    "",
    "Projects connected to you, the only places you can read or delegate work in:",
    #projects > 0 and table.concat(projects, "\n") or "(none; ask the user to connect one on the canvas)",
    #projects > 1 and "Start relative paths with the project's name. Always give path to the file tools and cwd when you delegate." or "Relative paths start at the project.",
    "",
    "Your soul, written by the user. It says who you are and how you work, and wins over the general advice above on how to work:",
    soul:match("%S") and (util.cut(soul, M.max_text)) or "(empty)",
    "",
    "Your own directory is @me/ in the file tools. Read there when it helps; you do not need to ask:",
    "- @me/docs/: documents you keep (decisions, plans, sketches, widgets, reports). Write them with write_own_file when the user asks for one or the work will need it later. Use save_plan for structured plans, save_sketch for structured JSON sketches, and save_widget for interactive HTML widgets shown on the canvas.",
    "- @me/history/: old notes moved out of your memory. Search it when the user refers to something you do not remember.",
    "- @me/skills/: instructions for kinds of work, approved by the user. Read the one that fits before you start:",
    #known > 0 and table.concat(known, "\n") or "  (no skills yet)",
    "",
    "Your memory, kept between conversations. Change it with update_memory, only when the user asks you to remember or forget something."
      .. (long and " It is getting long: suggest to the user moving notes that are no longer current to the history." or ""),
    memory:match("%S") and memory .. (cut and "\n[cut: the file is too long]" or "") or "(empty)",
  }, "\n")
end

-- Portable context block injected into the first turn of a direct ACP bot session.
function M.acp_context(bot)
  local home = core.realpath(M.dir(bot)) or M.dir(bot)
  local projects = {}
  for i, r in ipairs(M.roots(bot)) do
    projects[i] = ("- %s: %s"):format(r.name, core.realpath(r.path) or r.path)
  end
  local soul, memory = M.read(bot, "soul"), M.read(bot, "memory")
  local soul_text, soul_cut = util.cut(soul, M.max_text)
  local long = #memory > LONG_MEMORY
  local mem_cut
  memory, mem_cut = util.cut(memory, M.max_text)
  local known = skills(bot, home .. "/")
  local global_lines = {}
  for _, s in ipairs(skills_mod.list()) do
    if s.realpath then
      global_lines[#global_lines + 1] = ("- %s: %s"):format(util.oneline(s.realpath, 200), util.oneline(s.description, 200))
    end
  end
  local out = {
    "You are acting as the bot \"" .. bot.name .. "\".",
    "",
    "Connected project directories (the only project directories you should read or edit in):",
    #projects > 0 and table.concat(projects, "\n") or "(none connected yet)",
    "",
    "Bot directory: " .. home,
    "- " .. home .. "/soul.md: bot identity, tone, principles, and working style",
    "- " .. home .. "/memory.md: persistent notes kept across conversations",
    "- " .. home .. "/skills/: reusable instructions and skills",
    "- " .. home .. "/docs/: documents you write when needed",
    "- " .. home .. "/history/: archived memory notes (YYYY-MM.md)",
    "",
    "Soul (" .. home .. "/soul.md):",
    soul_text:match("%S") and soul_text .. (soul_cut and "\n[cut: the file is too long]" or "") or "(empty)",
    "",
    "Memory (" .. home .. "/memory.md):"
      .. (long and " (getting long; suggest archiving older entries to history/YYYY-MM.md)" or ""),
    memory:match("%S") and memory .. (mem_cut and "\n[cut: the file is too long]" or "") or "(empty)",
    "",
    "Available skills (read the relevant skill before acting, especially bot-memory before editing memory.md and bot-soul before editing soul.md; always ask the user for confirmation showing the exact change before writing to memory.md, soul.md, or skills/):",
    #known > 0 and table.concat(known, "\n") or "(no skills yet)",
  }
  if #global_lines > 0 then
    out[#out + 1] = ""
    out[#out + 1] = "Global skills (read when relevant):"
    out[#out + 1] = table.concat(global_lines, "\n")
  end
  return table.concat(out, "\n")
end

tools.register({
  name = "update_memory", bot = true,
  description = "Adds a note to your memory, which you will see in every future conversation, removes one, "
    .. "or moves old ones to @me/history/, where they are kept but no longer seen in every conversation. Only when the user asks. The user approves each change.",
  parameters = {
    add = { type = "string", description = "The note, complete enough to make sense later" },
    remove = { type = "string", description = "Part of the text of the one line to remove for good" },
    archive = { type = "array", items = { type = "string" }, description = "For each line to move to the history, part of its text" },
  },
  run = function(a, ctx)
    local note = a.add and util.oneline(util.utf8(a.add), MAX_NOTE):match("^%s*(.-)%s*$")
    if note == "" then note = nil end
    local wanted = {} -- { text, archive? }
    if a.remove and a.remove:match("%S") then wanted[1] = { text = a.remove } end
    for _, text in ipairs(a.archive or {}) do
      if type(text) ~= "string" or not text:match("%S") then error("archive must be a list of texts", 0) end
      wanted[#wanted + 1] = { text = text, archive = true }
    end
    if not note and #wanted == 0 then error("say what to add, remove or archive", 0) end
    -- Looks at the file again after the approval: it may have changed meanwhile.
    local function change()
      local kept, forget, old = {}, {}, {}
      local hits = {}
      for line in (M.read(ctx.bot, "memory"):gsub("%s*$", "") .. "\n"):gmatch("([^\n]*)\n") do
        local to
        for i, w in ipairs(wanted) do
          if line:find(w.text, 1, true) then
            hits[i] = (hits[i] or 0) + 1
            to = to or (w.archive and old or forget)
          end
        end
        to = to or kept
        to[#to + 1] = line
      end
      for i, w in ipairs(wanted) do
        if hits[i] ~= 1 then
          error(("%d lines of the memory contain %q; it must be exactly one"):format(hits[i] or 0, util.oneline(w.text, 100)), 0)
        end
      end
      if note then kept[#kept + 1] = "- " .. note end
      return table.concat(kept, "\n"):gsub("^\n+", "") .. "\n", table.concat(forget, "\n"), table.concat(old, "\n")
    end
    local text, forget, old = change()
    if #text > M.max_text then error("the memory is full; suggest to the user which notes to archive", 0) end
    if not ctx.approve(("Change the memory of %s?%s%s%s"):format(ctx.bot.name,
      forget ~= "" and "\nForget: " .. forget or "", old ~= "" and "\nMove to the history:\n" .. old or "", note and "\nRemember: " .. note or ""), "memory") then
      error("the user did not authorize the change; the memory is the same", 0)
    end
    if ctx.turn.cancelled then error("cancelled", 0) end
    local now, forget_now, old_now = change()
    if forget_now ~= forget or old_now ~= old then error("the memory changed meanwhile; try again", 0) end
    if old ~= "" then -- first, so a failure in between repeats a note instead of losing it
      local path = os.date("history/%Y-%m.md")
      local before = ""
      if core.stat(M.dir(ctx.bot) .. "/" .. path) then
        before = util.read_file(M.dir(ctx.bot) .. "/" .. path, 1024 * 1024) or error("cannot use " .. path, 0)
      end
      save(ctx.bot, path, before .. os.date("## Archived on %Y-%m-%d\n") .. old .. "\n\n")
    end
    M.write(ctx.bot, "memory", now)
    return "done"
  end,
})

tools.register({
  name = "write_own_file", bot = true,
  description = "Writes a text file in your own directory: docs/... for documents, or skills/<name>.md for instructions "
    .. "you will follow later (start it with a line that says when to use it). It cannot write in projects. "
    .. "The user approves skills and replacing a file.",
  parameters = {
    path = { type = "string", description = "e.g. @me/docs/release-plan.md" },
    content = { type = "string", description = "The whole text, or what to add with append" },
    append = { type = "boolean", description = "Add to the end of the file instead of replacing it" },
  },
  required = { "path", "content" },
  run = function(a, ctx)
    local path, text = a.path:gsub("^@me/", ""), util.utf8(a.content)
    local kind, depth = path:match("^(%a+)/"), 0
    for part in (path .. "/"):gmatch("([^/]*)/") do
      depth = depth + 1
      if part == "" or part:sub(1, 1) == "." or part:find("%c") or #part > 100 then error("invalid path: " .. util.oneline(path, 200), 0) end
    end
    if kind ~= "docs" and kind ~= "skills" or depth > 5 then error("write in docs/ or skills/ (up to 5 levels)", 0) end
    local function now()
      local full = M.dir(ctx.bot) .. "/" .. path
      if not core.stat(full) then
        if #M.files(ctx.bot) >= MAX_FILES then error("your directory is full; suggest to the user what to delete", 0) end
        return nil
      end
      if core.realpath(full) ~= core.realpath(M.dir(ctx.bot)) .. "/" .. path then error(path .. " is a link", 0) end
      return util.read_file(full, MAX_FILE) or error("cannot use " .. path .. " (not a file, or too large)", 0)
    end
    local old = now()
    local new = a.append and old and old .. (old:sub(-1) == "\n" and "" or "\n") .. text or text
    if #new > MAX_FILE then error(("a file can have up to %d bytes"):format(MAX_FILE), 0) end
    if kind == "skills" or old and not a.append then
      if not ctx.approve(("%s %s of %s?\n%s"):format(old and "Replace" or "Save", path, ctx.bot.name, new), "write") then
        error("the user did not authorize it; nothing was written", 0)
      end
      if ctx.turn.cancelled then error("cancelled", 0) end
      if now() ~= old then error("the file changed meanwhile; read it again", 0) end
    end
    save(ctx.bot, path, new)
    return "saved @me/" .. path
  end,
})

tools.register({
  name = "save_plan", bot = true,
  description = "Creates or updates a structured Markdown plan in @me/docs/plans/<slug>.md so it can be viewed and edited as a floating plan on the canvas. Use # Title and clear ## section headings.",
  parameters = {
    slug = { type = "string", description = "Short kebab-case name, e.g. \"oauth-login\"" },
    content = { type = "string", description = "Full Markdown content of the plan" },
  },
  required = { "slug", "content" },
  run = function(a, ctx)
    if not ctx.bot then error("save_plan is only available to bots", 0) end
    if type(a.slug) ~= "string" or not a.slug:match("[a-zA-Z0-9]") then
      error("invalid plan slug: provide a non-empty kebab-case name", 0)
    end
    local slug = M.slugify(a.slug)
    if slug == "" then error("invalid plan slug", 0) end
    local text = util.utf8(a.content)
    if #text > MAX_FILE then error(("a file can have up to %d bytes"):format(MAX_FILE), 0) end
    M.save_plan(ctx.bot, slug, text)
    return "saved plan @me/docs/plans/" .. slug .. ".md"
  end,
})

tools.register({
  name = "save_sketch", bot = true,
  description = "Creates or updates a structured JSON wireframe/diagram sketch in @me/docs/sketches/<slug>.sketch.json (elements: box, text, arrow) viewable and editable on the canvas.",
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
    local slug = M.slugify(a.slug, "sketch")
    M.save_sketch(ctx.bot, slug, {
      version = 1,
      title = a.title or a.slug,
      elements = a.elements,
    })
    return "saved sketch @me/docs/sketches/" .. slug .. ".sketch.json"
  end,
})

tools.register({
  name = "save_widget", bot = true,
  description = "Creates or updates an interactive sandboxed HTML/CSS/JS widget in @me/docs/widgets/<slug>.html viewable on the canvas with a safe window.teia postMessage bridge.",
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
    local slug = M.slugify(a.slug, "widget")
    M.save_widget(ctx.bot, slug, a.html)
    return "saved widget @me/docs/widgets/" .. slug .. ".html"
  end,
})

tools.register({
  name = "delete_own_file", bot = true,
  description = "Deletes a file of your own directory for good (docs, skills, history). The user approves it.",
  parameters = { path = { type = "string", description = "e.g. @me/history/2026-01.md" } },
  required = { "path" },
  run = function(a, ctx)
    local full, path = M.file(ctx.bot, a.path)
    if not ctx.approve(("Delete %s of %s for good?"):format(path, ctx.bot.name), "delete") then
      error("the user did not authorize it; the file is still there", 0)
    end
    assert(os.remove(full))
    return "deleted"
  end,
})

return M
