-- The admin tool group: what lets the editor's assistant reorganize the canvas — workspaces,
-- projects and bots, the things that live outside the agent. Every write declares manage_canvas
-- (never allow) and is always put to the user, whatever the approval level. The actions themselves
-- belong to webchat.lua, which serves the same ones for the page; this only names them for a bot.
local core = require("teia.core")
local policy = require("teia.policy")
local skills = require("teia.skills")
local store = require("teia.store")
local tools = require("teia.tools")
local util = require("teia.util")
local webchat = require("teia.service.webchat")

local MAX_QUESTION = 4000

tools.register_group({ name = "admin", opt_in = true,
  tools = { "admin_inspect", "admin_workspace_create", "admin_workspace_rename", "admin_workspace_remove",
    "admin_project_add", "admin_project_remove", "admin_bot_create", "admin_bot_update", "admin_bot_remove",
    "admin_bot_link" } })

skills.register("admin/SKILL.md", [[---
name: admin
description: Create and organize the workspaces, projects and bots of the editor; every change asks the user first.
---

# Organizing the Editor

You run the editor itself: you create and rename workspaces, add and remove projects, and create,
change, link or remove bots. These tools exist only for a bot, and every write asks the user with the
kind `canvas`, which no approval level answers on its own.

## Tools
- `admin_inspect`: lists every workspace, project and bot with its id, and which bot is the editor
  assistant (no workspace). Call it first; ids come from here.
- `admin_workspace_create(name)`, `admin_workspace_rename(workspace, name)`, `admin_workspace_remove(workspace)`.
- `admin_project_add(path, workspace?)`, `admin_project_remove(workspace, project)`.
- `admin_bot_create(workspace, name, policy?)`, `admin_bot_update(bot, name?, model?, color?, label?, policy?)`,
  `admin_bot_remove(bot)`, `admin_bot_link(bot, project, connected?)`.

## Rules
- Names and paths are what the user typed; the tools take names, not ids, where a name is what changes.
- `admin_bot_update` does not change the soul, the memory or the look: those belong to the bot's own
  tools and its page. It only renames, re-models, recolors, relabels or re-policies a bot.
- `admin_bot_remove` refuses the editor assistant; it cannot be removed.
- The page polls `/api/home` and `/api/state`, so a workspace or a bot appears within about two
  seconds. Do not reload anything; say what you did.
- To change the files of the page itself (themes, looks, text), use the `editor` skill, not these tools.
]], { groups = { "admin" } })

-- webchat raises a status table ("not found", "write a name"); the model needs its message.
local function call(fn, ...)
  local ok, res = pcall(fn, ...)
  if not ok then
    error(type(res) == "table" and res.message or tostring(res), 0)
  end
  return res
end

-- Every write first checks the policy and then asks, always, with a kind no level auto-approves.
local function authorize(ctx, question)
  if policy.decide_for(ctx, "manage_canvas", "ask") == "deny" then
    error("policy denies manage_canvas: the canvas cannot be changed here", 0)
  end
  if ctx.turn and ctx.turn.cancelled then error("cancelled", 0) end
  if not ctx.approve or not ctx.approve(util.cap_question(question, MAX_QUESTION), "canvas") then
    error("the user did not authorize the change to the canvas", 0)
  end
  if ctx.turn and ctx.turn.cancelled then error("cancelled", 0) end
end

local function workspace_name(id)
  local w = store.workspace(id)
  return w and util.utf8(w.name or "") or ("#" .. tostring(id))
end

local function project_path(id)
  local p = store.project(id)
  return p and util.utf8(p.path) or ("#" .. tostring(id))
end

local function bot_name(id)
  local b = store.bot(id)
  return b and util.utf8(b.name or "") or ("#" .. tostring(id))
end

