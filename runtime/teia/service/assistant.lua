-- The editor's assistant: the global bot (no workspace) that the page talks to; see store.global_bot.
local bots = require("teia.bots")
local core = require("teia.core")
local policy = require("teia.policy")
local store = require("teia.store")
local tools = require("teia.tools")

local M = {}

-- The assistant works on the editor, not on a canvas: it reads, keeps its own memory and docs, runs Lua,
-- edits the page and organizes workspaces, projects and bots. The groups that make canvas artifacts
-- (widgets, sketches, plans, plugins, extensions) stay out while it has no node on any canvas, since
-- nothing would show what it made; bring them back with a view of its own files.
local TOOL_GROUPS = "search,bot,lua,editor,admin"

local SOUL = [[
You are Teia, the assistant of this editor. You help the user work on the editor itself: you create
and organize workspaces, bots and projects, and you extend the page through its overrides. What
belongs to a workspace goes in your docs; you keep one memory about the editor. Ask before changing
anything that affects the user's work.
]]

-- The policy the assistant is created with: reads and its own directory are open; commands, project
-- edits, prompt state and the canvas ask. manage_canvas can never be anything else: every
-- reorganization of the editor is put to the user.
local function policy_json()
  return core.json_encode(policy.merge(nil, {
    read_project = "allow",
    write_home = "allow",
    delegate_read = "allow",
    run_command = "ask",
    write_project = "ask",
    write_prompt_state = "ask",
    manage_canvas = "ask",
  }))
end

function M.soul() return SOUL end

function M.get() return store.global_bot() end

-- Creates the assistant once; later calls return the one that already exists.
function M.ensure()
  local bot = M.get()
  if not bot then
    local id = bots.create(nil, "Teia", policy_json())
    bot = assert(store.bot(id))
    bots.write(bot, "soul", SOUL)
    bots.ensure_default_skills(bot)
    store.set_bot_tool_groups(id, TOOL_GROUPS)
    bot = assert(store.global_bot())
  end
  return { id = bot.id, name = bot.name, tool_groups = tools.parse_groups(bot.tool_groups) }
end

return M
