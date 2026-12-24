-- Conversations for `mico ui`: starts turns, keeps what is in progress and answers for the page.
-- Finished messages always come from the database, so `mico chat -c` and the page see the same ones.
local agent = require("mico.agent")
local config = require("mico.config")
local core = require("mico.core")
local future = require("mico.future")
local llm = require("mico.llm")
local store = require("mico.store")
local Turn = require("mico.turn")
local util = require("mico.util")

local MAX_MESSAGES, MAX_CHATS, MAX_LOG, MAX_NAME = 300, 50, 200, 60
local MAX_TEXT, MAX_ARGS, MAX_RESULT = 100000, 4000, 4000

local M = {}
local turns = {} -- chat id -> its current or last turn in this process
local approvals, run = 0, nil

local function refuse(status, message) error({ status = status, message = message }, 0) end

-- "env/..." is the one-off provider of MICO_BASE_URL, which has no name to look up.
local function model(ref)
  if ref and ref:match("^env/") and os.getenv("MICO_BASE_URL") then ref = nil end
  local ok, p = pcall(config.model, ref)
  if not ok then refuse(400, tostring(p)) end
  return p
end

local function chat(id) return store.chat(id) or refuse(404, "conversation not found") end
local function project(id) return store.project(id) or refuse(404, "project not found") end

local function workspace(id) return store.workspace(id) or refuse(404, "workspace not found") end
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

-- "waiting" (for an approval), "busy" or nil.
local function activity(t) return t and t.busy and (t.approval and "waiting" or "busy") or nil end

