-- Capability policies and presets for the four legacy approval levels.
local core = require("teia.core")
local M = {}

M.CAPABILITIES = {
  read_project = true,
  write_project = true,
  run_command = true,
  write_home = true,
  write_prompt_state = true,
  manage_canvas = true,
  delegate_read = true,
  delegate_edit = true,
  delegate_command = true,
  read_outside = true,
}

M.DECISIONS = {
  allow = true,
  ask = true,
  deny = true,
}

M.LEVELS = {
  ask = true,
  edits = true,
  commands = true,
  full = true,
}

-- Bot-orchestrator preset: reads the project and writes in @me/docs/, delegates reads freely,
-- asks for prompt state, edit delegations, and shell-capable delegations, and denies direct repo
-- edits, commands, and outside reads. A preset a bot can choose (see M.presets);
-- it is not applied to any bot by default.
M.BOT_ORCHESTRATOR = {
  read_project = "allow",
  write_project = "deny",
  run_command = "deny",
  write_home = "allow",
  write_prompt_state = "ask",
  manage_canvas = "deny",
  delegate_read = "allow",
  delegate_edit = "ask",
  delegate_command = "ask",
  read_outside = "deny",
}

-- Read-only policy for `teia ask --read-only`: reads the project freely, asks for outside reads,
-- and denies all writes, commands, prompt-state changes, and delegations.
M.READ_ONLY = {
  read_project = "allow",
  write_project = "deny",
  run_command = "deny",
  write_home = "deny",
  write_prompt_state = "deny",
  manage_canvas = "deny",
  delegate_read = "deny",
  delegate_edit = "deny",
  delegate_command = "deny",
  read_outside = "ask",
}

local PRESETS = {
  ask = {
    read_project = "allow",
    write_project = "ask",
    run_command = "ask",
    write_home = "allow",
    write_prompt_state = "ask",
    manage_canvas = "ask",
    delegate_read = "allow",
    delegate_edit = "ask",
    delegate_command = "ask",
    read_outside = "ask",
  },
  edits = {
    read_project = "allow",
    write_project = "allow",
    run_command = "ask",
    write_home = "allow",
    write_prompt_state = "ask",
    manage_canvas = "ask",
    delegate_read = "allow",
    delegate_edit = "allow",
    delegate_command = "ask",
    read_outside = "ask",
  },
  commands = {
    read_project = "allow",
    write_project = "allow",
    run_command = "allow",
    write_home = "allow",
    write_prompt_state = "ask",
    manage_canvas = "ask",
    delegate_read = "allow",
    delegate_edit = "allow",
    delegate_command = "allow",
    read_outside = "ask",
  },
  full = {
    read_project = "allow",
    write_project = "allow",
    run_command = "allow",
    write_home = "allow",
    write_prompt_state = "ask",
    manage_canvas = "ask",
    delegate_read = "allow",
    delegate_edit = "allow",
    delegate_command = "allow",
    -- full used to approve reads outside the project; secrets keep asking
    read_outside = "ask",
  },
}

local function check_cap(capability)
  if not M.CAPABILITIES[capability] then
    error("unknown capability: " .. tostring(capability), 0)
  end
end

local function check_decision(decision, capability)
  if not M.DECISIONS[decision] then
    error(("invalid decision %q for %s"):format(tostring(decision), capability), 0)
  end
  if capability == "write_prompt_state" and decision == "allow" then
    error("write_prompt_state cannot be allow: memory and skills always ask", 0)
  end
  if capability == "manage_canvas" and decision == "allow" then
    error("manage_canvas cannot be allow: workspaces, projects and bots always ask", 0)
  end
end

-- Returns a fresh capability -> decision table for a legacy approval level.
-- Ordered presets for the page, so it never repeats the capability tables. Each policy is a copy.
local PRESET_INFO = {
  { "ask", "Ask", "Reads freely; asks before edits, commands and outside reads." },
  { "edits", "Edits", "Edits the project without asking; asks before commands and outside reads." },
  { "commands", "Commands", "Edits, runs commands and delegates without asking; asks for outside reads and prompt state." },
  { "full", "Full", "Legacy level with the same decisions as Commands." },
}
function M.capability_list()
  return core.json_array({ "read_project", "write_project", "run_command", "write_home", "write_prompt_state",
    "manage_canvas", "delegate_read", "delegate_edit", "delegate_command", "read_outside" })
end

