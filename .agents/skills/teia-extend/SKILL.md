---
name: teia-extend
description: Extend teia itself with a new agent CLI, LLM provider or model-facing tool. Use when asked to support another coding agent or API in teia, or to give teia a new capability.
---

# Extending teia

Read [AGENTS.md](../../../AGENTS.md) first. Then decide where the change belongs:

- **Only for this user:** a file in `~/.config/teia/providers/` or `~/.config/teia/agents/`. No rebuild.
  Ask before writing there.
- **For everyone:** the same kind of file in `runtime/teia/providers/` or `runtime/teia/agents/`. The
  build copies it beside the binary and teia finds it by file name. A packaged install reads
  `../share/teia/runtime` instead, so there a file in `~/.config/teia/` is the reliable route.

## Provider

It must speak OpenAI's Chat Completions format with streaming and tools.

```lua
-- providers/acme.lua  ->  acme/<model>
return { base_url = "https://api.acme.com/v1", api_key_env = "ACME_API_KEY", description = "Acme" }
```

Optional: `model` (default), `headers`, `extra` (additional body fields), `idle_timeout`,
`models_url` and `models_list` (when the usable catalog is not at `/models`; see `cline.lua`), and
`usage(provider, opts)` / `parse_usage(body)` (optional quota probe returning `{ label, plan, windows, metrics, note }`; see `openrouter.lua`).
For the context window and reasoning levels there are `context`, `context_url`, `context_lookup` and
`efforts`; the full field set is in [docs/CONFIGURATION.md](../../../docs/CONFIGURATION.md).
Never write the key in the file. Check with `teia providers`, `teia models acme` and
`teia ask -m acme/<model> "Which files are in this directory?"`, which also exercises tool calls.

## Agent

To change the defaults of an existing CLI, or add a variant of it, `base` is enough:

```lua
return { base = "claude", model = "opus", description = "careful code review" }
```

The `claude` profile also takes `auth` (`subscription`, `api` or `auto`, the default) for which credentials
its CLI is given; see [docs/CONFIGURATION.md](../../../docs/CONFIGURATION.md).

For a new CLI, look for its headless mode and JSON output, then write a profile:

```lua
local core = require("teia.core")
return {
  bin = "acme",                        -- used to check that it is installed
  description = "Acme; good at X",     -- the model reads this to choose an agent
  command = function(o)                -- o: prompt, mode, model, session, cwd, max_cost_usd,
                                       -- ask, effort, live, images, cancel_grace, policy, level
    if o.max_cost_usd then error("acme has no cost limit (max_cost_usd)", 0) end
    local argv = { "acme", "run", "--json" }
    if o.mode == "read" then argv[#argv + 1] = "--read-only" end
    return { argv = argv, stdin = o.prompt }
  end,
  on_line = function(line, r)          -- one stdout line at a time; fill in r
    local ev = core.json_decode(line)
    if type(ev) ~= "table" then return end
    if ev.type == "final" then r.text = ev.text elseif ev.type == "error" then r.error = ev.message end
  end,
  models = function(opts)              -- optional: returns list of model IDs (or nil, err)
    return { "model-a", "model-b" }    -- or a static table { "model-a", ... }
  end,
  efforts = function()                 -- optional: reasoning levels by model, "*" for one not listed
    return { ["model-a"] = { levels = { "low", "high" }, default = "low" }, ["*"] = { levels = { "low" } } }
  end,                                 -- the level to use arrives in command as opts.effort, or nil
  usage = function(opts)               -- optional: returns { label, plan, windows, metrics, note } or nil, err
    return { label = "Acme", windows = { { label = "5h", used_pct = 20 } } }
  end,
}
```

- `mode = "read"` must be **enforced by the CLI**, not requested in the prompt. If it cannot be
  enforced, or an option is not supported, fail with `error(msg, 0)`.
- Prefer `stdin` for the prompt. If it must be an argument, put `--` before it.
- In `on_line`, set `r.text` (final answer only), `r.error`, `r.session_id`, `r.cost_usd` and
  `r.usage = { input =, output = }`, and count the answers of the model in `r.requests` only if the CLI tells them apart. Ignore lines you do not recognize. Without `on_line`, all of stdout
  is the answer.
- Optional `approvals = { read(line), answer(request, allow, why, unlimited) }` (`unlimited` lifts a
  step-limit question): the CLI asks for permission on stdout
  and waits on stdin, and the page of `teia ui` answers, in a chat or for a worker that edits (`read_mode = true`: also
  for one that reads). `command` then honours `o.ask` and returns `approvals = true`. See `claude.lua`.
  Without it, a direct chat with the level **Ask** is read-only. An optional `approvals.cancel(proc, done)`
  stops an agent that keeps stdin open. An optional `approvals.auto_approve(request, level, cwd)` says what
  a level answers by itself (see `aranha.lua` and `pi.lua`).
- Capture real output with `teia events <id>` and add a parser test with those lines to `tests/run.lua`.
- With the real CLI, check: a read, a refused write in read mode, an edit, a resumed session, a failure.

## Tool

If isolated Lua is enough (reading files, delegating, computing), no code change is needed: ask
`teia chat` to create it with `save_tool`. The steps below are for tools that need the core.

Tools are what the model inside teia can call. Add one only if `read_file`, `delegate` or `run_lua`
cannot do the job: each tool costs context in every request.

```lua
-- runtime/teia/tools_acme.lua
local files = require("teia.files")
local tools = require("teia.tools")

tools.register({
  name = "count_lines",
  access = "read",                     -- "read", "write" or "orchestrate": only shown in the settings
  capability = "read_project",         -- what a policy checks (policy.lua); without it none can deny the tool
  description = "Counts the lines of a text file.",
  parameters = { path = { type = "string", description = "Path, absolute or relative to the project" } },
  required = { "path" },
  -- advice = "...",                   -- optional: told to the model after repeated failures
  run = function(args, ctx)            -- returns text; error(msg, 0) goes back to the model
    local n = 0
    for _ in files.lines(files.read(files.resolve(args.path, ctx))) do n = n + 1 end
    return tostring(n)
  end,
})
```

1. Load it in `runtime/teia/boot.lua`, next to the other `require("teia.tools_...")` lines.
2. Send every path through `files.resolve` and every delegation through `delegation.lua`.
3. Ask with `ctx.approve(question, kind)` before any effect outside teia; `kind` (such as `"edit"` or
   `"cmd"`) decides which approval level answers by itself. It does not check a policy: the tool does that
   with `policy.decide_for` (see `tools_code.lua`). With no terminal or page to ask on it returns false
   (except `"edit"` under `teia ask --edit`). When no approval level may answer silently, pass a table of
   options instead of `kind` (see `service/extension_tools.lua`).
4. Cap the size of the output and say how to get the rest.
5. For long work, register an undo with `ctx.turn:on_cancel(fn)` so Ctrl-C stops it.
6. In `tests/agent.py`, add the name to the expected set in `simple_answer` and test the tool,
   including its refusals.
7. Add the file to the Map in `AGENTS.md` (one row, like the other `tools_*.lua`).

To expose something to `run_lua` scripts, add a method in `runlua.lua` (which validates it) and its
counterpart in `sandbox.lua`, and describe it in `tools_lua.lua`.
