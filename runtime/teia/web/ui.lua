-- `teia ui`: the web page, on the loopback interface. Routes and access checks.
require("teia.service.admin_tools") -- registers the admin tool group the assistant uses
local assistant = require("teia.service.assistant")
local block_types = require("teia.service.block_types")
local config = require("teia.config")
local plugins = require("teia.service.plugins")
local core = require("teia.core")
local dev = require("teia.web.dev")
local extensions = require("teia.service.extensions")
local files_api = require("teia.service.files_api")
local images_api = require("teia.service.images_api")
local pdf_api = require("teia.service.pdf_api")
local lan = require("teia.web.lan")
local mcp_discover = require("teia.service.mcp_discover")
local mcp_servers = require("teia.service.mcp_servers")
local phones = require("teia.web.phones")
local policy = require("teia.policy")
local prefs = require("teia.prefs")
local reload = require("teia.web.reload")
local settings = require("teia.service.settings")
local skills = require("teia.skills")
local store = require("teia.store")
local tasks = require("teia.service.tasks")
local tools_user = require("teia.tools_user")
local ui_files = require("teia.web.ui_files")
local ui_overrides = require("teia.service.ui_overrides")
local util = require("teia.util")
local voice = require("teia.service.voice")
local webchat = require("teia.service.webchat")
local worker = require("teia.worker")
local workflows = require("teia.service.workflows")

local DEFAULT_PORT = 7878
local MAX_HEAD = 16 * 1024
local CODE_MS, LINK_MS = 60000, 600000 -- a link is pasted by hand

local TYPES = { html = "text/html; charset=utf-8", json = "application/json; charset=utf-8", txt = "text/plain; charset=utf-8" }
local REASONS = { [200] = "OK", [206] = "Partial Content", [400] = "Bad Request", [403] = "Forbidden", [404] = "Not Found",
  [405] = "Method Not Allowed", [409] = "Conflict", [411] = "Length Required", [413] = "Content Too Large",
  [415] = "Unsupported Media Type", [416] = "Range Not Satisfiable", [500] = "Internal Server Error" }
local CSP = "default-src 'none'; script-src 'self'; style-src 'self'; img-src 'self' data:; font-src 'self'; connect-src 'self'; "
  .. "manifest-src 'self'; frame-src 'self'; base-uri 'none'; form-action 'none'; frame-ancestors 'none'"
-- A widget is a blob-less document served by us: a blob: iframe inherits the policy above, which
-- refuses the inline script and style every widget is made of. Here it is all it may use.
local FRAME_CSP = "default-src 'none'; script-src 'unsafe-inline'; style-src 'unsafe-inline'; "
  .. "img-src data: blob:; font-src data:; base-uri 'none'; form-action 'none'; frame-ancestors 'self'"
local FRAME_MS, FRAME_MAX = 60000, 160 * 1024
-- The browser's own viewer runs inside a same-origin iframe: the page refuses to be framed, so the PDF
-- document carries its own policy. It shows bytes and needs nothing else.
local PDF_CSP = "default-src 'none'; frame-ancestors 'self'; base-uri 'none'; form-action 'none'"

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

-- The PDF viewer asks for pieces of the file with Range; serve.c streams the body. The name the browser may
-- show is sanitized here, and the ETag is quoted with the size and mtime so a rewritten file changes it.
local function pdf_name(name)
  local clean = (name or ""):gsub("[^%w._-]", "_"):sub(1, 120)
  if clean == "" then clean = "document.pdf" end
  return clean
