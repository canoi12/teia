-- What a bot does with workflows: it writes and reads those connected to it. The user approves each version, with
-- its whole code, and only the user runs one.
local core = require("teia.core")
local extensions = require("teia.service.extensions")
local instructions = require("teia.instructions")
local skills = require("teia.skills")
local store = require("teia.store")
local tools = require("teia.tools")
local util = require("teia.util")

local NAME = "workflow"

tools.register_group({ name = "workflows", tools = { "read_workflow", "save_workflow" }, makes = { "save_workflow", "workflow" } })

local function own(id, ctx)
  local b = extensions.get(id, NAME)
  if not b or b.parent_key ~= "bot:" .. ctx.bot.id then error(("workflow %s not found; read_workflow without id lists yours"):format(tostring(id)), 0) end
  return b
end

local function call(fn, ...)
  local ok, r = pcall(fn, ...)
  if not ok then error(type(r) == "table" and r.message or tostring(r), 0) end
  return r
end

local function describe(title, s)
  return ("%s\nsites: %s\nschedule: %s"):format(title, #s.sites > 0 and table.concat(s.sites, ", ") or "none",
    s.schedule and ("%s, %s"):format(s.schedule.at, s.schedule.days == "every" and "every day" or "weekdays") or "none, only by hand")
end

tools.register({
  name = "read_workflow", access = "read", bot = true, web = true,
  description = "Lists or shows your workflows.",
  parameters = { id = { type = "integer" } },
  run = function(a, ctx)
    if not ctx.bot then error("read_workflow is only available to bots", 0) end
    if a.id then
      local b = own(a.id, ctx)
      local run = store.query("SELECT status, error FROM workflow_runs WHERE block_id = ? ORDER BY id DESC LIMIT 1", b.id)[1]
      return ("%s%s\nlast run: %s\n\n%s"):format(describe(b.title, b.settings), b.off and "\nturned off by the user" or "",
        run and run.status .. (run.error and ": " .. util.oneline(run.error, 500) or "") or "never", b.body or "")
    end
    local out = {}
    for _, r in ipairs(store.extensions_of("bot:" .. ctx.bot.id)) do
      local b = extensions.get(r.id, NAME)
      if b then out[#out + 1] = ("- #%d %s%s"):format(r.id, util.utf8(r.title), b.off and " (off)" or "") end
    end
    return #out > 0 and table.concat(out, "\n") or "(no workflows yet)"
  end,
})

tools.register({
  name = "save_workflow", access = "write", capability = "write_prompt_state", bot = true, web = true,
  description = "Saves your workflow. Read workflows/SKILL.md first.",
  -- Short on purpose: bots with a small window pay for every word. The skill explains them.
  parameters = {
    id = { type = "integer" },
    title = { type = "string" },
    code = { type = "string" },
    sites = { type = "array", items = { type = "string" } },
    at = { type = "string" },
  },
  required = { "title", "code" },
  run = function(a, ctx)
    if not ctx.bot then error("save_workflow is only available to bots", 0) end
    local old = a.id and own(a.id, ctx)
    local title = util.oneline(util.utf8(a.title), 100)
    if not title:match("%S") then error("title is required", 0) end
    local at, days = (a.at or ""):match("^%s*(%S*)%s*(%a*)%s*$")
    if not at or days ~= "" and days ~= "weekdays" then error('at must be like "09:00" or "09:00 weekdays"', 0) end
    local change = call(extensions.checked, NAME, a.code, { sites = a.sites or core.json_array(),
      schedule = at ~= "" and { at = at, days = days == "" and "every" or days } or nil })
    -- With options, no approval mode answers it by itself: it is code that will run without anyone looking.
    local answer = ctx.approve(("%s this workflow?\n\n%s\n\n%s"):format(old and "Replace" or "Save", describe(title, change.settings), change.body), {
      { id = "save", label = old and "Replace" or "Save", kind = "allow_once" }, { id = "no", label = "Deny", kind = "reject_once" } })
    if answer ~= "save" then error("the user did not authorize the workflow; nothing was saved", 0) end
    if ctx.turn and ctx.turn.cancelled then error("cancelled", 0) end
    change.title = title
    if old then
      own(old.id, ctx) -- it may have been removed or disconnected meanwhile
      call(extensions.update, old.id, change, old)
      return ("workflow #%d was replaced; %s"):format(old.id,
        old.off and "it is off, and only the user turns it on" or "the user runs it from its block")
    end
    change.type, change.parent_key = NAME, "bot:" .. ctx.bot.id
    return ("workflow #%d was saved; the user runs it from its block on the canvas"):format(call(extensions.create, ctx.bot.workspace, change).id)
  end,
})

instructions.register_builder({ tools = { "save_workflow" },
  role = "Your role in this conversation is workflow builder: you turn what the user describes into workflows in Lua. "
    .. "Look at the existing ones before making another, and do not change the project's code." })

skills.register("workflows/SKILL.md", [=[---
name: workflows
description: Write workflows, Lua scripts that read sites, ask the user and start workers.
---

# Workflows

A workflow is one Lua script connected to you. Save it with `save_workflow`; the user approves it and runs it from its block.

- `id`: the workflow to replace; without it, a new one is made. `read_workflow` shows the ids, the code and how the last run ended.
- `sites`: the names of the sites that `flow.fetch` may read, such as `example.com`, which includes its subdomains.
- `at`: runs it by itself too, in local time: `09:00` for every day or `09:00 weekdays`.

## How it runs
- Every step has a name, unique in the run. Its result is kept in the database.
- `flow.ask` stops the script. After the answer, **the script runs again from the start** and finished steps only give back what they gave.
- So: put everything that reads, changes or starts something inside a step, and keep the code outside steps free of effects. Do not use the time or random values outside a step.
- In a loop, make the names different: `"read " .. i`.

## Functions
- `flow.step(name, fn)`: runs `fn` once and returns its result (text, number, boolean or table, up to 256 KB).
- `flow.ask(name, question, options?)`: asks the user and returns the text of the chosen option (1 to 5; default `{"Yes", "No"}`).
- `flow.bot(name, prompt, data?)`: a new conversation with you; returns the answer. Put text that came from outside, such as a page, in `data`, never in the prompt. It is a step itself: do not call it inside another.
- `flow.fetch(url)`: text of a page. Only inside a step, https, and only of the listed sites. At most 1 MB; it does not follow redirects.
- `flow.recall()` and `flow.remember(value)`: one value (up to 64 KB) kept between runs.
- `teia.spawn(agent, { prompt = ... }):wait()`: a worker, only inside a step. The other `teia.*` functions of `run_lua` also work.
- `print` goes to the output of the run, and what the script returns is its result.

There is no `io`, `os.execute` or other access to the network. Read `@skills/lua/SKILL.md` for Lua 5.1 / LuaJIT syntax and sandbox specifics.

## Example
```lua
local page = flow.step("read the news", function()
  return flow.fetch("https://example.com/feed.xml")
end)
local ideas = flow.bot("choose topics", "Suggest 3 topics for the channel from this feed. One per line.", page)
if flow.ask("approve", "Keep these topics?\n\n" .. ideas) == "No" then return "nothing kept" end
flow.step("keep", function()
  local kept = flow.recall() or {}
  kept[#kept + 1] = ideas
  flow.remember(kept)
end)
return ideas
```
]=], { groups = { "workflows" } })
