-- Built-in guardrails: flow controls and safety rules for worker delegations and tool calls.
-- Registered as built-in extension types under plugin "guardrails", connected on the canvas to a chat, bot, or workspace.
local core = require("teia.core")
local delegation = require("teia.delegation")
local extensions = require("teia.service.extensions")
local store = require("teia.store")
local tools = require("teia.tools")
local util = require("teia.util")

local M = {}

local MAX_TEXT = 2000
local MAX_ITEMS = 200

local function is_list(t)
  if type(t) ~= "table" then return false end
  local n = 0
  for _ in pairs(t) do n = n + 1 end
  return n == #t
end

local function copy_list(t)
  local out = core.json_array()
  for i, v in ipairs(t) do out[i] = v end
  return out
end

local function defaults_of(fields)
  local out = {}
  for _, f in ipairs(fields) do
    out[f.key] = f.type == "list" and copy_list(f.default) or f.default
  end
  return out
end

local function check_settings(fields, s)
  if s == nil or s == core.null then s = {} end
  if type(s) ~= "table" then util.raise(400, "settings must be an object") end
  local known = {}
  for _, f in ipairs(fields) do known[f.key] = f end
  for k in pairs(s) do
    if not known[k] then util.raise(400, ("unknown setting %q"):format(tostring(k))) end
  end
  local out = {}
  for _, f in ipairs(fields) do
    local v = s[f.key]
    if v == nil or v == core.null then util.raise(400, ("settings is missing %q"):format(f.key)) end
    if f.type == "boolean" then
      if type(v) ~= "boolean" then util.raise(400, ("%s must be true or false"):format(f.key)) end
      out[f.key] = v
    elseif f.type == "number" then
      if type(v) ~= "number" or v ~= v or v == math.huge or v == -math.huge then
        util.raise(400, ("%s must be a number"):format(f.key))
      end
      out[f.key] = v
    else -- list
      if not is_list(v) then util.raise(400, ("%s must be a list"):format(f.key)) end
      if #v > MAX_ITEMS then util.raise(400, ("%s can have up to %d items"):format(f.key, MAX_ITEMS)) end
      local arr = core.json_array()
      for j, item in ipairs(v) do
        if type(item) ~= "string" then util.raise(400, ("%s items must be text"):format(f.key)) end
        if #item > MAX_TEXT then util.raise(400, ("%s items can have up to %d bytes"):format(f.key, MAX_TEXT)) end
        arr[j] = util.utf8(item)
      end
      out[f.key] = arr
    end
  end
  return out
end

