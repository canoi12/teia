-- Third-party delegation rules contributed by approved plugins. An approved plugin with `rules` in its
-- manifest registers one extension type per rule, `<plugin>/<rule>`, that the user connects on the canvas like
-- any other extension. When a worker is about to start, the active rule types of this conversation, of its bot
-- and of the whole workspace run in the sandbox and may refuse it. A rule is advice, not an authority: the
-- policy, the questions and the cwd checks of delegation.lua still decide after it, and the check may only refuse.
local core = require("teia.core")
local delegation = require("teia.delegation")
local effort = require("teia.effort")
local extensions = require("teia.service.extensions")
local runlua = require("teia.runlua")
local store = require("teia.store")
local tools = require("teia.tools")
local util = require("teia.util")
local worker = require("teia.worker")

local M = {}

local MAX_INSTANCES = 4
local RULE_TIMEOUT = 2
local MAX_TEXT = 2000
local MAX_ITEMS = 200
local MAX_REASON = 200
local MAX_NOTE = 200
local MAX_QUESTION = 400
local MAX_ASK_OPTIONS = 12
local MAX_OPTION_LABEL = 120

local by_plugin = {} -- plugin id -> list of type names it registered
local registered = {} -- type name -> { plugin, rule, checksum, run }
local check_on = { delegate = false, tool_call = false }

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

