-- Conversations of the editor: starts turns, keeps what is in progress and answers for the page.
-- Finished messages always come from the database, so `teia chat -c` and the page see the same ones.
local acp = require("teia.acp")
local agent = require("teia.agent")
local blocks_mod = require("teia.service.blocks")
local block_types = require("teia.service.block_types")
local extensions = require("teia.service.extensions")
local bot_assets = require("teia.service.bot_assets")
local bots = require("teia.bots")
local changes = require("teia.changes")
local config = require("teia.config")
local effort = require("teia.effort")
local events = require("teia.events")
local context = require("teia.context")
local core = require("teia.core")
local delegation = require("teia.delegation")
local future = require("teia.future")
local images = require("teia.images")
local llm = require("teia.llm")
local models_mod = require("teia.models")
local policy = require("teia.policy")
local plugins = require("teia.service.plugins")
local prefs = require("teia.prefs")
local store = require("teia.store")
local tools = require("teia.tools")
local tuning = require("teia.tuning")
local Turn = require("teia.turn")
local prices = require("teia.prices")
local usage_mod = require("teia.usage")
local util = require("teia.util")
local webchat_acp = require("teia.service.webchat_acp")
local webchat_assets = require("teia.service.webchat_assets")
local webchat_cli = require("teia.service.webchat_cli")
local webchat_codex = require("teia.service.webchat_codex")
local webchat_plans = require("teia.service.webchat_plans")
local webchat_sketches = require("teia.service.webchat_sketches")
local webchat_suggest = require("teia.service.webchat_suggest")
local webchat_subagents = require("teia.service.webchat_subagents")
require("teia.service.plugin_tools")
require("teia.service.extension_tools")
require("teia.service.extensions_guide")
require("teia.service.model_filter")
require("teia.service.worker_pick")
require("teia.service.guardrails")
require("teia.service.ui_tools")
local webchat_widgets = require("teia.service.webchat_widgets")
local worker = require("teia.worker")

local MAX_MESSAGES, MAX_CHATS, MAX_LOG, MAX_NAME = 300, 50, 200, 60
local MAX_TEXT, MAX_ARGS, MAX_RESULT = 100000, 4000, 4000
local MAX_HOME_QUESTION = 32000
local MAX_QUEUE = 20
local MAX_HOME_BOT_CACHE = 100

local M = {}
local turns = {} -- chat id -> its current or last turn in this process
local queues = {} -- chat id -> { items = { { id, place, text, ref, opts }, ... }, steer = nil }
local watchers = {}      -- chat id -> unsubscribe of its events listener
local event_timers = {}  -- chat id -> true while a delivery has been scheduled
local starting = {}      -- chat id -> its queued message is about to start a turn
local asking_bot = false -- true while M.ask_bot creates a headless workflow conversation
local EVENT_DELAY_MS = 150
local queue_seq = 0
local approvals, run = 0, nil
local home_cache = {} -- bot id -> { dir, files, docs, seq }
local home_cache_seq = 0

local refuse = util.raise

local function ensure_run()
  run = run or store.begin_run("ui")
  return run
end
M.run_id = ensure_run

-- "env/..." is the one-off provider of TEIA_BASE_URL / MICO_BASE_URL, which has no name to look up.
local function model(ref)
  local base = os.getenv("TEIA_BASE_URL") or os.getenv("MICO_BASE_URL")
  if ref and ref:match("^env/") and base and base ~= "" then ref = nil end
  local ok, p = pcall(config.model, ref)
  if not ok then refuse(400, tostring(p)) end
  return p
end

local function chat(id) return store.chat(id) or refuse(404, "conversation not found") end
local function project(id) return store.project(id) or refuse(404, "project not found") end

local function workspace(id) return store.workspace(id) or refuse(404, "workspace not found") end
local function bot(id) return store.bot(id) or refuse(404, "bot not found") end

local plans = webchat_plans({
  turns = turns,
  bot = bot,
  send = function(...) return M.send(...) end,
})
M.list_plans = plans.list_plans
M.get_plan = plans.get_plan
M.create_plan = plans.create_plan
M.update_plan = plans.update_plan
M.revise_plan = plans.revise_plan
M.execute_plan = plans.execute_plan
M.remove_plan = plans.remove_plan

local sketches = webchat_sketches({
  bot = bot,
  send = function(...) return M.send(...) end,
})
M.list_sketches = sketches.list_sketches
M.get_sketch = sketches.get_sketch
M.create_sketch = sketches.create_sketch
M.update_sketch = sketches.update_sketch
M.ask_sketch = sketches.ask_sketch
M.remove_sketch = sketches.remove_sketch

-- Attach write_home policy gating to the sketch and widget writers (registered in bot_assets.lua).
for _, spec in ipairs({
  { name = "save_sketch", label = "sketch", path = function(slug) return "docs/sketches/" .. slug .. ".sketch.json" end },
  { name = "save_widget", label = "widget", path = function(slug) return "docs/widgets/" .. slug .. ".html" end },
  { name = "edit_widget", label = "widget", path = function(slug) return "docs/widgets/" .. slug .. ".html" end },
}) do
  local t = tools.get(spec.name)
  if t and not t.capability then
    t.capability = "write_home"
    local orig_run = t.run
    t.run = function(a, ctx)
      local decision = policy.decide_for(ctx, "write_home", "allow")
      if decision == "deny" then
        error("policy denies write_home: cannot save " .. spec.label, 0)
      end
      if decision == "ask" then
        local slug = t.preflight and t.preflight(a, ctx)
          or type(a.slug) == "string" and bots.slugify(a.slug, spec.label) or spec.label
        if not ctx.approve(("Save %s of %s?"):format(spec.path(slug), ctx.bot and ctx.bot.name or "bot"), "write") then
          error("the user did not authorize it; nothing was written", 0)
        end
        if ctx.turn and ctx.turn.cancelled then error("cancelled", 0) end
      end
      return orig_run(a, ctx)
    end
  end
end

local widgets = webchat_widgets.new({
  bot = bot,
  send = function(...) return M.send(...) end,
})
M.list_widgets = widgets.list_widgets
M.get_widget = widgets.get_widget
M.create_widget = widgets.create_widget
M.update_widget = widgets.update_widget
M.ask_widget = widgets.ask_widget
M.ask_plugin = widgets.ask_plugin
M.remove_widget = widgets.remove_widget
M.run_widget_cmd = widgets.run_widget_cmd
M.get_widget_run = widgets.get_widget_run
M.cancel_widget_run = widgets.cancel_widget_run
M.widget_fs_tree = widgets.widget_fs_tree
M.widget_fs_read = widgets.widget_fs_read
M.widget_fs_write = widgets.widget_fs_write
M.widget_pdf = widgets.widget_pdf
M.widget_tasks = widgets.widget_tasks
M.widget_blocks = widgets.widget_blocks
M.list_blocks = blocks_mod.list

-- Plugin documents of a bot, created and removed from the page like its sketches and widgets.
function M.create_plugin_doc(bot_id, ptype, b)
  b = type(b) == "table" and b or {}
  webchat_assets.check_strings(b, { "title" })
  local title = (b.title and b.title:match("%S")) and util.oneline(b.title, 120):match("^%s*(.-)%s*$") or nil
  return plugins.create_bot_doc(bot(bot_id), ptype, title)
end

function M.remove_plugin_doc(bot_id, ptype, slug)
  plugins.remove_bot_doc(bot(bot_id), ptype, slug)
  return { ok = true }
end

M.create_block = blocks_mod.create
M.update_block = blocks_mod.update
M.remove_block = blocks_mod.remove
M.clear_blocks = blocks_mod.clear_parent
M.create_extension = extensions.create
M.update_extension = extensions.update
-- A project is only used from a workspace that holds it.
local function placed(workspace_id, project_id)
  workspace(workspace_id)
  for _, p in ipairs(store.placements()) do
    if p.workspace_id == workspace_id and p.project_id == project_id then return project(project_id) end
  end
  refuse(404, "this project is not in the workspace")
end

local function text_of(json)
  local m = json and core.json_decode(json)
  return type(m) == "table" and type(m.content) == "string" and m.content or ""
end

local function short(json) return util.oneline(text_of(json), 80) end
local function title(id) return short(store.first_message(id)) end
local function first_info(first_json)
  local text = text_of(first_json)
  local t = util.oneline(text, 80)
  local line = text:match("^[^\r\n]+") or ""
  local kind, art_title, slug = line:match("^(Widget) `(.-)` %(([%w_-]+)%)")
  if not kind then kind, art_title, slug = line:match("^(Sketch) `(.-)` %(([%w_-]+)%)") end
  local art = kind and { kind = kind:lower(), slug = slug, title = util.utf8(art_title) } or nil
  return t, art
end

-- "waiting" (for an approval), "busy" or nil.
local function activity(t) return t and t.busy and (t.approval and "waiting" or "busy") or nil end

local function project_worktrees(path, refresh)
  local list, loading = changes.worktrees_cached(path, refresh)
  local out = core.json_array()
  for i, wt in ipairs(list) do
    local item = { path = util.utf8(wt.path or ""), main = wt.main == true }
    if wt.head then item.head = wt.head end
    if wt.branch then item.branch = util.utf8(wt.branch) end
    if wt.detached then item.detached = true end
    if wt.bare then item.bare = true end
    if wt.locked then item.locked = true end
    if wt.prunable then item.prunable = true end
    out[i] = item
  end
  return out, loading
end

