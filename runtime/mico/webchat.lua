-- Conversations for `mico ui`: starts turns, keeps what is in progress and answers for the page.
-- Finished messages always come from the database, so `mico chat -c` and the page see the same ones.
local acp = require("mico.acp")
local agent = require("mico.agent")
local bots = require("mico.bots")
local changes = require("mico.changes")
local config = require("mico.config")
local core = require("mico.core")
local delegation = require("mico.delegation")
local future = require("mico.future")
local llm = require("mico.llm")
local models_mod = require("mico.models")
local store = require("mico.store")
local Turn = require("mico.turn")
local usage_mod = require("mico.usage")
local util = require("mico.util")
local worker = require("mico.worker")

local MAX_MESSAGES, MAX_CHATS, MAX_LOG, MAX_NAME = 300, 50, 200, 60
local MAX_TEXT, MAX_ARGS, MAX_RESULT = 100000, 4000, 4000

local M = {}
local turns = {} -- chat id -> its current or last turn in this process
local plan_runs = {} -- "bot_id:slug" -> { bot, slug, title, chat_id, started_at }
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
local function bot(id) return store.bot(id) or refuse(404, "bot not found") end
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

local function project_id_for_cwd(cwd)
  if not cwd then return nil end
  for _, p in ipairs(store.projects()) do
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

