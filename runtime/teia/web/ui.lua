-- `teia ui`: the web page, on the loopback interface. Routes and access checks.
local config = require("teia.config")
local context = require("teia.context")
local effort = require("teia.effort")
local core = require("teia.core")
local files_api = require("teia.web.files_api")
local images_api = require("teia.web.images_api")
local lan = require("teia.web.lan")
local mcp = require("teia.mcp")
local closing = require("teia.web.closing")
local phones = require("teia.web.phones")
local policy = require("teia.policy")
local prefs = require("teia.prefs")
local skills = require("teia.skills")
local store = require("teia.store")
local tools = require("teia.tools")
local tools_user = require("teia.tools_user")
local tuning = require("teia.tuning")
local ui_files = require("teia.web.ui_files")
local util = require("teia.util")
local voice = require("teia.web.voice")
local webchat = require("teia.web.webchat")
local worker = require("teia.worker")

local DEFAULT_PORT = 7878
local MAX_HEAD = 16 * 1024
local CODE_MS, LINK_MS = 60000, 600000 -- a link is pasted by hand
local MAX_TASKS, MAX_EVENTS = 100, 40
local MAX_SUMMARY, MAX_TEXT, MAX_LINE = 300, 20000, 500

local TYPES = { html = "text/html; charset=utf-8", json = "application/json; charset=utf-8", txt = "text/plain; charset=utf-8" }
local REASONS = { [200] = "OK", [400] = "Bad Request", [403] = "Forbidden", [404] = "Not Found",
  [405] = "Method Not Allowed", [409] = "Conflict", [411] = "Length Required", [413] = "Content Too Large",
  [415] = "Unsupported Media Type", [500] = "Internal Server Error" }
local CSP = "default-src 'none'; script-src 'self'; style-src 'self'; img-src 'self' data:; font-src 'self'; connect-src 'self'; "
  .. "manifest-src 'self'; frame-src 'self'; base-uri 'none'; form-action 'none'; frame-ancestors 'none'"
-- A widget is a blob-less document served by us: a blob: iframe inherits the policy above, which
-- refuses the inline script and style every widget is made of. Here it is all it may use.
local FRAME_CSP = "default-src 'none'; script-src 'unsafe-inline'; style-src 'unsafe-inline'; "
  .. "img-src data: blob:; font-src data:; base-uri 'none'; form-action 'none'; frame-ancestors 'self'"
local FRAME_MS, FRAME_MAX = 60000, 160 * 1024

local M = {}

-- kind: a name of TYPES, or a whole Content-Type.
local function response(status, kind, body, csp)
  return table.concat({
    ("HTTP/1.1 %d %s"):format(status, REASONS[status]),
    "Content-Type: " .. (TYPES[kind] or kind),
    "Content-Length: " .. #body,
    "Connection: close",
    "Cache-Control: no-store",
    "X-Content-Type-Options: nosniff",
    "Referrer-Policy: no-referrer",
    "Content-Security-Policy: " .. (csp or CSP),
    "", body,
  }, "\r\n")
end
local function fail(status) return response(status, "txt", REASONS[status] .. "\n") end

local function clean(row)
  for k, v in pairs(row) do
    if type(v) == "string" then row[k] = util.utf8(v) end
  end
  return row
end

local function json(value) return response(200, "json", assert(core.json_encode(value))) end

-- The page composes a widget document; an iframe cannot send the token, so it gets a random name
-- that lives for a minute. It holds no database content and its policy allows nothing but inline.
local frames = {}

local function purge_frames()
  local now = core.hrtime()
  for id, f in pairs(frames) do if now > f.expires then frames[id] = nil end end
end

local function new_frame(html)
  if type(html) ~= "string" or html == "" then util.raise(400, "html must be a string") end
  if #html > FRAME_MAX then util.raise(413, "the widget document is too large to show") end
  purge_frames()
  local id = util.random_hex()
  frames[id] = { html = html, expires = core.hrtime() + FRAME_MS }
  return { url = "/frame/" .. id }
end

local COLUMNS = "id, agent, cwd, model, mode, status, session_id, cost_usd, tokens_in, tokens_out, created_at, started_at, ended_at, chat_id, changes, closed"
local MAX_OPEN, MAX_CLOSED = 50, 200
local run = util.random_hex() -- a page that sees another one was loaded before teia started again

