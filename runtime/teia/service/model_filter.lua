-- The model filter, an extension: before a worker starts, the user picks its agent, model and effort among those listed
-- for that kind of task. The model that delegates only says the kind. With no filter connected nothing changes.
-- settings = { types = { { name, when, options = { { agent, model, effort? }, ... }, always = index of an option? }, ... } }
local core = require("teia.core")
local effort = require("teia.effort")
local delegation = require("teia.delegation")
local extensions = require("teia.service.extensions")
local store = require("teia.store")
local util = require("teia.util")
local worker = require("teia.worker")

local M = {}
local NAME = "model-filter"
local MAX_TYPES, MAX_NAME, MAX_WHEN, MAX_PROMPT = 8, 40, 200, 1500
local refuse = util.raise

local function text(v, what, max)
  if v == nil or v == core.null then return "" end
  if type(v) ~= "string" then refuse(400, what .. " must be text") end
  v = util.oneline(util.utf8(v), #v + 3):match("^%s*(.-)%s*$")
  if #v > max then refuse(400, ("%s can have up to %d bytes"):format(what, max)) end
  return v
end

-- An option without an effort, as all once were, leaves it to Settings.
local function level_of(o) return type(o.effort) == "string" and o.effort ~= "" and o.effort or nil end
local function same_option(a, b) return a.agent == b.agent and a.model == b.model and level_of(a) == level_of(b) end

-- "Simple change", "simple_change" and "SIMPLE-CHANGE" are the same: small models do not copy it to the letter.
local function same(name) return name:lower():gsub("[%s_-]+", " "):match("^%s*(.-)%s*$") end

local function check(s)
  if type(s) ~= "table" or type(s.types) ~= "table" then refuse(400, "types must be a list") end
  if #s.types > MAX_TYPES then refuse(400, ("up to %d kinds of task"):format(MAX_TYPES)) end
  local out, seen = core.json_array(), {}
  for i, t in ipairs(s.types) do
    if type(t) ~= "table" then refuse(400, "each kind must be an object") end
    local name = text(t.name, "the name of a kind", MAX_NAME)
    if name == "" then refuse(400, "each kind of task needs a name") end
    if seen[same(name)] then refuse(400, ('there are two kinds called "%s"'):format(name)) end
    seen[same(name)] = true
    local list, has = t.options ~= nil and t.options ~= core.null and t.options or {}, {}
    if type(list) ~= "table" then refuse(400, "the options of a kind are a list") end
    local options = core.json_array()
    for j, o in ipairs(list) do
      if type(o) ~= "table" then refuse(400, "each option must be an object") end
      local agent, model = text(o.agent, "the agent", 80), text(o.model, "the model", 200)
      local ok, err = pcall(worker.validate, agent, { prompt = "x", mode = "edit", model = model ~= "" and model or nil })
      if not ok then refuse(400, ("%s: %s"):format(name, type(err) == "table" and err.message or tostring(err))) end
      local level = text(o.effort, "the effort", 32)
      level = level ~= "" and level or nil
      if level then
        local takes, why = effort.accepts(agent, worker.profile(agent), model, level)
        if not takes then refuse(400, ("%s: %s"):format(name, why)) end
      end
      local key = agent .. "\n" .. model .. "\n" .. (level or "")
      if has[key] then refuse(400, ("%s: the same option twice"):format(name)) end
      has[key] = true
      options[j] = { agent = agent, model = model, effort = level }
    end
    local always = t.always ~= core.null and t.always or nil
    if always ~= nil and not options[always] then refuse(400, name .. ": the option always used is not in its list") end
    out[i] = { name = name, when = text(t.when, "when to use a kind", MAX_WHEN), options = options, always = always }
  end
  return { types = out }
end

local function option_label(o)
  local agent = type(o) == "table" and type(o.agent) == "string" and o.agent ~= "" and o.agent or "?"
  local model = type(o) == "table" and type(o.model) == "string" and o.model ~= "" and o.model or "default model"
  local level = type(o) == "table" and level_of(o)
  return agent .. " · " .. model .. (level and " · " .. level or "")
end

local function describe(s)
  local list = type(s) == "table" and type(s.types) == "table" and s.types or {}
  local lines = { ("Kinds (%d):"):format(#list) }
  for i, k in ipairs(list) do
    if type(k) == "table" then
      local name = type(k.name) == "string" and k.name ~= "" and k.name or "(unnamed)"
      lines[#lines + 1] = ("%d. %s"):format(i, name)
      if type(k.when) == "string" and k.when ~= "" then
        lines[#lines + 1] = "   when: " .. k.when
      end
      local opts = type(k.options) == "table" and k.options or {}
      if #opts == 0 then
        lines[#lines + 1] = "   options: (none)"
      else
        lines[#lines + 1] = "   options:"
        for _, o in ipairs(opts) do
          lines[#lines + 1] = "     - " .. option_label(o)
        end
      end
      local always_opt = k.always ~= nil and k.always ~= core.null and opts[k.always]
      lines[#lines + 1] = always_opt and ("   start: ALWAYS " .. option_label(always_opt)) or "   start: ask every time"
    end
  end
  return table.concat(lines, "\n")
end

-- Chat writes may never set 'always', because that skips asking the user who runs the task.
local function check_tool_write(settings)
  settings = check(settings)
  for _, k in ipairs(settings.types) do
    if k.always ~= nil and k.always ~= core.null then
      refuse(400, ("%s: chat cannot set 'always', because it skips the question about who does the task; send the settings without it, and the user can mark 'always use this one' in the answer to the question or in the Model filter form"):format(k.name))
    end
  end
  return settings
end

local function change_note(old_settings, new_settings)
  if type(old_settings) ~= "table" or type(old_settings.types) ~= "table" then return nil end
  local new_always = {}
  if type(new_settings) == "table" and type(new_settings.types) == "table" then
    for _, k in ipairs(new_settings.types) do
      if type(k) == "table" and type(k.name) == "string" and k.always ~= nil and k.always ~= core.null then
        new_always[same(k.name)] = true
      end
    end
  end
  local cleared = {}
  for _, k in ipairs(old_settings.types) do
    if type(k) == "table" and type(k.name) == "string" and k.always ~= nil and k.always ~= core.null then
      local o = type(k.options) == "table" and k.options[k.always]
      if not new_always[same(k.name)] then
        cleared[#cleared + 1] = o and ("%s (%s)"):format(k.name, option_label(o)) or k.name
      end
    end
  end
  if #cleared == 0 then return nil end
  return 'clears "always" on: ' .. table.concat(cleared, ", ")
end

extensions.register({ name = NAME, title = "Model filter", builtin = true, hook = "delegate", check = check, describe = describe,
  tool_write = { check = check_tool_write }, change_note = change_note, workspace = true,
  defaults = function()
    return { types = {
      { name = "Planning", when = "delivers a plan or a decision about what to do; changes no files" },
      { name = "Research", when = "reads or looks for something and reports what it found; changes no files" },
      { name = "Simple change", when = "changes files, few of them, as already described" },
      { name = "Complex change", when = "changes many files, or has to decide how along the way" },
    } }
  end })

local function filled(ext)
  for _, t in ipairs(ext and ext.settings.types or {}) do
    if #t.options > 0 then return ext end
  end
end

-- One of the bot without an effort allows any.
local function lists(ext, option)
  for _, t in ipairs(ext.settings.types) do
    for _, o in ipairs(t.options) do
      if same_option(o, option) or not level_of(o) and o.agent == option.agent and o.model == option.model then return true end
    end
  end
  return false
end

-- What applies to a conversation: { id, types }, or nil. Its own filter, else that of its bot; with both, only
-- what is in the two. With neither, that of its workspace. Each option keeps its place, which `always` refers to.
local function active(ctx)
  if ctx.by_user then return nil end
  local chat = ctx.chat and filled(extensions.of("chat:" .. ctx.chat, NAME))
  local bot = type(ctx.bot) == "table" and filled(extensions.of("bot:" .. ctx.bot.id, NAME))
  local own = chat or bot
  if not own then
    local c = type(ctx.bot) == "table" and ctx.bot or ctx.chat and store.chat(ctx.chat)
    own = c and c.workspace and filled(extensions.of("all:" .. c.workspace, NAME))
  end
  if not own then return nil end
  local types = {}
  for i, t in ipairs(own.settings.types) do
    local options = core.json_array()
    for j, o in ipairs(t.options) do
      if own == bot or not bot or lists(bot, o) then
        options[#options + 1] = { agent = o.agent, model = o.model, effort = level_of(o), always = t.always == j or nil }
      end
    end
    if #options > 0 then types[#types + 1] = { name = t.name, when = t.when, options = options, place = i } end
  end
  return { id = own.id, types = types }
end

local function find_kind(types, name)
  if type(name) ~= "string" then return #types == 1 and types[1] or nil end
  name = same(name)
  for _, t in ipairs(types) do
    if same(t.name) == name then return t end
  end
end

local function find_option(kind, picked)
  for _, o in ipairs(kind.options) do
    if same_option(o, picked) then return o end
  end
end

local function with(t, o)
  local out = {}
  for k, v in pairs(t) do out[k] = v end
  out.agent, out.model, out.effort = o.agent, o.model ~= "" and o.model or nil, o.effort
  return out
end

-- bad: { "task 1 does not say its kind", ... }
local function kind_error(bad, types)
  local names = {}
  for j, t in ipairs(types) do names[j] = ('"%s"%s'):format(t.name, t.when ~= "" and " (" .. t.when .. ")" or "") end
  return ("%s. Decide it yourself from the task and send the same request again, with kind in every task, set to one of: %s"):format(
    table.concat(bad, "; "), table.concat(names, "; "))
end

-- "Always use this one for this kind", said in the answer to a question.
local function remember(id, kind, o)
  local r = store.block(id)
  local meta = r and core.json_decode(r.meta)
  local t = meta and meta.settings.types[kind.place]
  if not t or t.name ~= kind.name then return end -- edited meanwhile
  for j, x in ipairs(t.options) do
    if same_option(x, o) then t.always = j end
  end
  extensions.update(id, { settings = meta.settings })
end

local function choose(tasks, ctx)
  local f = active(ctx)
  if not f then return tasks end
  if #f.types == 0 then
    error("the model filters of this conversation and of its bot have no model in common: ask the user to change one of them", 0)
  end
  -- The kind is up to the model: the user only picks who does the task.
  local kinds_of, bad = {}, {}
  for i, t in ipairs(tasks) do
    if type(t) ~= "table" then error("each task must be an object", 0) end
    kinds_of[i] = find_kind(f.types, t.kind)
    if not kinds_of[i] then
      bad[#bad + 1] = type(t.kind) == "string" and ('task %d: there is no kind "%s"'):format(i, util.oneline(t.kind, 60))
        or ("task %d does not say its kind"):format(i)
    end
  end
  if #bad > 0 then error(kind_error(bad, f.types), 0) end
  local out, asked, view = {}, {}, core.json_array()
  for i, t in ipairs(tasks) do
    local kind = kinds_of[i]
    -- A session goes on with the agent that began it.
    local only = type(t.continue_task) == "number" and delegation.task(t.continue_task, ctx).agent or nil
    -- What is wrong with the request itself is said before asking the user anything.
    local possible, problem = false, nil
    for _, o in ipairs(kind.options) do
      if not possible and (not only or o.agent == only) then
        local ok, err = pcall(delegation.plan, with(t, o), ctx)
        possible, problem = ok, not ok and tostring(err) or nil
      end
    end
    if not possible then
      error(("task %d: %s"):format(i, problem or ("the model filter does not list %s for this kind: start a new task"):format(only)), 0)
    end
    for _, o in ipairs(kind.options) do
      if o.always and (not only or o.agent == only) then out[i] = with(t, o) end
    end
    if not out[i] then
      asked[#asked + 1] = { i = i, only = only }
      local prompt, cut = util.cut(util.utf8(t.prompt), MAX_PROMPT)
      view[#view + 1] = { prompt = prompt, cut = cut or nil, kind = kind.name, only = only,
        mode = t.mode == "edit" and "edit" or nil,
        agent = type(t.agent) == "string" and util.utf8(t.agent) or nil, model = type(t.model) == "string" and util.utf8(t.model) or nil,
        effort = type(t.effort) == "string" and util.utf8(t.effort) or nil }
    end
  end
  if #asked == 0 then return out end

  local function read(answer)
    if type(answer) ~= "table" or #answer ~= #asked then refuse(400, "choose for every task") end
    local picks = {}
    for n, a in ipairs(answer) do
      local kind = type(a) == "table" and type(a.kind) == "string" and find_kind(f.types, a.kind)
      local o = kind and find_option(kind, a)
      if not o or asked[n].only and o.agent ~= asked[n].only then refuse(400, "choose one of the options") end
      picks[n] = { kind = kind, option = o, always = a.always == true }
    end
    return picks
  end
  local kinds = core.json_array()
  for j, k in ipairs(f.types) do
    kinds[j] = { name = k.name, when = k.when, options = k.options }
  end
  local picks = ctx.approve(#asked == 1 and "Who does this task?" or ("Who does these %d tasks?"):format(#asked),
    { form = { view = { type = NAME, kinds = kinds, tasks = view }, read = read } })
  if type(picks) ~= "table" then error("the user did not authorize the workers; none were started", 0) end
  for n, p in ipairs(picks) do
    if p.always then remember(f.id, p.kind, p.option) end
    out[asked[n].i] = with(tasks[asked[n].i], p.option)
  end
  return out
end

-- Registered below future choosers that pick the worker before the model filter.
delegation.register_chooser(NAME, {
  priority = 10,
  active = active,
  kinds = function(ctx)
    local f = active(ctx)
    return f and f.types or nil -- one that cannot be read refuses in choose
  end,
  choose = choose,
})

-- The last word, over the plan itself: whatever got here must be in the list.
delegation.register_gate("model-filter", function(o, ctx)
  if delegation.active_chooser(ctx, true) ~= NAME then return end
  local f = active(ctx)
  if not f then return end
  for _, k in ipairs(f.types) do
    for _, x in ipairs(k.options) do
      if x.agent == o.agent and (x.model == "" or x.model == o.model) and (not x.effort or x.effort == o.asked_effort) then
        o.alone = true -- its own workers would be out of reach
        return
      end
    end
  end
  error(("the model filter does not list %s%s"):format(o.agent, (o.model and " with " .. o.model or "") .. (o.asked_effort and " at effort " .. o.asked_effort or "")), 0)
end)

return M