function M.presets()
  local list = {}
  for _, p in ipairs(PRESET_INFO) do
    list[#list + 1] = { id = p[1], label = p[2], description = p[3], policy = M.merge(PRESETS[p[1]]) }
  end
  list[#list + 1] = { id = "orchestrator", label = "Orchestrator",
    description = "Reads and writes its own docs, delegates; no direct project edits or commands.",
    policy = M.merge(M.BOT_ORCHESTRATOR) }
  return core.json_array(list)
end

function M.preset(level)
  if not M.LEVELS[level] then error("unknown approval level: " .. tostring(level), 0) end
  local out = {}
  for cap, decision in pairs(PRESETS[level]) do out[cap] = decision end
  return out
end

-- Resolves capability against rules, defaulting omitted capabilities to "ask".
function M.decide(rules, capability)
  check_cap(capability)
  if rules ~= nil and type(rules) ~= "table" then
    error("policy rules must be a table", 0)
  end
  local decision = rules and rules[capability]
  if decision == nil then return "ask" end
  check_decision(decision, capability)
  return decision
end

-- Kinds of question (see ctx.approve) that each approval level answers by itself. A question of any
-- other kind, or of none, is always asked.
local AUTO_KINDS = {
  edits = { edit = true },
  commands = { edit = true, cmd = true },
  full = { edit = true, cmd = true, read = true },
}

function M.auto_approves(level, kind)
  local allowed = AUTO_KINDS[level]
  return type(kind) == "string" and allowed ~= nil and allowed[kind] == true
end

-- What the rules say of an agent's question: kind is "edit", "cmd" or "read"; outside: of the project.
-- Returns the decision and the capability that made it.
function M.decide_question(rules, kind, outside)
  if kind == "edit" then
    local d = M.decide(rules, "write_project")
    if d == "deny" then return "deny", "write_project" end
    if outside then
      local out = M.decide(rules, "read_outside")
      if out == "deny" then return "deny", "read_outside" end
      if d == "ask" or out == "ask" then return "ask", "read_outside" end
      return "allow", "write_project"
    end
    return d, "write_project"
  elseif kind == "cmd" then
    return M.decide(rules, "run_command"), "run_command"
  elseif kind == "read" then
    local cap = outside and "read_outside" or "read_project"
    return M.decide(rules, cap), cap
  end
  return "ask", "policy"
end

-- A conversation that cannot edit the project itself but may have others do it.
function M.orchestrates(rules)
  return rules ~= nil and M.decide(rules, "write_project") == "deny" and M.decide(rules, "delegate_edit") ~= "deny"
end

-- Returns the policy table attached to ctx (directly or via ctx.turn), or nil.
function M.for_ctx(ctx)
  if not ctx then return nil end
  if ctx.policy ~= nil then return ctx.policy end
  if type(ctx.turn) == "table" and ctx.turn.policy ~= nil then return ctx.turn.policy end
  return nil
end

-- Resolves capability against ctx.policy (or ctx.turn.policy), or returns default ("allow") when none is attached.
function M.decide_for(ctx, capability, default)
  check_cap(capability)
  local rules = M.for_ctx(ctx)
  if rules == nil then
    if default ~= nil then check_decision(default, capability) end
    return default or "allow"
  end
  return M.decide(rules, capability)
end

-- Returns a new rule table with overrides applied on top of base.
function M.merge(base, overrides)
  if base ~= nil and type(base) ~= "table" then error("base policy must be a table", 0) end
  if overrides ~= nil and type(overrides) ~= "table" then error("policy overrides must be a table", 0) end
  local out = {}
  if base then
    for cap, decision in pairs(base) do
      check_cap(cap)
      check_decision(decision, cap)
      out[cap] = decision
    end
  end
  if overrides then
    for cap, decision in pairs(overrides) do
      check_cap(cap)
      check_decision(decision, cap)
      out[cap] = decision
    end
  end
  return out
end

-- Resolves a normalized policy table with precedence request > chat > bot, or nil when none is set.
function M.resolve(inputs)
  if not inputs then return nil end
  if inputs.request ~= nil and inputs.request ~= core.null then
    return M.merge(nil, inputs.request)
  end
  local chat = inputs.chat
  if chat ~= nil and chat ~= core.null and chat ~= "" then
    local decoded = chat
    if type(chat) == "string" then
      local ok, res = pcall(core.json_decode, chat)
      if not ok then
        error(("chat has an invalid stored policy: %s"):format(tostring(res)), 0)
      end
      decoded = res
    end
    if type(decoded) ~= "table" then
      error("chat has an invalid stored policy: policy must be a table", 0)
    end
    return M.merge(nil, decoded)
  end
  local bot = inputs.bot
  if bot == nil or bot == core.null or bot == "" then return nil end
  local label = (type(inputs.bot_name) == "string" and inputs.bot_name ~= "") and ("bot " .. inputs.bot_name) or "bot"
  local decoded = bot
  if type(bot) == "string" then
    local ok, res = pcall(core.json_decode, bot)
    if not ok then
      error(("%s has an invalid stored policy: %s"):format(label, tostring(res)), 0)
    end
    decoded = res
  end
  if type(decoded) ~= "table" then
    error(("%s has an invalid stored policy: policy must be a table"):format(label), 0)
  end
  local ok, merged = pcall(M.merge, nil, decoded)
  if not ok then
    error(("%s has an invalid stored policy: %s"):format(label, tostring(merged)), 0)
  end
  return merged
end

return M
