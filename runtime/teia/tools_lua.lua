local runlua = require("teia.runlua")
local tools = require("teia.tools")

tools.register({
  name = "run_lua", access = "orchestrate",
  description = [[Runs a Lua 5.1 script in an isolated process and returns what it prints plus its return value (tables come out as JSON).
Use it when the work needs logic: steps that depend on earlier ones, loops, retries, many files, filtering large results. For standalone tasks, delegate is enough.
The script cannot access files, the network or commands directly; it only has Lua's pure libraries (string, table, math...) and:
  teia.read(path) -> content; teia.list(dir) -> {{name=,type=}}; teia.find(part_of_path, dir) -> {paths}
  teia.search(text, {path=, name=, ignore_case=, regex=, queries=, context=, count=, limit=}) -> {{file=, line=, text=}}
  teia.outline(path) -> {lines=, items=, text=}; teia.symbols(query|{map=,path=}) -> {{path=, line=, kind=, name=, sig=}} | map
  teia.edit(path, old, new, {replace_all=}) or teia.edit(path, {{old_text=, new_text=, replace_all=}}); teia.write(path, content)
  teia.edit_batch({{path=, old_text=, new_text=} | {path=, edits={...}} | {path=, content=}}); teia.exec(cmd, {cwd=, timeout=}) -> {ok=, code=, stdout=, stderr=, text=}
  teia.agents() -> {{name=, description=}}
  teia.models({agent=, provider=, query=}) -> {model_ids} (or {providers=, agents=} with no filter)
  teia.mcp_list(server?) -> servers | {id=, tools=}; teia.mcp_call(server, tool, args?) -> text
  teia.spawn(agent, {prompt=, mode="read"|"edit", cwd=, model=, effort=, timeout=seconds}) -> w   (does not wait)
  w:wait() -> r; w:cancel(); teia.wait_all({w1, w2}) -> {r1, r2}; teia.wait_any({w1, w2}) -> r, w
  r has ok, status, text, error, id, duration, cost_usd, effort, requests
  teia.go(fn, ...) -> task with :wait(); teia.sleep(seconds); teia.json.encode/decode
Failures in teia.* functions are Lua errors (use pcall); a worker's failure shows in r.ok and r.error. Workers still running when the script ends are cancelled. State does not persist between scripts.
Example:
  local a = teia.spawn("claude", { prompt = "List the likely causes of bug X in src/" })
  local b = teia.spawn("aranha", { prompt = "List the likely causes of bug X in src/" })
  for _, r in ipairs(teia.wait_all({ a, b })) do print(r.agent, r.ok and r.text or r.error) end]],
  parameters = { code = { type = "string", description = "Lua code" } },
  required = { "code" },
  advice = "read @skills/lua/SKILL.md for Lua 5.1 / LuaJIT syntax and sandbox specifics, inspect the error line, or simplify the script",
  run = function(a, ctx) return runlua.text(runlua.run(a.code, ctx), ctx.max_output) end,
})
