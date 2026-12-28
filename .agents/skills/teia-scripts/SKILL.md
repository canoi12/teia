---
name: teia-scripts
description: Write Lua scripts that orchestrate several AI coding agents with teia. Use for parallel work, pipelines where one step feeds the next, retries, voting or review loops, or any multi-agent flow run with `teia script.lua`.
---

# Writing teia scripts

A script is plain Lua 5.1 (LuaJIT) with a global `teia` and its arguments in `arg`. It runs as a
coroutine: waiting functions look synchronous while workers run in parallel.

```lua
-- usage: teia review.lua <directory>
local cwd = assert(arg[1], "usage: teia review.lua <directory>")

local workers = {}
for _, topic in ipairs({ "error handling", "concurrency" }) do
  workers[#workers + 1] = teia.spawn("claude", {
    cwd = cwd, mode = "read", timeout = 600,
    prompt = "Review " .. topic .. " in src/. List each problem as file:line and one sentence.",
  })
end

local failed = 0
for _, r in ipairs(teia.wait_all(workers)) do
  print(("## %s (%s)\n%s\n"):format(r.agent, r.status, r.text or r.error))
  if not r.ok then failed = failed + 1 end
end
return failed == 0 and 0 or 1
```

## API

- `teia.spawn(agent, opts) -> w` starts or queues a worker and returns at once. `opts`: `prompt`
  (required), `cwd`, `mode` (`"read"` by default, or `"edit"`), `model`, `session`, `timeout` and
  `idle_timeout` in seconds, `max_cost_usd` (claude only; the others refuse it), `acp` (`true` to
  run over ACP instead of CLI JSONL for agents that support it), `effort`, `quiet`, `cancel_grace`,
  `on_line`. The full list is in [docs/CLI.md](../../../docs/CLI.md).
- `w:wait([seconds]) -> r`, or `nil, "timeout"` while the worker goes on; `w:cancel()`.
- `teia.wait_all(ws, { timeout = s }) -> results, all_done`, in the order of the list. The entry of a
  worker that did not finish is only `{ ok = false, id, agent, status }`, with no `text` or `error`.
- `teia.wait_any(ws, { timeout = s }) -> r, w`, or `nil, "timeout"`.
- `teia.go(fn, ...) -> task` with `task:wait()`; `teia.sleep(seconds)`.
- `teia.exec(argv, { cwd =, timeout =, stdin = }) -> { ok, code, stdout, stderr, error }` runs a plain
  command. `argv` is a list; there is no shell. Without `timeout` it is 120 s; `env`, `max_output` and
  `keep` also exist.
- `teia.set_parallel(n)` sets how many workers run at once (default 4).
- `teia.json.encode(v)`, `teia.json.decode(s)`.
- `teia.models(opts)` and `teia.agent.register(name, profile)`: see [docs/CLI.md](../../../docs/CLI.md).

A result `r` has `ok`, `status`, `text`, `error`, `id`, `agent`, `session_id`, `cost_usd`, `usage`,
`duration`, `effort`, `cost_estimated`, `waited` (seconds spent waiting for the user) and `requests` (calls to the model, nil when the agent does not tell); edits in a git repository add `changes` (summary) and `diff`. A worker that fails does not raise an
error: check `r.ok`.

## Guidelines

- **Write complete prompts.** Each worker starts with no context: give paths, constraints and the exact
  output format you will parse.
- **Never let two workers edit the same files at once.** Split by directory, run them in sequence, or
  give each one its own git worktree as `cwd`.
- **Keep `mode = "read"`** unless the step must change files and the user agreed to edits. Scripts do
  not ask for approval: `mode = "edit"` takes effect immediately.
- **Verify with commands, not with reports.** After an edit, run the build or tests with `teia.exec` and
  feed failures back.
- **Bound every loop** and set `timeout`. Agents cost money and can hang.
- Whatever is still running when the script ends is stopped, so wait for what matters.

## Fix until the tests pass

```lua
local cwd, session = arg[1], nil
for attempt = 1, 3 do
  local t = teia.exec({ "make", "test" }, { cwd = cwd, timeout = 600 })
  if t.ok then print("tests pass"); return 0 end
  if t.error then error(t.error, 0) end
  local r = teia.spawn("codex", {
    cwd = cwd, mode = "edit", session = session, timeout = 1200,
    prompt = "Fix the cause of this test failure; do not change the tests.\n\n"
      .. (t.stdout .. t.stderr):sub(-6000),
  }):wait()
  if not r.ok then error(r.error, 0) end
  session = r.session_id -- the next attempt keeps the context
end
return teia.exec({ "make", "test" }, { cwd = cwd, timeout = 600 }).ok and 0 or 1
```

## Scripts for the `run_lua` tool

The model inside teia can also write scripts, but they run isolated: no `teia.exec`, `io`, `require` or
`arg`. They read through `teia.read`, `teia.list`, `teia.find` and `teia.search`, and have no way to write.
They can start workers (`teia.spawn`, `w:wait`, `w:cancel`, `teia.wait_all`, `teia.wait_any`) and use
`teia.go`, `teia.sleep`, `teia.agents`, `teia.models` and `teia.json`. The only way a script changes
anything is a worker with `mode = "edit"`, which goes through the usual delegation approvals. Limits: 20 s
of CPU, 512 MB of memory, 32 workers and 1 hour of wall time. The full list is in the tool's description,
in `runtime/teia/tools_lua.lua`.
