-- Bots: general-purpose agents with a soul and a memory of their own, connected to some projects.
-- <config>/bots/<dir>/ is the directory of the bot, for the user to read and edit too:
--   soul.md, memory.md   in every request to the model
--   skills/              instructions of its own; only their names and descriptions are in every request
--   docs/                what it writes down; history/ old notes of the memory. Read when needed.
-- The rest is in the store.
local changes = require("teia.changes")
local config = require("teia.config")
local core = require("teia.core")
local policy = require("teia.policy")
local skills_mod = require("teia.skills")
local store = require("teia.store")
local tools = require("teia.tools")
local util = require("teia.util")

local M = {}
M.max_text = 16000 -- both go in every request to the model
local MAX_FILE, MAX_NOTE = 64000, 1000
local MAX_FILES, LONG_MEMORY = 500, 6000
M.max_file = MAX_FILE
M.long_memory = LONG_MEMORY
local prompt_hooks, prompt_hook_order = {}, {}

function M.register_prompt_hook(name, fn)
  assert(type(name) == "string" and name ~= "", "prompt hook needs a name")
  assert(type(fn) == "function", "prompt hook needs a function")
  if not prompt_hooks[name] then prompt_hook_order[#prompt_hook_order + 1] = name end
  prompt_hooks[name] = fn
end

function M.dir(bot) return config.dir() .. "/bots/" .. bot.dir end

-- what: "soul" or "memory"
function M.read(bot, what)
  local path = M.dir(bot) .. "/" .. what .. ".md"
  if not core.stat(path) then return "" end
  return util.utf8(util.read_file(path, MAX_FILE) or util.raise(409, "cannot use " .. path .. " (not a file, or too large)"))
end

function M.write(bot, what, text)
  if #text > M.max_text then util.raise(400, ("the %s can have up to %d bytes"):format(what, M.max_text)) end
  local base = M.dir(bot)
  assert(core.mkdir(base))
  local name = what .. ".md"
  if util.is_link(base, name) then util.raise(403, name .. " is a link") end
  local path = base .. "/" .. name
  local home, real = core.realpath(base), core.realpath(path)
  if real and (not home or not util.same_path(real, home .. "/" .. name)) then util.raise(403, name .. " is a link") end
  util.write_file(path, text)
end

function M.create(workspace, name, policy_json)
  local base = name:lower():gsub("[^a-z0-9]+", "-"):gsub("^%-", ""):sub(1, 40):gsub("%-$", "")
  if base == "" then base = "bot" end
  local dir, n = base, 1
  while store.bot_dir_used(dir) or core.stat(M.dir({ dir = dir })) do
    n = n + 1
    dir = base .. "-" .. n
  end
  assert(core.mkdir(M.dir({ dir = dir })))
  return store.create_bot(workspace, name, dir, policy_json)
end

-- Files of its directory besides soul and memory, as { path, size } with relative paths. Links are not followed.
-- The second value is true when the cap hid a listable file or abandoned a directory that could hold one.
function M.files(bot)
  local out, truncated = {}, false
  local function go(rel, depth)
    local list = core.scandir(M.dir(bot) .. "/" .. rel) or {}
    table.sort(list, function(a, b) return a.name < b.name end)
    for i = 1, #list do
      local e = list[i]
      local path = rel .. e.name
      if #out >= MAX_FILES then
        -- The cap abandons this listing: a listable file left anywhere in it, or a directory whose
        -- subtree goes unvisited, means something was hidden. A dotfile (or too-deep directory) does not.
        for j = i, #list do
          local r = list[j]
          if r.name:sub(1, 1) ~= "." then
            if r.type == "dir" and depth < 5 then
              truncated = true
            elseif r.type == "file"
                and (rel .. r.name) ~= "soul.md" and (rel .. r.name) ~= "memory.md" and (rel .. r.name) ~= "avatar.data" then
              truncated = true
            end
          end
          if truncated then break end
        end
        return
      end
      if e.name:sub(1, 1) == "." then -- not for the bot
      elseif e.type == "dir" and depth < 5 then go(path .. "/", depth + 1)
      elseif e.type == "file" and path ~= "soul.md" and path ~= "memory.md" and path ~= "avatar.data" then
        local st = core.stat(M.dir(bot) .. "/" .. path)
        out[#out + 1] = { path = path, size = st and st.size or 0 }
      end
    end
  end
  go("", 1)
  return out, truncated
end

-- Real path of one of those files.
function M.file(bot, path)
  path = path:gsub("^@me/", "")
  for _, f in ipairs(M.files(bot)) do
    if f.path == path then return M.dir(bot) .. "/" .. path, path end
  end
  util.raise(404, "no such file in the directory of the bot: " .. path)
end

-- path is relative, already checked. Creates the directories.
local function save(bot, path, text)
  local dir_rel, leaf = path:match("^(.*)/([^/]+)$")
  assert(dir_rel and leaf, "invalid bot path")
  local home = assert(core.realpath(M.dir(bot)))
  local dir = M.dir(bot) .. "/" .. dir_rel
  local at = home
  for part in dir_rel:gmatch("[^/]+") do -- a link must not take the write elsewhere
    if util.is_link(at, part) then util.raise(403, dir .. " is a link; the bot does not write through links") end
    at = at .. "/" .. part
    local real = core.realpath(at)
    if real and not util.same_path(real, at) then util.raise(403, dir .. " is a link; the bot does not write through links") end
  end
  assert(core.mkdir(dir))
  local parent = home .. "/" .. dir_rel
  local full = home .. "/" .. path
  if util.is_link(parent, leaf) then
    util.raise(403, path .. " is a link; the bot does not write through links")
  end
  local real_full = core.realpath(full)
  if real_full and not util.same_path(real_full, full) then util.raise(403, path .. " is a link; the bot does not write through links") end
  util.write_file(full, text)
end

function M.save_doc(bot, path, text)
  return save(bot, path, text)
end

function M.check_doc_slug(slug, kind)
  if type(slug) ~= "string" or #slug < 1 or #slug > 60 or not slug:match("^[%w_-]+$") then
    util.raise(400, "invalid " .. kind .. " slug")
  end
end

function M.check_doc_links(bot, subroot, ext, slug)
  local base = M.dir(bot)
  if util.is_link(base, "docs") then util.raise(403, "docs is a link") end
  if util.is_link(base .. "/docs", subroot) then util.raise(403, "docs/" .. subroot .. " is a link") end
  if slug and util.is_link(base .. "/docs/" .. subroot, slug .. ext) then
    util.raise(403, "docs/" .. subroot .. "/" .. slug .. ext .. " is a link")
  end
  local home = core.realpath(base)
  if not home then return end
  local dir_rel = "docs/" .. subroot
  local checks = slug and { "docs", dir_rel, dir_rel .. "/" .. slug .. ext } or { "docs", dir_rel }
  for _, sub in ipairs(checks) do
    local full = base .. "/" .. sub
    if core.stat(full) and not util.same_path(core.realpath(full), home .. "/" .. sub) then
      util.raise(403, sub .. " is a link")
    end
  end
end

function M.slugify(text, fallback)
  local s = tostring(text or ""):lower():gsub("[^a-z0-9]+", "-"):gsub("^%-+", ""):sub(1, 50):gsub("%-+$", "")
  return s ~= "" and s or (fallback or "plan")
end

function M.unique_doc_slug(bot, subroot, ext, fallback, text)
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

local function copy_item(item)
  local out = {}
  for k, v in pairs(item) do out[k] = v end
  return out
end

function M.scan_docs(bot, files_list, pattern, parse_fn, cache)
  local out = {}
  local base = M.dir(bot)
  for _, f in ipairs(files_list or M.files(bot)) do
    local slug = f.path:match(pattern)
    if slug and #slug <= 60 then
      local full = base .. "/" .. f.path
      local st = core.stat(full)
      local c = cache and st and st.type == "file" and cache[full]
      local item
      if c and c.mtime == st.mtime and c.size == st.size then
        item = copy_item(c.item)
      else
        item = parse_fn(full, f, slug, st)
        if cache then
          if st and st.type == "file" and item then
            cache[full] = { mtime = st.mtime, size = st.size, item = copy_item(item) }
          else
            cache[full] = nil
          end
        end
      end
      out[#out + 1] = item
    end
  end
  table.sort(out, function(a, b)
    if a.mtime ~= b.mtime then return a.mtime > b.mtime end
    return a.slug < b.slug
  end)
  return out
end

function M.plans(bot, files_list, cache)
  return M.scan_docs(bot, files_list, "^docs/plans/([%w_-]+)%.md$", function(full, f, slug, st)
    local text = util.utf8(util.read_file(full, MAX_FILE) or "")
    return {
      slug = slug,
      path = f.path,
      title = M.plan_title(text, slug),
      size = (st and st.size) or f.size or 0,
      mtime = (st and st.mtime) or 0,
    }
  end, cache)
end

function M.unique_plan_slug(bot, text)
  return M.unique_doc_slug(bot, "plans", ".md", "plan", text)
end

function M.read_plan(bot, slug)
  M.check_doc_slug(slug, "plan")
  M.check_doc_links(bot, "plans", ".md", slug)
  local rel = "docs/plans/" .. slug .. ".md"
  local full = M.dir(bot) .. "/" .. rel
  if not core.stat(full) then
    return { slug = slug, path = rel, title = M.plan_title("", slug), text = "", exists = false }
  end
  local text = util.utf8(util.read_file(full, MAX_FILE) or util.raise(409, "cannot use " .. rel .. " (not a file, or too large)"))
  return { slug = slug, path = rel, title = M.plan_title(text, slug), text = text, exists = true }
end

function M.save_plan(bot, slug, text)
  M.check_doc_slug(slug, "plan")
  if type(text) ~= "string" then util.raise(400, "plan content must be text") end
  local utf8_text = util.utf8(text)
  if #utf8_text > MAX_FILE then util.raise(400, ("a file can have up to %d bytes"):format(MAX_FILE)) end
  assert(core.mkdir(M.dir(bot)))
  M.check_doc_links(bot, "plans", ".md", slug)
  local rel = "docs/plans/" .. slug .. ".md"
  save(bot, rel, utf8_text)
  return { slug = slug, path = rel, title = M.plan_title(utf8_text, slug) }
end

function M.remove_plan(bot, slug)
  M.check_doc_slug(slug, "plan")
  M.check_doc_links(bot, "plans", ".md", slug)
  local full = M.file(bot, "docs/plans/" .. slug .. ".md")
  assert(os.remove(full))
  return true
end

-- Name and description of each skill: skills/<name>.md or skills/<name>/SKILL.md.
function M.skills(bot)
  local out = {}
  for _, f in ipairs(M.files(bot)) do
    if f.path:match("^skills/[^/]+%.md$") or f.path:match("^skills/[^/]+/SKILL%.md$") then
      local text = util.utf8(util.read_file(M.dir(bot) .. "/" .. f.path, MAX_FILE) or "")
      local about = text:match("\ndescription:%s*([^\n]+)") or text:match("%S[^\n]*") or ""
      out[#out + 1] = { path = f.path, description = util.oneline(about:gsub("^#+%s*", ""), 200) }
      if #out == 50 then break end
    end
  end
  return out
end

local function skills(bot, prefix)
  local out = {}
  for i, s in ipairs(M.skills(bot)) do
    out[i] = ("- %s%s: %s"):format(prefix or "@me/", util.oneline(s.path, 100), s.description)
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
    local base = util.basename(p.path)
    if base == "" then base = "root" end
    local name = unique_root(base, used)
    out[#out + 1] = { name = name, path = p.path }
    seen_paths[util.path_key(core.realpath(p.path) or p.path)] = true
    local ok, wts = pcall(changes.worktrees_for, p.path)
    if ok and type(wts) == "table" then
      for _, wt in ipairs(wts) do
        if type(wt.path) == "string" and wt.path ~= "" then
          local real = util.path_key(core.realpath(wt.path) or wt.path)
          if not seen_paths[real] and core.stat(wt.path) then
            seen_paths[real] = true
            local suffix = wt.branch and wt.branch:gsub("[^%w._-]+", "-") or util.basename(wt.path)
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
function M.prompt(bot, allowed)
  local projects = {}
  for i, r in ipairs(M.roots(bot)) do projects[i] = ("- %s: %s"):format(r.name, r.path) end
  local soul, memory = M.read(bot, "soul"), M.read(bot, "memory")
  local cut
  local long = #memory > LONG_MEMORY
  memory, cut = util.cut(memory, M.max_text)
  local can_read = allowed == nil or allowed.names.read_file
  local can_write_own = allowed == nil or allowed.names.write_own_file
  local can_memory = allowed == nil or allowed.names.update_memory
  local can_plan = allowed == nil or allowed.names.save_plan
  local out = {
    "Your name is " .. bot.name .. ".",
    "",
    "Projects connected to you, the only places you can read or delegate work in:",
    #projects > 0 and table.concat(projects, "\n") or "(none; ask the user to connect one on the canvas)",
    #projects > 1 and "Start relative paths with the project's name. Always give path to the file tools and cwd when you delegate." or "Relative paths start at the project.",
    "",
    "Your soul, written by the user. It says who you are and how you work, and wins over the general advice above on how to work:",
    soul:match("%S") and (util.cut(soul, M.max_text)) or "(empty)",
  }
  if can_read or can_write_own then
    local known = skills(bot)
    out[#out + 1] = ""
    out[#out + 1] = "Your own directory is @me/ in the file tools. Read there when it helps; you do not need to ask:"
    out[#out + 1] = "- @me/docs/: documents you keep (decisions, plans, reports)."
      .. (can_write_own and " Write them with write_own_file when the user asks for one or the work will need it later." or "")
      .. (can_plan and " Use save_plan for structured plans." or "")
    out[#out + 1] = "- @me/history/: old notes moved out of your memory. Search it when the user refers to something you do not remember."
    out[#out + 1] = "- @me/skills/: instructions for kinds of work, approved by the user. Read the one that fits before you start:"
    out[#out + 1] = #known > 0 and table.concat(known, "\n") or "  (no skills yet)"
  end
  if can_memory then
    out[#out + 1] = ""
    out[#out + 1] = "Your memory, kept between conversations. Change it with update_memory, only when the user asks you to remember or forget something."
      .. (long and " It is getting long: suggest to the user moving notes that are no longer current to the history." or "")
    out[#out + 1] = memory:match("%S") and memory .. (cut and "\n[cut: the file is too long]" or "") or "(empty)"
  elseif memory:match("%S") then
    out[#out + 1] = ""
    out[#out + 1] = "Your memory, kept between conversations:"
    out[#out + 1] = memory .. (cut and "\n[cut: the file is too long]" or "")
  end
  for _, name in ipairs(prompt_hook_order) do
    local extra = prompt_hooks[name](bot, allowed)
    if type(extra) == "string" and extra:match("%S") then
      out[#out + 1] = ""
      out[#out + 1] = extra
    end
  end
  return table.concat(out, "\n")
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

-- The first message of a bot to an external agent, which knows nothing of the bot. A command ("/name ...")
-- only works at the start.
function M.first_prompt(bot, text)
  local context = M.acp_context(bot)
  if text:match("^/[%w_:.-]+%f[%s%z]") then return text .. "\n\n---\n\n" .. context end
  return context .. "\n\n---\n\n" .. text
end

tools.register({
  name = "update_memory", access = "write", bot = true, capability = "write_prompt_state",
  description = "Adds a note to your memory, seen in every future conversation, removes one, "
    .. "or moves old ones to @me/history/, kept but no longer always seen. Only when the user asks. The user approves each change.",
  parameters = {
    add = { type = "string", description = "The note, complete enough to make sense later" },
    remove = { type = "string", description = "Part of the text of the one line to remove for good" },
    archive = { type = "array", items = { type = "string" }, description = "For each line to move to the history, part of its text" },
  },
  run = function(a, ctx)
    local decision = policy.decide_for(ctx, "write_prompt_state", "ask")
    if decision == "deny" then
      error("policy denies write_prompt_state: cannot update memory", 0)
    end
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
    if decision == "ask" and not ctx.approve(("Change the memory of %s?%s%s%s"):format(ctx.bot.name,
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
  name = "write_own_file", access = "write", bot = true,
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
    local pol = policy.for_ctx(ctx)
    local cap = kind == "skills" and "write_prompt_state" or "write_home"
    local decision = pol and policy.decide(pol, cap) or nil
    if decision == "deny" then
      error(("policy denies %s: cannot write @me/%s"):format(cap, path), 0)
    end
    local function now()
      local full = M.dir(ctx.bot) .. "/" .. path
      if not core.stat(full) then
        if #M.files(ctx.bot) >= MAX_FILES then error("your directory is full; suggest to the user what to delete", 0) end
        return nil
      end
      if not util.same_path(core.realpath(full), core.realpath(M.dir(ctx.bot)) .. "/" .. path) then error(path .. " is a link", 0) end
      return util.read_file(full, MAX_FILE) or error("cannot use " .. path .. " (not a file, or too large)", 0)
    end
    local old = now()
    local new = a.append and old and old .. (old:sub(-1) == "\n" and "" or "\n") .. text or text
    if #new > MAX_FILE then error(("a file can have up to %d bytes"):format(MAX_FILE), 0) end
    local ask = decision and decision == "ask" or (not decision and (kind == "skills" or old and not a.append))
    if ask then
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
  name = "list_plans", access = "read", bot = true,
  description = "Lists your plans (slug, title, path).",
  parameters = {},
  run = function(_, ctx)
    if not ctx.bot then error("list_plans is only available to bots", 0) end
    local plans = M.plans(ctx.bot)
    if #plans == 0 then return "(no plans yet)" end
    local out = {}
    for i, p in ipairs(plans) do
      out[i] = ("- %s: %s (@me/%s)"):format(p.slug, p.title, p.path)
    end
    return table.concat(out, "\n")
  end,
})

tools.register({
  name = "read_plan", access = "read", bot = true,
  description = "Reads one of your plans.",
  parameters = {
    slug = { type = "string" },
  },
  required = { "slug" },
  run = function(a, ctx)
    if not ctx.bot then error("read_plan is only available to bots", 0) end
    local p = M.read_plan(ctx.bot, a.slug)
    if not p.exists then error("plan not found: " .. a.slug, 0) end
    return p.text
  end,
})

tools.register({
  name = "save_plan", access = "write", bot = true, capability = "write_home",
  description = "REQUIRED to create or update a Markdown plan (@me/docs/plans/<slug>.md), instead of only pasting it in chat.",
  parameters = {
    slug = { type = "string", description = "Short kebab-case name, e.g. \"oauth-login\"" },
    content = { type = "string", description = "The whole Markdown" },
  },
  required = { "slug", "content" },
  run = function(a, ctx)
    local decision = policy.decide_for(ctx, "write_home", "allow")
    if decision == "deny" then
      error("policy denies write_home: cannot save plan", 0)
    end
    if not ctx.bot then error("save_plan is only available to bots", 0) end
    if type(a.slug) ~= "string" or not a.slug:match("[a-zA-Z0-9]") then
      error("invalid plan slug: provide a non-empty kebab-case name", 0)
    end
    local slug = M.slugify(a.slug)
    if slug == "" then error("invalid plan slug", 0) end
    local text = util.utf8(a.content)
    if #text > MAX_FILE then error(("a file can have up to %d bytes"):format(MAX_FILE), 0) end
    if decision == "ask" then
      if not ctx.approve(("Save docs/plans/%s.md of %s?\n%s"):format(slug, ctx.bot.name, text), "write") then
        error("the user did not authorize it; nothing was written", 0)
      end
      if ctx.turn and ctx.turn.cancelled then error("cancelled", 0) end
    end
    M.save_plan(ctx.bot, slug, text)
    return "saved plan @me/docs/plans/" .. slug .. ".md"
  end,
})

tools.register({
  name = "delete_own_file", access = "write", bot = true, capability = "write_home",
  description = "Deletes a file of your own directory for good (docs, skills, history). The user approves it.",
  parameters = { path = { type = "string", description = "e.g. @me/history/2026-01.md" } },
  required = { "path" },
  run = function(a, ctx)
    local full, path = M.file(ctx.bot, a.path)
    local kind = path:match("^(%a+)/")
    local cap = kind == "skills" and "write_prompt_state" or "write_home"
    local decision = policy.decide_for(ctx, cap, "ask")
    if decision == "deny" then
      error(("policy denies %s: cannot delete own file"):format(cap), 0)
    end
    if decision == "ask" and not ctx.approve(("Delete %s of %s for good?"):format(path, ctx.bot.name), "delete") then
      error("the user did not authorize it; the file is still there", 0)
    end
    assert(os.remove(full))
    return "deleted"
  end,
})

return M