tools.register({
  name = "admin_inspect", access = "read", bot = true, web = true,
  description = "Lists the workspaces, projects and bots of the editor with their ids, and says which bot is the editor assistant.",
  run = function(_, ctx)
    if policy.decide_for(ctx, "read_project", "allow") == "deny" then
      error("policy denies read_project: the canvas cannot be inspected here", 0)
    end
    local spaces, by_id = core.json_array(), {}
    for _, w in ipairs(store.workspaces()) do
      local item = { id = w.id, name = util.utf8(w.name or ""), projects = core.json_array(), bots = core.json_array() }
      spaces[#spaces + 1] = item
      by_id[w.id] = item
    end
    for _, p in ipairs(store.placements()) do
      local w = by_id[p.workspace_id]
      if w then table.insert(w.projects, p.project_id) end
    end
    local projects = core.json_array()
    for _, p in ipairs(store.projects()) do
      projects[#projects + 1] = { id = p.id, path = util.utf8(p.path) }
    end
    local links = {}
    for _, l in ipairs(store.bot_links()) do
      links[l.bot_id] = links[l.bot_id] or core.json_array()
      table.insert(links[l.bot_id], l.project_id)
    end
    local bots_out, assistant = core.json_array(), core.null
    for _, b in ipairs(store.bots()) do
      if b.workspace_id == nil then
        assistant = b.id
      elseif by_id[b.workspace_id] then
        table.insert(by_id[b.workspace_id].bots, b.id)
      end
      bots_out[#bots_out + 1] = {
        id = b.id, name = util.utf8(b.name or ""), workspace = b.workspace_id,
        tool_groups = tools.parse_groups(b.tool_groups) or core.json_array(),
        projects = links[b.id] or core.json_array(),
      }
    end
    return core.json_encode({ assistant = assistant, workspaces = spaces, projects = projects, bots = bots_out })
  end,
})

tools.register({
  name = "admin_workspace_create", access = "write", capability = "manage_canvas", bot = true, web = true,
  description = "Creates a workspace. Asks the user first.",
  parameters = {
    name = { type = "string", description = "Name of the workspace" },
  },
  required = { "name" },
  run = function(a, ctx)
    authorize(ctx, ("create the workspace \"%s\""):format(util.utf8(a.name)))
    local res = call(webchat.create_workspace, a.name)
    return ("created the workspace #%d \"%s\""):format(res.id, util.utf8(a.name))
  end,
})

tools.register({
  name = "admin_workspace_rename", access = "write", capability = "manage_canvas", bot = true, web = true,
  description = "Renames a workspace. Asks the user first.",
  parameters = {
    workspace = { type = "integer", description = "Id of the workspace, from admin_inspect" },
    name = { type = "string", description = "New name" },
  },
  required = { "workspace", "name" },
  run = function(a, ctx)
    local old = workspace_name(a.workspace)
    authorize(ctx, ("rename the workspace \"%s\" to \"%s\""):format(old, util.utf8(a.name)))
    call(webchat.rename_workspace, a.workspace, a.name)
    return ("renamed the workspace \"%s\" to \"%s\""):format(old, util.utf8(a.name))
  end,
})

tools.register({
  name = "admin_workspace_remove", access = "write", capability = "manage_canvas", bot = true, web = true,
  description = "Removes a workspace, its canvas and its projects, keeping the conversations. Asks the user first.",
  parameters = {
    workspace = { type = "integer", description = "Id of the workspace, from admin_inspect" },
  },
  required = { "workspace" },
  run = function(a, ctx)
    local name = workspace_name(a.workspace)
    authorize(ctx, ("remove the workspace \"%s\" and its canvas"):format(name))
    call(webchat.remove_workspace, a.workspace)
    return ("removed the workspace \"%s\""):format(name)
  end,
})

tools.register({
  name = "admin_project_add", access = "write", capability = "manage_canvas", bot = true, web = true,
  description = "Adds a directory as a project, in a workspace or in the first that fits. Asks the user first.",
  parameters = {
    path = { type = "string", description = "Full path of the directory" },
    workspace = { type = "integer", description = "Workspace to add it to (default: where it already is, or the first)" },
  },
  required = { "path" },
  run = function(a, ctx)
    local where = a.workspace and ("the workspace \"%s\""):format(workspace_name(a.workspace)) or "a workspace"
    authorize(ctx, ("add the project \"%s\" to %s"):format(util.utf8(a.path), where))
    local res = call(webchat.add_project, a.path, a.workspace)
    return ("added the project #%d \"%s\" to the workspace #%d"):format(res.id, util.utf8(a.path), res.workspace)
  end,
})

tools.register({
  name = "admin_project_remove", access = "write", capability = "manage_canvas", bot = true, web = true,
  description = "Takes a project out of a workspace, keeping its directory and conversations. Asks the user first.",
  parameters = {
    workspace = { type = "integer", description = "Id of the workspace, from admin_inspect" },
    project = { type = "integer", description = "Id of the project, from admin_inspect" },
  },
  required = { "workspace", "project" },
  run = function(a, ctx)
    local path, name = project_path(a.project), workspace_name(a.workspace)
    authorize(ctx, ("remove the project \"%s\" from the workspace \"%s\""):format(path, name))
    call(webchat.remove_project, a.workspace, a.project)
    return ("removed the project \"%s\" from the workspace \"%s\""):format(path, name)
  end,
})

tools.register({
  name = "admin_bot_create", access = "write", capability = "manage_canvas", bot = true, web = true,
  description = "Creates a bot in a workspace. Asks the user first.",
  parameters = {
    workspace = { type = "integer", description = "Id of the workspace, from admin_inspect" },
    name = { type = "string", description = "Name of the bot" },
    policy = { type = "object", description = "Optional capability policy; omit for the default" },
  },
  required = { "workspace", "name" },
  run = function(a, ctx)
    local name = workspace_name(a.workspace)
    authorize(ctx, ("create the bot \"%s\" in the workspace \"%s\""):format(util.utf8(a.name), name))
    local res = call(webchat.create_bot, a.workspace, a.name, a.policy)
    return ("created the bot #%d \"%s\" in the workspace \"%s\""):format(res.id, util.utf8(a.name), name)
  end,
})

tools.register({
  name = "admin_bot_update", access = "write", capability = "manage_canvas", bot = true, web = true,
  description = "Renames a bot, or changes its model, color, label or policy. Soul, memory and looks are changed elsewhere. Asks the user first.",
  parameters = {
    bot = { type = "integer", description = "Id of the bot, from admin_inspect" },
    name = { type = "string", description = "New name" },
    model = { type = "string", description = "Model reference, e.g. \"anthropic/claude\", or \"\" to clear" },
    color = { type = "string", description = "#rrggbb, or \"\" to clear" },
    label = { type = "string", description = "Short label, or \"\" to clear" },
    policy = { type = "object", description = "Capability policy to store" },
    soul = { type = "string", description = "Refused: use the bot's own tools or its page" },
    memory = { type = "string", description = "Refused: use the bot's own tools or its page" },
    style = { type = "string", description = "Refused: the looks of the page are chosen on the bot's page" },
  },
  required = { "bot" },
  run = function(a, ctx)
    if a.style ~= nil then
      error("the look of a bot is chosen on its page; it cannot be set here", 0)
    end
    if a.soul ~= nil or a.memory ~= nil then
      error("the soul and the memory are changed with the bot's own tools, never here", 0)
    end
    local b = { name = a.name, model = a.model, color = a.color, label = a.label }
    if a.policy ~= nil then b.policy = a.policy end
    local changed = {}
    for _, k in ipairs({ "name", "model", "color", "label" }) do
      if b[k] ~= nil then changed[#changed + 1] = k end
    end
    if a.policy ~= nil then changed[#changed + 1] = "policy" end
    if #changed == 0 then error("say what to change: name, model, color, label or policy", 0) end
    local name = bot_name(a.bot)
    authorize(ctx, ("update the bot \"%s\" (%s)"):format(name, table.concat(changed, ", ")))
    call(webchat.update_bot, a.bot, b)
    return ("updated the bot \"%s\" (%s)"):format(name, table.concat(changed, ", "))
  end,
})

tools.register({
  name = "admin_bot_remove", access = "write", capability = "manage_canvas", bot = true, web = true,
  description = "Removes a bot and its links. Refuses the editor assistant. Asks the user first.",
  parameters = {
    bot = { type = "integer", description = "Id of the bot, from admin_inspect" },
  },
  required = { "bot" },
  run = function(a, ctx)
    local b = store.bot(a.bot)
    if not b then error("no such bot: #" .. tostring(a.bot), 0) end
    if not b.workspace then error("the editor assistant cannot be removed", 0) end
    local name = util.utf8(b.name or "")
    authorize(ctx, ("remove the bot \"%s\" and its links"):format(name))
    call(webchat.remove_bot, a.bot)
    return ("removed the bot \"%s\""):format(name)
  end,
})

tools.register({
  name = "admin_bot_link", access = "write", capability = "manage_canvas", bot = true, web = true,
  description = "Connects a bot to a project, or disconnects it. What connects is what the bot can read. Asks the user first.",
  parameters = {
    bot = { type = "integer", description = "Id of the bot, from admin_inspect" },
    project = { type = "integer", description = "Id of the project, from admin_inspect" },
    connected = { type = "boolean", description = "true to connect (default), false to disconnect" },
  },
  required = { "bot", "project" },
  run = function(a, ctx)
    local b = store.bot(a.bot)
    if not b then error("no such bot: #" .. tostring(a.bot), 0) end
    if not store.project(a.project) then error("no such project: #" .. tostring(a.project), 0) end
    local on = a.connected ~= false
    local name, path = bot_name(a.bot), project_path(a.project)
    authorize(ctx, ("%s the bot \"%s\" %s the project \"%s\""):format(
      on and "connect" or "disconnect", name, on and "to" or "from", path))
    if b.workspace ~= nil then
      call(webchat.link_bot, a.bot, a.project, on)
    else
      -- The editor assistant has no workspace, and webchat.link_bot requires a placement: link it here.
      store.link_bot(a.bot, a.project, on)
    end
    return ("%s the bot \"%s\" %s the project \"%s\""):format(on and "connected" or "disconnected", name, on and "to" or "from", path)
  end,
})
