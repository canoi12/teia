local runlua = require("mico.runlua")
local tools = require("mico.tools")
local util = require("mico.util")

tools.register({
  name = "run_lua",
  description = [[Runs a Lua 5.1 script in an isolated process and returns what it prints plus its return value (tables come out as JSON).
Use it when the work needs logic: steps that depend on earlier ones, loops, retries, many files, filtering large results. For standalone tasks, delegate is enough.
The script cannot access files, the network or commands directly; it only has Lua's pure libraries (string, table, math...) and:
  mico.read(path) -> content; mico.list(dir) -> {{name=,type=}}; mico.find(part_of_path, dir) -> {paths}
  mico.search(text, {path=, name=, ignore_case=}) -> {{file=, line=, text=}}
  mico.agents() -> {{name=, description=}}
  mico.spawn(agent, {prompt=, mode="read"|"edit", cwd=, model=, timeout=seconds}) -> w   (does not wait)
  w:wait() -> r; w:cancel(); mico.wait_all({w1, w2}) -> {r1, r2}; mico.wait_any({w1, w2}) -> r, w
  r has ok, status, text, error, id, cost_usd
  mico.go(fn, ...) -> task with :wait(); mico.sleep(seconds); mico.json.encode/decode
Failures in mico.* functions are Lua errors (use pcall); a worker's failure shows in r.ok and r.error. Workers still running when the script ends are cancelled. State does not persist between scripts.
Example:
  local a = mico.spawn("claude", { prompt = "List the likely causes of bug X in src/" })
  local b = mico.spawn("codex", { prompt = "List the likely causes of bug X in src/" })
  for _, r in ipairs(mico.wait_all({ a, b })) do print(r.agent, r.ok and r.text or r.error) end]],
  parameters = { code = { type = "string", description = "Lua code" } },
  required = { "code" },
  run = function(a, ctx)
    local r = runlua.run(a.code, ctx)
    local parts = {}
    if r.output ~= "" then parts[#parts + 1] = r.output end
    if r.value then
      local v, was_cut = util.cut(r.value, 24000)
      parts[#parts + 1] = "[return value]\n" .. v .. (was_cut and "\n[cut]" or "")
    end
    if not r.ok then
      parts[#parts + 1] = r.error
      error(table.concat(parts, "\n"), 0)
    end
    return #parts > 0 and table.concat(parts, "\n") or "(the script finished without printing anything)"
  end,
})