-- Everything the sidebar shows, whatever the workspace.
function M.home()
  local out, active = core.json_array(), core.json_array()
  for id, t in pairs(turns) do
    local a = activity(t)
    if a then
      local c = chat(id)
      active[#active + 1] = { chat = id, workspace = c.workspace, project = chat_project(c), bot = c.bot, title = title(id), activity = a }
    end
  end
  for i, p in ipairs(store.projects()) do
    out[i] = { id = p.id, path = util.utf8(p.path), worktrees = (project_worktrees(p.path)) }
  end
  local spaces, by_id = core.json_array(), {}
  for i, w in ipairs(store.workspaces()) do
    spaces[i] = { id = w.id, name = w.name, projects = core.json_array(), bots = core.json_array() }
    by_id[w.id] = spaces[i]
  end
  for _, p in ipairs(store.placements()) do table.insert(by_id[p.workspace_id].projects, p.project_id) end
  local function has_doc(b, what)
    local ok, text = pcall(bots.read, b, what)
    return ok and type(text) == "string" and text:match("%S") ~= nil
  end
  local links, bot_exists = {}, {}
  for _, b in ipairs(store.bots()) do
    links[b.id] = core.json_array()
    bot_exists[b.id] = true
    table.insert(by_id[b.workspace_id].bots, {
      id = b.id, name = b.name, model = b.model, projects = links[b.id],
      plans = core.json_array(bots.plans(b)),
      has_soul = has_doc(b, "soul"),
      has_memory = has_doc(b, "memory"),
    })
  end
  for _, l in ipairs(store.bot_links()) do table.insert(links[l.bot_id], l.project_id) end
  local runs = core.json_array()
  for _, r in pairs(plan_runs) do
    if bot_exists[r.bot] then
      runs[#runs + 1] = {
        bot = r.bot,
        slug = r.slug,
        title = r.title,
        chat_id = r.chat_id,
        busy = (turns[r.chat_id] ~= nil and turns[r.chat_id].busy) or false,
        started_at = r.started_at,
      }
    end
  end
  table.sort(runs, function(x, y)
    if x.started_at ~= y.started_at then return x.started_at > y.started_at end
    return x.chat_id > y.chat_id
  end)
  local ok, p = pcall(config.model)
  table.sort(active, function(x, y) return x.chat < y.chat end)
  return { workspaces = spaces, projects = out, active = active, plan_runs = runs, model = ok and p.ref or nil, problem = not ok and tostring(p) or nil }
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

function M.create_bot(workspace_id, name)
  workspace(workspace_id)
  return { id = bots.create(workspace_id, name_of(name)) }
end

function M.bot(id)
  local b, projects = bot(id), core.json_array()
  for i, p in ipairs(store.bot_projects(id)) do projects[i] = p.id end
  local out = { id = id, name = b.name, model = b.model, projects = projects, dir = util.utf8(bots.dir(b)) }
  for _, what in ipairs({ "soul", "memory" }) do
    local ok, text = pcall(bots.read, b, what)
    if not ok then refuse(409, text) end
    out[what] = text
  end
  out.files = core.json_array(bots.files(b))
  for _, f in ipairs(out.files) do f.path = util.utf8(f.path) end
  out.plans = core.json_array(bots.plans(b))
  return out
end

local function bot_file(id, path)
  if type(path) ~= "string" then refuse(400, "path must be text") end
  local ok, full = pcall(bots.file, bot(id), path)
  if not ok then refuse(404, full) end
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

-- b.was holds the texts the page started from: what the bot or an editor wrote meanwhile is not lost.
function M.update_bot(id, b)
  local old, texts = bot(id), {}
  local name = b.name == nil and old.name or name_of(b.name)
  local ref = b.model == nil and old.model or b.model
  if type(ref) ~= "string" and ref ~= nil then refuse(400, "model must be a string") end
  if ref == "" then ref = nil end
  if ref then ref = model(ref).ref end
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
  for what, text in pairs(texts) do bots.write(old, what, text) end
  store.update_bot(id, name, ref)
  return M.bot(id)
end

local function plan_call(fn, ...)
  local ok, res = pcall(fn, ...)
  if ok then return res end
  local msg = tostring(res)
  if msg:find("invalid", 1, true) or msg:find("up to", 1, true) or msg:find("must be", 1, true) then
    refuse(400, msg)
  elseif msg:find("no such file", 1, true) then
    refuse(404, msg)
  else
    refuse(409, msg)
  end
end

function M.list_plans(bot_id)
  return { plans = core.json_array(bots.plans(bot(bot_id))) }
end

function M.get_plan(bot_id, slug)
  return plan_call(bots.read_plan, bot(bot_id), slug)
end

local function plan_target(bot_row, slug, engine)
  local is_acp = type(engine) == "string" and engine ~= "" and engine ~= "mico"
  local bot_dir = core.realpath(bots.dir(bot_row)) or bots.dir(bot_row)
  local target = is_acp
    and (bot_dir .. "/docs/plans/" .. slug .. ".md")
    or (("@me/docs/plans/%s.md by calling `save_plan(slug=%q, content=...)`"):format(slug, slug))
  return target, is_acp
end

local function fence_for(s)
  local max_run = 2
  for ticks in tostring(s or ""):gmatch("(`+)") do
    if #ticks > max_run then max_run = #ticks end
  end
  return string.rep("`", max_run + 1)
end

function M.create_plan(bot_id, b)
  local bot_row = bot(bot_id)
  if type(b.content) == "string" then
    if b.slug ~= nil and type(b.slug) ~= "string" then refuse(400, "slug must be a string") end
    if b.title ~= nil and type(b.title) ~= "string" then refuse(400, "title must be a string") end
    local slug = (b.slug and b.slug ~= "") and bots.slugify(b.slug)
      or bots.unique_plan_slug(bot_row, b.title or b.content:match("[^\n]+") or "plan")
    return plan_call(bots.save_plan, bot_row, slug, b.content)
  end
  if type(b.goal) == "string" and b.goal:match("%S") then
    if b.title ~= nil and type(b.title) ~= "string" then refuse(400, "title must be a string") end
    if b.model ~= nil and type(b.model) ~= "string" then refuse(400, "model must be a string") end
    if b.engine ~= nil and type(b.engine) ~= "string" then refuse(400, "engine must be a string") end
    local slug = bots.unique_plan_slug(bot_row, b.title or b.goal)
    local target, is_acp = plan_target(bot_row, slug, b.engine)
    local ref = (b.model ~= nil and b.model ~= "") and b.model or (not is_acp and bot_row.model or nil)
    local prompt = table.concat({
      "Create a clear, structured Markdown implementation plan for the following goal:",
      "",
      b.goal,
      "",
      "Inspect the connected projects as needed to ground the plan in the actual codebase, then save the plan to " .. target .. ".",
      "Start with a `# <Title>` heading and organize the plan into clear `##` sections (such as `## Goal`, `## Approach`, `## Steps`, and `## Verification`).",
      "After saving the plan file, reply with a short summary.",
    }, "\n")
    local res = M.send(nil, { bot = bot_id }, prompt, ref, { engine = b.engine })
    return {
      slug = slug,
      path = "docs/plans/" .. slug .. ".md",
      title = util.oneline(b.title or b.goal, 80),
      chat_id = res.id,
    }
  end
  refuse(400, "provide a goal or content for the plan")
end

function M.revise_plan(bot_id, slug, b)
  local bot_row = bot(bot_id)
  if type(b.instruction) ~= "string" or not b.instruction:match("%S") then
    refuse(400, "provide a revision instruction")
  end
  if b.section ~= nil and type(b.section) ~= "string" then refuse(400, "section must be a string") end
  if b.selection ~= nil and type(b.selection) ~= "string" then refuse(400, "selection must be a string") end
  if b.model ~= nil and type(b.model) ~= "string" then refuse(400, "model must be a string") end
  if b.engine ~= nil and type(b.engine) ~= "string" then refuse(400, "engine must be a string") end
  local plan = plan_call(bots.read_plan, bot_row, slug)
  if not plan.exists then refuse(404, "plan not found") end
  local target, is_acp = plan_target(bot_row, slug, b.engine)
  local parts = {
    ("Revise the existing Markdown plan `@me/docs/plans/%s.md` (%s)."):format(slug, plan.title),
    "",
  }
  if b.section and b.section:match("%S") then
    parts[#parts + 1] = "Target section heading: " .. b.section
  end
  if b.selection and b.selection:match("%S") then
    local sf = fence_for(b.selection)
    parts[#parts + 1] = "Selected excerpt to revise:"
    parts[#parts + 1] = sf .. "markdown"
    parts[#parts + 1] = b.selection
    parts[#parts + 1] = sf
  end
  parts[#parts + 1] = "Revision instruction:"
  parts[#parts + 1] = b.instruction
  parts[#parts + 1] = ""
  parts[#parts + 1] = "Rules:"
  parts[#parts + 1] = "- Revise ONLY the requested section/excerpt while preserving all other sections, headings, and details intact."
  parts[#parts + 1] = "- Save the complete updated Markdown plan to " .. target .. "."
  parts[#parts + 1] = "- Reply with a brief summary of what changed."
  parts[#parts + 1] = ""
  local pf = fence_for(plan.text)
  parts[#parts + 1] = "Current full plan Markdown:"
  parts[#parts + 1] = pf .. "markdown"
  parts[#parts + 1] = plan.text
  parts[#parts + 1] = pf
  local prompt = table.concat(parts, "\n")
  local ref = (b.model ~= nil and b.model ~= "") and b.model or (not is_acp and bot_row.model or nil)
  local res = M.send(nil, { bot = bot_id }, prompt, ref, { engine = b.engine })
  return { slug = slug, chat_id = res.id }
end

function M.execute_plan(bot_id, slug, b)
  b = type(b) == "table" and b or {}
  local bot_row = bot(bot_id)
  local p = plan_call(bots.read_plan, bot_row, slug)
  if not p.exists then refuse(404, "plan not found") end
  if b.notes ~= nil and type(b.notes) ~= "string" then refuse(400, "notes must be a string") end
  if b.model ~= nil and type(b.model) ~= "string" then refuse(400, "model must be a string") end
  if b.engine ~= nil and type(b.engine) ~= "string" then refuse(400, "engine must be a string") end
  local parts = {
    ("Execute the following implementation plan (`@me/docs/plans/%s.md`, %s)."):format(slug, p.title),
    "",
    "Instructions:",
    "- Execute the plan step-by-step across the connected projects/worktrees.",
    "- Use `delegate` for parallel or larger tasks, or `edit_file`, `write_file`, and `run_command` for direct changes.",
    "- Verify all relevant tests and checks pass before reporting completion.",
    "",
  }
  if b.notes and b.notes:match("%S") then
    parts[#parts + 1] = "User execution notes:"
    parts[#parts + 1] = b.notes
    parts[#parts + 1] = ""
  end
  local pf = fence_for(p.text)
  parts[#parts + 1] = "Plan Markdown:"
  parts[#parts + 1] = pf .. "markdown"
  parts[#parts + 1] = p.text
  parts[#parts + 1] = pf
  local prompt = table.concat(parts, "\n")
  local is_acp = type(b.engine) == "string" and b.engine ~= "" and b.engine ~= "mico"
  local ref = (b.model ~= nil and b.model ~= "") and b.model or (not is_acp and bot_row.model or nil)
  local res = M.send(nil, { bot = bot_id }, prompt, ref, { engine = b.engine })
  plan_runs[bot_id .. ":" .. slug] = {
    bot = bot_id,
    slug = slug,
    title = p.title,
    chat_id = res.id,
    started_at = core.now(),
  }
  return { slug = slug, chat_id = res.id, title = p.title }
end

function M.update_plan(bot_id, slug, text)
  local bot_row = bot(bot_id)
  if type(text) ~= "string" then refuse(400, "text must be a string") end
  return plan_call(bots.save_plan, bot_row, slug, text)
end

function M.remove_plan(bot_id, slug)
  plan_call(bots.remove_plan, bot(bot_id), slug)
  plan_runs[bot_id .. ":" .. slug] = nil
  return { ok = true }
end

-- The files stay in its directory.
function M.remove_bot(id)
  bot(id)
  idle("this bot is still working", function(c) return c.bot == id end)
  store.remove_bot(id)
  local prefix = id .. ":"
  for k in pairs(plan_runs) do
    if k:sub(1, #prefix) == prefix then plan_runs[k] = nil end
  end
  return { ok = true }
end

function M.link_bot(id, project_id, on)
  if type(on) ~= "boolean" then refuse(400, "connected must be true or false") end
  if type(project_id) ~= "number" then refuse(400, "project must be a number") end
  placed(bot(id).workspace, project_id)
  store.link_bot(id, project_id, on)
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
local KINDS = { bot = true, project = true, wt = true, chat = true, scripts = true, task = true, plan = true, doc = true }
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
          chats[id] = { project = chat_project(c), bot = c.bot, title = title(c.id), cwd = c.cwd and util.utf8(c.cwd) or nil }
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
  return { items = out, chats = chats, plans = plans, docs = docs }
end

function M.save_layout(workspace_id, items)
  workspace(workspace_id)
  if type(items) ~= "table" then refuse(400, "items must be an object") end
  local out, n = {}, 0
  for key, item in pairs(items) do
    n = n + 1
    local kind = type(key) == "string" and (
      (#key < 90 and key:match("^(plan):%d+-[%w_-]+$")) or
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
    out[i] = { id = c.id, cwd = util.utf8(c.cwd), title = short(c.first), model = c.model, engine = c.engine, activity = activity(turns[c.id]) }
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
    if m.mico_compacted_ack then
      -- synthetic ack for provider role alternation; hidden in the UI
    elseif m.role == "tool" then
      local call = calls[m.tool_call_id]
      if call then call.result = util.cut(tostring(m.content), MAX_RESULT) end
    else
      if type(m.content) == "string" and m.content ~= "" then
        out[#out + 1] = { role = m.mico_compacted and "summary" or m.role, text = (util.cut(m.content, MAX_TEXT)) }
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
  local u = (t and t.session and t.session.usage)
    or (c.tokens_in and { input = c.tokens_in, output = c.tokens_out, cache_hit = c.tokens_cached })
    or nil
  local out = { id = id, project = chat_project(c), bot = c.bot, cwd = c.cwd and util.utf8(c.cwd) or nil,
    model = c.model, engine = c.engine, ext_session_id = c.ext_session_id,
    delegate_agent = c.delegate_agent, delegate_model = c.delegate_model, usage = u, rev = now, busy = t ~= nil and t.busy }
  if rev ~= now then out.items, out.title = items(id), title(id) end
  if t then
    if t.acp then
      out.live = t.busy and util.utf8(table.concat(t.text)) or nil
      out.live_thought = t.busy and t.thought and #t.thought > 0 and util.utf8(util.cut(table.concat(t.thought), MAX_TEXT)) or nil
      out.live_tools = core.json_array(t.live_tools or {})
    else
      out.live = t.busy and t.at == #t.session.messages and util.utf8(table.concat(t.text)) or nil
    end
    out.log, out.error, out.lost = core.json_array(t.log), t.error, t.lost
    if t.approval then out.approval = { id = t.approval.id, question = t.approval.question, options = t.approval.options } end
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
  function ui.approve(question, options)
    local mine, before = future.new(), last
    last = mine
    before:wait_done()
    local answer = false
    if not t.turn.cancelled then
      approvals = approvals + 1
      local f = future.new()
      local opts = type(options) == "table" and #options > 0 and options or nil
      t.approval = { id = approvals, question = util.utf8(util.printable(question)), options = opts, future = f }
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

local function acp_tool_args(input)
  if input == nil or input == core.null then return nil end
  local s = type(input) == "string" and input or core.json_encode(input)
  if not s then return nil end
  return util.utf8(util.cut(s, MAX_ARGS))
end

local function acp_tool_result(output, content, status)
  local text
  if output ~= nil and output ~= core.null then
    text = type(output) == "string" and output or core.json_encode(output)
  elseif type(content) == "table" and #content > 0 then
    local parts = {}
    for _, block in ipairs(content) do
      if type(block) == "table" then
        if block.type == "content" and type(block.content) == "table" and type(block.content.text) == "string" then
          parts[#parts + 1] = block.content.text
        elseif block.type == "text" and type(block.text) == "string" then
          parts[#parts + 1] = block.text
        elseif block.type == "diff" and type(block.path) == "string" then
          parts[#parts + 1] = "diff: " .. block.path
        end
      end
    end
    text = #parts > 0 and table.concat(parts, "\n") or core.json_encode(content)
  end
  if text then
    text = util.utf8(util.cut(text, MAX_RESULT))
    if (status == "failed" or status == "error") and not text:match("^error:") then
      text = "error: " .. text
    end
    return text
  end
  if status == "failed" or status == "error" then return "error: failed" end
  if status == "completed" then return "" end
  return nil
end

local function acp_permission_question(engine, params)
  local tc = type(params.toolCall) == "table" and params.toolCall or params
  local what = util.oneline(tc.title or tc.kind or "tool", 120)
  local q = ("Allow %s to run %s?"):format(engine, what)
  local details = acp_tool_args(tc.rawInput or tc.input or params.rawInput)
  if details and details ~= "" and details ~= "{}" then
    q = q .. "\n" .. util.cut(details, 500)
  end
  return q
end

local function send_acp(id, c, b, engine, cwd, workspace_id, joins, text, ref, project_cwd)
  if not acp.supported(engine) then
    refuse(400, "agent " .. engine .. " does not support direct ACP chat")
  end
  if b then
    local ok_s, serr = pcall(bots.ensure_default_skills, b)
    if not ok_s then refuse(409, tostring(serr)) end
  end
  local prof = worker.profile(engine)
  local chosen_model = ref or (c and c.model) or (prof and prof.defaults and prof.defaults.model) or nil
  run = run or store.begin_run("ui")
  if not id then
    id = store.create_chat(cwd, chosen_model, workspace_id, b and b.id or nil, engine, project_cwd)
  else
    if joins then store.set_chat_workspace(id, workspace_id) end
    if ref and ref ~= c.model then store.set_chat_model(id, ref) end
  end
  local user_row = store.add_message(id, core.json_encode({ role = "user", content = util.utf8(text) }))
  local t = { turn = Turn.new(), acp = true, cwd = cwd, busy = true, text = {}, thought = {}, log = {},
    live_tools = {}, live_tools_by_id = {}, at = 0 }
  turns[id] = t
  local ui = make_ui(t)
  future.go(function()
    local client, err = acp.acquire(engine, cwd)
    if not client then return nil, err end
    local sid = c and c.ext_session_id
    local fresh_session = false
    client.loaded_sessions = client.loaded_sessions or {}
    client.session_models = client.session_models or {}
    if sid and not client.loaded_sessions[sid] then
      if client.capabilities and client.capabilities.loadSession then
        local ok_load = client:load_session(sid, cwd)
        if ok_load then
          client.loaded_sessions[sid] = true
        else
          sid = nil
        end
      else
        sid = nil
      end
    end
    if not sid then
      local nerr
      sid, nerr = client:new_session(cwd)
      if not sid then return nil, nerr end
      client.loaded_sessions[sid] = true
      store.set_chat_ext_session(id, sid)
      fresh_session = true
    end
    if chosen_model and client.session_models[sid] ~= chosen_model then
      local ok_m, merr = client:set_model(sid, chosen_model)
      if ok_m or (merr and merr:lower():find("method not found", 1, true)) then
        client.session_models[sid] = chosen_model
      else
        ui.notify("! model: " .. tostring(merr))
      end
    end
    local prompt_text = (b and fresh_session) and (bots.acp_context(b) .. "\n\n---\n\n" .. text) or text
    local res, perr = client:prompt(sid, prompt_text, {
      turn = t.turn,
      on_text = function(s) t.text[#t.text + 1] = util.printable(s) end,
      on_thought = function(s) t.thought[#t.thought + 1] = util.printable(s) end,
      on_tool = function(ev)
        local now = core.now()
        local tl = ev.id and t.live_tools_by_id[ev.id]
        if not tl then
          tl = {
            id = ev.id,
            kind = type(ev.kind) == "string" and ev.kind or nil,
            name = util.utf8(ev.title or ev.kind or "tool"),
            args = acp_tool_args(ev.input),
            status = ev.status,
            started_at = now,
            at = now,
          }
          t.live_tools[#t.live_tools + 1] = tl
          if ev.id then t.live_tools_by_id[ev.id] = tl end
        else
          if type(ev.kind) == "string" then tl.kind = ev.kind end
          if ev.title or ev.kind then tl.name = util.utf8(ev.title or ev.kind) end
          if ev.input ~= nil and ev.input ~= core.null then tl.args = acp_tool_args(ev.input) end
          if ev.status ~= nil then tl.status = ev.status end
          tl.at = now
        end
        local res_str = acp_tool_result(ev.output, ev.content, ev.status)
        if res_str ~= nil and (res_str ~= "" or tl.result == nil) then
          tl.result = res_str
        end
      end,
      on_permission = function(params)
        local perm_options = {}
        if type(params.options) == "table" then
          for _, o in ipairs(params.options) do
            if type(o) == "table" and type(o.optionId) == "string" and o.optionId ~= "" then
              perm_options[#perm_options + 1] = {
                id = util.utf8(o.optionId),
                label = util.utf8(util.oneline(o.name or o.kind or o.optionId, 60)),
                kind = type(o.kind) == "string" and o.kind or nil,
              }
            end
          end
        end
        return ui.approve(acp_permission_question(engine, params), #perm_options > 0 and perm_options or nil)
      end,
    })
    if not res then return nil, perr end
    return res
  end):on_done(function(f)
    local ok, res, err = f.value[1], f.value[2], f.value[3]
    if not ok then res, err = nil, res end
    local is_cancel = t.turn.cancelled or err == "cancelled" or (res and res.stop_reason == "cancelled")
    local answer = res and res.text or table.concat(t.text)
    local has_tools = #t.live_tools > 0
    if is_cancel then
      t.error = "interrupted"
    elseif err then
      t.error = util.utf8(util.printable(err))
    end
    if has_tools then
      local calls = {}
      for i, tl in ipairs(t.live_tools) do
        local call_id = tl.id or ("acp_" .. i)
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
      for i, tl in ipairs(t.live_tools) do
        local result = tl.result
        if result == nil and not err and not is_cancel then result = "" end
        if result ~= nil then
          store.add_message(id, core.json_encode({
            role = "tool",
            tool_call_id = calls[i].id,
            content = util.utf8(result),
          }))
        end
      end
    end
    if is_cancel then
      store.add_message(id, core.json_encode({ role = "assistant", content = util.utf8(answer .. "[interrupted by the user]") }))
    elseif answer ~= "" then
      store.add_message(id, core.json_encode({ role = "assistant", content = util.utf8(answer) }))
    elseif err and not has_tools then
      store.delete_message(user_row)
      t.lost = util.utf8(text)
    end
    if res and type(res.usage) == "table" then
      local u = res.usage
      local tin = tonumber(u.inputTokens or u.input_tokens or u.prompt_tokens or u.input)
      local tout = tonumber(u.outputTokens or u.output_tokens or u.completion_tokens or u.output)
      local tcached = tonumber(u.cachedReadTokens or u.cacheReadTokens or u.cached_tokens or u.cache_hit or u.prompt_cache_hit_tokens)
      if tin or tout or tcached then
        store.set_chat_usage(id, tin, tout, tcached)
      end
    end
    t.busy, t.approval, t.live_tools, t.live_tools_by_id, t.text, t.thought = false, nil, nil, nil, nil, nil
  end)
  return { id = id }
end

-- Without id, starts a new conversation, with a bot or in a project of a workspace. Returns its id right away; the turn goes on.
-- A conversation without a workspace joins the one it is used from.
-- place = { workspace, project } or { bot }
function M.send(id, place, text, ref, opts)
  opts = opts or {}
  if type(text) ~= "string" or not text:match("%S") then refuse(400, "write a message") end
  if ref ~= nil and type(ref) ~= "string" then refuse(400, "model must be a string") end
  if ref == "" then ref = nil end
  if opts.engine ~= nil and type(opts.engine) ~= "string" then refuse(400, "engine must be a string") end
  local req_engine = opts.engine
  if req_engine == "" or req_engine == "mico" then req_engine = nil end
  if opts.delegate_agent ~= nil and type(opts.delegate_agent) ~= "string" then refuse(400, "delegate_agent must be a string") end
  if opts.delegate_model ~= nil and type(opts.delegate_model) ~= "string" then refuse(400, "delegate_model must be a string") end
  local c = id and chat(id)
  local b = place.bot and bot(place.bot)
  if c and c.bot then b = store.bot(c.bot) or refuse(409, "the bot of this conversation was removed") end
  if c and req_engine and req_engine ~= c.engine then
    refuse(400, "cannot change the engine of an existing conversation")
  end
  local req_cwd = opts.cwd ~= core.null and opts.cwd or nil
  if req_cwd ~= nil and type(req_cwd) ~= "string" then refuse(400, "cwd must be a string") end
  if req_cwd ~= nil and (id or b) then refuse(400, "cwd can only be set for a new project conversation") end
  local engine = c and c.engine or req_engine
  local workspace_id = b and b.workspace or place.workspace
  local joins = c and not b and not c.workspace and workspace_id ~= nil
  if joins then placed(type(workspace_id) == "number" and workspace_id or -1, chat_project(c)) end
  local cwd, project_cwd = c and c.cwd, nil
  if not cwd then
    if b then
      local roots = engine and bots.roots(b)
      local first = roots and roots[1] and roots[1].path
      local st = first and core.stat(first)
      cwd = (st and st.type == "dir") and first or bots.dir(b)
    else
      local proj = placed(workspace_id, place.project)
      project_cwd = proj.path
      if req_cwd ~= nil then
        cwd = is_project_worktree(proj.path, req_cwd)
        if not cwd then refuse(400, "cwd is not a worktree of this project") end
      else
        cwd = proj.path
      end
    end
  end
  if not b and not core.stat(cwd) then refuse(400, "the directory is gone: " .. cwd) end
  if id and turns[id] and turns[id].busy then refuse(409, "this conversation is still working") end
  if engine then return send_acp(id, c, b, engine, cwd, workspace_id, joins, text, ref, project_cwd) end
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
  local provider = model(ref or c and c.model or b and b.model)
  run = run or store.begin_run("ui")
  local session = agent.new({ provider = provider, cwd = cwd, resume = id, workspace = workspace_id, bot = b,
    delegate_agent = da, delegate_model = dm, project_cwd = project_cwd })
  if joins then store.set_chat_workspace(id, workspace_id) end
  if c and c.model ~= provider.ref then session:set_provider(provider) end
  if da ~= (c and c.delegate_agent) or dm ~= (c and c.delegate_model) then session:set_delegate(da, dm) end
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

function M.compact(id, focus)
  local c = chat(id)
  if c.engine then refuse(400, "compaction is only available for mico conversations") end
  if focus ~= nil and type(focus) ~= "string" then refuse(400, "focus must be a string") end
  if turns[id] and turns[id].busy then refuse(409, "this conversation is still working") end
  local b = c.bot and (store.bot(c.bot) or refuse(409, "the bot of this conversation was removed")) or nil
  if #store.messages(id) < 2 then refuse(400, "nothing to compact yet") end
  local provider = model(c.model or b and b.model)
  local session = agent.new({ provider = provider, cwd = c.cwd, resume = id, workspace = c.workspace, bot = b })
  local t = { turn = Turn.new(), session = session, cwd = c.cwd, busy = true,
    text = {}, log = { "compacting conversation..." }, at = #session.messages }
  turns[id] = t
  future.go(session.compact, session, t.turn, make_ui(t), focus):on_done(function(f)
    local ok, summary, err, before = f.value[1], f.value[2], f.value[3], f.value[4]
    t.busy, t.approval = false, nil
    if not ok then err = summary end
    if err then t.error = err == "cancelled" and "interrupted" or util.utf8(util.printable(err))
    else t.log[#t.log + 1] = ("compacted %d messages into a summary"):format(before) end
    t.session, t.text = nil, nil
  end)
  return { id = id }
end

function M.approve(id, approval, allow, option_id)
  chat(id)
  local a = turns[id] and turns[id].approval
  if not a or a.id ~= approval then refuse(409, "this question is no longer open") end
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
    a.future:resolve(allow)
  end
  return { ok = true }
end

-- Tasks, from the page. What the user asks for there needs no other approval, but a bot keeps its reach.
local function task(id)
  local ok, t = pcall(delegation.task, id, {})
  return ok and t or refuse(404, "task not found")
end

function M.cancel_task(id)
  local t, w = task(id), worker.live[id]
  if t.status ~= "queued" and t.status ~= "running" then refuse(409, "this task already ended") end
  if not w then refuse(409, "another mico started this task; stop it there") end
  w:cancel("cancelled by the user; do not start it again unless they ask")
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
    chat = t.chat_id, turn = Turn.new(), notify = function() end, approve = function() return true end }
  run = run or store.begin_run("ui")
  local ok, w = pcall(function()
    local o = delegation.plan(request, ctx)
    delegation.authorize(o, ctx)
    o.by_user = true
    return delegation.start(o, ctx)
  end)
  if not ok then refuse(409, tostring(w)) end
  return { id = w.id }
end

function M.repeat_task(id)
  local t = task(id)
  -- One that continued a session makes no sense without it.
  local continued = t.session_id and store.query("SELECT 1 FROM tasks WHERE session_id = ? AND id < ? LIMIT 1", t.session_id, id)[1]
  return start_task(t, { agent = t.agent, model = t.model, mode = t.mode, cwd = t.cwd, prompt = t.prompt,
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

-- Models of every provider that is ready. Fetched in the background and kept for a while; the page asks again.
local MODELS_MS = 600000
local models, pending, fetched
function M.models(refresh)
  if refresh and pending == 0 then models = nil end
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
  local ov = models_mod.overview()
  return { models = models, loading = pending > 0, providers = core.json_array(ov.providers), agents = core.json_array(ov.agents) }
end

local agent_pending = {}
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
    return { agent = name, models = core.json_array(), providers = core.json_array(),
      default = profile.defaults and profile.defaults.model, listable = true, loading = true }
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
    default = state.meta.default, listable = true, loading = false }
end

function M.usage(window, refresh)
  window = window or "24h"
  if not usage_mod.WINDOWS[window] then refuse(400, "invalid usage window") end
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
