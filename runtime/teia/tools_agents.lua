-- Delegation to external agents.
local config = require("teia.config")
local core = require("teia.core")
local delegation = require("teia.delegation")
local models = require("teia.models")
local policy = require("teia.policy")
local store = require("teia.store")
local tools = require("teia.tools")
local util = require("teia.util")
local worker = require("teia.worker")

local MAX_TASKS, MAX_TEXT, MAX_READ = 8, 8000, 24000
local STATUSES = {
  queued = true, running = true, succeeded = true, failed = true,
  timeout = true, idle_timeout = true, output_limit = true, cancelled = true, interrupted = true,
}

local function paginate(s, offset, ctx)
  local rest = (s or ""):sub(offset + 1)
  local text, was_cut = util.cut(rest, ctx.max_output or MAX_READ)
  return text .. (was_cut and ("\n[continues at offset=%d]"):format(offset + #text) or "")
end

local function task_silence(id)
  local w = worker.live[id]
  local s = w and w:silence()
  if s and w.opts.quiet and s >= w.opts.quiet then return s end
end

-- note: what to know about its effort.
local function describe(r, max, note)
  local head = ("task #%d (%s): %s in %.0fs"):format(r.id, r.agent, r.status, r.duration or 0)
  if r.error then head = head .. "\nerror: " .. r.error end
  if note then head = head .. "\nnote: " .. note end
  if r.changes then head = head .. "\nchanges in the repository meanwhile: " .. r.changes end
  if r.stderr and not r.ok then head = head .. "\nstderr: " .. util.cut(r.stderr, 1500) end
  local text, was_cut = util.cut(r.text or "", max)
  if was_cut then text = text .. ("\n[cut; use read_task with id=%d and offset=%d]"):format(r.id, #text) end
  return head .. (text ~= "" and "\n\n" .. text or "")
end

local function copy(t)
  local out = {}
  for k, v in pairs(t) do out[k] = v end
  return out
end

-- With kinds of task to tell apart, each one says its own.
local function with_kinds(params, ctx)
  local kinds = delegation.kinds and delegation.kinds(ctx)
  if not kinds or #kinds == 0 then return params end
  local names, lines = {}, {}
  for i, k in ipairs(kinds) do
    names[i] = k.name
    lines[i] = k.name .. (k.when and k.when ~= "" and ": " .. k.when or "")
  end
  local tasks = copy(params.tasks)
  tasks.items = copy(tasks.items)
  tasks.items.properties = copy(tasks.items.properties)
  tasks.items.properties.kind = { type = "string", enum = names,
    description = "Kind of this task: decide it yourself, do not ask. Judge by what this worker itself will do and deliver, not by the whole request; "
      .. "tasks of the same call often differ. The user then picks the agent and the model among those of the kind; yours are only suggestions.\n" .. table.concat(lines, "\n") }
  tasks.items.required = { "prompt", "kind" }
  return { tasks = tasks }
end

tools.register({
  name = "delegate", access = "orchestrate", adapt = with_kinds,
  description = "Runs tasks on coding agents (not model providers), in parallel, and waits for all to finish. "
    .. "Each agent starts knowing nothing about this conversation: the prompt must be complete.",
  parameters = {
    tasks = {
      type = "array", description = "1 to " .. MAX_TASKS .. " tasks that do not depend on each other",
      items = {
        type = "object", required = { "prompt" },
        properties = {
          agent = { type = "string", description = "Agent name (default: the preferred agent, else aranha)" },
          prompt = { type = "string", description = "Complete instructions: context, files, expected result" },
          mode = { type = "string", enum = { "read", "edit" }, description = "read only investigates; edit changes files, with the approval the user chose. Default: read, or edit if you cannot edit the project yourself" },
          cwd = { type = "string", description = "Working directory (default: the project's)" },
          model = { type = "string", description = "Only if the user asks for a specific model; use list_models to check exact IDs" },
          effort = { type = "string", description = "Reasoning effort, only if the user asks: low, medium, high..." },
          continue_task = { type = "integer", description = "Continues the session of an earlier task, by id" },
          acp = { type = "boolean", description = "Use ACP, in agents that support it" },
        },
      },
    },
  },
  required = { "tasks" },
  run = function(a, ctx)
    if #a.tasks < 1 or #a.tasks > MAX_TASKS then error("send 1 to " .. MAX_TASKS .. " tasks", 0) end
    -- Validate and approve everything before starting any of them.
    local plans = {}
    for i, t in ipairs(delegation.requests(a.tasks, ctx)) do
      local ok, o = pcall(delegation.plan, t, ctx)
      if not ok then error(("task %d: %s"):format(i, tostring(o)), 0) end
      plans[i] = o
    end
    for i, o in ipairs(plans) do
      if not delegation.authorize(o, ctx) then
        error(("the user did not authorize task %d (%s); none were started"):format(i, o.mode), 0)
      end
    end
    local workers, out = {}, {}
    for i, o in ipairs(plans) do workers[i] = delegation.start(o, ctx) end
    -- Answers that do not fit together get equal shares, so none of them is cut off whole.
    local results, total, max = {}, 0, ctx.max_output or MAX_READ
    for i, w in ipairs(workers) do
      results[i] = w:wait()
      total = total + math.min(#(results[i].text or ""), MAX_TEXT)
    end
    local share = total <= max and MAX_TEXT or math.min(MAX_TEXT, math.max(300, math.floor(max / #workers) - 300))
    for i, r in ipairs(results) do out[i] = describe(r, share, plans[i].effort_note) end
    return table.concat(out, "\n\n---\n\n")
  end,
})

tools.register({
  name = "read_task", access = "read",
  description = "Reads a delegated task.",
  parameters = {
    id = { type = "integer", description = "Task id" },
    offset = { type = "integer", description = "First byte (default 0)" },
    section = { type = "string", enum = { "answer", "diff", "events", "status" }, description = "Default: answer; events is the raw output" },
  },
  required = { "id" },
  run = function(a, ctx)
    local t = delegation.task(a.id, ctx)
    local section = a.section or "answer"
    local offset = math.max(0, math.floor(a.offset or 0))
    if section == "answer" then
      local head = ("task #%d (%s): %s\n%s"):format(t.id, t.agent, t.status, t.error or "")
      if t.changes and t.changes ~= "" then head = head .. "\nchanges: " .. t.changes end
      return head .. "\n" .. paginate(t.text, offset, ctx)
    elseif section == "diff" then
      return ("task #%d (%s): %s\n%s"):format(t.id, t.agent, t.changes or "no diff recorded", paginate(t.diff, offset, ctx))
    elseif section == "events" then
      local rows = store.query("SELECT stream, line FROM events WHERE task_id = ? ORDER BY id", t.id)
      local lines = {}
      for i, e in ipairs(rows) do lines[i] = e.stream .. "\t" .. e.line end
      local raw = table.concat(lines, "\n")
      if raw == "" and offset == 0 then return "(no events)" end
      return paginate(raw, offset, ctx)
    elseif section == "status" then
      local lines = {
        "id: " .. t.id,
        "agent: " .. t.agent,
      }
      if t.model then lines[#lines + 1] = "model: " .. t.model end
      if t.effort then lines[#lines + 1] = "effort: " .. (t.effort ~= "" and t.effort or "default of the agent") end
      if t.mode then lines[#lines + 1] = "mode: " .. t.mode end
      if t.acp ~= nil then lines[#lines + 1] = "acp: " .. (t.acp == 1 and "true" or "false") end
      lines[#lines + 1] = "status: " .. t.status
      if t.cwd then lines[#lines + 1] = "cwd: " .. t.cwd end
      if t.session_id then lines[#lines + 1] = "session_id: " .. t.session_id end
      if t.started_at then
        lines[#lines + 1] = ("duration: %.1fs"):format(((t.ended_at or core.now()) - t.started_at) / 1000)
      end
      local silent = task_silence(t.id)
      if silent then lines[#lines + 1] = ("quiet: silent for %.0fs"):format(silent) end
      if t.cost_usd then lines[#lines + 1] = ("cost_usd: $%.4f"):format(t.cost_usd) end
      if t.cost_estimated then lines[#lines + 1] = ("cost_estimated_by_teia: $%.4f"):format(t.cost_estimated) end
      if t.tokens_in then lines[#lines + 1] = "tokens_in: " .. tostring(t.tokens_in) end
      if t.tokens_out then lines[#lines + 1] = "tokens_out: " .. tostring(t.tokens_out) end
      if t.tokens_cached then lines[#lines + 1] = "tokens_cached: " .. t.tokens_cached end
      if t.context_used then lines[#lines + 1] = ("context: %d%s"):format(t.context_used, t.context_size and " of " .. t.context_size or "") end
      if t.requests then lines[#lines + 1] = "requests: " .. t.requests end
      if t.waited_ms then lines[#lines + 1] = ("waited_for_user: %.1fs"):format(t.waited_ms / 1000) end
      if t.changes then lines[#lines + 1] = "changes: " .. t.changes end
      if t.error then lines[#lines + 1] = "error: " .. t.error end
      local p, cut = util.cut(t.prompt or "", 2000)
      lines[#lines + 1] = "prompt: " .. p .. (cut and "... [cut]" or "")
      return table.concat(lines, "\n")
    else
      error("section must be answer, diff, events or status", 0)
    end
  end,
})

tools.register({
  name = "list_tasks", access = "read",
  description = "Lists the delegated tasks, active and recent: status, duration, changes and start of the prompt.",
  parameters = {
    limit = { type = "integer", description = "Default 20, max 50" },
    status = { type = "string", enum = { "queued", "running", "succeeded", "failed", "timeout", "idle_timeout", "output_limit", "cancelled", "interrupted" } },
    chat_only = { type = "boolean", description = "Only tasks of the current conversation" },
  },
  run = function(a, ctx)
    local limit = math.max(1, math.min(50, math.floor(a.limit or 20)))
    local where, args = {}, {}
    if ctx.bot then
      where[#where + 1] = "c.bot_id = ?"
      args[#args + 1] = ctx.bot.id
      if a.chat_only then
        if not ctx.chat then return "(no tasks)" end
        where[#where + 1] = "t.chat_id = ?"
        args[#args + 1] = ctx.chat
      end
    elseif a.chat_only then
      if not ctx.chat then return "(no tasks)" end
      where[#where + 1] = "t.chat_id = ?"
      args[#args + 1] = ctx.chat
    elseif ctx.cwd then
      where[#where + 1] = "(c.cwd = ? OR (t.chat_id IS NULL AND t.cwd = ?))"
      args[#args + 1] = ctx.cwd
      args[#args + 1] = ctx.cwd
    end
    if a.status and a.status ~= "" then
      if not STATUSES[a.status] then error("invalid status: " .. tostring(a.status), 0) end
      where[#where + 1] = "t.status = ?"
      args[#args + 1] = a.status
    end
    args[#args + 1] = limit
    local sql = "SELECT t.* FROM tasks t LEFT JOIN chats c ON c.id = t.chat_id"
    if #where > 0 then sql = sql .. " WHERE " .. table.concat(where, " AND ") end
    sql = sql .. " ORDER BY t.id DESC LIMIT ?"
    local rows = store.query(sql, unpack(args))
    if #rows == 0 then return "(no tasks)" end
    local lines = {}
    for i, t in ipairs(rows) do
      local agent = t.model and (t.agent .. "[" .. t.model .. "]") or t.agent
      local dur = t.started_at and ("%.1fs"):format(((t.ended_at or core.now()) - t.started_at) / 1000) or "-"
      local silent = task_silence(t.id)
      local st = t.status .. (silent and (" (silent %.0fs)"):format(silent) or "")
      local parts = { ("#%d"):format(t.id), st, agent, t.mode or "-", dur }
      if t.changes and t.changes ~= "" then parts[#parts + 1] = t.changes end
      parts[#parts + 1] = util.oneline(t.prompt or "", 60)
      lines[i] = table.concat(parts, "  ")
    end
    return table.concat(lines, "\n")
  end,
})

tools.register({
  name = "cancel_task", access = "write",
  description = "Cancels a running or queued delegated task (worker) by id.",
  parameters = {
    id = { type = "integer", description = "Task id" },
    reason = { type = "string", description = "Short reason recorded on the task" },
  },
  required = { "id" },
  run = function(a, ctx)
    local t = delegation.task(a.id, ctx)
    if t.status ~= "running" and t.status ~= "queued" then
      error(("task #%d already finished (%s)"):format(t.id, t.status), 0)
    end
    local w = worker.live[t.id]
    if not w then
      error(("task #%d was started by another teia process and cannot be cancelled here"):format(t.id), 0)
    end
    w:cancel(a.reason and a.reason ~= "" and a.reason or "cancelled by orchestrator")
    return ("cancelled task #%d (%s)"):format(t.id, t.agent)
  end,
})

tools.register({
  name = "delete_task", access = "write",
  description = "Deletes finished tasks and their events for good. The user approves each call.",
  parameters = {
    id = { type = "integer", description = "One task" },
    ids = {
      type = "array",
      items = { type = "integer" },
      description = "1 to 50 tasks at once",
    },
  },
  run = function(a, ctx)
    if a.id == nil and a.ids == nil then
      error("provide id or ids", 0)
    end
    if a.id ~= nil and a.ids ~= nil then
      error("provide either id or ids, not both", 0)
    end
    local raw_ids
    if a.id ~= nil then
      raw_ids = { a.id }
    else
      if #a.ids < 1 or #a.ids > 50 then
        error("ids must contain 1 to 50 task ids", 0)
      end
      for k in pairs(a.ids) do
        if type(k) ~= "number" or k < 1 or k > #a.ids or k % 1 ~= 0 then
          error("ids must be an array of integers", 0)
        end
      end
      raw_ids = a.ids
    end
    local seen, tasks = {}, {}
    for _, tid in ipairs(raw_ids) do
      if type(tid) ~= "number" or tid % 1 ~= 0 or tid ~= tid or math.abs(tid) == math.huge then
        error("task id must be an integer", 0)
      end
      if not seen[tid] then
        seen[tid] = true
        local t = delegation.task(tid, ctx)
        if t.status == "queued" or t.status == "running" or worker.live[t.id] then
          error(("task #%d is still %s; cancel it first"):format(t.id, t.status), 0)
        end
        tasks[#tasks + 1] = t
      end
    end
    local prompt
    if #tasks == 1 then
      local t = tasks[1]
      prompt = ("Delete task #%d (%s, %s)?\n%s"):format(t.id, t.agent, t.status, util.oneline(t.prompt, 160))
    else
      local lines = { ("Delete %d tasks?"):format(#tasks) }
      for _, t in ipairs(tasks) do
        lines[#lines + 1] = ("- #%d (%s, %s): %s"):format(t.id, t.agent, t.status, util.oneline(t.prompt, 120))
      end
      prompt = table.concat(lines, "\n")
    end
    if not ctx.approve(prompt) then
      if #tasks == 1 then
        error("the user did not authorize deleting task #" .. tasks[1].id, 0)
      end
      error(("the user did not authorize deleting %d tasks"):format(#tasks), 0)
    end
    local deleted = {}
    for _, t in ipairs(tasks) do
      store.delete_task(t.id)
      worker.forget(t.id)
      deleted[#deleted + 1] = ("#%d (%s)"):format(t.id, t.agent)
    end
    if #tasks == 1 then
      return ("deleted task #%d (%s)"):format(tasks[1].id, tasks[1].agent)
    end
    return ("deleted %d tasks: %s"):format(#tasks, table.concat(deleted, ", "))
  end,
})

local function check_agent_name(name)
  if type(name) ~= "string" or name == "" or #name > 40 or not name:match("^[a-z][a-z0-9_-]*$") then
    error("name must be lowercase letters, digits, _ or -, starting with a letter, up to 40 characters", 0)
  end
end

local function check_positive(v, label)
  if type(v) ~= "number" or not (v > 0) or v == math.huge then
    error(label .. " must be a positive number", 0)
  end
end

-- Reads only the static `base` field of existing agent files to catch cycles before writing.
local function has_cycle(name, base, dir)
  local seen = { [name] = true }
  local cur = base
  while cur do
    if seen[cur] then return true end
    seen[cur] = true
    local path = dir .. "/" .. cur .. ".lua"
    if not core.stat(path) then break end
    local chunk = loadfile(path)
    if not chunk then break end
    local ok, t = pcall(chunk)
    if not ok or type(t) ~= "table" or t.base == cur then break end
    cur = t.base
  end
  return false
end

local function reload_agents()
  worker.reload(config.reload_agents())
  models.clear_cache()
end

tools.register({
  name = "manage_agents", access = "write",
  description = "Lists the agents, or saves or removes the profile of one in <config>/agents/<name>.lua. The user approves saving and removing.",
  parameters = {
    action = { type = "string", enum = { "list", "save", "remove" } },
    name = { type = "string", description = "For save and remove: lowercase letters, digits, _ or -, up to 40" },
    base = { type = "string", description = "Agent it starts from, e.g. aranha, pi, codex, claude; required for a new one" },
    model = { type = "string", description = "Default model" },
    description = { type = "string", description = "Up to 500 bytes" },
    mode = { type = "string", enum = { "read", "edit" }, description = "Default mode" },
    timeout = { type = "number", description = "Seconds" },
    idle_timeout = { type = "number", description = "Seconds without output before it is stopped" },
    quiet = { type = "number", description = "Seconds without output before a warning" },
  },
  required = { "action" },
  run = function(a, ctx)
    if a.action ~= "list" then
      if policy.decide_for(ctx, "write_prompt_state", "ask") == "deny" then
        error("policy denies write_prompt_state: cannot modify agents", 0)
      end
    end
    if a.action == "list" then
      local agents = config.agents()
      local builtins = config.builtin_agents()
      local avail = {}
      for _, x in ipairs(worker.available()) do avail[x.name] = true end
      local names = {}
      for name in pairs(agents) do names[#names + 1] = name end
      table.sort(names)
      if #names == 0 then return "(no agents configured)" end
      local dir = config.dir() .. "/agents"
      local lines = {}
      for _, name in ipairs(names) do
        local c = agents[name]
        local kind = builtins[name] and (core.stat(dir .. "/" .. name .. ".lua") and "override" or "built-in") or "custom"
        local meta = { avail[name] and "installed" or "not found", kind }
        if c.bin then meta[#meta + 1] = "bin=" .. c.bin end
        if c.model then meta[#meta + 1] = "model=" .. c.model end
        if c.mode then meta[#meta + 1] = "mode=" .. c.mode end
        if c.timeout then meta[#meta + 1] = "timeout=" .. tostring(c.timeout) .. "s" end
        local desc = c.description and (" - " .. c.description) or ""
        lines[#lines + 1] = ("%s (%s)%s"):format(name, table.concat(meta, ", "), desc)
      end
      return table.concat(lines, "\n")
    elseif a.action == "save" then
      check_agent_name(a.name)
      local name = a.name
      local builtins = config.builtin_agents()
      local agents = config.agents()
      local dir = config.dir() .. "/agents"
      local path = dir .. "/" .. name .. ".lua"
      local base = a.base ~= "" and a.base or nil
      if not builtins[name] then
        if not base then error("base is required for custom agents", 0) end
        if base == name then error("base cannot be the same as name", 0) end
        if not agents[base] then error("unknown base agent: " .. tostring(base), 0) end
      elseif base then
        if base == name then
          base = nil
        elseif not agents[base] then
          error("unknown base agent: " .. tostring(base), 0)
        end
      end
      if base and has_cycle(name, base, dir) then error("circular base agent: " .. tostring(base), 0) end
      if a.description ~= nil then
        if type(a.description) ~= "string" or not a.description:match("%S") or #a.description > 500 then
          error("description must be a non-empty string up to 500 bytes", 0)
        end
      end
      if a.model ~= nil then
        if type(a.model) ~= "string" or not a.model:match("%S") or #a.model > 200 then
          error("model must be a non-empty string up to 200 bytes", 0)
        end
      end
      if a.mode ~= nil and a.mode ~= "read" and a.mode ~= "edit" then
        error('mode must be "read" or "edit"', 0)
      end
      if a.timeout ~= nil then check_positive(a.timeout, "timeout") end
      if a.idle_timeout ~= nil then check_positive(a.idle_timeout, "idle_timeout") end
      if a.quiet ~= nil then check_positive(a.quiet, "quiet") end

      local lines = { "return {" }
      if base then lines[#lines + 1] = ("  base = %q,"):format(base) end
      if a.model then lines[#lines + 1] = ("  model = %q,"):format(util.utf8(a.model)) end
      if a.description then lines[#lines + 1] = ("  description = %q,"):format(util.utf8(a.description)) end
      if a.mode then lines[#lines + 1] = ("  mode = %q,"):format(a.mode) end
      if a.timeout then lines[#lines + 1] = ("  timeout = %s,"):format(tostring(a.timeout)) end
      if a.idle_timeout then lines[#lines + 1] = ("  idle_timeout = %s,"):format(tostring(a.idle_timeout)) end
      if a.quiet then lines[#lines + 1] = ("  quiet = %s,"):format(tostring(a.quiet)) end
      lines[#lines + 1] = "}"
      local content = table.concat(lines, "\n") .. "\n"

      local exists = core.stat(path) ~= nil
      local prev = exists and util.read_file(path, 16000) or nil
      if not ctx.approve(("%s agent %s in %s?\n\n%s"):format(exists and "Replace" or "Create", name, path, content)) then
        error("the user did not authorize saving agent " .. name, 0)
      end
      if ctx.turn and ctx.turn.cancelled then error("cancelled", 0) end
      assert(core.mkdir(dir))
      util.write_file(path, content)
      local ok, err = pcall(reload_agents)
      if not ok then
        if prev then util.write_file(path, prev) else os.remove(path) end
        pcall(reload_agents)
        error("failed to reload agents: " .. tostring(err), 0)
      end
      return ("saved agent %s (%s); it is ready to use now"):format(name, path)
    elseif a.action == "remove" then
      check_agent_name(a.name)
      local name = a.name
      local builtins = config.builtin_agents()
      local path = config.dir() .. "/agents/" .. name .. ".lua"
      if not core.stat(path) then
        if builtins[name] then
          error(("cannot remove built-in agent %s (no user file at %s)"):format(name, path), 0)
        end
        error("agent file not found: " .. name, 0)
      end
      local content = util.read_file(path, 16000) or ""
      if not ctx.approve(("Remove agent file %s?\n\n%s"):format(path, content)) then
        error("the user did not authorize removing agent " .. name, 0)
      end
      if ctx.turn and ctx.turn.cancelled then error("cancelled", 0) end
      assert(os.remove(path))
      local ok, err = pcall(reload_agents)
      if not ok then
        util.write_file(path, content)
        pcall(reload_agents)
        error("cannot remove agent " .. name .. ": " .. tostring(err), 0)
      end
      return ("removed agent %s%s"):format(name, builtins[name] and " (restored built-in defaults)" or "")
    else
      error("action must be list, save or remove", 0)
    end
  end,
})
