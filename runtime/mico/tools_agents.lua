-- Delegation to external agents.
local delegation = require("mico.delegation")
local store = require("mico.store")
local tools = require("mico.tools")
local util = require("mico.util")

local MAX_TASKS, MAX_TEXT = 8, 8000

local function describe(r)
  local head = ("task #%d (%s): %s in %.0fs"):format(r.id, r.agent, r.status, r.duration or 0)
  if r.error then head = head .. "\nerror: " .. r.error end
  if r.stderr and not r.ok then head = head .. "\nstderr: " .. util.cut(r.stderr, 1500) end
  local text, was_cut = util.cut(r.text or "", MAX_TEXT)
  if was_cut then text = text .. ("\n[cut; use read_task with id=%d and offset=%d]"):format(r.id, #text) end
  return head .. (text ~= "" and "\n\n" .. text or "")
end

tools.register({
  name = "delegate",
  description = "Hands tasks to external coding agents, in parallel, and waits for all of them to finish. "
    .. "Each agent starts knowing nothing about this conversation: the prompt must be complete.",
  parameters = {
    tasks = {
      type = "array", description = "1 to " .. MAX_TASKS .. " tasks that do not depend on each other",
      items = {
        type = "object", required = { "prompt" },
        properties = {
          agent = { type = "string", description = "Agent name (not needed with continue_task)" },
          prompt = { type = "string", description = "Complete instructions: context, files, expected result" },
          mode = { type = "string", enum = { "read", "edit" }, description = "read (default) only investigates; edit changes files and asks the user for approval" },
          cwd = { type = "string", description = "Working directory (default: the project's)" },
          model = { type = "string", description = "Only if the user asks for a specific model" },
          continue_task = { type = "integer", description = "Continues the session of an earlier task, by id" },
        },
      },
    },
  },
  required = { "tasks" },
  run = function(a, ctx)
    if #a.tasks < 1 or #a.tasks > MAX_TASKS then error("send 1 to " .. MAX_TASKS .. " tasks", 0) end
    -- Validate and approve everything before starting any of them.
    local plans = {}
    for i, t in ipairs(a.tasks) do
      local ok, o = pcall(delegation.plan, t, ctx)
      if not ok then error(("task %d: %s"):format(i, tostring(o)), 0) end
      plans[i] = o
    end
    for i, o in ipairs(plans) do
      if not delegation.authorize(o, ctx) then
        error(("the user did not authorize task %d (edit); none were started"):format(i), 0)
      end
    end
    local workers, out = {}, {}
    for i, o in ipairs(plans) do workers[i] = delegation.start(o, ctx) end
    for i, w in ipairs(workers) do out[i] = describe(w:wait()) end
    return table.concat(out, "\n\n---\n\n")
  end,
})

tools.register({
  name = "read_task",
  description = "Reads the full answer of a task that was already delegated.",
  parameters = {
    id = { type = "integer", description = "Task id" },
    offset = { type = "integer", description = "First byte (default 0)" },
  },
  required = { "id" },
  run = function(a)
    local t = store.query("SELECT * FROM tasks WHERE id = ?", a.id)[1]
    if not t then error("task not found", 0) end
    local rest = (t.text or ""):sub((a.offset or 0) + 1)
    local text, was_cut = util.cut(rest, 24000)
    return ("task #%d (%s): %s\n%s\n%s"):format(t.id, t.agent, t.status, t.error or "", text)
      .. (was_cut and ("\n[continues at offset=%d]"):format((a.offset or 0) + #text) or "")
  end,
})