-- The settings of a type start from the defaults the manifest declares, one fresh copy each time.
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
    if f.type == "text" then
      if type(v) ~= "string" then util.raise(400, ("%s must be text"):format(f.key)) end
      if #v > MAX_TEXT then util.raise(400, ("%s can have up to %d bytes"):format(f.key, MAX_TEXT)) end
      out[f.key] = util.utf8(v)
    elseif f.type == "boolean" then
      if type(v) ~= "boolean" then util.raise(400, ("%s must be true or false"):format(f.key)) end
      out[f.key] = v
    elseif f.type == "number" then
      if type(v) ~= "number" or v ~= v or v == math.huge or v == -math.huge then
        util.raise(400, ("%s must be a number"):format(f.key))
      end
      out[f.key] = v
    elseif f.type == "select" then
      local found = false
      for _, o in ipairs(f.options) do if o == v then found = true end end
      if not found then util.raise(400, ("%s must be one of: %s"):format(f.key, table.concat(f.options, ", "))) end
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
      elseif f.type == "text" then
        shown = (type(v) == "string" and v ~= "") and util.oneline(v, 120) or "(empty)"
      else
        shown = util.oneline(tostring(v), 120)
      end
      lines[#lines + 1] = ("%s: %s"):format(f.label or f.key, shown)
    end
    return #lines > 0 and (title .. "\n" .. table.concat(lines, "\n")) or title
  end
end

local function register_type(name, info)
  local r = info.run
  extensions.register({
    name = name,
    title = r.title,
    plugin = info.plugin,
    builtin = false,
    hook = r.on,
    workspace = true,
    fields = r.settings,
    defaults = function() return defaults_of(r.settings) end,
    check = function(s) return check_settings(r.settings, s) end,
    describe = describe_settings(r.title, r.settings),
  })
end

-- Where a plan stands: the bot, the conversation and the workspace of ctx, when known.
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

-- Every active instance of every approved rule type for this event that applies here, one per target. An instance
-- that is off is skipped; one that cannot be read is carried as broken, so it refuses instead of looking like no rule.
local function active_instances(ctx, event)
  local bot_id, chat_id, workspace_id = scope_of(ctx)
  local parents = {}
  if chat_id then parents[#parents + 1] = "chat:" .. chat_id end
  if bot_id then parents[#parents + 1] = "bot:" .. bot_id end
  if workspace_id then parents[#parents + 1] = "all:" .. workspace_id end
  local list = {}
  for name, info in pairs(registered) do
    if info.run.on == event then
      for _, pk in ipairs(parents) do
        local ok, inst = pcall(extensions.of, pk, name)
        if not ok then
          list[#list + 1] = { type = name, broken = true, why = type(inst) == "table" and inst.message or tostring(inst) }
        elseif inst then
          list[#list + 1] = { id = inst.id, type = name, settings = inst.settings }
        end
      end
    end
  end
  table.sort(list, function(a, b)
    if a.type ~= b.type then return a.type < b.type end
    return (a.id or 0) < (b.id or 0)
  end)
  return list, bot_id, chat_id, workspace_id
end

local function has_perm(perms, perm)
  for _, p in ipairs(perms or {}) do
    if p == perm then return true end
  end
  return false
end

local function resolve_worker_patch(o, patch, require_any)
  if type(patch) ~= "table" then error("worker must be an object", 0) end
  local any = false
  for k, v in pairs(patch) do
    if k ~= "agent" and k ~= "model" and k ~= "effort" then
      error(("unknown worker key %q"):format(tostring(k)), 0)
    end
    if type(v) ~= "string" then
      error(("worker.%s must be a string"):format(k), 0)
    end
    any = true
  end
  if require_any and not any then
    error("worker must set at least one of agent, model, effort", 0)
  end
  local agent = (patch.agent and patch.agent ~= "") and patch.agent or o.agent
  local model = o.model
  if patch.model ~= nil then model = patch.model ~= "" and patch.model or nil end
  local eff = o.effort
  if patch.effort ~= nil then eff = patch.effort ~= "" and patch.effort or nil end
  worker.validate(agent, { prompt = o.prompt or "x", mode = o.mode, model = model })
  if eff then
    local takes, why = effort.accepts(agent, worker.profile(agent), model or "", eff)
    if not takes then error(why, 0) end
  end
  return agent, model, eff, patch.effort ~= nil
end

local function apply_worker_patch(o, patch, require_any)
  local agent, model, eff, set_effort = resolve_worker_patch(o, patch, require_any)
  o.agent = agent
  o.model = model
  o.effort = eff
  if set_effort then o.asked_effort = eff ~= nil or nil end
end

local function validate_ask(o, decoded)
  local q = decoded.question
  if type(q) ~= "string" or not q:match("%S") or #q > MAX_QUESTION then
    error(("question must be a non-empty string up to %d bytes"):format(MAX_QUESTION), 0)
  end
  local opts = decoded.options
  if not is_list(opts) or #opts < 1 or #opts > MAX_ASK_OPTIONS then
    error(("options must be a list of 1 to %d entries"):format(MAX_ASK_OPTIONS), 0)
  end
  local patches = {}
  for i, opt in ipairs(opts) do
    if type(opt) ~= "table" then error(("option %d must be an object"):format(i), 0) end
    if type(opt.label) ~= "string" or not opt.label:match("%S") or #opt.label > MAX_OPTION_LABEL then
      error(("option %d: label must be a non-empty string up to %d bytes"):format(i, MAX_OPTION_LABEL), 0)
    end
    local patch = {}
    for k, v in pairs(opt) do
      if k ~= "label" and k ~= "agent" and k ~= "model" and k ~= "effort" then
        error(("option %d: unknown key %q"):format(i, tostring(k)), 0)
      end
      if k ~= "label" then patch[k] = v end
    end
    resolve_worker_patch(o, patch, false)
    patches[i] = patch
  end
  local def = decoded.default
  if def ~= nil then
    if type(def) ~= "number" or def < 1 or def > #opts or def ~= math.floor(def) then
      error(("default must be an integer between 1 and %d"):format(#opts), 0)
    end
  end
  return q, opts, patches, def
end

-- The answer of one rule: nil lets the action through; a string is the refusal told to the model and the user.
local function judge(inst, r, what, opts)
  if not r.ok then
    return ("plugin rule %s (#%d) failed: %s; turn it off on the canvas or fix the plugin"):format(
      inst.type, inst.id, util.oneline(util.utf8(tostring(r.error or "unknown error")), 160))
  end
  local decoded = type(r.value) == "string" and core.json_decode(r.value) or nil
  if type(decoded) ~= "table" then
    return ("plugin rule %s (#%d) gave no answer; expected { decision = \"allow\" } or { decision = \"deny\", reason = \"...\" }; turn it off on the canvas or fix it"):format(
      inst.type, inst.id)
  end
  local decision = decoded.decision
  if decision == "allow" then return nil end
  if decision == "deny" then
    local reason = decoded.reason
    if type(reason) ~= "string" or reason:match("^%s*$") then
      return ("plugin rule %s (#%d) refused %s without a reason"):format(inst.type, inst.id, what)
    end
    return ("plugin rule %s (#%d) refused %s: %s"):format(inst.type, inst.id, what, util.oneline(util.utf8(reason), MAX_REASON))
  end
  if decision == "rewrite" then
    if not (opts and opts.event == "delegate" and opts.allow_rewrite) then
      return ("plugin rule %s (#%d) answered \"rewrite\" without permission \"delegate.rewrite\""):format(inst.type, inst.id)
    end
    if decoded.note ~= nil and (type(decoded.note) ~= "string" or #decoded.note > MAX_NOTE) then
      return ("plugin rule %s (#%d) invalid rewrite note"):format(inst.type, inst.id)
    end
    local ok, err = pcall(apply_worker_patch, opts.payload, decoded.worker, true)
    if not ok then
      return ("plugin rule %s (#%d) invalid rewrite: %s"):format(
        inst.type, inst.id, util.oneline(util.utf8(type(err) == "table" and err.message or tostring(err)), MAX_REASON))
    end
    if type(decoded.note) == "string" and decoded.note:match("%S") and opts.ctx and opts.ctx.notify then
      opts.ctx.notify(("! %s (#%d): %s"):format(inst.type, inst.id, util.oneline(util.utf8(decoded.note), MAX_NOTE)))
    end
    return nil
  end
  if decision == "ask" then
    if not (opts and opts.event == "delegate" and opts.allow_rewrite) then
      return ("plugin rule %s (#%d) answered \"ask\" without permission \"delegate.rewrite\""):format(inst.type, inst.id)
    end
    local ok, q, ask_opts, patches, def = pcall(validate_ask, opts.payload, decoded)
    if not ok then
      return ("plugin rule %s (#%d) invalid ask: %s"):format(
        inst.type, inst.id, util.oneline(util.utf8(type(q) == "table" and q.message or tostring(q)), MAX_REASON))
    end
    if not (opts.ctx and opts.ctx.approve) then
      return ("plugin rule %s (#%d) requires user choice (no interactive approval available)"):format(inst.type, inst.id)
    end
    local ui_options = {}
    for i, opt in ipairs(ask_opts) do
      ui_options[i] = {
        id = tostring(i),
        label = util.oneline(util.utf8(opt.label), MAX_OPTION_LABEL),
        kind = "allow_once",
        default = (def == i) or nil,
      }
    end
    ui_options[#ui_options + 1] = { id = "cancel", label = "Cancel", kind = "reject_once" }
    local chosen = opts.ctx.approve(util.utf8(q), ui_options)
    if not chosen or chosen == "cancel" then
      return ("the user did not authorize plugin rule %s (#%d)"):format(inst.type, inst.id)
    end
    local pick_idx
    if chosen == true then
      pick_idx = def or 1
    elseif type(chosen) == "string" then
      for i = 1, #ask_opts do
        if tostring(i) == chosen then pick_idx = i; break end
      end
    end
    if not pick_idx then
      return ("the user did not authorize plugin rule %s (#%d)"):format(inst.type, inst.id)
    end
    local pok, perr = pcall(apply_worker_patch, opts.payload, patches[pick_idx], false)
    if not pok then
      return ("plugin rule %s (#%d) invalid choice: %s"):format(
        inst.type, inst.id, util.oneline(util.utf8(type(perr) == "table" and perr.message or tostring(perr)), MAX_REASON))
    end
    return nil
  end
  return ("plugin rule %s (#%d) answered %q; expected { decision = \"allow\" } or { decision = \"deny\", reason = \"...\" }"):format(
    inst.type, inst.id, util.oneline(tostring(decision), 40))
end

-- Reads the rule again from the plugin and runs it in the sandbox, pure and with a short timeout. A plugin
-- that is no longer approved at the same checksum is refused: a rule that cannot be read never looks like none.
local function run_one(inst, event, payload, what, ctx, bot_id, chat_id, workspace_id)
  if inst.broken then
    return ("plugin rule %s cannot be read here; turn it off on the canvas or review the plugin again"):format(inst.type)
  end
  local info = registered[inst.type]
  if not info then return nil end
  local plugins = require("teia.service.plugins")
  local ok, mod = pcall(plugins.rules, info.plugin)
  if not ok then
    -- A plugin that cannot be read is a plugin that is no longer approved here: drop what it registered
    -- now, as a package tool does, so a stale skill, tool or rule type does not outlive the refusal.
    pcall(plugins.sync)
    return ("plugin rule %s (#%d) cannot be checked; turn it off on the canvas or fix the plugin"):format(inst.type, inst.id)
  end
  if not mod or mod.state ~= "approved" or mod.checksum ~= info.checksum then
    -- rereads the plugin without syncing on purpose; the refusal must still drop what it registered.
    pcall(plugins.sync)
    return ("plugin rule %s (#%d) is no longer approved at the reviewed version; turn it off on the canvas, or review and approve the plugin again"):format(inst.type, inst.id)
  end
  local rule
  for _, r in ipairs(mod.rules) do if r.id == info.rule then rule = r end end
  if not rule then
    pcall(plugins.sync)
    return ("plugin rule %s (#%d) is no longer in the plugin; turn it off on the canvas"):format(inst.type, inst.id)
  end
  local args = {
    api = 1,
    event = event,
    settings = inst.settings,
    context = { bot = bot_id, chat = chat_id, workspace = workspace_id, by_user = ctx.by_user == true },
  }
  if event == "delegate" then
    args.worker = {
      agent = payload.agent, model = payload.model, effort = payload.effort,
      mode = payload.mode, cwd = payload.cwd, prompt = payload.prompt,
    }
  else
    args.tool = { name = payload.name, args = payload.args }
  end
  local r = runlua.run({
    code = rule.code,
    args = args,
    allow = {},
    timeout = RULE_TIMEOUT,
  }, ctx)
  return judge(inst, r, what, {
    event = event,
    payload = payload,
    allow_rewrite = event == "delegate" and has_perm(mod.permissions, "delegate.rewrite"),
    ctx = ctx,
  })
end

local function check(o, ctx)
  local list, bot_id, chat_id, workspace_id = active_instances(ctx, "delegate")
  if #list == 0 then return end
  o.alone = true -- its own workers would be out of reach of the rules
  if #list > MAX_INSTANCES then
    error(("too many plugin rules apply here (%d, at most %d run); turn some of them off on the canvas"):format(#list, MAX_INSTANCES), 0)
  end
  -- Rules with delegate.rewrite run first so deny-only rules always inspect the final rewritten worker.
  local plugins = require("teia.service.plugins")
  local ordered, others, perm_cache = {}, {}, {}
  for _, inst in ipairs(list) do
    local info = registered[inst.type]
    local can_rewrite = false
    if info then
      if perm_cache[info.plugin] == nil then
        local ok, mod = pcall(plugins.rules, info.plugin)
        perm_cache[info.plugin] = ok and mod and has_perm(mod.permissions, "delegate.rewrite") or false
      end
      can_rewrite = perm_cache[info.plugin]
    end
    if can_rewrite then
      ordered[#ordered + 1] = inst
    else
      others[#others + 1] = inst
    end
  end
  for _, inst in ipairs(others) do ordered[#ordered + 1] = inst end
  for _, inst in ipairs(ordered) do
    local why = run_one(inst, "delegate", o, "the worker", ctx, bot_id, chat_id, workspace_id)
    if why then error(why, 0) end
  end
end

local function check_tool(tool_name, tool_args, ctx)
  local bot_id, chat_id, workspace_id = scope_of(ctx)
  if not chat_id and not bot_id and not workspace_id then return end
  local list = active_instances(ctx, "tool_call")
  if #list == 0 then return end
  if #list > MAX_INSTANCES then
    error(("too many plugin rules apply here (%d, at most %d run); turn some of them off on the canvas"):format(#list, MAX_INSTANCES), 0)
  end
  local what = "tool " .. tostring(tool_name)
  local payload = { name = tool_name, args = tool_args }
  for _, inst in ipairs(list) do
    local why = run_one(inst, "tool_call", payload, what, ctx, bot_id, chat_id, workspace_id)
    if why then error(why, 0) end
  end
end

local function sync_check()
  local any_delegate, any_tool = false, false
  for _, info in pairs(registered) do
    if info.run.on == "delegate" then any_delegate = true
    elseif info.run.on == "tool_call" then any_tool = true end
  end
  if any_delegate and not check_on.delegate then
    delegation.register_check("plugins", check)
    check_on.delegate = true
  elseif not any_delegate and check_on.delegate then
    delegation.unregister_check("plugins")
    check_on.delegate = false
  end
  if any_tool and not check_on.tool_call then
    tools.register_check("plugins", check_tool)
    check_on.tool_call = true
  elseif not any_tool and check_on.tool_call then
    tools.unregister_check("plugins")
    check_on.tool_call = false
  end
end

-- One plugin: register its rule types while it is approved, drop them otherwise.
function M.sync_one(e)
  local prev = by_plugin[e.id] or {}
  local fresh, names = {}, {}
  if e.state == "approved" and e.rule_list then
    for _, r in ipairs(e.rule_list) do
      local name = e.id .. "/" .. r.id
      names[#names + 1] = name
      fresh[name] = { plugin = e.id, rule = r.id, checksum = e.checksum, run = r }
    end
  end
  for _, name in ipairs(prev) do
    if not fresh[name] then
      if extensions.spec(name) then extensions.unregister(name) end
      registered[name] = nil
    end
  end
  for _, name in ipairs(names) do
    if extensions.spec(name) then extensions.unregister(name) end
    register_type(name, fresh[name])
    registered[name] = fresh[name]
  end
  by_plugin[e.id] = names
  sync_check()
end

-- The whole set: drop the types of plugins that are gone, then keep the check in step.
function M.prune(entries)
  local keep = {}
  for _, e in ipairs(entries) do keep[e.id] = true end
  for id in pairs(by_plugin) do
    if not keep[id] then M.sync_one({ id = id }) end
  end
  sync_check()
end

return M
