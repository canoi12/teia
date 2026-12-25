---
name: mico-scripts
description: Write Lua scripts that orchestrate several AI coding agents with mico. Use for parallel work, pipelines where one step feeds the next, retries, voting or review loops, or any multi-agent flow run with `mico script.lua`.
---

# Writing mico scripts

A script is plain Lua 5.1 (LuaJIT) with a global `mico` and its arguments in `arg`. It runs as a
coroutine: waiting functions look synchronous while workers run in parallel.

```lua
-- usage: mico review.lua <directory>
local cwd = assert(arg[1], "usage: mico review.lua <directory>")

local workers = {}
for _, topic in ipairs({ "error handling", "concurrency" }) do
  workers[#workers + 1] = mico.spawn("claude", {
    cwd = cwd, mode = "read", timeout = 600,
    prompt = "Review " .. topic .. " in src/. List each problem as file:line and one sentence.",
  })
end

local failed = 0
for _, r in ipairs(mico.wait_all(workers)) do
  print(("## %s (%s)\n%s\n"):format(r.agent, r.status, r.text or r.error))
  if not r.ok then failed = failed + 1 end
end
return failed == 0 and 0 or 1
```

## API

- `mico.spawn(agent, opts) -> w` starts or queues a worker and returns at once. `opts`: `prompt`
  (required), `cwd`, `mode` (`"read"` by default, or `"edit"`), `model`, `session`, `timeout` and
  `idle_timeout` in seconds, `max_cost_usd` (claude only; the others refuse it), `acp` (`true` to
  run over ACP instead of CLI JSONL for agents that support it).
- `w:wait([seconds]) -> r`, or `nil, "timeout"` while the worker goes on; `w:cancel()`.
- `mico.wait_all(ws, { timeout = s }) -> results, all_done`, in the order of the list.
- `mico.wait_any(ws, { timeout = s }) -> r, w`, or `nil, "timeout"`.
- `mico.go(fn, ...) -> task` with `task:wait()`; `mico.sleep(seconds)`.
- `mico.exec(argv, { cwd =, timeout =, stdin = }) -> { ok, code, stdout, stderr, error }` runs a plain
  command. `argv` is a list; there is no shell.
- `mico.set_parallel(n)` sets how many workers run at once (default 4).
- `mico.json.encode(v)`, `mico.json.decode(s)`.

A result `r` has `ok`, `status`, `text`, `error`, `id`, `agent`, `session_id`, `cost_usd`, `usage` and
`duration`; edits in a git repository add `changes` (summary) and `diff`. A worker that fails does not raise an
error: check `r.ok`.

## Guidelines

- **Write complete prompts.** Each worker starts with no context: give paths, constraints and the exact
  output format you will parse.
- **Never let two workers edit the same files at once.** Split by directory, run them in sequence, or
  give each one its own git worktree as `cwd`.
- **Keep `mode = "read"`** unless the step must change files and the user agreed to edits. Scripts do
  not ask for approval: `mode = "edit"` takes effect immediately.
- **Verify with commands, not with reports.** After an edit, run the build or tests with `mico.exec` and
  feed failures back.
- **Bound every loop** and set `timeout`. Agents cost money and can hang.
- Whatever is still running when the script ends is stopped, so wait for what matters.

## Fix until the tests pass

```lua
local cwd, session = arg[1], nil
for attempt = 1, 3 do
  local t = mico.exec({ "make", "test" }, { cwd = cwd, timeout = 600 })
  if t.ok then print("tests pass"); return 0 end
  if t.error then error(t.error, 0) end
  local r = mico.spawn("codex", {
    cwd = cwd, mode = "edit", session = session, timeout = 1200,
    prompt = "Fix the cause of this test failure; do not change the tests.\n\n"
      .. (t.stdout .. t.stderr):sub(-6000),
  }):wait()
  if not r.ok then error(r.error, 0) end
  session = r.session_id -- the next attempt keeps the context
end
return mico.exec({ "make", "test" }, { cwd = cwd, timeout = 600 }).ok and 0 or 1
```

## Scripts for the `run_lua` tool

The model inside mico can also write scripts, but they run isolated: no `mico.exec`, `io`, `require` or
`arg`. They read through `mico.read`, `mico.list`, `mico.find` and `mico.search`, and edits ask the user
for approval. The full list is in the tool's description, in `runtime/mico/tools_lua.lua`.