end
local function pdf_head(status, lines)
  local out = { ("HTTP/1.1 %d %s"):format(status, REASONS[status]) }
  for _, l in ipairs(lines) do out[#out + 1] = l end
  out[#out + 1] = "Connection: close"
  out[#out + 1] = "Cache-Control: no-store"
  out[#out + 1] = "X-Content-Type-Options: nosniff"
  out[#out + 1] = "Referrer-Policy: no-referrer"
  out[#out + 1] = "Content-Security-Policy: " .. PDF_CSP
  out[#out + 1] = ""
  out[#out + 1] = ""
  return table.concat(out, "\r\n")
end
local function pdf_common(name, length, tag)
  return {
    "Content-Type: application/pdf",
    ('Content-Disposition: inline; filename="%s"'):format(name),
    "Content-Length: " .. length,
    "Accept-Ranges: bytes",
    "ETag: " .. tag,
  }
end
-- RFC 9110 single range: { start, length }, false when unsatisfiable, nil when the header is ignored.
local function parse_range(value, size)
  local spec = value:match("^%s*bytes%s*=%s*(.-)%s*$")
  if not spec or spec == "" or spec:find(",") then return nil end
  local a, b = spec:match("^(%d*)%-(%d*)$")
  if not a or (a == "" and b == "") then return nil end
  if a == "" then
    local n = tonumber(b)
    if not n or n == 0 or size == 0 then return false end
    local start = size - n
    if start < 0 then start = 0 end
    return start, size - start
  end
  local start = tonumber(a)
  if not start or start >= size then return false end
  local last
  if b == "" then last = size - 1
  else
    last = tonumber(b)
    if not last then return nil end
    if last >= size then last = size - 1 end
  end
  if last < start then return nil end
  return start, last - start + 1
end
-- A stream table for serve.c, or a whole answer for HEAD and 416.
local function pdf_answer(method, headers, doc)
  local size = doc.size
  local name = pdf_name(doc.name)
  local tag = '"' .. size .. "-" .. ("%.0f"):format(doc.mtime) .. '"'
  if method == "HEAD" then return pdf_head(200, pdf_common(name, size, tag)) end
  local range = headers.range
  if range and headers["if-range"] and headers["if-range"] ~= tag then range = nil end
  if range then
    local start, length = parse_range(range, size)
    if start == false then
      return pdf_head(416, { "Content-Type: text/plain; charset=utf-8", "Content-Length: 0", "Content-Range: bytes */" .. size })
    end
    if start then
      local lines = pdf_common(name, length, tag)
      lines[#lines + 1] = ("Content-Range: bytes %d-%d/%d"):format(start, start + length - 1, size)
      return { head = pdf_head(206, lines), path = doc.full, offset = start, length = length, size = size }
    end
  end
  return { head = pdf_head(200, pdf_common(name, size, tag)), path = doc.full, offset = 0, length = size, size = size }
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

local lasting_token = false -- it is the daemon: a reload gives the page back the same way in
local run = util.random_hex() -- a page that sees another one was loaded before teia started again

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

-- The looks of the bots depend on the theme of the page: the service only keeps the text of the choice.
local function with_look(bot)
  bot.style = ui_files.bot_look(bot.style)
  return bot
end

local function home()
  local out = webchat.home()
  for _, w in ipairs(out.workspaces) do
    for _, b in ipairs(w.bots) do with_look(b) end
  end
  out.flows = workflows.active()
  return out
end

local function inbox()
  local out = tasks.inbox()
  out.flows = workflows.active()
  return out
end

local function update_bot(id, b)
  local old = b.style ~= nil and store.bot(id)
  if old then
    if type(b.style) ~= "string" then util.raise(400, "style must be a string") end
    if b.style ~= "" and b.style ~= ui_files.bot_look(old.style) and not ui_files.has_bot_style(b.style) then
      util.raise(400, "no such canvas style: " .. b.style)
    end
    b.style = ui_files.with_bot_look(old.style, b.style ~= "" and b.style or nil) or ""
  end
  return with_look(webchat.update_bot(id, b))
end

local BUILTIN_EXT_META = {
  workflow = {
    description = "Runs durable multi-step Lua scripts on a bot, on demand or on a schedule.",
    group = "extensions",
    skill = "workflows/SKILL.md",
    hook = "workflow",
  },
}

-- The built-in plugins are the native artifact types and built-in extensions: always trusted, shown
-- read-only next to the installed ones. One entry per native plugin (types sharing an id collapse).
local function native_plugins()
  local out, seen = core.json_array(), {}
  for _, t in ipairs(block_types.list()) do
    local id = t.plugin or t.id
    if t.trust == "native" and not seen[id] then
      seen[id] = true
      out[#out + 1] = { id = id, title = t.title, description = t.description, group = t.group, icon = t.icon,
        skill = t.skill, doc = t.doc, tools = core.json_array(t.tools) }
    end
  end
  local guardrail_rules, native_rules = core.json_array(), {}
  for _, t in ipairs(extensions.types()) do
    if t.builtin == true then
      if t.name == "model-filter" or t.name == "worker-pick" then
        native_rules[t.name] = true
      elseif t.plugin == "guardrails" then
        guardrail_rules[#guardrail_rules + 1] = t.name
      elseif not seen[t.name] then
        seen[t.name] = true
        local meta = BUILTIN_EXT_META[t.name]
        if meta then
          out[#out + 1] = { id = t.name, title = t.title, description = meta.description,
            group = meta.group, skill = meta.skill, hook = t.hook or meta.hook }
        else
          out[#out + 1] = { id = t.name, title = t.title, hook = t.hook }
        end
      end
    end
  end
  if native_rules["model-filter"] or native_rules["worker-pick"] or #guardrail_rules > 0 then
    local rules = core.json_array()
    if native_rules["model-filter"] then rules[#rules + 1] = "model-filter" end
    if native_rules["worker-pick"] then rules[#rules + 1] = "worker-pick" end
    for _, name in ipairs(guardrail_rules) do rules[#rules + 1] = name end
    out[#out + 1] = {
      id = "guardrails",
      title = "Guardrails",
      description = "Built-in flow controls and safety rules for delegations and tool calls.",
      group = "extensions",
      skill = "guardrails/SKILL.md",
      rules = rules,
    }
  end
  return out
end

-- Lua patterns for a path -> function(body, captures...) returning a table. POST may start work.
local GET = {
  { "^/api/home$", home },
  { "^/api/inbox$", inbox },
  { "^/api/workflows/files$", workflows.files },
  { "^/api/workflows/(%d+)$", function(_, id) return workflows.view(tonumber(id)) end },
  { "^/api/workflows/(%d+)/runs/(%d+)$", function(_, id, r) return workflows.view(tonumber(id), tonumber(r)) end },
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
  { "^/api/assistant$", function() return assistant.get() end },
  { "^/api/bots/(%d+)$", function(_, b) return with_look(webchat.bot(tonumber(b))) end },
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
  { "^/api/plugins$", function() return { plugins = plugins.list(), native = native_plugins() } end },
  { "^/api/mcp/servers$", function() return mcp_servers.list() end },
  { "^/api/mcp/discovered$", function() return mcp_discover.discover() end },
  { "^/api/rule%-types$", function() return { types = extensions.types() } end },
  { "^/api/plugins/([%w_-]+)/review$", function(_, id) return plugins.review(id) end },
  { "^/api/plugins/([%w_-]+)/view$", function(_, id) return plugins.view(id) end },
  { "^/api/tools$", function() return { tools = core.json_array(tools_user.list_ui()) } end },
  { "^/api/tools/read$", function() return call_api(tools_user.read_source, nil) end },
  { "^/api/tools/read%?(.*)$", function(_, qs)
    local q = parse_query(qs)
    return call_api(tools_user.read_source, q.name)
  end },
  { "^/api/closed%-tasks%?(.*)$", function(_, qs) return tasks.closed(parse_query(qs)) end },
  { "^/api/phones$", phones.list },
  { "^/api/settings$", settings.view },
  { "^/api/dev$", function()
    local s = dev.state()
    s.info = dev.info(lasting_token)
    return s
  end },
  { "^/api/tool%-groups$", settings.tool_groups },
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
  { "^/api/plugins/([%w_-]+)/approve$", function(b, id) return plugins.approve(id, b.checksum) end },
  { "^/api/plugins/([%w_-]+)/revoke$", function(_, id) return plugins.revoke(id) end },
  { "^/api/mcp/servers$", function(b) return mcp_servers.save(b) end },
  { "^/api/mcp/servers/([%w_-]+)/remove$", function(_, id) return mcp_servers.remove(id) end },
  { "^/api/mcp/servers/([%w_-]+)/toggle$", function(b, id) return mcp_servers.toggle(id, b.enabled) end },
  { "^/api/mcp/servers/([%w_-]+)/probe$", function(_, id) return mcp_servers.probe(id) end },
  { "^/api/projects$", function(b) return webchat.add_project(b.path, b.workspace) end },
  { "^/api/workspaces$", function(b) return webchat.create_workspace(b.name) end },
  { "^/api/workspaces/(%d+)$", function(b, w) return webchat.rename_workspace(tonumber(w), b.name) end },
  { "^/api/workspaces/(%d+)/remove$", function(_, w) return webchat.remove_workspace(tonumber(w)) end },
  { "^/api/workspaces/(%d+)/layout$", function(b, w) return webchat.save_layout(tonumber(w), b.items) end },
  { "^/api/workspaces/(%d+)/blocks$", function(b, w) return webchat.create_block(tonumber(w), b) end },
  { "^/api/workspaces/(%d+)/blocks/clear$", function(b, w) return webchat.clear_blocks(tonumber(w), b.parent_key) end },
  { "^/api/workspaces/(%d+)/extensions$", function(b, w) return webchat.create_extension(tonumber(w), b) end },
  { "^/api/extensions/(%d+)$", function(b, id) return webchat.update_extension(tonumber(id), b) end },
  { "^/api/workflows/(%d+)/run$", function(_, id) return workflows.start(tonumber(id)) end },
  { "^/api/workflows/runs/(%d+)/cancel$", function(_, r) return workflows.cancel(tonumber(r)) end },
  { "^/api/workflows/runs/(%d+)/resume$", function(_, r) return workflows.resume(tonumber(r)) end },
  { "^/api/workflows/runs/(%d+)/answer$", function(b, r) return workflows.answer(tonumber(r), b) end },
  { "^/api/blocks/(%d+)$", function(b, id) return webchat.update_block(tonumber(id), b) end },
  { "^/api/blocks/(%d+)/remove$", function(_, id) return webchat.remove_block(tonumber(id)) end },
  { "^/api/workspaces/(%d+)/projects/(%d+)/remove$", function(_, w, p) return webchat.remove_project(tonumber(w), tonumber(p)) end },
  { "^/api/workspaces/(%d+)/projects/(%d+)/chats$",
    function(b, w, p) return webchat.send(nil, { workspace = tonumber(w), project = tonumber(p) }, b.text, b.model, b) end },
  { "^/api/workspaces/(%d+)/projects/(%d+)/chats/new$",
    function(b, w, p) return webchat.new_chat({ workspace = tonumber(w), project = tonumber(p), cwd = b.cwd }) end },
  { "^/api/chats/(%d+)$", function(b, id) return webchat.send(tonumber(id), { workspace = b.workspace }, b.text, b.model, b) end },
  { "^/api/workspaces/(%d+)/projects/(%d+)/chats/suggest$",
    function(b, w, p) return webchat.suggest(nil, { workspace = tonumber(w), project = tonumber(p) }, b) end },
  { "^/api/bots/(%d+)/chats/suggest$", function(b, id) return webchat.suggest(nil, { bot = tonumber(id) }, b) end },
  { "^/api/chats/(%d+)/suggest$", function(b, id) return webchat.suggest(tonumber(id), {}, b) end },
  { "^/api/workspaces/(%d+)/bots$", function(b, w) return webchat.create_bot(tonumber(w), b.name, b.policy) end },
  { "^/api/assistant$", function() return assistant.ensure() end },
  { "^/api/bots/(%d+)$", function(b, id) return update_bot(tonumber(id), b) end },
  { "^/api/bots/(%d+)/files$", function(b, id) return webchat.read_bot_file(tonumber(id), b.path) end },
  { "^/api/bots/(%d+)/files/remove$", function(b, id) return webchat.remove_bot_file(tonumber(id), b.path) end },
  { "^/api/bots/(%d+)/remove$", function(_, id) return webchat.remove_bot(tonumber(id)) end },
  { "^/api/bots/(%d+)/projects$", function(b, id) return webchat.link_bot(tonumber(id), b.project, b.connected) end },
  { "^/api/bots/(%d+)/chats$", function(b, id) return webchat.send(nil, { bot = tonumber(id) }, b.text, b.model, b) end },
  { "^/api/bots/(%d+)/chats/new$", function(_, id) return webchat.new_chat({ bot = tonumber(id) }) end },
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
  { "^/api/bots/(%d+)/plugins/([%w_-]+)/([%w_-]+)/ask$", function(b, id, kind, slug) return webchat.ask_plugin(tonumber(id), kind, slug, b) end },
  { "^/api/bots/(%d+)/plugins/([%w_-]+)$", function(b, id, kind) return webchat.create_plugin_doc(tonumber(id), kind, b) end },
  { "^/api/bots/(%d+)/plugins/([%w_-]+)/([%w_-]+)/remove$", function(_, id, kind, slug) return webchat.remove_plugin_doc(tonumber(id), kind, slug) end },
  { "^/api/bots/(%d+)/widgets/([%w_-]+)/run$", function(b, id, slug) return webchat.run_widget_cmd(tonumber(id), slug, b) end },
  { "^/api/bots/(%d+)/widgets/([%w_-]+)/fs/tree$", function(b, id, slug) return webchat.widget_fs_tree(tonumber(id), slug, b) end },
  { "^/api/bots/(%d+)/widgets/([%w_-]+)/fs/read$", function(b, id, slug) return webchat.widget_fs_read(tonumber(id), slug, b) end },
  { "^/api/bots/(%d+)/widgets/([%w_-]+)/fs/write$", function(b, id, slug) return webchat.widget_fs_write(tonumber(id), slug, b) end },
  { "^/api/bots/(%d+)/widgets/([%w_-]+)/pdf$", function(b, id, slug) return webchat.widget_pdf(tonumber(id), slug, b) end },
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
  { "^/api/closed%-tasks/remove$", function(b) return tasks.remove_closed(b) end },
  { "^/api/chats/(%d+)/discard$", function(_, id) return webchat.discard_empty(tonumber(id)) end },
  { "^/api/chats/(%d+)/cancel$", function(_, id) return webchat.cancel(tonumber(id)) end },
  { "^/api/chats/(%d+)/queue/remove$", function(b, c) return webchat.remove_queued(tonumber(c), b.queue_id) end },
  { "^/api/chats/(%d+)/queue/steer$", function(b, c) return webchat.promote_queued(tonumber(c), b.queue_id) end },
  { "^/api/chats/(%d+)/compact$", function(b, id) return webchat.compact(tonumber(id), b.focus) end },
  { "^/api/chats/(%d+)/approve$", function(b, id) return webchat.approve(tonumber(id), b.approval, b.allow, b.option, b.form) end },
  { "^/api/chats/(%d+)/permissions$", function(b, id) return webchat.set_chat_permissions(tonumber(id), b) end },
  { "^/api/chats/(%d+)/clear$", function(b, id) return webchat.clear_chat(tonumber(id)) end },
  { "^/api/chats/(%d+)/remove$", function(b, id) return webchat.remove_chat(tonumber(id), b.workers) end },
  { "^/api/fs/write$", function(b)
    return files_api.write(b.scope, b.id, b.cwd ~= core.null and b.cwd or nil, b.path, b.text)
  end },
  { "^/api/pdf$", function(b) return pdf_api.open(b.scope, b.id, b.cwd, b.path) end },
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
    if b.providers ~= nil then
      if type(b.providers) ~= "table" then util.raise(400, "providers settings must be an object") end
      patch.providers = b.providers
    end
    if b.appearance ~= nil then
      if type(b.appearance) ~= "table" then util.raise(400, "appearance settings must be an object") end
      local theme = b.appearance.theme
      if type(theme) == "string" and theme ~= "" and not ui_files.has_theme(theme) then util.raise(400, "no such theme") end
      patch.appearance = b.appearance
    end
    if next(patch) == nil then util.raise(400, "voice, permissions, agent, workers, efforts, models, appearance or providers settings must be provided") end
    call_api(prefs.save, patch)
    if patch.voice then voice.sync() end
    if patch.providers then
      config.reload_providers()
      webchat.forget_models()
    end
    return settings.view()
  end },
  { "^/api/reload$", function(b)
    if not lasting_token then util.raise(409, "only the daemon reloads: `teia ui` would come back with another token") end
    return reload.request(b)
  end },
  { "^/api/dev/install$", function(b)
    return dev.start({ repo = b.repo, prefix = b.prefix, now = b.now, lasting = lasting_token })
  end },
  { "^/api/dev/cancel$", function() return dev.cancel() end },
  { "^/api/dev/settings$", function(b) return dev.save(b) end },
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

local unread -- handle answered before the whole request arrived: serve.c then reads the rest before it closes
-- request is what arrived so far; nil asks for more. lan_host: its address, when it came by the local network.
local function handle(request, hosts, token, codes, lan_host)
  unread = false
  local head, start = request:sub(1, MAX_HEAD):match("^(.-\r\n)\r\n()")
  if not head then
    unread = true
    return #request >= MAX_HEAD and fail(400) or nil
  end
  local method, path = head:match("^(%u+) (/[^ \r\n]*) HTTP/1%.[01]\r\n")
  if not method then return fail(400) end
  local headers = {}
  for name, value in head:gmatch("\n([^:\r\n]+):[ \t]*([^\r\n]-)[ \t]*\r") do
    name = name:lower()
    if headers[name] then return fail(400) end
    headers[name] = value
  end
  if method == "POST" then
    local size = (headers["content-length"] or ""):match("^%d+$")
    unread = not size or #request - start + 1 < tonumber(size)
    if size and start - 1 + tonumber(size) < core.max_request and unread then return nil end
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
  if method ~= "GET" and method ~= "POST" and method ~= "HEAD" then return fail(405) end
  local pdf_id, pdf_qs = path:match("^/pdf/(%x%x%x%x%x%x%x%x%x%x%x%x%x%x%x%x%x%x%x%x%x%x%x%x%x%x%x%x%x%x%x%x)%??(.*)$")
  if method == "HEAD" and not pdf_id then return fail(405) end

  if path:sub(1, 5) ~= "/api/" and path:sub(1, 7) ~= "/frame/" and path:sub(1, 5) ~= "/pdf/" then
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
  if pdf_id and (method == "GET" or method == "HEAD") then
    -- Every range request carries the page token, or the key of the phone, in the query: the URL is no
    -- longer a capability, so a phone that was removed loses the PDF on its very next request.
    local t = parse_query(pdf_qs or "").t
    if not t or t == "" then return fail(403) end
    if remote then
      if not phones.known(remote, t) then return fail(403) end
    elseif t ~= token then
      return fail(403)
    end
    local ok, doc = pcall(pdf_api.resolve, pdf_id)
    if not ok then
      if util.is_status_error(doc) then return fail(doc.status) end
      error(doc, 0) -- a bug, not a refusal
    end
    return pdf_answer(method, headers, doc)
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
    if path:match("^/api/phones") or path:match("^/api/codes") or path:match("^/api/app%-key")
      or path:match("^/api/dev") or path == "/api/reload"
      or path:match("^/api/plugins/[%w_-]+/approve$") or path:match("^/api/plugins/[%w_-]+/revoke$")
      or (method == "POST" and path:match("^/api/mcp/servers")) then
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
  local open = path == "/api/state" and "" or path:match("^/api/state%?open=([%d,]*)$")
  if open then
    local state = tasks.state(open)
    state.run = run
    state.ui_rev = ui_overrides.rev()
    return json(state)
  end
  local id = path:match("^/api/tasks/(%d+)$")
  if id then
    local t = tasks.view(tonumber(id))
    return t and json(t) or fail(404)
  end
  return route(GET, path)
end

M.check = ui_files.check

-- lasting: the daemon, whose token survives restarts and which `teia open` finds.
function M.start(arg, lasting)
  local port = arg == nil and DEFAULT_PORT or tonumber(arg)
  if not port or port < 0 or port > 65535 or port % 1 ~= 0 then error("invalid port: " .. tostring(arg), 0) end
  ui_files.check()
  worker.interactive = true -- the page shows what they ask
  store.reap() -- fail now, not on the first request, if the database cannot be opened
  plugins.sync() -- approved plugin skills are there from the start, also after a restart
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
    if ok then return res, unread end
    io.stderr:write("teia: ui: ", util.printable(res), "\n")
    return fail(500), unread
  end
  local bound, err = core.serve(port, function(request) return answer(request) end)
  if not bound then
    error(("cannot listen on port %d: %s (is the daemon running? use `teia open`; or try another port)"):format(port, err), 0)
  end
  voice.sync()
  workflows.watch()
  phones.port = bound
  lan.start(bound % 65535 + 1, answer)
  hosts["127.0.0.1:" .. bound], hosts["localhost:" .. bound] = true, true
  if lasting then
    lasting_token = true
    store.set_setting("daemon", core.json_encode({ pid = core.pid(), port = bound, token = token, run = run }))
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