local function project_cwds(project_path)
  local seen, out = { [project_path] = true }, { project_path }
  for _, wt in ipairs((changes.worktrees_cached(project_path))) do
    if wt.path and wt.path ~= "" and not seen[wt.path] then
      seen[wt.path] = true
      out[#out + 1] = wt.path
    end
  end
  return out
end

local function project_id_for_cwd(cwd, proj_list)
  if not cwd then return nil end
  for _, p in ipairs(proj_list or store.projects()) do
    if p.path == cwd then return p.id end
    for _, wt in ipairs((changes.worktrees_cached(p.path))) do
      if wt.path == cwd then return p.id end
    end
  end
  return nil
end

M.project_for_cwd = project_id_for_cwd

local function chat_project(c)
  return c.project or (not c.bot and project_id_for_cwd(c.cwd)) or nil
end

local function is_project_worktree(proj_path, cwd)
  if cwd == proj_path then return proj_path end
  local real = core.realpath(cwd)
  if real == proj_path then return proj_path end
  for _, wt in ipairs((changes.worktrees_cached(proj_path))) do
    if wt.path == cwd or (real and wt.path == real) then return wt.path end
  end
  return nil
end

local function bot_home_cache(b)
  local dir = bots.dir(b)
  home_cache_seq = home_cache_seq + 1
  local entry = home_cache[b.id]
  if not entry or entry.dir ~= dir then
    entry = { dir = dir, files = {}, docs = {}, seq = home_cache_seq }
    home_cache[b.id] = entry
  else
    entry.seq = home_cache_seq
  end
  return entry
end

local function cached_stat_doc(docs_cache, key, path, read_fn)
  local st = core.stat(path)
  if not st then
    docs_cache[key] = nil
    return read_fn(nil)
  end
  local c = docs_cache[key]
  if c and c.mtime == st.mtime and c.size == st.size then return c.val end
  local val = read_fn(st)
  docs_cache[key] = { mtime = st.mtime, size = st.size, val = val }
  return val
end

local function prune_home_cache(bot_rows)
  local count = 0
  for id in pairs(home_cache) do
    if not bot_rows[id] then home_cache[id] = nil else count = count + 1 end
  end
  while count > MAX_HOME_BOT_CACHE do
    local oldest_id, oldest_seq
    for id, e in pairs(home_cache) do
      if not oldest_seq or e.seq < oldest_seq then oldest_id, oldest_seq = id, e.seq end
    end
    if not oldest_id then break end
    home_cache[oldest_id] = nil
    count = count - 1
  end
end

function M.clear_home_cache()
  home_cache = {}
  home_cache_seq = 0
end

-- The conversations that work or wait for an answer, in every workspace.
function M.active()
  local active = core.json_array()
  for id, t in pairs(turns) do
    local a = activity(t)
    if a then
      local c = chat(id)
      local t_title, t_art = first_info(store.first_message(id))
      local item = { chat = id, workspace = c.workspace, project = chat_project(c), bot = c.bot, cwd = util.utf8(c.cwd), title = t_title, activity = a, artifact = t_art }
      if t.approval then
        local q, cut = util.cut(t.approval.question, MAX_HOME_QUESTION)
        item.approval, item.question, item.options, item.since = t.approval.id, q, t.approval.options, t.approval.at
        item.form = t.approval.form and t.approval.form.view
        item.cut = cut or util.is_capped(q) or nil -- nobody may allow there what is not all there
      end
      active[#active + 1] = item
    end
  end
  return active
end

-- Everything the sidebar shows, whatever the workspace.
function M.home()
  local out, active = core.json_array(), M.active()
  for i, p in ipairs(store.projects()) do
    out[i] = { id = p.id, path = util.utf8(p.path), worktrees = (project_worktrees(p.path)) }
  end
  local spaces, by_id, marks = core.json_array(), {}, store.blocks_marks()
  for i, w in ipairs(store.workspaces()) do
    spaces[i] = { id = w.id, name = w.name, blocks = marks[w.id], projects = core.json_array(), bots = core.json_array() }
    by_id[w.id] = spaces[i]
  end
  for _, p in ipairs(store.placements()) do table.insert(by_id[p.workspace_id].projects, p.project_id) end
  local function has_doc(b, what, entry)
    return cached_stat_doc(entry.docs, what, entry.dir .. "/" .. what .. ".md", function(st)
      if not st then return false end
      local ok, text = pcall(bots.read, b, what)
      return ok and type(text) == "string" and text:match("%S") ~= nil
    end)
  end
  local links, bot_rows = {}, {}
  for _, b in ipairs(store.bots()) do
    -- A bot without a workspace is the editor's assistant: it has no node on any canvas.
    if b.workspace_id ~= nil then
      links[b.id] = core.json_array()
      bot_rows[b.id] = b
      local flist = bots.files(b)
      local entry = bot_home_cache(b)
      local seen_files = {}
      for _, f in ipairs(flist) do seen_files[entry.dir .. "/" .. f.path] = true end
      local avatar_url
      if b.avatar == "image" then
        avatar_url = cached_stat_doc(entry.docs, "avatar", entry.dir .. "/avatar.data", function(st)
          return st and bot_assets.read_avatar(b) or nil
        end)
      else
        entry.docs.avatar = nil
      end
      local bot_plans = core.json_array(bots.plans(b, flist, entry.files))
      local bot_sketches = core.json_array(bot_assets.sketches(b, flist, entry.files))
      local bot_widgets = core.json_array(bot_assets.widgets(b, flist, entry.files))
      local bot_plugin_docs = core.json_array(plugins.bot_docs(b, flist, entry.files))
      for k in pairs(entry.files) do
        if not seen_files[k] then entry.files[k] = nil end
      end
      local ok_bp, bot_policy = pcall(policy.resolve, { bot = b.policy, bot_name = b.name })
      table.insert(by_id[b.workspace_id].bots, {
        id = b.id, name = b.name, label = b.label, model = b.model, color = b.color,
        avatar = b.avatar, style = b.style,
        avatar_url = avatar_url,
        policy = ok_bp and bot_policy or nil,
        policy_error = not ok_bp and tostring(bot_policy) or nil,
        projects = links[b.id],
        plans = bot_plans,
        sketches = bot_sketches,
        widgets = bot_widgets,
        plugin_docs = bot_plugin_docs,
        has_soul = has_doc(b, "soul", entry),
        has_memory = has_doc(b, "memory", entry),
      })
    end
  end
  prune_home_cache(bot_rows)
  for _, l in ipairs(store.bot_links()) do
    if links[l.bot_id] then table.insert(links[l.bot_id], l.project_id) end
  end
  local runs = plans.home_plan_runs(bot_rows)
  local ok, p = pcall(config.model)
  table.sort(active, function(x, y) return x.chat < y.chat end)
  local approval_mode = (prefs.get("permissions").approval_mode) or "ask"
  local types = core.json_array()
  for i, t in ipairs(block_types.list()) do
    types[i] = { id = t.id, title = t.title, modal = t.modal, doc = t.doc, tools = core.json_array(t.tools),
      trust = t.trust, group = t.group, skill = t.skill, icon = t.icon, description = t.description }
  end
  return { workspaces = spaces, projects = out, active = active, plan_runs = runs, model = ok and p.ref or nil, problem = not ok and tostring(p) or nil, approval_mode = approval_mode, efforts = prefs.get("efforts"), block_types = types, plugins = plugins.approved(), assistant = (store.global_bot() or {}).id }
end

local function name_of(name)
  name = type(name) == "string" and util.oneline(util.printable(name), MAX_NAME) or ""
  if not name:match("%S") then refuse(400, "write a name") end
  return util.utf8(name)
end
local function idle(message, matches)
  for id, t in pairs(turns) do
    if t.busy and matches(chat(id)) then refuse(409, message) end
  end
end

function M.create_workspace(name) return { id = store.create_workspace(name_of(name)) } end
function M.rename_workspace(id, name)
  workspace(id)
  store.rename_workspace(id, name_of(name))
  return { ok = true }
end
-- Conversations and files are kept; see store.lua.
function M.remove_workspace(id)
  workspace(id)
  if #store.workspaces() == 1 then refuse(409, "this is the only workspace") end
  for _, b in ipairs(store.bots()) do
    if b.workspace_id == id then refuse(409, "remove the bots of this workspace first") end
  end
  idle("a conversation of this workspace is still working", function(c) return c.workspace == id end)
  store.remove_workspace(id)
  return { ok = true }
end
function M.remove_project(workspace_id, project_id)
  placed(workspace_id, project_id)
  idle("a conversation of this project is still working",
    function(c) return c.workspace == workspace_id and chat_project(c) == project_id end)
  store.unplace_project(project_id, workspace_id)
  return { ok = true }
end

local function parse_bot_policy(raw)
  if raw == nil or raw == core.null or raw == "" then return nil end
  if type(raw) ~= "table" then refuse(400, "policy must be an object") end
  local ok_p, merged = pcall(policy.merge, nil, raw)
  if not ok_p then refuse(400, tostring(merged)) end
  return core.json_encode(merged)
end

function M.create_bot(workspace_id, name, policy_val)
  workspace(workspace_id)
  return { id = bots.create(workspace_id, name_of(name), parse_bot_policy(policy_val)) }
end

function M.bot(id)
  local b, projects = bot(id), core.json_array()
  local tg = tools.parse_groups(b.tool_groups)
  for i, p in ipairs(store.bot_projects(id)) do projects[i] = p.id end
  local ok_p, bot_policy = pcall(policy.resolve, { bot = b.policy, bot_name = b.name })
  local out = {
    id = id, name = b.name, label = b.label, model = b.model, color = b.color,
    avatar = b.avatar, style = b.style,
    avatar_url = b.avatar == "image" and bot_assets.read_avatar(b) or nil,
    policy = ok_p and bot_policy or nil,
    policy_error = not ok_p and tostring(bot_policy) or nil,
    projects = projects, dir = util.utf8(bots.dir(b)),
    tool_groups = tg and core.json_array(tg) or nil,
  }
  for _, what in ipairs({ "soul", "memory" }) do
    local ok, text = pcall(bots.read, b, what)
    if not ok then
      if util.is_status_error(text) then error(text, 0) end
      refuse(409, tostring(text))
    end
    out[what] = text
  end
  local flist, truncated = bots.files(b)
  out.files = core.json_array(flist)
  -- The asset builders share the one list: no second scan of the directory.
  out.plans = core.json_array(bots.plans(b, flist))
  out.sketches = core.json_array(bot_assets.sketches(b, flist))
  out.widgets = core.json_array(bot_assets.widgets(b, flist))
  out.plugin_docs = core.json_array(plugins.bot_docs(b, flist))
  out.truncated = truncated or nil
  out.limits = { text = bots.max_text, long_memory = bots.long_memory }
  for _, f in ipairs(out.files) do f.path = util.utf8(f.path) end
  return out
end

local function bot_file(id, path)
  if type(path) ~= "string" then refuse(400, "path must be text") end
  local ok, full = pcall(bots.file, bot(id), path)
  if not ok then
    if util.is_status_error(full) then error(full, 0) end
    refuse(409, tostring(full))
  end
  return full
end
function M.read_bot_file(id, path)
  local text = util.read_file(bot_file(id, path), 1024 * 1024) or refuse(409, "the file is too large to show")
  return { text = util.utf8(text) }
end
function M.remove_bot_file(id, path)
  assert(os.remove(bot_file(id, path)))
  return { ok = true }
end

-- b.style is kept as it comes: which looks exist is for who shows them (ui_files.lua).
-- b.was holds the texts the page started from: what the bot or an editor wrote meanwhile is not lost.
function M.update_bot(id, b)
  local old, texts = bot(id), {}
  local name = b.name == nil and old.name or name_of(b.name)
  local ref = b.model == nil and old.model or b.model
  if type(ref) ~= "string" and ref ~= nil then refuse(400, "model must be a string") end
  if ref == "" then ref = nil end
  if ref then ref = model(ref).ref end
  local color = b.color == nil and old.color or b.color
  if color ~= nil then
    if type(color) ~= "string" then refuse(400, "color must be a string") end
    if color == "" then
      color = nil
    elseif color:match("^#%x%x%x%x%x%x$") then
      color = color:lower()
    else
      refuse(400, "color must be a #rrggbb hex value")
    end
  end
  local avatar = b.avatar == nil and old.avatar or b.avatar
  local avatar_write, avatar_clear
  if b.avatar_url ~= nil then
    if type(b.avatar_url) ~= "string" then refuse(400, "avatar_url must be a string") end
    if b.avatar_url == "" then
      avatar_clear = true
    else
      if not bot_assets.valid_avatar_url(b.avatar_url) then
        refuse(400, "avatar image must be a PNG, JPEG or WebP data URL up to 128 KB")
      end
      avatar_write = b.avatar_url
      if b.avatar == nil then avatar = "image" end
    end
  end
  local AVATARS = {
    spider = true, letter = true, image = true, bot = true, spark = true,
    terminal = true, code = true, bolt = true, eye = true, shield = true,
    compass = true, book = true, bug = true,
  }
  if avatar ~= nil then
    if type(avatar) ~= "string" then refuse(400, "avatar must be a string") end
    if avatar == "" then
      avatar = nil
    elseif not AVATARS[avatar] then
      refuse(400, "unknown avatar icon")
    end
  end
  if avatar == "image" and not avatar_write and not bot_assets.read_avatar(old) then
    refuse(400, "upload an avatar image first")
  end
  local style = old.style
  if b.style ~= nil then
    if type(b.style) ~= "string" then refuse(400, "style must be a string") end
    style = b.style ~= "" and b.style or nil
  end
  local label = old.label
  if b.label ~= nil then
    if type(b.label) ~= "string" then refuse(400, "label must be a string") end
    local trimmed = b.label:gsub("[%c]+", " "):gsub("^%s+", ""):gsub("%s+$", "")
    if #trimmed > 64 then refuse(400, "label can have up to 64 bytes") end
    label = trimmed ~= "" and trimmed or nil
  end
  for _, what in ipairs({ "soul", "memory" }) do
    local text = b[what]
    if text ~= nil then
      if type(text) ~= "string" then refuse(400, what .. " must be text") end
      if #text > bots.max_text then refuse(400, ("the %s can have up to %d bytes"):format(what, bots.max_text)) end
      if type(b.was) ~= "table" or b.was[what] ~= M.bot(id)[what] then
        refuse(409, ("the %s changed meanwhile; close this panel and open it again"):format(what))
      end
      texts[what] = text
    end
  end
  local bot_policy = old.policy
  if b.policy ~= nil then
    bot_policy = parse_bot_policy(b.policy)
  end
  for what, text in pairs(texts) do bots.write(old, what, text) end
  if avatar_write then bot_assets.write_avatar(old, avatar_write)
  elseif avatar_clear then bot_assets.remove_avatar(old) end
  store.update_bot(id, name, ref, color, avatar, style, bot_policy, label)
  if home_cache[id] then home_cache[id].docs = {} end
  return M.bot(id)
end

-- The files stay in its directory.
function M.remove_bot(id)
  local b = bot(id)
  if not b.workspace then refuse(409, "the editor assistant cannot be removed") end
  idle("this bot is still working", function(c) return c.bot == id end)
  store.remove_bot(id)
  plans.clear_bot_runs(id)
  home_cache[id] = nil
  return { ok = true }
end

function M.link_bot(id, project_id, on)
  if type(on) ~= "boolean" then refuse(400, "connected must be true or false") end
  if type(project_id) ~= "number" then refuse(400, "project must be a number") end
  placed(bot(id).workspace, project_id)
  store.link_bot(id, project_id, on)
  return { ok = true }
end

-- Without a workspace (`teia open`), stays where it is or goes to the first one.
function M.add_project(path, workspace_id)
  if workspace_id ~= nil then workspace(type(workspace_id) == "number" and workspace_id or -1) end
  if type(path) ~= "string" or path:find("%z") then refuse(400, "path must be a string") end
  if path == "~" or path:sub(1, 2) == "~/" then path = (util.home() or "") .. path:sub(2) end
  if path:sub(1, 1) ~= "/" and not path:match("^[A-Za-z]:[/\\]") then refuse(400, "write the full path of a directory") end
  local real, err = core.realpath(path)
  if not real then refuse(400, err) end
  if core.stat(real).type ~= "dir" then refuse(400, real .. " is not a directory") end
  local id = store.add_project(real)
  return { id = id, workspace = store.place_project(id, workspace_id) }
end

-- The canvas of a workspace. Which conversations are open and where everything is, kept for every browser.
local KINDS = { bot = true, project = true, wt = true, chat = true, scripts = true, task = true, plan = true, planrun = true, doc = true, widget = true, sketch = true, block = true }
local FIELDS = { x = "number", y = "number", w = "number", h = "number", at = "number",
  min = "boolean", open = "boolean" }
local MAX_ITEMS, MAX_NUMBER = 1000, 1e14

function M.layout(workspace_id)
  workspace(workspace_id)
  local out, chats, plans, docs = {}, {}, {}, {}
  for _, row in ipairs(store.layout(workspace_id)) do
    local item = core.json_decode(row.json)
    local id = row.key:match("^chat:(%d+)$")
    local p_bot, p_slug = row.key:match("^plan:(%d+)-([%w_-]+)$")
    local d_bot, d_what = row.key:match("^doc:(%d+)-(%a+)$")
    if id then
      local c = store.chat(tonumber(id))
      if c and (c.workspace and c.workspace ~= workspace_id or c.bot and not store.bot(c.bot)) then c = nil end
      if c then
        out[row.key] = item
        if item.open then
          local c_title, c_art = first_info(store.first_message(c.id))
          chats[id] = { project = chat_project(c), bot = c.bot, title = c_title, cwd = c.cwd and util.utf8(c.cwd) or nil, artifact = c_art }
        end
      end
    elseif p_bot and p_slug then
      local b = store.bot(tonumber(p_bot))
      if b and b.workspace == workspace_id then
        out[row.key] = item
        if item.open then
          local ok, p = pcall(bots.read_plan, b, p_slug)
          plans[row.key] = { bot = b.id, slug = p_slug, title = ok and p.title or bots.plan_title("", p_slug) }
        end
      end
    elseif d_bot and (d_what == "soul" or d_what == "memory") then
      local b = store.bot(tonumber(d_bot))
      if b and b.workspace == workspace_id then
        out[row.key] = item
        if item.open then
          docs[row.key] = { bot = b.id, what = d_what }
        end
      end
    else
      out[row.key] = item
    end
  end
  for _, b in ipairs(store.bots()) do
    if b.workspace_id == workspace_id then
      for _, c in ipairs(store.bot_chats(b.id, 30)) do
        local sid = tostring(c.id)
        local key = "chat:" .. sid
        if not chats[sid] and not (out[key] and out[key].open == false) then
          local c_title, art = first_info(c.first)
          if art then
            chats[sid] = { bot = b.id, title = c_title, cwd = c.cwd and util.utf8(c.cwd) or nil, artifact = art }
          end
        end
      end
    end
  end
  return { items = out, chats = chats, plans = plans, docs = docs, blocks = blocks_mod.list(workspace_id).blocks }
end

function M.save_layout(workspace_id, items)
  workspace(workspace_id)
  if type(items) ~= "table" then refuse(400, "items must be an object") end
  local out, n = {}, 0
  for key, item in pairs(items) do
    n = n + 1
    local kind = type(key) == "string" and (
      (#key < 90 and key:match("^(plan):%d+-[%w_-]+$")) or
      (#key < 90 and key:match("^(planrun):%d+-[%w_-]+$")) or
      (#key < 90 and (key:match("^(widget):%d+:[%w_-]+$") or key:match("^(sketch):%d+:[%w_-]+$"))) or
      (#key < 40 and (key:match("^(doc):%d+-soul$") or key:match("^(doc):%d+-memory$"))) or
      (#key < 40 and key:match("^(%l+):%d[%d-]*$"))
    )
    if not kind or not KINDS[kind] or n > MAX_ITEMS then refuse(400, "invalid layout item") end
    if item == core.null then out[key] = false
    else
      if type(item) ~= "table" then refuse(400, "invalid layout item") end
      for k, v in pairs(item) do
        if not FIELDS[k] or type(v) ~= FIELDS[k] or type(v) == "number" and math.abs(v) > MAX_NUMBER then
          refuse(400, "invalid layout field")
        end
      end
      out[key] = core.json_encode(item)
    end
  end
  store.save_layout(workspace_id, out)
  return { ok = true }
end

local function list(rows)
  local out = core.json_array()
  for i, c in ipairs(rows) do
    out[i] = {
      id = c.id, cwd = util.utf8(c.cwd), title = short(c.first),
      model = c.model, engine = c.engine, updated_at = c.updated_at,
      activity = activity(turns[c.id]),
    }
  end
  return { chats = out }
end
function M.list(workspace_id, project_id)
  local p = placed(workspace_id, project_id)
  return list(store.chats_in(project_cwds(p.path), workspace_id, MAX_CHATS))
end
function M.bot_list(id)
  bot(id)
  return list(store.bot_chats(id, MAX_CHATS))
end

-- Messages in API format -> what the page shows. A tool's result joins its call.
local function items(id)
  local out, calls = core.json_array(), {}
  for _, row in ipairs(store.last_messages(id, MAX_MESSAGES)) do
    local m = core.json_decode(row.json)
    if m.teia_compacted_ack or m.mico_compacted_ack then
      -- synthetic ack for provider role alternation; hidden in the UI
    elseif m.role == "tool" then
      local call = calls[m.tool_call_id]
      if call then
        call.result = util.cut(tostring(m.content), MAX_RESULT)
        if type(m.teia_duration_ms) == "number" then call.duration_ms = m.teia_duration_ms end
      end
    else
      if type(m.content) == "string" and m.content ~= "" then
        out[#out + 1] = { role = m.teia_event and "event" or ((m.teia_compacted or m.mico_compacted) and "summary" or m.role),
          text = (util.cut(m.content, MAX_TEXT)), at = row.at, images = m.teia_images }
      end
      for _, c in ipairs(m.tool_calls or {}) do
        local f = c["function"]
        local call = { role = "tool", id = c.id, name = f.name, args = util.cut(f.arguments, MAX_ARGS) }
        calls[c.id] = call
        out[#out + 1] = call
      end
    end
  end
  return out
end

-- The agent preferred for a conversation's workers and its model. Aranha is who answers and what
-- delegate uses by default: choosing it, as older conversations could, is no preference.
local function preferred(agent, model)
  if agent == "aranha" then return nil, nil end
  return agent, model
end

-- rev is what the page already has; the messages are only sent again when they changed.
function M.view(id, rev)
  local c, t = chat(id), turns[id]
  local now = store.chat_rev(id)
  local u = (t and t.session and t.session.usage)
    or (t and t.context and t.context.input and { input = t.context.input, output = t.context.output, cache_hit = t.context.cache_hit })
    or (c.tokens_in and { input = c.tokens_in, output = c.tokens_out, cache_hit = c.tokens_cached })
    or nil
  local q = queues[id]
  local q_out = {}
  if q then
    if q.steer then
      q_out[#q_out + 1] = { id = q.steer.id, text = util.utf8(q.steer.text), images = q.steer.opts.images, steering = true }
    end
    for _, item in ipairs(q.items) do
      q_out[#q_out + 1] = { id = item.id, text = util.utf8(item.text), images = item.opts.images, steering = false }
    end
  end
  local window, compact_at
  if not c.engine then
    local ok, provider = true, t and t.session and t.session.provider
    if not provider then ok, provider = pcall(model, c.model) end
    window = ok and context.cached(provider) or nil
    compact_at = ok and tuning.compact_share(provider) or nil
  else
    window = t and t.context and t.context.size or c.context_size
  end
  local tg = (t and t.session and t.session.tool_groups) or tools.parse_groups(c.tool_groups)
  local active = not tg and not c.engine and agent.active_groups(id) or nil
  local pref_agent, pref_model = preferred(c.delegate_agent, c.delegate_model)
  local policy_active
  if t and t.busy then
    policy_active = t.policy ~= nil
  else
    local b = c.bot and store.bot(c.bot) or nil
    local ok_p, resolved_p = pcall(policy.resolve, {
      chat = c.policy,
      bot = (not c.engine) and b and b.policy or nil,
      bot_name = b and b.name,
    })
    policy_active = not ok_p or resolved_p ~= nil
  end
  local out = { id = id, project = chat_project(c), bot = c.bot, cwd = c.cwd and util.utf8(c.cwd) or nil,
    model = c.model, effort = c.effort, engine = c.engine, ext_session_id = c.ext_session_id,
    delegate_agent = pref_agent, delegate_model = pref_model,
    tool_groups = tg and core.json_array(tg) or nil,
    active_tool_groups = active and core.json_array(active) or nil, usage = u, context = window,
    compact_at = compact_at, rev = now,
    busy = t ~= nil and t.busy,
    queue = core.json_array(q_out),
    approval_mode = (t and t.busy and t.approval_mode) or c.approval_mode or prefs.get("permissions").approval_mode or "ask",
    chat_approval_mode = c.approval_mode,
    chat_worker_level = c.worker_level,
    policy_active = policy_active }
  if rev ~= now then out.items, out.title = items(id), title(id) end
  local subagents = webchat_subagents.collect({
    chat_id = id,
    rev = now,
    engine = c.engine,
    ext_session_id = c.ext_session_id,
    turn = t,
    items = out.items,
    load_items = function() return items(id) end,
  })
  if subagents then out.subagents = subagents end
  if t then
    if t.acp or t.cli then
      out.live = t.busy and util.utf8(table.concat(t.text)) or nil
      out.live_tools = core.json_array(t.live_tools or {})
    else
      out.live = t.busy and t.at == #t.session.messages and util.utf8(table.concat(t.text)) or nil
    end
    -- Only while the turn runs: what the model thought is not kept in the conversation.
    out.live_thought = t.busy and t.thought and #t.thought > 0 and util.utf8(util.cut(table.concat(t.thought), MAX_TEXT)) or nil
    out.log, out.error, out.lost, out.lost_images = core.json_array(t.log), t.error, t.lost, t.lost_images
    if t.approval then out.approval = { id = t.approval.id, question = t.approval.question, options = t.approval.options, form = t.approval.form and t.approval.form.view } end
  end
  return out
end

local function push_log(t, s)
  if #t.log == MAX_LOG then table.remove(t.log, 1) end
  t.log[#t.log + 1] = util.utf8(util.printable(s))
end

local deliver_events

local function schedule_event_turn(id)
  if event_timers[id] then return end
  event_timers[id] = true
  core.timer(EVENT_DELAY_MS, function()
    event_timers[id] = nil
    deliver_events(id)
  end)
end

local function watch(id)
  if asking_bot or watchers[id] then return end
  watchers[id] = events.watch(id, function(ev)
    if ev.kind == "task" then
      local t = turns[id]
      if t then push_log(t, ev.text) end
      schedule_event_turn(id)
    elseif ev.kind == "notice" then
      local t = turns[id]
      if t then push_log(t, ev.text) end
    end
  end)
end

local function unwatch(id)
  local off = watchers[id]
  if off then
    watchers[id] = nil
    off()
  end
  event_timers[id] = nil
  starting[id] = nil
end

local function make_ui(t)
  local ui = {}
  function ui.notify(s)
    push_log(t, s)
  end
  function ui.text(s)
    -- A new message in the history means the text so far is already part of it.
    if t.at ~= #t.session.messages then t.at, t.text = #t.session.messages, {} end
    t.text[#t.text + 1] = util.printable(s)
  end
  function ui.reason(s)
    -- Same as ui.text: a new message in the history means the reasoning so far belongs to the past one.
    if t.at ~= #t.session.messages then t.at, t.text, t.thought = #t.session.messages, {}, {} end
    t.thought = t.thought or {}
    t.thought[#t.thought + 1] = util.printable(s)
  end
  function ui.tool() end -- the page shows calls from the history
  function ui.tool_error(name, msg) ui.notify(("! %s: %s"):format(name, util.oneline(msg, 200))) end
  function ui.retry(err, s)
    -- The attempt is repeated, so what it thought is dropped.
    t.thought = {}
    ui.notify(("! %s; retrying in %.0fs"):format(util.oneline(err, 200), s))
  end

  -- Tools run in parallel; questions are asked one at a time.
  local last = future.new()
  last:resolve(true)
  -- options: { id, label, kind }, answered with an id. Or { form = { view, read } }: the page shows view and
  -- answers with what read(answer) accepts and turns into the result.
  -- ask (optional): whoever asks can take the question back: ask.withdrawn = true, and resolve ask.future if set.
  function ui.approve(question, kind_or_options, ask)
    if not t.policy and policy.auto_approves(t.approval_mode, kind_or_options) then
      if t.turn.cancelled then return false end
      return true
    end
    local mine, before = future.new(), last
    last = mine
    before:wait_done()
    local answer = false
    if not t.turn.cancelled and not (ask and ask.withdrawn) then
      approvals = approvals + 1
      local f = future.new()
      if ask then ask.future = f end
      local opts = type(kind_or_options) == "table" and #kind_or_options > 0 and kind_or_options or nil
      local form = type(kind_or_options) == "table" and kind_or_options.form or nil
      t.approval = { id = approvals, question = util.utf8(util.printable(question)), options = opts, form = form, future = f, at = core.now() }
      local off = t.turn:on_cancel(function() f:resolve(false) end)
      f:wait_done()
      off()
      answer, t.approval = f.value, nil
    end
    mine:resolve(true)
    return answer
  end
  return ui
end

local drain_queue

local function add_lost(t, text, image_ids)
  t.lost = t.lost and (t.lost .. "\n\n" .. text) or text
  for _, image in ipairs(image_ids or {}) do
    t.lost_images = t.lost_images or {}
    t.lost_images[#t.lost_images + 1] = image
  end
end

-- Sends a queued message. The page no longer has its text, so a failure must give it back.
local function send_queued(id, item)
  if not turns[id] then
    starting[id] = nil
    return
  end -- removed or emptied by /clear: what was queued belongs to the old content
  local prev = turns[id]
  local ok, err = pcall(M.send, id, item.place or {}, item.text, item.ref, item.opts, item.at)
  starting[id] = nil
  local t = turns[id]
  if ok then
    -- The new turn must not hide what an earlier queued message lost: the page may not have seen it.
    if prev and prev.queue_failed and t and t ~= prev then
      t.error, t.lost, t.lost_images, t.queue_failed = prev.error, prev.lost, prev.lost_images, true
    end
    return
  end
  if not t then return end -- the conversation was removed
  if util.is_status_error(err) and err.status == 409 and t.busy then
    local q = queues[id]
    if not q then q = { items = {}, steer = nil }; queues[id] = q end
    table.insert(q.items, 1, item) -- the end of that turn drains it
    return
  end
  t.error = util.utf8(util.printable(tostring(err)))
  add_lost(t, util.utf8(item.text), item.opts.images)
  t.queue_failed = true
  drain_queue(id)
end

function drain_queue(id, t)
  local q = queues[id]
  if not q then return end
  if t and t.user_cancelled then
    queues[id] = nil
    return
  end
  local next_item
  if q.steer then
    next_item = q.steer
    q.steer = nil
  elseif #q.items > 0 then
    next_item = table.remove(q.items, 1)
  end
  if not q.steer and #q.items == 0 then
    queues[id] = nil
  end
  if next_item then
    starting[id] = true
    future.go(send_queued, id, next_item)
  end
end

local function finish_turn(id, t, opts)
  if opts.is_cancel then
    t.error = "interrupted"
  elseif opts.err then
    t.error = util.utf8(util.printable(opts.err))
  end
  if opts.lost then add_lost(t, util.utf8(opts.lost), opts.lost_images) end
  t.busy, t.approval = false, nil
  t.session, t.text, t.thought = nil, nil, nil
  t.live_tools, t.live_tools_by_id = nil, nil
  t.live_subagents, t.live_subagents_by_id = nil, nil
  if t.ended then t.ended:resolve(true) end
  drain_queue(id, t)
  -- After an event turn that failed the tasks stay delivered = 0 and must wait for the user's next message,
  -- never retry in a loop; after a successful event turn they were marked delivered so there is nothing left;
  -- when the user has something queued, drain_queue set starting[id] and the queued message carries the report.
  if not opts.is_cancel and not opts.err and not t.event then
    schedule_event_turn(id)
  end
end

local function finish_direct_turn(id, t, f, opts)
  local ok, res, err = f.value[1], f.value[2], f.value[3]
  if not ok then res, err = nil, res end
  local is_cancel = t.turn.cancelled or err == "cancelled" or (type(res) == "table" and res.stop_reason == "cancelled")
  local answer = (type(res) == "table" and res.text) or table.concat(t.text)
  if #answer > MAX_TEXT then answer = util.cut(answer, MAX_TEXT) end
  local live_tools = t.live_tools or {}
  local has_tools = #live_tools > 0
  if has_tools then
    local calls = {}
    local prefix = opts.call_prefix or "tool_"
    for i, tl in ipairs(live_tools) do
      local call_id = tl.id or (prefix .. i)
      calls[i] = {
        id = call_id,
        type = "function",
        ["function"] = {
          name = util.utf8(tl.name or "tool"),
          arguments = tl.args or "{}",
        },
      }
    end
    store.add_message(id, core.json_encode({ role = "assistant", tool_calls = calls }))
    for i, tl in ipairs(live_tools) do
      local result = tl.result
      if result == nil and not err and not is_cancel then result = "" end
      if result ~= nil then
        local dur_ms = (tl.started_at and tl.at and tl.at >= tl.started_at) and math.floor(tl.at - tl.started_at) or nil
        store.add_message(id, core.json_encode({
          role = "tool",
          tool_call_id = calls[i].id,
          content = util.utf8(result),
          teia_duration_ms = dur_ms,
        }))
      end
    end
  end
  local lost
  if is_cancel then
    store.add_message(id, core.json_encode({ role = "assistant", content = util.utf8(answer .. "[interrupted by the user]") }))
  elseif answer ~= "" then
    store.add_message(id, core.json_encode({ role = "assistant", content = util.utf8(answer) }))
  elseif err and not has_tools then
    store.delete_message(opts.user_row)
    lost = opts.text
  end
  -- res.usage is what the whole turn spent, which says nothing about the context. An agent that
  -- finished without telling leaves it unknown.
  local held = t.context or {}
  if held.input or type(res) == "table" and not err and not is_cancel then
    store.set_chat_usage(id, held.input, held.output, held.cache_hit, held.size)
  end
  finish_turn(id, t, { is_cancel = is_cancel, err = err, lost = lost, lost_images = opts.images })
end

local acp_chat = webchat_acp({
  turns = turns,
  make_ui = make_ui,
  ensure_run = ensure_run,
  refuse = refuse,
  finish_direct_turn = finish_direct_turn,
  MAX_ARGS = MAX_ARGS,
  MAX_RESULT = MAX_RESULT,
})

local cli_chat = webchat_cli.new({
  turns = turns,
  make_ui = make_ui,
  ensure_run = ensure_run,
  refuse = refuse,
  finish_direct_turn = finish_direct_turn,
  MAX_ARGS = MAX_ARGS,
  MAX_RESULT = MAX_RESULT,
})

local codex_chat = webchat_codex.new({
  turns = turns,
  make_ui = make_ui,
  ensure_run = ensure_run,
  refuse = refuse,
  finish_direct_turn = finish_direct_turn,
  MAX_ARGS = MAX_ARGS,
  MAX_RESULT = MAX_RESULT,
})

local function parse_send(text, ref, opts)
  opts = opts or {}
  local req_mode = opts.mode ~= core.null and opts.mode or nil
  if req_mode ~= nil then
    if type(req_mode) ~= "string" then refuse(400, "invalid mode") end
    if req_mode == "" then req_mode = nil
    elseif req_mode ~= "queue" and req_mode ~= "steer" then refuse(400, "invalid mode") end
  end
  local pictures = opts.images ~= nil and opts.images ~= core.null and images.load(opts.images) or {}
  local image_ids = pictures[1] and {} or nil
  for i, image in ipairs(pictures) do image_ids[i] = image.id end
  if type(text) ~= "string" or not text:match("%S") then refuse(400, "write a message") end
  if ref ~= nil and type(ref) ~= "string" then refuse(400, "model must be a string") end
  if ref == "" then ref = nil end
  if opts.engine ~= nil and type(opts.engine) ~= "string" then refuse(400, "engine must be a string") end
  local req_engine = webchat_assets.is_external_engine(opts.engine) and opts.engine or nil
  if opts.delegate_agent ~= nil and type(opts.delegate_agent) ~= "string" then refuse(400, "delegate_agent must be a string") end
  if opts.delegate_model ~= nil and type(opts.delegate_model) ~= "string" then refuse(400, "delegate_model must be a string") end
  local tool_groups_set, tool_groups = false, nil
  if opts.tool_groups ~= nil then
    tool_groups_set = true
    if opts.tool_groups == core.null or opts.tool_groups == "" then
      tool_groups = nil
    elseif type(opts.tool_groups) == "table" then
      local ok, res, list = pcall(tools.choose, opts.tool_groups)
      if not ok then refuse(400, tostring(res)) end
      tool_groups = list
    else
      refuse(400, "tool_groups must be a list of tool group names")
    end
  end
  local function level(name)
    local v = opts[name]
    if v == nil or v == core.null or v == "" then return nil end
    if type(v) ~= "string" then refuse(400, name .. " must be a string") end
    if not policy.LEVELS[v] then refuse(400, "invalid " .. name) end
    return v
  end
  local req_approval, worker_level = level("approval_mode"), level("worker_level")
  local chosen_effort = opts.effort ~= core.null and opts.effort or ""
  if opts.effort ~= nil and chosen_effort ~= "" and not effort.valid(chosen_effort) then refuse(400, "invalid effort") end
  local max_steps = opts.max_steps ~= core.null and opts.max_steps or nil
  if max_steps ~= nil and not (type(max_steps) == "number" and max_steps >= 0 and max_steps <= 1000 and max_steps % 1 == 0) then
    refuse(400, "max_steps must be an integer between 0 (no limit) and 1000")
  end
  local policy_set, req_policy = false, nil
  if opts.policy ~= nil then
    policy_set = true
    if opts.policy == core.null or opts.policy == "" then
      req_policy = nil
    elseif type(opts.policy) == "table" then
      local ok_p, merged = pcall(policy.merge, nil, opts.policy)
      if not ok_p then refuse(400, tostring(merged)) end
      req_policy = merged
    else
      refuse(400, "policy must be an object")
    end
  end
  if req_approval and req_policy then
    refuse(400, "cannot set both approval_mode and policy")
  end
  return {
    opts = opts,
    image_ids = image_ids,
    pictures = image_ids and pictures,
    mode = req_mode,
    ref = ref,
    engine = req_engine,
    tool_groups_set = tool_groups_set,
    tool_groups = tool_groups,
    req_approval = req_approval,
    req_worker_level = worker_level,
    approval_mode = req_approval or prefs.get("permissions").approval_mode or "ask",
    worker_level = worker_level or prefs.get("workers").approval_mode,
    max_steps = max_steps,
    effort = opts.effort ~= nil and chosen_effort or nil, -- "" goes back to the default
    policy_set = policy_set,
    policy = req_policy,
  }
end

-- One directory is all an external agent works in: the directory of a bot, with its soul and its skills, is not one.
local function bot_root(b)
  for _, r in ipairs(bots.roots(b)) do
    local st = r.path and core.stat(r.path)
    if st and st.type == "dir" then return r.path end
  end
  refuse(400, "the bot has no connected project for an external agent")
end

local function resolve_send_target(id, place, req)
  local c = id and chat(id)
  local b = place.bot and bot(place.bot)
  if c and c.bot then b = store.bot(c.bot) or refuse(409, "the bot of this conversation was removed") end
  -- A conversation without a message has settled nothing yet: this one may still choose its agent.
  local blank = c ~= nil and not c.ext_session_id and not store.first_message(c.id)
  if c and not blank and req.engine and req.engine ~= c.engine then
    refuse(400, "cannot change the engine of an existing conversation")
  end
  local req_cwd = req.opts.cwd ~= core.null and req.opts.cwd or nil
  if req_cwd ~= nil and type(req_cwd) ~= "string" then refuse(400, "cwd must be a string") end
  if req_cwd ~= nil and ((c and not blank) or b) then refuse(400, "cwd can only be set for a new project conversation") end
  local engine = req.engine or (c and c.engine)
  if (req.effort or "") ~= "" and engine and not effort.known(worker.profile(engine)) then
    refuse(400, "effort cannot be chosen for this agent")
  end
  if engine and req.tool_groups ~= nil then
    refuse(400, "tool_groups is only supported for native chats")
  end
  local workspace_id = place.workspace
  if b then workspace_id = b.workspace end
  local joins = c and not b and not c.workspace and workspace_id ~= nil
  if joins then placed(type(workspace_id) == "number" and workspace_id or -1, chat_project(c)) end
  -- Where it runs is not settled either while there is no message: the same choices as for a new one.
  local cwd, project_cwd = c and c.cwd, nil
  if b and engine and (blank or not cwd) then
    cwd = bot_root(b)
  elseif not b and (blank or not cwd) then
    local proj = placed((c and c.workspace) or workspace_id, place.project or chat_project(c))
    project_cwd = proj.path
    if req_cwd ~= nil then
      cwd = is_project_worktree(proj.path, req_cwd)
      if not cwd then refuse(400, "cwd is not a worktree of this project") end
    else
      cwd = cwd or proj.path
    end
  elseif not cwd then
    cwd = bots.dir(b)
  end
  if not b and not core.stat(cwd) then refuse(400, "the directory is gone: " .. cwd) end
  return {
    chat = c,
    bot = b,
    engine = engine,
    workspace_id = workspace_id,
    joins = joins,
    cwd = cwd,
    project_cwd = project_cwd,
  }
end

-- The conversation of a window the page opens before anything is said: the row is there from the start, so
-- the window has the key it really has, and the first message is written into it.
function M.new_chat(place)
  local b = place.bot and bot(place.bot)
  local workspace_id, project_cwd, cwd = place.workspace, nil, nil
  if b then
    workspace_id, cwd = b.workspace, bots.dir(b)
  else
    local proj = placed(workspace_id, place.project)
    project_cwd, cwd = proj.path, proj.path
    if place.cwd ~= nil and place.cwd ~= core.null then
      if type(place.cwd) ~= "string" then refuse(400, "cwd must be a string") end
      cwd = is_project_worktree(proj.path, place.cwd)
      if not cwd then refuse(400, "cwd is not a worktree of this project") end
    end
  end
  if not core.stat(cwd) then refuse(400, "the directory is gone: " .. cwd) end
  return { id = store.create_chat(cwd, nil, workspace_id, b and b.id or nil, nil, project_cwd) }
end

M.suggest = webchat_suggest(resolve_send_target)

local function enqueue_send(id, place, text, req)
  if not req.mode then refuse(409, "this conversation is still working") end
  local clean_opts = {}
  for k, v in pairs(req.opts) do
    if k ~= "mode" then clean_opts[k] = v end
  end
  local q = queues[id]
  if not q then q = { items = {}, steer = nil }; queues[id] = q end
  if req.mode == "queue" then
    if #q.items >= MAX_QUEUE then refuse(409, "queue is full") end
    queue_seq = queue_seq + 1
    q.items[#q.items + 1] = { id = queue_seq, place = place, text = text, ref = req.ref, opts = clean_opts, at = core.now() }
    return { id = id, queued = true, queue_id = queue_seq }
  end
  -- req.mode == "steer"
  queue_seq = queue_seq + 1
  local item = { id = queue_seq, place = place, text = text, ref = req.ref, opts = clean_opts, at = core.now() }
  if q.steer then table.insert(q.items, 1, q.steer) end
  q.steer = item
  turns[id].steering = true
  turns[id].turn:cancel()
  return { id = id, steered = true, queue_id = queue_seq }
end

local function resolve_delegation(c, opts)
  local da, dm
  if opts.delegate_agent ~= nil then
    da = opts.delegate_agent ~= "" and opts.delegate_agent or nil
    if not da then
      dm = nil
    else
      dm = (opts.delegate_model ~= nil and opts.delegate_model ~= "") and opts.delegate_model
        or (opts.delegate_model == "" and nil or (c and c.delegate_agent == da and c.delegate_model or nil))
    end
  else
    da = c and c.delegate_agent or nil
    if opts.delegate_model ~= nil then
      dm = opts.delegate_model ~= "" and opts.delegate_model or nil
    else
      dm = c and c.delegate_model or nil
    end
  end
  if da and not worker.profile(da) then refuse(400, "unknown agent: " .. da) end
  if dm and not da then refuse(400, "choose an agent before setting a delegation model") end
  return preferred(da, dm)
end

local function create_native_turn(id, session, cwd, pol, approval_mode, prev_log, is_event)
  ensure_run()
  local turn = Turn.new()
  turn.policy = pol
  if is_event then turn.event = true end
  local t = {
    turn = turn,
    session = session,
    cwd = cwd,
    busy = true,
    text = {},
    log = prev_log or {},
    at = -1,
    approval_mode = approval_mode,
    policy = pol,
    event = is_event or nil,
  }
  turns[id] = t
  watch(id)
  local level, unavailable = effort.resolve("aranha", worker.profile("aranha"), session.provider.ref, session.provider.effort)
  if unavailable and session.provider.effort then
    push_log(t, "! " .. effort.unavailable(session.provider.ref, unavailable, level))
  end
  return t
end

local function start_native_turn(id, target, text, req, pol, sent_at)
  local c, b = target.chat, target.bot
  local da, dm = resolve_delegation(c, req.opts)
  local provider = model(req.ref or c and c.model or b and b.model)
  local chat_effort = req.effort or c and c.effort or ""
  provider.effort = chat_effort ~= "" and chat_effort or nil
  ensure_run()
  local session = agent.new({
    provider = provider,
    cwd = target.cwd,
    resume = id,
    workspace = target.workspace_id,
    bot = b,
    delegate_agent = da,
    delegate_model = dm,
    tool_groups = req.tool_groups_set and req.tool_groups or nil,
    project_cwd = target.project_cwd,
    max_steps = req.max_steps,
    approval_mode = req.approval_mode,
    worker_level = req.worker_level,
  })
  if target.joins then store.set_chat_workspace(id, target.workspace_id) end
  if c and c.model ~= provider.ref then session:set_provider(provider) end
  if req.effort then store.set_chat_effort(session.chat_id, provider.effort) end
  if da ~= (c and c.delegate_agent) or dm ~= (c and c.delegate_model) then session:set_delegate(da, dm) end
  if c and req.tool_groups_set then
    local prev = c.tool_groups or ""
    local next_str = req.tool_groups and table.concat(req.tool_groups, ",") or ""
    if next_str ~= prev then session:set_tool_groups(req.tool_groups) end
  end
  id = session.chat_id
  local before = #session.messages
  local t = create_native_turn(id, session, target.cwd, pol, req.approval_mode)
  future.go(session.run, session, text, t.turn, make_ui(t), sent_at, req.image_ids):on_done(function(f)
    local ok, answer, err = f.value[1], f.value[2], f.value[3]
    if not ok then answer, err = nil, answer end
    -- A question that got nowhere left the history; give it back so it can be sent again.
    local lost = #session.messages == before and text or nil
    finish_turn(id, t, { is_cancel = err == "cancelled", err = err, lost = lost, lost_images = req.image_ids })
  end)
  return { id = id }
end

local function start_event_turn(id)
  local c = store.chat(id)
  if not c then return end
  local b = c.bot and store.bot(c.bot) or nil
  if c.bot and not b then return end
  local da, dm = preferred(c.delegate_agent, c.delegate_model)
  local ok_m, provider = pcall(model, c.model or (b and b.model))
  if not ok_m then
    if turns[id] then
      local msg = type(provider) == "table" and (provider.error or provider.message) or tostring(provider)
      push_log(turns[id], "! " .. util.oneline(msg, 200))
    end
    return
  end
  local chat_effort = c.effort or ""
  provider.effort = chat_effort ~= "" and chat_effort or nil
  local approval_mode = c.approval_mode or prefs.get("permissions").approval_mode or "ask"
  local worker_level = c.worker_level or prefs.get("workers").approval_mode
  local ok_pol, pol = pcall(policy.resolve, { chat = c.policy, bot = b and b.policy, bot_name = b and b.name })
  if not ok_pol then
    if turns[id] then
      local msg = type(pol) == "table" and (pol.error or pol.message) or tostring(pol)
      push_log(turns[id], "! " .. util.oneline(msg, 200))
    end
    return
  end
  ensure_run()
  local session = agent.new({
    provider = provider,
    cwd = c.cwd,
    resume = id,
    workspace = c.workspace,
    bot = b,
    delegate_agent = da,
    delegate_model = dm,
    project_cwd = c.project_cwd,
    approval_mode = approval_mode,
    worker_level = worker_level,
  })
  local prev_log = turns[id] and turns[id].log or {}
  local t = create_native_turn(id, session, c.cwd, pol, approval_mode, prev_log, true)
  future.go(session.run, session, "", t.turn, make_ui(t)):on_done(function(f)
    local ok, answer, err = f.value[1], f.value[2], f.value[3]
    if not ok then answer, err = nil, answer end
    finish_turn(id, t, { is_cancel = err == "cancelled", err = err })
  end)
end

deliver_events = function(id)
  if not store.chat(id) then return end
  local t = turns[id]
  if t and (t.busy or t.user_cancelled) then return end
  if starting[id] then return end
  local q = queues[id]
  if q and (q.steer or #q.items > 0) then return end
  if #store.undelivered_tasks(id) == 0 then return end
  start_event_turn(id)
end

-- Without id, starts a new conversation, with a bot or in a project of a workspace. Returns its id right away; the turn goes on.
-- A conversation without a workspace joins the one it is used from.
-- place = { workspace, project } or { bot }. sent_at: when a message from the queue was sent.
function M.send(id, place, text, ref, opts, sent_at)
  if text == "" and opts and type(opts.images) == "table" and opts.images[1] then text = images.ALONE end
  local req = parse_send(text, ref, opts)
  local target = resolve_send_target(id, place, req)
  req.approval_mode = req.req_approval or (target.chat and target.chat.approval_mode) or prefs.get("permissions").approval_mode or "ask"
  req.worker_level = req.req_worker_level or (target.chat and target.chat.worker_level) or prefs.get("workers").approval_mode
  if id and turns[id] and turns[id].busy then
    local queued = enqueue_send(id, place, text, req)
    for _, image in ipairs(req.image_ids or {}) do store.claim_image(image, id) end
    return queued
  end
  local chat_pol = (not req.policy_set) and target.chat and target.chat.policy or nil
  local bot_pol = (not target.engine) and target.bot and target.bot.policy or nil
  local ok_pol, pol = pcall(policy.resolve, {
    request = req.policy,
    chat = chat_pol,
    bot = bot_pol,
    bot_name = target.bot and target.bot.name,
  })
  if not ok_pol then refuse(400, tostring(pol)) end
  local res
  if target.engine then
    if acp.supported(target.engine) then
      res = acp_chat.send(id, target.chat, target.bot, target.engine, target.cwd, target.workspace_id,
        target.joins, text, req.ref, target.project_cwd, req.approval_mode, pol, sent_at, req.effort, req.pictures, req.image_ids)
    elseif webchat_codex.supported(target.engine) then
      res = codex_chat.send(id, target.chat, target.bot, target.engine, target.cwd, target.workspace_id,
        target.joins, text, req.ref, target.project_cwd, req.approval_mode, pol, sent_at, req.effort, req.pictures, req.image_ids)
    elseif webchat_cli.supported(target.engine) then
      res = cli_chat.send(id, target.chat, target.bot, target.engine, target.cwd, target.workspace_id,
        target.joins, text, req.ref, target.project_cwd, req.approval_mode, pol, sent_at, req.effort, req.pictures, req.image_ids)
    else
      refuse(400, "agent " .. target.engine .. " is not available for direct chat")
    end
  else
    res = start_native_turn(id, target, text, req, pol, sent_at)
  end
  for _, image in ipairs(req.image_ids or {}) do store.claim_image(image, res.id) end
  if req.policy_set and res and res.id then
    store.set_chat_policy(res.id, req.policy and core.json_encode(req.policy) or nil)
  end
  return res
end

-- Sends a prompt to a bot in a new conversation, tells its id, and waits for the answer. Returns it, or nil and why.
function M.ask_bot(bot_id, prompt, started)
  asking_bot = true
  local ok, res = pcall(M.send, nil, { bot = bot_id }, prompt)
  asking_bot = false
  if not ok then error(res, 0) end
  local id = res.id
  started(id)
  local t = turns[id]
  if t.busy then
    t.ended = future.new()
    t.ended:wait_done()
  end
  if t.error then return nil, t.error end
  local list = store.messages(id)
  local last = list[#list] and core.json_decode(list[#list].json)
  if not last or last.role ~= "assistant" or type(last.content) ~= "string" then return nil, "the bot gave no answer" end
  return util.utf8(last.content)
end

function M.cancel(id)
  chat(id)
  queues[id] = nil
  local t = turns[id]
  if t and t.busy then
    t.user_cancelled = true
    t.turn:cancel()
  end
  return { ok = true }
end

function M.remove_queued(id, queue_id)
  chat(id)
  if queue_id == core.null then queue_id = nil end
  if queue_id ~= nil and type(queue_id) ~= "number" then refuse(400, "queue_id must be a number") end
  local q = queues[id]
  if not q then return { ok = true } end
  if queue_id == nil then
    queues[id] = nil
    return { ok = true }
  end
  if q.steer and q.steer.id == queue_id then
    q.steer = nil
  else
    for i, item in ipairs(q.items) do
      if item.id == queue_id then
        table.remove(q.items, i)
        break
      end
    end
  end
  if not q.steer and #q.items == 0 then queues[id] = nil end
  return { ok = true }
end

function M.promote_queued(id, queue_id)
  chat(id)
  if type(queue_id) ~= "number" then refuse(400, "queue_id must be a number") end
  local q = queues[id]
  local idx, item
  if q then
    for i, it in ipairs(q.items) do
      if it.id == queue_id then idx, item = i, it; break end
    end
  end
  if not item then refuse(404, "queued message not found") end
  table.remove(q.items, idx)
  if q.steer then table.insert(q.items, 1, q.steer) end
  q.steer = item
  local t = turns[id]
  if t and t.busy then
    t.steering = true
    t.turn:cancel()
  else
    drain_queue(id)
  end
  return { ok = true }
end

function M.compact(id, focus)
  local c = chat(id)
  if c.engine then refuse(400, "compaction is only available for teia conversations") end
  if focus ~= nil and type(focus) ~= "string" then refuse(400, "focus must be a string") end
  if turns[id] and turns[id].busy then refuse(409, "this conversation is still working") end
  local b = c.bot and (store.bot(c.bot) or refuse(409, "the bot of this conversation was removed")) or nil
  if #store.messages(id) < 2 then refuse(400, "nothing to compact yet") end
  local provider = model(c.model or b and b.model)
  provider.effort = c.effort
  local session = agent.new({ provider = provider, cwd = c.cwd, resume = id, workspace = c.workspace, bot = b })
  local ok_pol, pol = pcall(policy.resolve, {
    chat = c.policy,
    bot = b and b.policy or nil,
    bot_name = b and b.name,
  })
  local t = { turn = Turn.new(), session = session, cwd = c.cwd, busy = true,
    policy = ok_pol and pol or nil,
    text = {}, log = { "compacting conversation..." }, at = #session.messages }
  turns[id] = t
  future.go(session.compact, session, t.turn, make_ui(t), focus):on_done(function(f)
    local ok, summary, err, before = f.value[1], f.value[2], f.value[3], f.value[4]
    if not ok then err = summary end
    if not err then t.log[#t.log + 1] = ("compacted %d messages into a summary"):format(before) end
    finish_turn(id, t, { is_cancel = err == "cancelled", err = err })
  end)
  return { id = id }
end

-- Answers a question held in memory: { future, options?, form? }.
function M.resolve_approval(a, allow, option_id, form)
  if option_id == core.null then option_id = nil end
  if option_id ~= nil then
    if type(option_id) ~= "string" then refuse(400, "option must be a string") end
    if allow ~= nil and type(allow) ~= "boolean" then refuse(400, "allow must be true or false") end
    local valid = false
    if type(a.options) == "table" then
      for _, o in ipairs(a.options) do
        if o.id == option_id then valid = true; break end
      end
    end
    if not valid then refuse(400, "invalid approval option") end
    a.future:resolve(option_id)
  else
    if type(allow) ~= "boolean" then refuse(400, "allow must be true or false") end
    a.future:resolve(allow and a.form and a.form.read(form) or allow)
  end
  return { ok = true }
end

function M.approve(id, approval, allow, option_id, form)
  chat(id)
  local a = turns[id] and turns[id].approval
  if not a or a.id ~= approval then refuse(409, "this question is no longer open") end
  return M.resolve_approval(a, allow, option_id, form)
end

function M.set_chat_permissions(id, body)
  local c = chat(id)
  if type(body) ~= "table" then refuse(400, "invalid permissions body") end
  local function parse_level(field, current)
    if body[field] == nil then return current end
    if body[field] == core.null or body[field] == "" then return nil end
    if type(body[field]) ~= "string" or not policy.LEVELS[body[field]] then refuse(400, "invalid " .. field) end
    return body[field]
  end
  local next_approval = parse_level("approval_mode", c.approval_mode)
  local next_worker = parse_level("worker_level", c.worker_level)
  store.set_chat_permissions(id, next_approval, next_worker)
  return { ok = true, approval_mode = next_approval, worker_level = next_worker }
end

-- Tasks, from the page. What the user asks for there needs no other approval, but a bot keeps its reach.
local function task(id)
  local ok, t = pcall(delegation.task, id, {})
  return ok and t or refuse(404, "task not found")
end

function M.cancel_task(id)
  local t, w = task(id), worker.live[id]
  if t.status ~= "queued" and t.status ~= "running" then refuse(409, "this task already ended") end
  if not w then refuse(409, "another teia started this task; stop it there") end
  w:cancel("cancelled by the user; do not start it again unless they ask")
  return { ok = true }
end

-- unlimited: also lifts the step limit that the question is about.
function M.answer_task(id, question, allow, unlimited)
  task(id)
  if type(allow) ~= "boolean" then refuse(400, "allow must be true or false") end
  local w = worker.live[id]
  if not w or not w:answer(question, allow, unlimited == true) then refuse(409, "this question is no longer open") end
  return { ok = true }
end

local function start_task(t, request)
  if t.status == "queued" or t.status == "running" then refuse(409, "this task did not finish yet") end
  if request.continue_task then
    for _, w in pairs(worker.live) do
      if w.opts.session == t.session_id then refuse(409, ("task %d is already continuing this session"):format(w.id)) end
    end
  end
  local b = t.bot_id and (store.bot(t.bot_id) or refuse(409, "the bot of this task was removed"))
  local ctx = { cwd = t.cwd, bot = b, home = b and bots.dir(b), roots = b and function() return bots.roots(b) end,
    chat = t.chat_id, by_user = true, turn = Turn.new(), notify = function() end, approve = function() return true end,
    approval_mode = prefs.get("permissions").approval_mode, worker_level = prefs.get("workers").approval_mode }
  ensure_run()
  local ok, w = pcall(function()
    local o = delegation.plan(request, ctx)
    if not delegation.authorize(o, ctx) then error("the worker was not authorized", 0) end
    o.by_user = true
    return delegation.start(o, ctx)
  end)
  if not ok then
    if util.is_status_error(w) then error(w, 0) end
    refuse(409, tostring(w))
  end
  return { id = w.id }
end

function M.repeat_task(id)
  local t = task(id)
  -- One that continued a session makes no sense without it.
  local continued = t.session_id and store.query("SELECT 1 FROM tasks WHERE session_id = ? AND id < ? LIMIT 1", t.session_id, id)[1]
  return start_task(t, { agent = t.agent, model = t.model, mode = t.mode, cwd = t.cwd, prompt = t.prompt,
    effort = effort.known(worker.profile(t.agent)) and t.effort or nil,
    acp = t.acp == 1 and true or (t.acp == 0 and false or nil),
    continue_task = continued and id or nil })
end

function M.continue_task(id, prompt, mode)
  if type(prompt) ~= "string" or not prompt:match("%S") then refuse(400, "write what to do next") end
  if mode ~= "read" and mode ~= "edit" then refuse(400, "mode must be read or edit") end
  return start_task(task(id), { continue_task = id, prompt = prompt, mode = mode })
end

function M.remove_task(id)
  local t = task(id)
  if t.status == "queued" or t.status == "running" or worker.live[id] then
    refuse(409, "cancel this task before removing it")
  end
  store.delete_task(id)
  worker.forget(id)
  return { ok = true }
end

-- Off the canvas, or back on it to stay until the user closes it.
function M.close_task(id, closed)
  local t = task(id)
  if closed and (t.status == "queued" or t.status == "running") then refuse(409, "this task did not finish yet") end
  store.set_closed(id, closed and 1 or 0)
  return { ok = true }
end

-- workers: "delete" (the default) stops and deletes those of the conversation; "keep" leaves them closed in the project.
function M.remove_chat(id, workers)
  chat(id)
  if workers ~= nil and workers ~= "keep" and workers ~= "delete" then refuse(400, "workers must be keep or delete") end
  if workers == nil then workers = "delete" end
  if turns[id] and turns[id].busy then refuse(409, "this conversation is still working") end
  local tasks = store.query("SELECT id, status FROM tasks WHERE chat_id = ?", id)
  local function active(t) return t.status == "queued" or t.status == "running" end
  if workers == "delete" then
    for _, t in ipairs(tasks) do
      if active(t) and not worker.live[t.id] then refuse(409, "another teia is running a worker of this conversation; stop it there") end
    end
  end
  for _, t in ipairs(tasks) do
    local w = worker.live[t.id]
    if workers ~= "delete" then
      if not active(t) then store.set_closed(t.id, 1) end
    elseif w then -- it still writes its end: deleted after that
      store.set_closed(t.id, 1)
      w.future:on_done(function() store.delete_task(t.id); worker.forget(t.id) end)
      w:cancel("cancelled by the user, who deleted its conversation")
    else
      store.delete_task(t.id)
      worker.forget(t.id)
    end
  end
  unwatch(id)
  turns[id] = nil
  queues[id] = nil
  webchat_subagents.forget(id)
  store.delete_chat(id)
  return { ok = true }
end

-- The conversation the page opened and closed again without writing anything: it leaves nothing behind.
function M.discard_empty(id)
  chat(id)
  if turns[id] and turns[id].busy then refuse(409, "this conversation is still working") end
  if store.first_message(id) or #store.query("SELECT id FROM tasks WHERE chat_id = ?", id) > 0 then
    return { removed = false }
  end
  unwatch(id)
  turns[id], queues[id] = nil, nil
  webchat_subagents.forget(id)
  store.delete_chat(id)
  return { removed = true }
end

-- Empties the conversation in place: the page asked for it with /clear. Messages and images go; an
-- external agent starts a new session on the next message.
function M.clear_chat(id)
  chat(id)
  if turns[id] and turns[id].busy then refuse(409, "this conversation is still working") end
  if queues[id] then refuse(409, "this conversation has queued messages; remove them first") end
  for _, t in ipairs(store.query("SELECT id, status FROM tasks WHERE chat_id = ?", id)) do
    if (t.status == "queued" or t.status == "running") and worker.live[t.id] then
      refuse(409, "this conversation still has workers running")
    end
  end
  unwatch(id)
  local undelivered = store.undelivered_tasks(id)
  if #undelivered > 0 then
    local ids = {}
    for i, t in ipairs(undelivered) do ids[i] = t.id end
    store.mark_tasks_delivered(ids)
  end
  store.clear_chat(id)
  turns[id] = nil
  webchat_subagents.forget(id)
  return { ok = true }
end

-- The prices for the workers whose agent does not tell its cost, asked for when the page needs them.
local pricing
local function refresh_prices()
  if pricing then return end
  pricing = true
  future.go(prices.refresh):on_done(function() pricing = false end)
end

-- Models of every provider that is ready. Fetched in the background and kept for a while; the page asks again.
local MODELS_MS = 600000
local models, pending, fetched, gen = nil, nil, nil, 0
function M.models(refresh)
  refresh_prices()
  if refresh and pending == 0 then models = nil end
  if not models or pending == 0 and core.hrtime() - fetched > MODELS_MS then
    gen = gen + 1
    local mine = gen
    models, pending, fetched = core.json_array(), 0, core.hrtime()
    for _, p in ipairs(config.providers()) do
      if p.ready then
        pending = pending + 1
        future.go(function()
          local provider = config.provider(p.name)
          local ids = llm.models(provider)
          context.refresh(provider) -- also tells the efforts
          return ids
        end):on_done(function(f)
          if mine ~= gen then return end
          pending = pending - 1
          for _, id in ipairs(f.value[1] and f.value[2] or {}) do models[#models + 1] = p.name .. "/" .. id end
          if pending == 0 then table.sort(models) end
        end)
      end
    end
  end
  local ov = models_mod.overview()
  return { models = models, loading = pending > 0, providers = core.json_array(ov.providers), agents = core.json_array(ov.agents),
    default = effort.model_of("aranha"), efforts = effort.known(worker.profile("aranha")) }
end

local agent_pending = {}
-- The providers changed in Settings: drop the cached list and advance the generation so any
-- in-flight fetch from an earlier round is ignored instead of resurrecting stale models.
function M.forget_models()
  gen = gen + 1
  models, fetched, pending = nil, 0, 0
  agent_pending = {}
  models_mod.clear_cache()
end

function M.agent_models(name, refresh)
  local profile = worker.profile(name)
  if not profile then refuse(404, "unknown agent: " .. name) end
  local state = agent_pending[name]
  if not state or (refresh and not state.pending) then
    state = { pending = true }
    agent_pending[name] = state
    future.go(function()
      return models_mod.of_agent(name, { refresh = refresh == true })
    end):on_done(function(f)
      state.pending = false
      if not f.value[1] then
        state.err = f.value[2]
      else
        state.ids, state.meta, state.extra = f.value[2], f.value[3], f.value[4]
      end
    end)
  end
  if state.pending then
    local partial = models_mod.progress_of_agent(name)
    local ids = partial and core.json_array(partial) or core.json_array()
    local subs = partial and core.json_array(models_mod.subproviders(partial)) or core.json_array()
    return { agent = name, models = ids, providers = subs,
      default = profile.defaults and profile.defaults.model, efforts = effort.known(profile),
      listable = true, loading = true }
  end
  agent_pending[name] = nil
  if state.err then refuse(400, tostring(state.err)) end
  if not state.ids then
    if state.extra then
      return { agent = name, models = core.json_array(), providers = core.json_array(),
        default = state.extra.default, listable = false, loading = false }
    end
    refuse(400, tostring(state.meta))
  end
  return { agent = name, models = core.json_array(state.ids), providers = core.json_array(models_mod.subproviders(state.ids)),
    default = state.meta.default, efforts = effort.known(profile), listable = true, loading = false }
end

function M.usage(window, refresh)
  window = window or "24h"
  if not usage_mod.WINDOWS[window] then refuse(400, "invalid usage window") end
  refresh_prices()
  return {
    window = window,
    tracked = usage_mod.local_stats(window),
    quotas = usage_mod.quotas(refresh == true),
  }
end

function M.project_worktrees(project_id, refresh)
  local p = project(project_id)
  local list, loading = project_worktrees(p.path, refresh == true)
  return { id = project_id, worktrees = list, loading = loading }
end

return M
