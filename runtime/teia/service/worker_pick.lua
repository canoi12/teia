-- The worker picker, an extension: before a worker starts, the user picks its agent, model, effort and ACP mode
-- for each kind of task, from recent choices or by assembling one. The model that delegates only says the kind.
-- settings = { types = { { name, when, always? = { agent, model, effort?, acp? } }, ... } }
local core = require("teia.core")
local effort = require("teia.effort")
local delegation = require("teia.delegation")
local extensions = require("teia.service.extensions")
local store = require("teia.store")
local util = require("teia.util")
local worker = require("teia.worker")

local M = {}
local NAME = "worker-pick"
local RECENT_KEY = "worker-pick-recent"
local MAX_TYPES, MAX_NAME, MAX_WHEN, MAX_PROMPT = 12, 40, 200, 1500
local MAX_RECENT, MAX_RECENT_KINDS = 8, 64
local FAILED = { failed = true, timeout = true, idle_timeout = true, output_limit = true }
local refuse = util.raise

local function text(v, what, max)
  if v == nil or v == core.null then return "" end
  if type(v) ~= "string" then refuse(400, what .. " must be text") end
  v = util.oneline(util.utf8(v), #v + 3):match("^%s*(.-)%s*$")
  if #v > max then refuse(400, ("%s can have up to %d bytes"):format(what, max)) end
  return v
end

local function level_of(o) return type(o) == "table" and type(o.effort) == "string" and o.effort ~= "" and o.effort or nil end
local function acp_of(o)
  if type(o) ~= "table" or type(o.acp) ~= "boolean" then return nil end
  return o.acp
end
local function acp_state(v)
  if v == true then return true end
  if v == false then return false end
  return nil
end

-- "Simple change", "simple_change" and "SIMPLE-CHANGE" are the same: small models do not copy it to the letter.
local function same(name) return name:lower():gsub("[%s_-]+", " "):match("^%s*(.-)%s*$") end

local function has_acp(agent)
  local p = worker.profile(agent)
  return p ~= nil and type(p.acp) == "table" and type(p.acp[1]) == "string" and p.acp[1] ~= ""
end

local function check_always(name, a)
  if type(a) ~= "table" then refuse(400, name .. ": always must be an object") end
  local agent, model = text(a.agent, "the agent", 80), text(a.model, "the model", 200)
  local level = text(a.effort, "the effort", 32)
  level = level ~= "" and level or nil
  local acp = a.acp
  if acp == core.null then acp = nil end
  if acp ~= nil and type(acp) ~= "boolean" then refuse(400, name .. ": acp must be true or false") end
  local ok, err = pcall(worker.validate, agent, { prompt = "x", mode = "edit",
    model = model ~= "" and model or nil, acp = acp })
  if not ok then refuse(400, ("%s: %s"):format(name, type(err) == "table" and err.message or tostring(err))) end
  if acp == true and not has_acp(agent) then refuse(400, ("%s: agent %s does not support ACP"):format(name, agent)) end
  if level then
    local takes, why = effort.accepts(agent, worker.profile(agent), model, level)
    if not takes then refuse(400, ("%s: %s"):format(name, why)) end
  end
  return { agent = agent, model = model, effort = level, acp = acp }
end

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
    local raw_always = t.always
    if raw_always == core.null then raw_always = nil end
    local always = raw_always ~= nil and check_always(name, raw_always) or nil
    out[i] = { name = name, when = text(t.when, "when to use a kind", MAX_WHEN), always = always }
  end
  return { types = out }
end

local function pick_label(o)
  local agent = type(o) == "table" and type(o.agent) == "string" and o.agent ~= "" and o.agent or "?"
  local model = type(o) == "table" and type(o.model) == "string" and o.model ~= "" and o.model or "default model"
  local level = level_of(o)
  local acp = acp_of(o)
  return agent .. " · " .. model .. (level and " · " .. level or "") .. (acp == true and " · ACP" or acp == false and " · CLI" or "")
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
      local always = k.always ~= nil and k.always ~= core.null and k.always
      lines[#lines + 1] = type(always) == "table" and ("   start: ALWAYS " .. pick_label(always)) or "   start: ask every time"
    end
  end
  return table.concat(lines, "\n")
end

-- Chat writes may never set 'always', because that skips asking the user who runs the task.
local function check_tool_write(settings)
  settings = check(settings)
  for _, k in ipairs(settings.types) do
    if k.always ~= nil and k.always ~= core.null then
      refuse(400, ("%s: chat cannot set 'always', because it skips the question about who does the task; send the settings without it, and the user can mark 'always use this one' in the answer to the question or in the Worker picker form"):format(k.name))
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
      if not new_always[same(k.name)] then
        cleared[#cleared + 1] = type(k.always) == "table" and ("%s (%s)"):format(k.name, pick_label(k.always)) or k.name
      end
    end
  end
  if #cleared == 0 then return nil end
  return 'clears "always" on: ' .. table.concat(cleared, ", ")
end

extensions.register({ name = NAME, title = "Worker picker", builtin = true, hook = "delegate", check = check, describe = describe,
  tool_write = { check = check_tool_write }, change_note = change_note, workspace = true,
  defaults = function()
    return { types = {
      { name = "Planning", when = "delivers a plan or a decision about what to do; changes no files" },
      { name = "Research", when = "reads or looks for something and reports what it found; changes no files" },
      { name = "Simple change", when = "changes files, few of them, as already described" },
      { name = "Complex change", when = "changes many files, or has to decide how along the way" },
      { name = "Test", when = "runs, writes, or fixes tests and reports the results" },
      { name = "Plan revision", when = "reviews or updates an existing plan without editing project code" },
    } }
  end })

local function filled(ext)
  if not ext then return nil end
  local types = type(ext.settings) == "table" and ext.settings.types
  return type(types) == "table" and #types > 0 and ext or nil
end

-- What applies to a conversation: { id, types }, or nil. Its own picker, else that of its bot, else its
-- workspace's. A picker with no kind does nothing.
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
  return { id = own.id, types = own.settings.types }
end

local function find_kind(types, name)
  if type(name) ~= "string" then return #types == 1 and types[1] or nil end
  name = same(name)
  for _, t in ipairs(types) do
    if same(t.name) == name then return t end
  end
end

local function with(t, p)
  local out = {}
  for k, v in pairs(t) do out[k] = v end
  out.agent = p.agent
  out.model = type(p.model) == "string" and p.model ~= "" and p.model or nil
  out.effort = level_of(p)
  if p.acp ~= nil then out.acp = p.acp end
  return out
end

-- bad: { "task 1 does not say its kind", ... }
local function kind_error(bad, types)
  local names = {}
  for j, t in ipairs(types) do
    local when = type(t.when) == "string" and t.when or ""
    names[j] = ('"%s"%s'):format(t.name, when ~= "" and " (" .. when .. ")" or "")
  end
  return ("%s. Decide it yourself from the task and send the same request again, with kind in every task, set to one of: %s"):format(
    table.concat(bad, "; "), table.concat(names, "; "))
end

local function recent_key(agent, model, acp)
  return (agent or "") .. "\n" .. (model or "") .. "\n" .. (acp == true and "1" or acp == false and "0" or "")
end
local function recent_entry_key(e)
  return (e.agent or "") .. "\n" .. (e.model or "") .. "\n" .. (e.effort or "") .. "\n" .. (e.acp == true and "1" or e.acp == false and "0" or "")
end

-- A broken file of recents must never take the question down: it reads as empty.
local function recent_read()
  local data = { by_kind = {} }
  local raw = store.setting(RECENT_KEY)
  if type(raw) ~= "string" or raw == "" then return data end
  local ok, decoded = pcall(core.json_decode, raw)
  if not ok or type(decoded) ~= "table" or type(decoded.by_kind) ~= "table" then return data end
  for k, list in pairs(decoded.by_kind) do
    if type(k) == "string" and type(list) == "table" then
      local out = core.json_array()
      for _, e in ipairs(list) do
        if type(e) == "table" and type(e.agent) == "string" and e.agent ~= "" then
          out[#out + 1] = {
            agent = e.agent,
            model = type(e.model) == "string" and e.model or "",
            effort = type(e.effort) == "string" and e.effort or "",
            acp = acp_state(e.acp),
            at = type(e.at) == "number" and e.at or 0,
            uses = type(e.uses) == "number" and e.uses or 1,
          }
          if #out >= MAX_RECENT then break end
        end
      end
      if #out > 0 then data.by_kind[k] = out end
    end
  end
  return data
end

local function record_recent(kind_name, p)
  local data = recent_read()
  local key = same(kind_name)
  local list = data.by_kind[key] or {}
  local now = core.now()
  local model = type(p.model) == "string" and p.model or ""
  local level = level_of(p) or ""
  local acp = acp_state(p.acp)
  local want = (p.agent or "") .. "\n" .. model .. "\n" .. level .. "\n" .. (acp == true and "1" or acp == false and "0" or "")
  local kept, match = core.json_array(), nil
  for _, e in ipairs(list) do
    if recent_entry_key(e) == want then
      if not match then
        match = { agent = e.agent, model = model, effort = level, acp = acp, at = now, uses = (e.uses or 1) + 1 }
      end
    else
      kept[#kept + 1] = e
    end
  end
  if not match then match = { agent = p.agent, model = model, effort = level, acp = acp, at = now, uses = 1 } end
  table.insert(kept, 1, match)
  while #kept > MAX_RECENT do table.remove(kept) end
  data.by_kind[key] = kept
  local keys = {}
  for k in pairs(data.by_kind) do keys[#keys + 1] = k end
  while #keys > MAX_RECENT_KINDS do
    local oldest, oldest_at = nil, nil
    for _, k in ipairs(keys) do
      local latest = 0
      for _, e in ipairs(data.by_kind[k]) do if e.at > latest then latest = e.at end end
      if not oldest or latest < oldest_at or (latest == oldest_at and k < oldest) then oldest, oldest_at = k, latest end
    end
    data.by_kind[oldest] = nil
    for i, k in ipairs(keys) do
      if k == oldest then table.remove(keys, i); break end
    end
  end
  local encoded = core.json_encode(data)
  if encoded then store.set_setting(RECENT_KEY, encoded) end
end

-- The last status of each (agent, model, acp) among the last 50 ended tasks decides whether it just failed.
local function failed_combos()
  local failed, seen = {}, {}
  local ok, rows = pcall(store.query, [[SELECT agent, model, acp, status FROM tasks
    WHERE status NOT IN ('queued','running','cancelled') ORDER BY id DESC LIMIT 50]])
  if not ok or type(rows) ~= "table" then return failed end
  for _, r in ipairs(rows) do
    local acp
    if r.acp == 1 then acp = true elseif r.acp == 0 then acp = false end
    local key = recent_key(r.agent, r.model or "", acp)
    if not seen[key] then
      seen[key] = true
      failed[key] = FAILED[r.status] == true
    end
  end
  return failed
end

local function kind_recent(data, kind, avail, failed)
  local list = data.by_kind[same(kind.name)] or {}
  local good, bad = core.json_array(), core.json_array()
  for _, e in ipairs(list) do
    local keep = avail[e.agent] ~= nil
    if keep and e.acp == true then keep = has_acp(e.agent) end
    if keep and e.effort ~= "" then
      local takes = effort.accepts(e.agent, worker.profile(e.agent), e.model, e.effort)
      keep = takes == true
    end
    if keep then
      local out = {
        agent = e.agent, model = e.model, effort = e.effort,
        acp = e.acp, at = e.at, uses = e.uses,
        last_failed = failed[recent_key(e.agent, e.model, e.acp)] == true,
      }
      if out.last_failed then bad[#bad + 1] = out else good[#good + 1] = out end
    end
  end
  for _, e in ipairs(bad) do good[#good + 1] = e end
  return good
end

local function suggestion_of(t, only, avail, ctx)
  local s = {}
  local raw_agent = type(t.agent) == "string" and util.utf8(t.agent) or nil
  local agent = only or raw_agent
  if agent and agent ~= "" then s.agent = agent end
  if type(t.model) == "string" then s.model = util.utf8(t.model) end
  if type(t.effort) == "string" and t.effort ~= "" then s.effort = util.utf8(t.effort) end
  if type(t.acp) == "boolean" then s.acp = t.acp end
  local pick = { agent = s.agent, model = s.model or "", effort = s.effort, acp = s.acp }
  local ok, res
  if s.agent and not avail[s.agent] then
    ok, res = false, worker.unknown_agent(s.agent)
  else
    ok, res = pcall(delegation.plan, with(t, pick), ctx)
    if ok and type(res) == "table" and res.effort_note then s.note = res.effort_note end
  end
  s.valid = ok == true
  if not s.valid then s.note = tostring(res) end
  return s, pick
end

local function always_usable(a, avail, failed)
  if not avail[a.agent] then return false end
  if a.acp == true and not has_acp(a.agent) then return false end
  if type(a.effort) == "string" and a.effort ~= "" then
    local takes = effort.accepts(a.agent, worker.profile(a.agent), a.model or "", a.effort)
    if not takes then return false end
  end
  if failed[recent_key(a.agent, a.model or "", acp_of(a))] then return false end
  return true
end

-- "Always use this one for this kind", said in the answer to a question.
local function remember(id, kind, pick, want)
  local r = store.block(id)
  local meta = r and core.json_decode(r.meta)
  local settings = meta and meta.settings
  if type(settings) ~= "table" or type(settings.types) ~= "table" then return end
  local target
  for _, t in ipairs(settings.types) do
    if type(t) == "table" and type(t.name) == "string" and same(t.name) == same(kind.name) then target = t; break end
  end
  if not target then return end -- edited meanwhile
  if want then
    target.always = { agent = pick.agent, model = type(pick.model) == "string" and pick.model or "",
      effort = level_of(pick), acp = acp_of(pick) }
  else
    if target.always == nil then return end
    target.always = nil
  end
  extensions.update(id, { settings = settings })
end

local function choose(tasks, ctx)
  local f = active(ctx)
  if not f then return tasks end
  local types = f.types
  local kinds_of, bad = {}, {}
  for i, t in ipairs(tasks) do
    if type(t) ~= "table" then error("each task must be an object", 0) end
    kinds_of[i] = find_kind(types, t.kind)
    if not kinds_of[i] then
      bad[#bad + 1] = type(t.kind) == "string" and ('task %d: there is no kind "%s"'):format(i, util.oneline(t.kind, 60))
        or ("task %d does not say its kind"):format(i)
    end
  end
  if #bad > 0 then error(kind_error(bad, types), 0) end

  local avail_list = worker.available()
  local avail = {}
  for _, a in ipairs(avail_list) do avail[a.name] = a end
  local failed = failed_combos()
  local recent_data = recent_read()
  local out, asked, view = {}, {}, core.json_array()
  local prompts = {}

  for i, t in ipairs(tasks) do
    local kind = kinds_of[i]
    -- A session goes on with the agent that began it.
    local only = type(t.continue_task) == "number" and delegation.task(t.continue_task, ctx).agent or nil
    local applied
    if kind.always and (not only or kind.always.agent == only) and always_usable(kind.always, avail, failed) then
      if pcall(delegation.plan, with(t, kind.always), ctx) then applied = kind.always end
    end
    if applied then
      out[i] = with(t, applied)
    else
      local suggestion, suggested_pick = suggestion_of(t, only, avail, ctx)
      -- What is wrong with the request itself is said before asking the user anything.
      local possible, problem = false, nil
      local function try(pick)
        if possible or not pick then return end
        local ok, err = pcall(delegation.plan, with(t, pick), ctx)
        if ok then possible = true else problem = tostring(err) end
      end
      if only and not avail[only] then
        problem = ("%s is not an available agent"):format(only)
      else
        if kind.always and avail[kind.always.agent] and (not only or kind.always.agent == only) then try(kind.always) end
        if suggestion.valid then try(suggested_pick) end
        if only then
          try({ agent = only, model = "" })
        else
          for _, a in ipairs(avail_list) do
            if possible then break end
            try({ agent = a.name, model = "" })
          end
        end
      end
      if not possible then
        error(("task %d: %s"):format(i, problem or "no available agent can do this task"), 0)
      end
      asked[#asked + 1] = { i = i, only = only }
      local prompt, cut = util.cut(util.utf8(t.prompt), MAX_PROMPT)
      prompts[#prompts + 1] = { prompt = prompt, cut = cut or nil, kind = kind.name, only = only,
        mode = t.mode == "edit" and "edit" or nil, suggestion = suggestion }
    end
  end
  if #asked == 0 then return out end

  local function read(answer)
    if type(answer) ~= "table" or #answer ~= #asked then refuse(400, "choose for every task") end
    local picks = {}
    for n, a in ipairs(answer) do
      if type(a) ~= "table" then refuse(400, "choose for every task") end
      local kind = type(a.kind) == "string" and find_kind(types, a.kind) or nil
      if not kind then refuse(400, "choose one of the kinds of task") end
      if type(a.agent) ~= "string" then refuse(400, "choose an available agent") end
      local agent = text(a.agent, "the agent", 80)
      if agent == "" or not avail[agent] then
        refuse(400, ("%s is not an available agent"):format(agent ~= "" and agent or "(none)"))
      end
      local only = asked[n].only
      if only and agent ~= only then refuse(400, ("choose %s, which goes on with this task"):format(only)) end
      local model = ""
      if a.model ~= nil and a.model ~= core.null then
        model = text(a.model, "the model", 200)
      end
      local level = nil
      if a.effort ~= nil and a.effort ~= core.null then
        local e = text(a.effort, "the effort", 32)
        level = e ~= "" and e or nil
      end
      local acp = nil
      if a.acp ~= nil and a.acp ~= core.null then
        if type(a.acp) ~= "boolean" then refuse(400, "acp must be true or false") end
        acp = a.acp
      end
      if acp == true and not has_acp(agent) then refuse(400, ("agent %s does not support ACP"):format(agent)) end
      local effective_acp = acp
      if effective_acp == nil then
        local raw = tasks[asked[n].i]
        if type(raw.acp) == "boolean" then
          effective_acp = raw.acp
        elseif type(raw.continue_task) == "number" then
          local ok, old = pcall(delegation.task, raw.continue_task, ctx)
          if ok and old and old.acp ~= nil then effective_acp = old.acp == 1 end
        end
      end
      if level then
        if effective_acp then
          if not effort.valid(level) then refuse(400, "invalid effort") end
        else
          local takes, why = effort.accepts(agent, worker.profile(agent), model, level)
          if not takes then refuse(400, tostring(why or ("%s has no effort %s"):format(agent, level))) end
        end
      end
      local always = nil
      if a.always ~= nil and a.always ~= core.null then
        if type(a.always) ~= "boolean" then refuse(400, "always must be true or false") end
        always = a.always
      end
      local pick = { agent = agent, model = model, effort = level, acp = acp }
      local ok, err = pcall(delegation.plan, with(tasks[asked[n].i], pick), ctx)
      if not ok then refuse(400, tostring(err)) end
      picks[n] = { kind = kind, pick = pick, always = always }
    end
    return picks
  end

  local agents, kinds = core.json_array(), core.json_array()
  for _, a in ipairs(avail_list) do
    local model = a.defaults and type(a.defaults.model) == "string" and a.defaults.model or ""
    agents[#agents + 1] = { name = a.name, model = model, acp = has_acp(a.name) }
  end
  for _, k in ipairs(types) do
    kinds[#kinds + 1] = { name = k.name, when = type(k.when) == "string" and k.when or "",
      recent = kind_recent(recent_data, k, avail, failed) }
  end
  for i = 1, #asked do view[i] = prompts[i] end
  local picks = ctx.approve(#asked == 1 and "Who does this task?" or ("Who does these %d tasks?"):format(#asked),
    { form = { view = { type = NAME, agents = agents, kinds = kinds, tasks = view }, read = read } })
  if type(picks) ~= "table" then error("the user did not authorize the workers; none were started", 0) end
  for n, p in ipairs(picks) do
    record_recent(p.kind.name, p.pick)
    if p.always == true then remember(f.id, p.kind, p.pick, true)
    elseif p.always == false then remember(f.id, p.kind, p.pick, false) end
    out[asked[n].i] = with(tasks[asked[n].i], p.pick)
  end
  return out
end

-- Registered below the model filter: with options, that one chooses; otherwise this one does.
delegation.register_chooser(NAME, {
  priority = 20,
  active = active,
  kinds = function(ctx)
    local f = active(ctx)
    if not f then return nil end
    local out = core.json_array()
    for i, k in ipairs(f.types) do
      out[i] = { name = k.name, when = type(k.when) == "string" and k.when or "" }
    end
    return out
  end,
  choose = choose,
})

-- The last word, over the plan itself: whatever got here must be available here.
delegation.register_gate(NAME, function(o, ctx)
  if delegation.active_chooser(ctx, true) ~= NAME then return end
  local f = active(ctx)
  if not f then return end
  o.alone = true -- its own workers would be out of reach
  for _, a in ipairs(worker.available()) do
    if a.name == o.agent then return end
  end
  error(("%s is not an available agent for the worker picker"):format(o.agent), 0)
end)

return M