local function describe_settings(title, fields)
  return function(s)
    if type(s) ~= "table" then s = defaults_of(fields) end
    local lines = {}
    for _, f in ipairs(fields) do
      local v = s[f.key]
      if v == nil or v == core.null then v = f.default end
      local shown
      if f.type == "list" then
        shown = is_list(v) and #v > 0 and table.concat(v, ", ") or "(empty)"
      elseif f.type == "boolean" then
        shown = v and "yes" or "no"
      else
        shown = util.oneline(tostring(v), 120)
      end
      lines[#lines + 1] = ("%s: %s"):format(f.label or f.key, shown)
    end
    return #lines > 0 and (title .. "\n" .. table.concat(lines, "\n")) or title
  end
end

local function norm_path(p)
  if type(p) ~= "string" then return "" end
  local s = p
  while s:sub(1, 2) == "./" or s:sub(1, 1) == "/" do
    if s:sub(1, 2) == "./" then s = s:sub(3) else s = s:sub(2) end
  end
  return s:lower()
end

local function eval_model_guard(id, s, o)
  local agent = type(o.agent) == "string" and o.agent:lower() or ""
  for _, pat in ipairs(s.blocked_agents or {}) do
    local p = type(pat) == "string" and pat:match("^%s*(.-)%s*$"):lower() or ""
    if p ~= "" and agent == p then
      return ("guardrail model-guard (#%d) blocked agent %q"):format(id, tostring(o.agent or ""))
    end
  end
  local model = type(o.model) == "string" and o.model:lower() or ""
  if model ~= "" then
    for _, pat in ipairs(s.blocked_models or {}) do
      local p = type(pat) == "string" and pat:lower() or ""
      if p ~= "" and model:find(p, 1, true) then
        return ("guardrail model-guard (#%d) blocked model %q (matched %q)"):format(id, o.model, pat)
      end
    end
  end
  if o.mode ~= "read" then
    for _, pat in ipairs(s.read_only_agents or {}) do
      local p = type(pat) == "string" and pat:match("^%s*(.-)%s*$"):lower() or ""
      if p ~= "" and agent == p then
        return ("guardrail model-guard (#%d) allows %q only in read mode"):format(id, tostring(o.agent or ""))
      end
    end
  end
  return nil
end

local function eval_prompt_gate(id, s, o)
  if s.edit_only and o.mode == "read" then return nil end
  local min_chars = type(s.min_chars) == "number" and s.min_chars or 0
  if min_chars > 0 then
    local trimmed = tostring(o.prompt or ""):match("^%s*(.-)%s*$")
    if #trimmed < min_chars then
      return ("guardrail prompt-gate (#%d) requires a prompt of at least %s characters; provide a self-contained task description"):format(
        id, tostring(min_chars))
    end
  end
  return nil
end

local function eval_protected_paths(id, s, tool_name, args)
  local applies = tool_name == "edit_file" or tool_name == "write_file"
    or (tool_name == "read_file" and s.block_read == true)
  if not applies then return nil end
  local raw = type(args) == "table" and args.path or nil
  local path = norm_path(raw)
  if path == "" then return nil end
  for _, pat in ipairs(s.paths or {}) do
    local np = norm_path(pat)
    if np ~= "" then
      if path == np or path:sub(1, #np) == np or path:find("/" .. np, 1, true) then
        return ("guardrail protected-paths (#%d) blocked %s on protected path %q (matched %q)"):format(
          id, tostring(tool_name), tostring(raw), tostring(pat))
      end
    end
  end
  return nil
end

local function eval_command_safety(id, s, tool_name, args)
  if tool_name ~= "run_command" then return nil end
  local raw = type(args) == "table" and (args.command or args.cmd) or nil
  if type(raw) ~= "string" then return nil end
  local cmd = raw:lower()
  for _, pat in ipairs(s.blocked_patterns or {}) do
    if type(pat) == "string" and pat ~= "" then
      if cmd:find(pat:lower(), 1, true) then
        return ("guardrail command-safety (#%d) blocked command matching %q"):format(id, pat)
      end
    end
  end
  return nil
end

local RULES = {
  {
    name = "guardrails/model-guard",
    title = "Model guard",
    hook = "delegate",
    fields = {
      { key = "blocked_models", type = "list", label = "Blocked model patterns", default = {} },
      { key = "blocked_agents", type = "list", label = "Blocked agents", default = {} },
      { key = "read_only_agents", type = "list", label = "Read-only agents (forbid edit mode)", default = {} },
    },
    eval = eval_model_guard,
  },
  {
    name = "guardrails/protected-paths",
    title = "Protected paths",
    hook = "tool_call",
    fields = {
      { key = "paths", type = "list", label = "Protected path prefixes", default = { "third_party/", ".env" } },
      { key = "block_read", type = "boolean", label = "Also block reading these paths", default = false },
    },
    eval = eval_protected_paths,
  },
  {
    name = "guardrails/command-safety",
    title = "Command safety",
    hook = "tool_call",
    fields = {
      { key = "blocked_patterns", type = "list", label = "Blocked command patterns",
        default = { "rm -rf", "git push --force", "git push -f", "git reset --hard", "sudo " } },
    },
    eval = eval_command_safety,
  },
  {
    name = "guardrails/prompt-gate",
    title = "Prompt gate",
    hook = "delegate",
    fields = {
      { key = "min_chars", type = "number", label = "Minimum prompt length (chars)", default = 40 },
      { key = "edit_only", type = "boolean", label = "Apply only to edit workers", default = true },
    },
    eval = eval_prompt_gate,
  },
}

local BY_NAME = {}
for _, r in ipairs(RULES) do
  BY_NAME[r.name] = r
  extensions.register({
    name = r.name,
    title = r.title,
    plugin = "guardrails",
    builtin = true,
    hook = r.hook,
    workspace = true,
    fields = r.fields,
    defaults = function() return defaults_of(r.fields) end,
    check = function(s) return check_settings(r.fields, s) end,
    describe = describe_settings(r.title, r.fields),
  })
end

local function scope_of(ctx)
  local bot_id = type(ctx.bot) == "table" and ctx.bot.id or nil
  local chat_id = type(ctx.chat) == "number" and ctx.chat or nil
  local workspace_id = type(ctx.bot) == "table" and ctx.bot.workspace or nil
  if not workspace_id and chat_id then
    local c = store.chat(chat_id)
    workspace_id = c and c.workspace or nil
  end
  return bot_id, chat_id, workspace_id
end

local function active_instances(ctx, event)
  local bot_id, chat_id, workspace_id = scope_of(ctx)
  if not chat_id and not bot_id and not workspace_id then return {} end
  local parents = {}
  if chat_id then parents[#parents + 1] = "chat:" .. chat_id end
  if bot_id then parents[#parents + 1] = "bot:" .. bot_id end
  if workspace_id then parents[#parents + 1] = "all:" .. workspace_id end
  local list = {}
  for _, pk in ipairs(parents) do
    for _, r in ipairs(store.extensions_of(pk)) do
      local meta = r.meta and core.json_decode(r.meta)
      if type(meta) ~= "table" or type(meta.type) ~= "string" then
        error(("guardrail (#%d) has unreadable settings; turn it off on the canvas or fix it"):format(r.id), 0)
      end
      if meta.off ~= true then
        local spec = BY_NAME[meta.type]
        if spec and spec.hook == event then
          if type(meta.settings) ~= "table" then
            error(("guardrail %s (#%d) has unreadable settings; turn it off on the canvas or fix it"):format(meta.type, r.id), 0)
          end
          list[#list + 1] = { id = r.id, spec = spec, settings = meta.settings }
        end
      end
    end
  end
  table.sort(list, function(a, b)
    if a.spec.name ~= b.spec.name then return a.spec.name < b.spec.name end
    return a.id < b.id
  end)
  return list
end

local function check_delegate(o, ctx)
  local list = active_instances(ctx, "delegate")
  if #list == 0 then return end
  o.alone = true
  for _, inst in ipairs(list) do
    local why = inst.spec.eval(inst.id, inst.settings, o)
    if why then error(why, 0) end
  end
end

local GUARDED_TOOLS = {
  edit_file = true,
  write_file = true,
  read_file = true,
  run_command = true,
}

local function check_tool(tool_name, tool_args, ctx)
  if not GUARDED_TOOLS[tool_name] then return end
  local list = active_instances(ctx, "tool_call")
  if #list == 0 then return end
  for _, inst in ipairs(list) do
    local why = inst.spec.eval(inst.id, inst.settings, tool_name, tool_args)
    if why then error(why, 0) end
  end
end

delegation.register_check("guardrails", check_delegate)
tools.register_check("guardrails", check_tool)

return M