-- Everything the sidebar shows, whatever the workspace.
function M.home()
  local out, active = core.json_array(), core.json_array()
  for id, t in pairs(turns) do
    local a = activity(t)
    if a then
      local c = chat(id)
      active[#active + 1] = { chat = id, workspace = c.workspace, project = c.project, title = title(id), activity = a }
    end
  end
  for i, p in ipairs(store.projects()) do
    out[i] = { id = p.id, path = util.utf8(p.path) }
  end
  local spaces, by_id = core.json_array(), {}
  for i, w in ipairs(store.workspaces()) do
    spaces[i] = { id = w.id, name = w.name, projects = core.json_array() }
    by_id[w.id] = spaces[i].projects
  end
  for _, p in ipairs(store.placements()) do table.insert(by_id[p.workspace_id], p.project_id) end
  local ok, p = pcall(config.model)
  table.sort(active, function(x, y) return x.chat < y.chat end)
  return { workspaces = spaces, projects = out, active = active, model = ok and p.ref or nil, problem = not ok and tostring(p) or nil }
end

local function name_of(name)
  name = type(name) == "string" and util.oneline(util.printable(name), MAX_NAME) or ""
  if not name:match("%S") then refuse(400, "write a name for the workspace") end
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
  idle("a conversation of this workspace is still working", function(c) return c.workspace == id end)
  store.remove_workspace(id)
  return { ok = true }
end
function M.remove_project(workspace_id, project_id)
  placed(workspace_id, project_id)
  idle("a conversation of this project is still working",
    function(c) return c.workspace == workspace_id and c.project == project_id end)
  store.unplace_project(project_id, workspace_id)
  return { ok = true }
end

-- Without a workspace (`mico open`), stays where it is or goes to the first one.
function M.add_project(path, workspace_id)
  if workspace_id ~= nil then workspace(type(workspace_id) == "number" and workspace_id or -1) end
  if type(path) ~= "string" or path:find("%z") then refuse(400, "path must be a string") end
  if path == "~" or path:sub(1, 2) == "~/" then path = (os.getenv("HOME") or "") .. path:sub(2) end
  if path:sub(1, 1) ~= "/" then refuse(400, "write the full path of a directory") end
  local real, err = core.realpath(path)
  if not real then refuse(400, err) end
  if core.stat(real).type ~= "dir" then refuse(400, real .. " is not a directory") end
  local id = store.add_project(real)
  return { id = id, workspace = store.place_project(id, workspace_id) }
end

-- The canvas of a workspace. Which conversations are open and where everything is, kept for every browser.
local KINDS = { project = true, chat = true, scripts = true, task = true }
local FIELDS = { x = "number", y = "number", w = "number", h = "number", at = "number",
  min = "boolean", open = "boolean" }
local MAX_ITEMS, MAX_NUMBER = 1000, 1e14

function M.layout(workspace_id)
  workspace(workspace_id)
  local out, chats = {}, {}
  for _, row in ipairs(store.layout(workspace_id)) do
    local item, id = core.json_decode(row.json), row.key:match("^chat:(%d+)$")
    local c = id and store.chat(tonumber(id))
    if c and c.workspace and c.workspace ~= workspace_id then c = nil end
    if not id or c then out[row.key] = item end
    if c and item.open then chats[id] = { project = c.project, title = title(c.id) } end
  end
  return { items = out, chats = chats }
end

function M.save_layout(workspace_id, items)
  workspace(workspace_id)
  if type(items) ~= "table" then refuse(400, "items must be an object") end
  local out, n = {}, 0
  for key, item in pairs(items) do
    n = n + 1
    local kind = type(key) == "string" and #key < 40 and key:match("^(%l+):%d+$")
    if not KINDS[kind] or n > MAX_ITEMS then refuse(400, "invalid layout item") end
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

function M.list(workspace_id, project_id)
  local out = core.json_array()
  for i, c in ipairs(store.chats(placed(workspace_id, project_id).path, workspace_id, MAX_CHATS)) do
    out[i] = { id = c.id, title = short(c.first), model = c.model, activity = activity(turns[c.id]) }
  end
  return { chats = out }
end

-- Messages in API format -> what the page shows. A tool's result joins its call.
local function items(id)
  local out, calls = core.json_array(), {}
  for _, row in ipairs(store.last_messages(id, MAX_MESSAGES)) do
    local m = core.json_decode(row.json)
    if m.role == "tool" then
      local call = calls[m.tool_call_id]
      if call then call.result = util.cut(tostring(m.content), MAX_RESULT) end
    else
      if type(m.content) == "string" and m.content ~= "" then
        out[#out + 1] = { role = m.role, text = (util.cut(m.content, MAX_TEXT)) }
      end
      for _, c in ipairs(m.tool_calls or {}) do
        local f = c["function"]
        local call = { role = "tool", name = f.name, args = util.cut(f.arguments, MAX_ARGS) }
        calls[c.id] = call
        out[#out + 1] = call
      end
    end
  end
  return out
end

-- rev is what the page already has; the messages are only sent again when they changed.
function M.view(id, rev)
  local c, t = chat(id), turns[id]
  local now = store.chat_rev(id)
  local out = { id = id, project = c.project, model = c.model, rev = now, busy = t ~= nil and t.busy }
  if rev ~= now then out.items, out.title = items(id), title(id) end
  if t then
    out.live = t.busy and t.at == #t.session.messages and util.utf8(table.concat(t.text)) or nil
    out.log, out.error, out.lost = core.json_array(t.log), t.error, t.lost
    if t.approval then out.approval = { id = t.approval.id, question = t.approval.question } end
  end
  return out
end

local function make_ui(t)
  local ui = {}
  function ui.notify(s)
    if #t.log == MAX_LOG then table.remove(t.log, 1) end
    t.log[#t.log + 1] = util.utf8(util.printable(s))
  end
  function ui.text(s)
    -- A new message in the history means the text so far is already part of it.
    if t.at ~= #t.session.messages then t.at, t.text = #t.session.messages, {} end
    t.text[#t.text + 1] = util.printable(s)
  end
  function ui.tool() end -- the page shows calls from the history
  function ui.tool_error(name, msg) ui.notify(("! %s: %s"):format(name, util.oneline(msg, 200))) end
  function ui.retry(err, s) ui.notify(("! %s; retrying in %.0fs"):format(util.oneline(err, 200), s)) end

  -- Tools run in parallel; questions are asked one at a time.
  local last = future.new()
  last:resolve(true)
  function ui.approve(question)
    local mine, before = future.new(), last
    last = mine
    before:wait_done()
    local answer = false
    if not t.turn.cancelled then
      approvals = approvals + 1
      local f = future.new()
      t.approval = { id = approvals, question = util.utf8(util.printable(question)), future = f }
      local off = t.turn:on_cancel(function() f:resolve(false) end)
      f:wait_done()
      off()
      answer, t.approval = f.value, nil
    end
    mine:resolve(true)
    return answer == true
  end
  return ui
end

-- Without id, starts a new conversation in the project. Returns its id right away; the turn goes on.
-- A conversation without a workspace joins the one it is used from.
function M.send(id, workspace_id, project_id, text, ref)
  if type(text) ~= "string" or not text:match("%S") then refuse(400, "write a message") end
  if ref ~= nil and type(ref) ~= "string" then refuse(400, "model must be a string") end
  if ref == "" then ref = nil end
  local c = id and chat(id)
  local joins = c and not c.workspace and workspace_id ~= nil
  if joins then placed(type(workspace_id) == "number" and workspace_id or -1, c.project) end
  local cwd = c and c.cwd or placed(workspace_id, project_id).path
  if not core.stat(cwd) then refuse(400, "the directory is gone: " .. cwd) end
  if id and turns[id] and turns[id].busy then refuse(409, "this conversation is still working") end
  local provider = model(ref or c and c.model)
  run = run or store.begin_run("ui")
  local session = agent.new({ provider = provider, cwd = cwd, resume = id, workspace = workspace_id })
  if joins then store.set_chat_workspace(id, workspace_id) end
  if c and c.model ~= provider.ref then session:set_provider(provider) end
  id = session.chat_id
  local before = #session.messages
  local t = { turn = Turn.new(), session = session, cwd = cwd, busy = true, text = {}, log = {}, at = -1 }
  turns[id] = t
  future.go(session.run, session, text, t.turn, make_ui(t)):on_done(function(f)
    local ok, answer, err = f.value[1], f.value[2], f.value[3]
    t.busy, t.approval = false, nil
    if not ok then answer, err = nil, answer end
    if err then t.error = err == "cancelled" and "interrupted" or util.utf8(util.printable(err)) end
    -- A question that got nowhere left the history; give it back so it can be sent again.
    if #session.messages == before then t.lost = util.utf8(text) end
    t.session, t.text = nil, nil -- a finished turn only keeps what the page shows
  end)
  return { id = id }
end

function M.cancel(id)
  chat(id)
  local t = turns[id]
  if t and t.busy then t.turn:cancel() end
  return { ok = true }
end

function M.approve(id, approval, allow)
  chat(id)
  local a = turns[id] and turns[id].approval
  if not a or a.id ~= approval then refuse(409, "this question is no longer open") end
  if type(allow) ~= "boolean" then refuse(400, "allow must be true or false") end
  a.future:resolve(allow)
  return { ok = true }
end

-- Models of every provider that is ready. Fetched in the background and kept for a while; the page asks again.
local MODELS_MS = 600000
local models, pending, fetched
function M.models()
  if not models or pending == 0 and core.hrtime() - fetched > MODELS_MS then
    models, pending, fetched = core.json_array(), 0, core.hrtime()
    for _, p in ipairs(config.providers()) do
      if p.ready then
        pending = pending + 1
        future.go(function() return llm.models(config.provider(p.name)) end):on_done(function(f)
          pending = pending - 1
          for _, id in ipairs(f.value[1] and f.value[2] or {}) do models[#models + 1] = p.name .. "/" .. id end
          if pending == 0 then table.sort(models) end
        end)
      end
    end
  end
  return { models = models, loading = pending > 0 }
end

return M