-- which: SQL for the ids of the tasks, about ids. Gives them for the page, with what each one asks.
local function tasks_for_page(which, ids, proj_list)
  -- A task belongs to the project of its conversation, even when it works in a subdirectory or worktree.
  local rows = store.query("SELECT " .. COLUMNS .. [[, substr(prompt, 1, ?) AS prompt, (SELECT p.id FROM projects p
      WHERE p.path = ifnull((SELECT c.cwd FROM chats c WHERE c.id = tasks.chat_id), tasks.cwd)) AS project,
      ifnull((SELECT c.cwd FROM chats c WHERE c.id = tasks.chat_id), tasks.cwd) AS owner_cwd,
      (SELECT c.workspace_id FROM chats c WHERE c.id = tasks.chat_id) AS workspace, (SELECT c.bot_id FROM chats c WHERE c.id = tasks.chat_id) AS bot,
      substr(error, 1, 200) AS error,
      CASE status WHEN 'running' THEN ifnull((SELECT at FROM events WHERE task_id = tasks.id ORDER BY id DESC LIMIT 1), started_at) END AS heard_at
    FROM tasks WHERE id IN (]] .. which .. [[)
    ORDER BY status IN ('queued', 'running') DESC, id DESC LIMIT ?]],
    MAX_SUMMARY, core.json_encode(ids), MAX_TASKS)
  table.sort(rows, function(a, b) return a.id > b.id end) -- the limit never leaves out one that works
  local tasks, now = core.json_array(), core.now()
  for i = #rows, 1, -1 do
    local t, w = clean(rows[i]), worker.live[rows[i].id]
    if not t.project and t.owner_cwd then t.project = webchat.project_for_cwd(t.owner_cwd, proj_list) end
    t.owner_cwd = nil
    local limit = worker.QUIET
    if w then limit = w.opts.quiet end
    if t.heard_at and limit and now - t.heard_at >= limit * 1000 then t.quiet = now - t.heard_at end
    t.heard_at = nil
    local q = w and w.questions[1]
    if q then
      t.quiet = nil
      t.ask = { id = q.id, question = q.text, at = q.at, limit = q.limit, more = #w.questions - 1 }
    end
    tasks[#tasks + 1] = t
  end
  return tasks, now
end

-- What waits for the user, for a page that nobody is looking at. It must not call closing.sweep: that
-- page may have a worker open, and does not say so.
local function inbox()
  store.reap()
  local asking = core.json_array()
  for id, w in pairs(worker.live) do
    if w.questions[1] then asking[#asking + 1] = id end
  end
  local tasks, now = tasks_for_page([[SELECT id FROM tasks WHERE closed IS NULL AND status NOT IN ('queued', 'running', 'succeeded', 'cancelled')
    UNION SELECT value FROM json_each(?)]], asking, store.projects())
  return { now = now, tasks = tasks, active = webchat.active() }
end

-- list: the ids of the tasks that the page has open, separated by commas. It gets those even if closed.
local function state(list)
  store.reap()
  local open, ids = {}, core.json_array()
  for id in (list or ""):gmatch("%d+") do
    id = tonumber(id)
    if #ids < MAX_OPEN and id < 2 ^ 53 and not open[id] then open[id] = true; ids[#ids + 1] = id end
  end
  local closes_at = closing.sweep(open)
  local proj_list = store.projects()
  local tasks, now = tasks_for_page([[SELECT id FROM tasks WHERE closed IS NULL UNION SELECT id FROM tasks WHERE closed = 0
      UNION SELECT value FROM json_each(?)]], ids, proj_list)
  for _, t in ipairs(tasks) do t.closes_at = closes_at(t) end
  local closed = core.json_array()
  for _, c in ipairs(store.closed_counts()) do
    closed[#closed + 1] = clean({ chat_id = c.chat_id, cwd = c.dir, n = c.n,
      project = c.dir and webchat.project_for_cwd(c.dir, proj_list) or nil })
  end
  return json({ now = now, run = run, tasks = tasks, closed = closed })
end

-- Closed tasks of a conversation, or those that no conversation started in a directory.
local function closed_tasks(q)
  local chat = tonumber(q.chat)
  if not chat and not q.cwd then util.raise(400, "chat or cwd is required") end
  local rows = store.query("SELECT " .. COLUMNS .. ", substr(prompt, 1, ?) AS prompt FROM tasks WHERE closed = 1 AND "
    .. (chat and "chat_id = ?" or "chat_id IS NULL AND cwd = ?") .. " ORDER BY id DESC LIMIT ?",
    MAX_SUMMARY, chat or q.cwd, MAX_CLOSED)
  local out = core.json_array()
  for i, t in ipairs(rows) do out[i] = clean(t) end
  return { tasks = out }
end

local function task(id)
  local t = store.query("SELECT " .. COLUMNS .. [[, substr(prompt, 1, ?) AS prompt,
    substr(text, 1, ?) AS text, substr(error, 1, ?) AS error, diff FROM tasks WHERE id = ?]],
    MAX_TEXT, MAX_TEXT, MAX_TEXT, id)[1]
  if not t then return fail(404) end
  local rows = store.query("SELECT stream, substr(line, 1, ?) AS line FROM events WHERE task_id = ? ORDER BY id DESC LIMIT ?",
    MAX_LINE, id, MAX_EVENTS)
  local events = core.json_array()
  for i = #rows, 1, -1 do events[#events + 1] = clean(rows[i]) end
  local act = worker.activity(id)
  if not act and t.agent then
    local ev_rows = store.query("SELECT line FROM events WHERE task_id = ? AND stream = 'stdout' ORDER BY id ASC LIMIT 2000", id)
    if #ev_rows > 0 then
      local lines = {}
      for i = 1, #ev_rows do lines[i] = ev_rows[i].line end
      act = worker.replay_activity(t.agent, lines)
    end
  end
  local activity = core.json_array()
  for _, ev in ipairs(act or {}) do
    activity[#activity + 1] = clean({
      at = ev.at, started_at = ev.started_at, id = ev.id, kind = ev.kind, title = ev.title,
      detail = ev.detail, input = ev.input, output = ev.output, status = ev.status,
    })
  end
  if t.status == "running" then
    local lc, ld = worker.live_diff(id)
    if lc then t.changes = lc end
    if ld then t.diff = ld; t.live_diff = true end
  end
  clean(t).events = events
  t.activity = activity
  return json(t)
end

local function url_decode(s)
  return (s:gsub("+", " "):gsub("%%(%x%x)", function(h) return string.char(tonumber(h, 16)) end))
end

local function parse_query(qs)
  local q = {}
  if not qs or qs == "" then return q end
  for part in qs:gmatch("[^&]+") do
    local k, v = part:match("^([^=]+)=?(.*)$")
    if k then q[url_decode(k)] = url_decode(v) end
  end
  return q
end

local function call_api(fn, ...)
  local ok, res = pcall(fn, ...)
  if ok then return res end
  if util.is_status_error(res) then error(res, 0) end
  local msg = tostring(res)
  local status = (msg:find("no such", 1, true) or msg:find("not found", 1, true)) and 404
    or (msg:find("is a link", 1, true) or msg:find("escape", 1, true)) and 403
    or 400
  util.raise(status, msg)
end

-- What each group costs in a request, for the Tools popover.
local function tool_groups_payload()
  local by_name, order = {}, {}
  for _, spec in ipairs(tools.specs({ bot = true, home = "", roots = function() return {} end })) do
    local name = spec["function"].name
    order[#order + 1] = name
    by_name[name] = { name = name, tokens = math.ceil(#core.json_encode(spec) / 3),
      bot_only = tools.get(name).bot == true }
  end
  local grouped, groups = {}, {}
  for _, g in ipairs(tools.GROUP_ORDER) do
    local list = core.json_array()
    for _, name in ipairs(order) do
      local member = tools.allowed(tools.get(name), tools.resolve_groups({ g }))
      if member then list[#list + 1], grouped[name] = by_name[name], true end
    end
    groups[#groups + 1] = { name = g, tools = list }
  end
  local other = core.json_array()
  for _, name in ipairs(order) do
    if not grouped[name] then other[#other + 1] = by_name[name] end
  end
  return { default = prefs.get("agent").tool_groups or "auto", groups = core.json_array(groups), other = other }
end

local ACCESS_ORDER = { read = 1, write = 2, orchestrate = 3, user = 4 }

-- The context known for the models with settings of their own, whatever limit they have.
local function known_windows(saved)
  local out = {}
  for ref in pairs(saved) do
    local ok, provider = pcall(config.model, ref)
    out[ref] = ok and not ref:match("/%*$") and context.known(provider) or nil
  end
  return out
end

local function settings_payload()
  local vp = prefs.get("voice")
  local pp = prefs.get("permissions")
  local mp = prefs.get("models")
  local ok, m = pcall(config.model)
  local agents = core.json_array()
  for _, name in ipairs(worker.names()) do
    local p = worker.profile(name)
    if p then
      local has_acp = type(p.acp) == "table" and type(p.acp[1]) == "string" and p.acp[1] ~= ""
      agents[#agents + 1] = {
        name = name,
        bin = p.bin,
        installed = (not p.bin) or (util.which(p.bin) ~= nil),
        acp = has_acp,
        direct = has_acp or (type(p.command) == "function" and type(p.on_line) == "function"),
        default_model = (type(p.defaults) == "table" and p.defaults.model) or nil,
        efforts = effort.known(p),
        description = p.description,
      }
    end
  end

  local all_specs = tools.specs({ bot = true, home = "", roots = function() return {} end })
  local native_tools_list, user_tool_names = {}, {}
  for _, spec in ipairs(all_specs) do
    local f = spec["function"]
    local t = tools.get(f.name)
    local is_user = t and t.user == true
    local access = is_user and "user" or (t and t.access or "write")
    local groups = core.json_array()
    for _, g in ipairs(tools.GROUP_ORDER) do
      if g ~= "basic" and tools.allowed(t, tools.resolve_groups({ g })) then groups[#groups + 1] = g end
    end
    if is_user then user_tool_names[#user_tool_names + 1] = f.name end
    native_tools_list[#native_tools_list + 1] = {
      name = f.name,
      description = util.utf8(f.description or ""),
      access = access,
      bot_only = (t and t.bot == true) or false,
      groups = groups,
    }
  end
  table.sort(user_tool_names)
  table.sort(native_tools_list, function(a, b)
    if a.access ~= b.access then
      local ra, rb = ACCESS_ORDER[a.access] or 9, ACCESS_ORDER[b.access] or 9
      if ra ~= rb then return ra < rb end
      return a.access < b.access
    end
    return a.name < b.name
  end)

  local resolved_mcp = mcp.resolve_groups()
  local enabled_mcp = {}
  for _, g in ipairs(resolved_mcp.list) do enabled_mcp[g] = true end
  local mcp_groups, seen_groups = {}, {}
  local function add_mcp_group(g)
    local spec = mcp.GROUPS[g]
    if not spec or seen_groups[g] then return end
    seen_groups[g] = true
    local gtools
    if spec == true then
      gtools = user_tool_names
    else
      gtools = {}
      for _, name in ipairs(spec) do
        local t = tools.get(name)
        if not (t and (t.web == true or t.user == true)) then
          gtools[#gtools + 1] = name
        end
      end
    end
    mcp_groups[#mcp_groups + 1] = {
      name = g,
      enabled = enabled_mcp[g] == true,
      tools = core.json_array(gtools),
    }
  end
  for _, g in ipairs(tools.GROUP_ORDER) do add_mcp_group(g) end
  local extra_groups = {}
  for g in pairs(mcp.GROUPS) do if not seen_groups[g] then extra_groups[#extra_groups + 1] = g end end
  table.sort(extra_groups)
  for _, g in ipairs(extra_groups) do add_mcp_group(g) end

  return {
    voice = {
      prefs = vp,
      status = voice.status(),
      models = core.json_array(voice.list_models(vp.models_dir)),
    },
    permissions = {
      approval_mode = pp.approval_mode or "ask",
      max_steps = pp.max_steps or 40,
    },
    agent = { tool_groups = prefs.get("agent").tool_groups or "auto" },
    workers = closing.settings(),
    efforts = prefs.get("efforts"),
    models = mp,
    model_windows = known_windows(mp),
    default_compact_at = tuning.COMPACT_AT,
    default_model = ok and m.ref or nil,
    providers = core.json_array(config.providers()),
    agents = agents,
    mcp = {
      transport = "stdio",
      command = core.exepath() or "teia",
      default_groups = core.json_array(resolved_mcp.list),
      groups = core.json_array(mcp_groups),
    },
    native_tools = core.json_array(native_tools_list),
  }
end

-- Lua patterns for a path -> function(body, captures...) returning a table. POST may start work.
local GET = {
  { "^/api/home$", function() return webchat.home() end },
  { "^/api/inbox$", function() return inbox() end },
  { "^/api/theme$", function() return ui_files.theme_state(ui_files.active_theme(), false) end },
  { "^/api/theme%?safe=1$", function() return ui_files.theme_state(nil, true) end },
  { "^/api/projects/(%d+)/worktrees$", function(_, id) return webchat.project_worktrees(tonumber(id), false) end },
  { "^/api/projects/(%d+)/worktrees%?(.+)$", function(_, id, qs)
    local refresh = false
    for part in qs:gmatch("[^&]+") do
      local k, v = part:match("^([^=]+)=?(.*)$")
      if k == "refresh" then refresh = (v == "1" or v == "true") end
    end
    return webchat.project_worktrees(tonumber(id), refresh)
  end },
  { "^/api/workspaces/(%d+)/layout$", function(_, w) return webchat.layout(tonumber(w)) end },
  { "^/api/workspaces/(%d+)/blocks$", function(_, w) return webchat.list_blocks(tonumber(w)) end },
  { "^/api/workspaces/(%d+)/projects/(%d+)/chats$", function(_, w, p) return webchat.list(tonumber(w), tonumber(p)) end },
  { "^/api/chats/(%d+)$", function(_, id) return webchat.view(tonumber(id)) end },
  { "^/api/chats/(%d+)%?rev=([%d-]+)$", function(_, id, rev) return webchat.view(tonumber(id), rev) end },
  { "^/api/bots/(%d+)$", function(_, b) return webchat.bot(tonumber(b)) end },
  { "^/api/bots/(%d+)/chats$", function(_, b) return webchat.bot_list(tonumber(b)) end },
  { "^/api/bots/(%d+)/plans$", function(_, b) return webchat.list_plans(tonumber(b)) end },
  { "^/api/bots/(%d+)/plans/([%w_-]+)$", function(_, b, slug) return webchat.get_plan(tonumber(b), slug) end },
  { "^/api/bots/(%d+)/sketches$", function(_, b) return webchat.list_sketches(tonumber(b)) end },
  { "^/api/bots/(%d+)/sketches/([%w_-]+)$", function(_, b, slug) return webchat.get_sketch(tonumber(b), slug) end },
  { "^/api/bots/(%d+)/widgets$", function(_, b) return webchat.list_widgets(tonumber(b)) end },
  { "^/api/bots/(%d+)/widgets/([%w_-]+)$", function(_, b, slug) return webchat.get_widget(tonumber(b), slug) end },
  { "^/api/bots/(%d+)/widgets/([%w_-]+)/tasks$", function(_, id, slug) return webchat.widget_tasks(tonumber(id), slug) end },
  { "^/api/widget%-runs/([%w_-]+)$", function(_, id) return webchat.get_widget_run(id) end },
  { "^/api/models$", function() return webchat.models(false) end },
  { "^/api/models%?refresh=1$", function() return webchat.models(true) end },
  { "^/api/agents/([%w_-]+)/models$", function(_, name) return webchat.agent_models(name, false) end },
  { "^/api/agents/([%w_-]+)/models%?refresh=1$", function(_, name) return webchat.agent_models(name, true) end },
  { "^/api/usage$", function() return webchat.usage("24h", false) end },
  { "^/api/usage%?(.+)$", function(_, qs)
    local window, refresh = "24h", false
    for part in qs:gmatch("[^&]+") do
      local k, v = part:match("^([^=]+)=?(.*)$")
      if k == "window" then window = v
      elseif k == "refresh" then refresh = (v == "1" or v == "true")
      end
    end
    return webchat.usage(window, refresh)
  end },
  { "^/api/fs/tree$", function() return files_api.tree() end },
  { "^/api/fs/tree%?(.*)$", function(_, qs)
    local q = parse_query(qs)
    return files_api.tree(q.scope, q.id, q.cwd, q.path)
  end },
  { "^/api/fs/read$", function() return files_api.read() end },
  { "^/api/fs/read%?(.*)$", function(_, qs)
    local q = parse_query(qs)
    return files_api.read(q.scope, q.id, q.cwd, q.path)
  end },
  { "^/api/policy/presets$", function() return { capabilities = policy.capability_list(), presets = policy.presets() } end },
  { "^/api/images/(%x+)$", function(_, id) return images_api.read(id) end },
  { "^/api/skills$", function() return { skills = core.json_array(skills.list()) } end },
  { "^/api/skills/read$", function() return call_api(skills.read_info, nil) end },
  { "^/api/skills/read%?(.*)$", function(_, qs)
    local q = parse_query(qs)
    return call_api(skills.read_info, q.path)
  end },
  { "^/api/tools$", function() return { tools = core.json_array(tools_user.list_ui()) } end },
  { "^/api/tools/read$", function() return call_api(tools_user.read_source, nil) end },
  { "^/api/tools/read%?(.*)$", function(_, qs)
    local q = parse_query(qs)
    return call_api(tools_user.read_source, q.name)
  end },
  { "^/api/closed%-tasks%?(.*)$", function(_, qs) return closed_tasks(parse_query(qs)) end },
  { "^/api/phones$", phones.list },
  { "^/api/settings$", settings_payload },
  { "^/api/tool%-groups$", tool_groups_payload },
  { "^/api/voice/status$", function() return voice.status() end },
  { "^/api/voice/jobs/([%w_-]+)$", function(_, id) return voice.job(id) end },
}
local new_code -- set by M.start

-- What an installed app keeps to get the token when its icon opens it. Unlike the token, it can be taken back.
local function app_key()
  local key = store.setting("app_key")
  if not key or key == "" then
    key = util.random_hex()
    store.set_setting("app_key", key)
  end
  return { key = key }
end

local POST = {
  { "^/api/codes$", function(b) return { code = new_code(b.link and LINK_MS or CODE_MS) } end },
  { "^/api/app%-key$", app_key },
  { "^/api/app%-key/remove$", function() store.set_setting("app_key", ""); return {} end },
  { "^/api/phones/invite$", function(b) return phones.invite(b.way) end },
  { "^/api/phones/lan$", function(b) lan.turn(b.on); return phones.list() end },
  { "^/api/phones/lan/code$", function() return phones.lan_code() end },
  { "^/api/phones/code$", function(b) return phones.new_code(b.host, b.login) end },
  { "^/api/phones/(%d+)/remove$", function(_, id) return phones.remove(tonumber(id)) end },
  { "^/api/widget%-frames$", function(b) return new_frame(b.html) end },
  { "^/api/projects$", function(b) return webchat.add_project(b.path, b.workspace) end },
  { "^/api/workspaces$", function(b) return webchat.create_workspace(b.name) end },
  { "^/api/workspaces/(%d+)$", function(b, w) return webchat.rename_workspace(tonumber(w), b.name) end },
  { "^/api/workspaces/(%d+)/remove$", function(_, w) return webchat.remove_workspace(tonumber(w)) end },
  { "^/api/workspaces/(%d+)/layout$", function(b, w) return webchat.save_layout(tonumber(w), b.items) end },
  { "^/api/workspaces/(%d+)/blocks$", function(b, w) return webchat.create_block(tonumber(w), b) end },
  { "^/api/workspaces/(%d+)/blocks/clear$", function(b, w) return webchat.clear_blocks(tonumber(w), b.parent_key) end },
  { "^/api/blocks/(%d+)$", function(b, id) return webchat.update_block(tonumber(id), b) end },
  { "^/api/blocks/(%d+)/remove$", function(_, id) return webchat.remove_block(tonumber(id)) end },
  { "^/api/workspaces/(%d+)/projects/(%d+)/remove$", function(_, w, p) return webchat.remove_project(tonumber(w), tonumber(p)) end },
  { "^/api/workspaces/(%d+)/projects/(%d+)/chats$",
    function(b, w, p) return webchat.send(nil, { workspace = tonumber(w), project = tonumber(p) }, b.text, b.model, b) end },
  { "^/api/chats/(%d+)$", function(b, id) return webchat.send(tonumber(id), { workspace = b.workspace }, b.text, b.model, b) end },
  { "^/api/workspaces/(%d+)/projects/(%d+)/chats/suggest$",
    function(b, w, p) return webchat.suggest(nil, { workspace = tonumber(w), project = tonumber(p) }, b) end },
  { "^/api/bots/(%d+)/chats/suggest$", function(b, id) return webchat.suggest(nil, { bot = tonumber(id) }, b) end },
  { "^/api/chats/(%d+)/suggest$", function(b, id) return webchat.suggest(tonumber(id), {}, b) end },
  { "^/api/workspaces/(%d+)/bots$", function(b, w) return webchat.create_bot(tonumber(w), b.name, b.policy) end },
  { "^/api/bots/(%d+)$", function(b, id) return webchat.update_bot(tonumber(id), b) end },
  { "^/api/bots/(%d+)/files$", function(b, id) return webchat.read_bot_file(tonumber(id), b.path) end },
  { "^/api/bots/(%d+)/files/remove$", function(b, id) return webchat.remove_bot_file(tonumber(id), b.path) end },
  { "^/api/bots/(%d+)/remove$", function(_, id) return webchat.remove_bot(tonumber(id)) end },
  { "^/api/bots/(%d+)/projects$", function(b, id) return webchat.link_bot(tonumber(id), b.project, b.connected) end },
  { "^/api/bots/(%d+)/chats$", function(b, id) return webchat.send(nil, { bot = tonumber(id) }, b.text, b.model, b) end },
  { "^/api/bots/(%d+)/plans$", function(b, id) return webchat.create_plan(tonumber(id), b) end },
  { "^/api/bots/(%d+)/plans/([%w_-]+)$", function(b, id, slug) return webchat.update_plan(tonumber(id), slug, b.text) end },
  { "^/api/bots/(%d+)/plans/([%w_-]+)/revise$", function(b, id, slug) return webchat.revise_plan(tonumber(id), slug, b) end },
  { "^/api/bots/(%d+)/plans/([%w_-]+)/execute$", function(b, id, slug) return webchat.execute_plan(tonumber(id), slug, b) end },
  { "^/api/bots/(%d+)/plans/([%w_-]+)/remove$", function(_, id, slug) return webchat.remove_plan(tonumber(id), slug) end },
  { "^/api/bots/(%d+)/sketches$", function(b, id) return webchat.create_sketch(tonumber(id), b) end },
  { "^/api/bots/(%d+)/sketches/([%w_-]+)$", function(b, id, slug) return webchat.update_sketch(tonumber(id), slug, b) end },
  { "^/api/bots/(%d+)/sketches/([%w_-]+)/ask$", function(b, id, slug) return webchat.ask_sketch(tonumber(id), slug, b) end },
  { "^/api/bots/(%d+)/sketches/([%w_-]+)/remove$", function(_, id, slug) return webchat.remove_sketch(tonumber(id), slug) end },
  { "^/api/bots/(%d+)/widgets$", function(b, id) return webchat.create_widget(tonumber(id), b) end },
  { "^/api/bots/(%d+)/widgets/([%w_-]+)$", function(b, id, slug) return webchat.update_widget(tonumber(id), slug, b.html) end },
  { "^/api/bots/(%d+)/widgets/([%w_-]+)/ask$", function(b, id, slug) return webchat.ask_widget(tonumber(id), slug, b) end },
  { "^/api/bots/(%d+)/widgets/([%w_-]+)/run$", function(b, id, slug) return webchat.run_widget_cmd(tonumber(id), slug, b) end },
  { "^/api/bots/(%d+)/widgets/([%w_-]+)/fs/tree$", function(b, id, slug) return webchat.widget_fs_tree(tonumber(id), slug, b) end },
  { "^/api/bots/(%d+)/widgets/([%w_-]+)/fs/read$", function(b, id, slug) return webchat.widget_fs_read(tonumber(id), slug, b) end },
  { "^/api/bots/(%d+)/widgets/([%w_-]+)/fs/write$", function(b, id, slug) return webchat.widget_fs_write(tonumber(id), slug, b) end },
  { "^/api/bots/(%d+)/widgets/([%w_-]+)/blocks$", function(b, id, slug) return webchat.widget_blocks(tonumber(id), slug, b) end },
  { "^/api/bots/(%d+)/widgets/([%w_-]+)/remove$", function(_, id, slug) return webchat.remove_widget(tonumber(id), slug) end },
  { "^/api/widget%-runs/([%w_-]+)/cancel$", function(_, id) return webchat.cancel_widget_run(id) end },
  { "^/api/tasks/(%d+)/cancel$", function(_, id) return webchat.cancel_task(tonumber(id)) end },
  { "^/api/tasks/(%d+)/answer$", function(b, id) return webchat.answer_task(tonumber(id), b.question, b.allow, b.unlimited) end },
  { "^/api/tasks/(%d+)/repeat$", function(_, id) return webchat.repeat_task(tonumber(id)) end },
  { "^/api/tasks/(%d+)/continue$", function(b, id) return webchat.continue_task(tonumber(id), b.prompt, b.mode) end },
  { "^/api/tasks/(%d+)/remove$", function(_, id) return webchat.remove_task(tonumber(id)) end },
  { "^/api/tasks/(%d+)/close$", function(_, id) return webchat.close_task(tonumber(id), true) end },
  { "^/api/tasks/(%d+)/reopen$", function(_, id) return webchat.close_task(tonumber(id), false) end },
  { "^/api/chats/(%d+)/cancel$", function(_, id) return webchat.cancel(tonumber(id)) end },
  { "^/api/chats/(%d+)/queue/remove$", function(b, c) return webchat.remove_queued(tonumber(c), b.queue_id) end },
  { "^/api/chats/(%d+)/queue/steer$", function(b, c) return webchat.promote_queued(tonumber(c), b.queue_id) end },
  { "^/api/chats/(%d+)/compact$", function(b, id) return webchat.compact(tonumber(id), b.focus) end },
  { "^/api/chats/(%d+)/approve$", function(b, id) return webchat.approve(tonumber(id), b.approval, b.allow, b.option) end },
  { "^/api/chats/(%d+)/remove$", function(b, id) return webchat.remove_chat(tonumber(id), b.workers) end },
  { "^/api/fs/write$", function(b)
    return files_api.write(b.scope, b.id, b.cwd ~= core.null and b.cwd or nil, b.path, b.text)
  end },
  { "^/api/images$", function() return images_api.start() end },
  { "^/api/images/(%x+)$", function(b, id) return images_api.add(id, b.data, b.last) end },
  { "^/api/skills/save$", function(b) return call_api(skills.save, b.path, b.text) end },
  { "^/api/skills/remove$", function(b) return call_api(skills.remove, b.path) end },
  { "^/api/tools/remove$", function(b) return call_api(tools_user.remove, b.name) end },
  { "^/api/settings$", function(b)
    local patch = {}
    if b.voice ~= nil then
      if type(b.voice) ~= "table" then util.raise(400, "voice settings must be an object") end
      patch.voice = b.voice
    end
    if b.permissions ~= nil then
      if type(b.permissions) ~= "table" then util.raise(400, "permissions settings must be an object") end
      patch.permissions = b.permissions
    end
    if b.agent ~= nil then
      if type(b.agent) ~= "table" then util.raise(400, "agent settings must be an object") end
      patch.agent = b.agent
    end
    if b.workers ~= nil then
      if type(b.workers) ~= "table" then util.raise(400, "workers settings must be an object") end
      patch.workers = b.workers
    end
    if b.efforts ~= nil then
      if type(b.efforts) ~= "table" then util.raise(400, "efforts must be an object") end
      patch.efforts = b.efforts
    end
    if b.models ~= nil then
      if type(b.models) ~= "table" then util.raise(400, "models must be an object") end
      patch.models = b.models
    end
    if b.appearance ~= nil then
      if type(b.appearance) ~= "table" then util.raise(400, "appearance settings must be an object") end
      local theme = b.appearance.theme
      if type(theme) == "string" and theme ~= "" and not ui_files.has_theme(theme) then util.raise(400, "no such theme") end
      patch.appearance = b.appearance
    end
    if next(patch) == nil then util.raise(400, "voice, permissions, agent, workers, efforts, models or appearance settings must be provided") end
    call_api(prefs.save, patch)
    if patch.voice then voice.sync() end
    return settings_payload()
  end },
  { "^/api/voice/start$", function(b) return voice.start(b) end },
  { "^/api/voice/chunk$", function(b) return voice.chunk(b.id, b.data) end },
  { "^/api/voice/finish$", function(b) return voice.finish(b.id) end },
}

local function route(routes, path, body)
  for _, r in ipairs(routes) do
    local found = { path:match(r[1]) }
    if found[1] then
      local ok, res = pcall(r[2], body, unpack(found))
      if ok then return json(res) end
      if not util.is_status_error(res) then error(res, 0) end -- a bug, not a refusal
      return response(res.status, "json", core.json_encode({ error = util.utf8(res.message) }))
    end
  end
  return fail(404)
end

-- request is what arrived so far; nil asks for more. lan_host: its address, when it came by the local network.
local function handle(request, hosts, token, codes, lan_host)
  local head, start = request:sub(1, MAX_HEAD):match("^(.-\r\n)\r\n()")
  if not head then return #request >= MAX_HEAD and fail(400) or nil end
  local method, path = head:match("^(%u+) (/[^ \r\n]*) HTTP/1%.[01]\r\n")
  if not method then return fail(400) end
  local headers = {}
  for name, value in head:gmatch("\n([^:\r\n]+):[ \t]*([^\r\n]-)[ \t]*\r") do
    name = name:lower()
    if headers[name] then return fail(400) end
    headers[name] = value
  end
  -- Refusing before the body arrives closes the socket with unread bytes: Windows resets it and the answer is lost.
  if method == "POST" then
    local size = (headers["content-length"] or ""):match("^%d+$")
    if size and start - 1 + tonumber(size) < core.max_request and #request - start + 1 < tonumber(size) then return nil end
  end
  -- A foreign name resolving to 127.0.0.1 (DNS rebinding) or a foreign page is refused.
  -- One that came through a proxy is only welcome at the address of Tailscale, never as a local one.
  local remote
  if lan_host then
    if headers.host ~= lan_host then return fail(403) end
    remote = "lan"
  elseif not hosts[headers.host or ""] then
    if not phones.allows(headers) then return fail(403) end
    remote = "tailscale"
  elseif (headers["x-forwarded-for"] or headers["x-forwarded-host"]) then
    return fail(403)
  end
  if headers.origin and headers.origin ~= (remote and "https://" or "http://") .. headers.host then return fail(403) end
  if method ~= "GET" and method ~= "POST" then return fail(405) end

  if path:sub(1, 5) ~= "/api/" and path:sub(1, 7) ~= "/frame/" then
    local safe = path:sub(1, 6) == "/safe/" -- the page as teia ships it
    local file = path:sub(safe and 7 or 2)
    -- A service worker outlives the page and also sees /safe/, so only the one teia ships can be one.
    local is_worker = file == "sw.js"
    if headers["service-worker"] and not is_worker then return fail(403) end
    local body, kind
    if lan_host and file == "teia.crt" then
      return method == "GET" and response(200, "application/x-x509-ca-cert", lan.authority()) or fail(405)
    end
    if file:match("^theme%.css%??%d*$") then -- the number keeps a changed theme out of the cache of the page
      body, kind = ui_files.theme_css(not safe and ui_files.active_theme() or nil, safe), ui_files.TYPES.css
    else
      body, kind = ui_files.read(file == "" and "index.html" or file, safe or is_worker)
    end
    if not body then return fail(404) end
    return method == "POST" and fail(405) or response(200, kind, body)
  end
  local frame = method == "GET" and path:match("^/frame/(%x%x%x%x%x%x%x%x%x%x%x%x%x%x%x%x%x%x%x%x%x%x%x%x%x%x%x%x%x%x%x%x)$")
  if frame then
    purge_frames()
    local f = frames[frame]
    if not f then return fail(404) end
    return response(200, "html", f.html, FRAME_CSP)
  end
  if path:sub(1, 5) ~= "/api/" then return fail(404) end
  -- The files above are public; everything else needs the token, or a code or key to get it.
  if remote then
    if method == "POST" and path == "/api/token" then
      local key = phones.pair(remote, headers["x-teia-phone-code"], headers["x-teia-phone-name"])
      return key and json({ token = key }) or fail(403)
    end
    if not phones.known(remote, headers["x-teia-token"]) then return fail(403) end
    -- A phone does not give access to others, here or there: what it has ends when it is removed.
    if path:match("^/api/phones") or path:match("^/api/codes") or path:match("^/api/app%-key") then
      return response(403, "json", core.json_encode({ error = "only on the computer" }))
    end
  elseif method == "POST" and path == "/api/token" then
    local code, key = headers["x-teia-code"], headers["x-teia-app-key"]
    if code then
      local expires = codes[code]
      codes[code] = nil
      if expires and core.hrtime() <= expires then return json({ token = token }) end
    elseif key and key ~= "" and key == store.setting("app_key") then
      return json({ token = token })
    end
    return fail(403)
  elseif headers["x-teia-token"] ~= token then
    return fail(403)
  end
  if method == "POST" then
    if headers["content-type"] ~= "application/json" then return fail(415) end
    local size = (headers["content-length"] or ""):match("^%d+$")
    if not size or headers["transfer-encoding"] then return fail(411) end
    if start - 1 + tonumber(size) >= core.max_request then return fail(413) end
    if #request - start + 1 < tonumber(size) then return nil end
    local body = core.json_decode(request:sub(start, start + tonumber(size) - 1))
    if type(body) ~= "table" then return fail(400) end
    return route(POST, path, body)
  end
  if path == "/api/state" then return state() end
  local open = path:match("^/api/state%?open=([%d,]*)$")
  if open then return state(open) end
  local id = path:match("^/api/tasks/(%d+)$")
  if id then return task(tonumber(id)) end
  return route(GET, path)
end

-- lasting: the daemon, whose token survives restarts and which `teia open` finds.
function M.start(arg, lasting)
  local port = arg == nil and DEFAULT_PORT or tonumber(arg)
  if not port or port < 0 or port > 65535 or port % 1 ~= 0 then error("invalid port: " .. tostring(arg), 0) end
  ui_files.check()
  worker.interactive = true -- the page shows what they ask
  store.reap() -- fail now, not on the first request, if the database cannot be opened
  local saved = lasting and core.json_decode(store.setting("daemon") or "")
  local token, hosts, codes = type(saved) == "table" and saved.token or util.random_hex(), {}, {}
  function new_code(ms)
    for c, expires in pairs(codes) do if core.hrtime() > expires then codes[c] = nil end end
    local c = util.random_hex()
    codes[c] = core.hrtime() + ms
    return c
  end
  local function answer(request, lan_host)
    local ok, res = pcall(handle, request, hosts, token, codes, lan_host)
    if ok then return res end
    io.stderr:write("teia: ui: ", util.printable(res), "\n")
    return fail(500)
  end
  local bound, err = core.serve(port, function(request) return answer(request) end)
  if not bound then
    error(("cannot listen on port %d: %s (is the daemon running? use `teia open`; or try another port)"):format(port, err), 0)
  end
  voice.sync()
  phones.port = bound
  lan.start(bound % 65535 + 1, answer)
  hosts["127.0.0.1:" .. bound], hosts["localhost:" .. bound] = true, true
  if lasting then
    store.set_setting("daemon", core.json_encode({ pid = core.pid(), port = bound, token = token }))
    io.stdout:write(("teia daemon on port %d; `teia open` opens it\n"):format(bound)) -- no token: this goes to the log
    io.stdout:flush()
    return
  end
  local project = store.add_project(core.cwd())
  store.place_project(project)
  io.stdout:write(("teia ui: http://127.0.0.1:%d/#%s&project=%d\nCtrl-C stops it.\n"):format(bound, token, project))
  io.stdout:flush()
end

return M
