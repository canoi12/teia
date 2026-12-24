-- Runtime tests with fake agents (sh). Run: mico tests/run.lua
local store = require("mico.store")
local core = require("mico.core")
local count = 0
local function test(name, fn)
  local t0 = core.hrtime()
  local ok, err = xpcall(fn, debug.traceback)
  if not ok then error("FAILED: " .. name .. "\n" .. err, 0) end
  count = count + 1
  print(("ok  %-52s %5.0f ms"):format(name, core.hrtime() - t0))
end
local function eq(a, b) if a ~= b then error(("expected %s, got %s"):format(tostring(b), tostring(a)), 2) end end
local function throws(pat, fn, ...)
  local ok, err = pcall(fn, ...)
  if ok or not tostring(err):find(pat) then error("expected an error with '" .. pat .. "', got " .. tostring(err), 2) end
end

-- The prompt is the sh script itself.
mico.agent.register("sh", { command = function(o) return { argv = { "sh", "-c", o.prompt }, stdin = o.input } end })
local function sh(prompt, o) o = o or {}; o.prompt = prompt; return mico.spawn("sh", o) end

test("json: round trip", function()
  local s = [[{"a":[],"b":{},"c":null,"d":[1,2.5,"\u00e7"],"e":true}]]
  local v = mico.json.decode(s)
  eq(v.c, mico.json.null); eq(v.d[3], "ç")
  eq(mico.json.encode(v.a), "[]"); eq(mico.json.encode(v.b), "{}"); eq(mico.json.encode(v.d), '[1,2.5,"ç"]')
  eq((mico.json.decode("{")), nil)
  local cyc = {}; cyc.x = cyc
  for _, bad in ipairs({ cyc, { 1, x = 2 }, { [10] = 1 }, { f = print }, 0 / 0, "\255" }) do
    local r, e = mico.json.encode(bad); eq(r, nil); assert(e)
  end
  eq((mico.json.decode(("["):rep(5000) .. ("]"):rep(5000))), nil)
end)

test("worker: success, text and record", function()
  local r = sh("echo one; echo two"):wait()
  eq(r.ok, true); eq(r.status, "succeeded"); eq(r.text, "one\ntwo")
  local t = store.query("SELECT * FROM tasks WHERE id = ?", r.id)[1]
  eq(t.status, "succeeded"); eq(t.text, "one\ntwo")
  eq(store.query("SELECT count(*) n FROM events WHERE task_id = ?", r.id)[1].n, 2)
end)

test("worker: failure carries code and stderr", function()
  local r = sh("echo bad >&2; exit 3"):wait()
  eq(r.ok, false); eq(r.status, "failed"); eq(r.exit_code, 3); eq(r.stderr, "bad\n")
end)

test("worker: large stdin and output without newline", function()
  eq(#sh("cat", { input = ("x"):rep(3e6) }):wait().text, 3e6)
end)

test("worker: child that ignores stdin does not crash mico", function()
  eq(sh("exec 0<&-; echo ok", { input = ("x"):rep(3e6) }):wait().text, "ok")
end)

test("wait_all runs in parallel and keeps order", function()
  local t0 = core.hrtime()
  local r, all = mico.wait_all({ sh("sleep 0.4; echo a"), sh("sleep 0.2; echo b"), sh("echo c") })
  eq(all, true); eq(r[1].text .. r[2].text .. r[3].text, "abc")
  assert(core.hrtime() - t0 < 700, "did not run in parallel")
end)

test("parallelism limit queues", function()
  mico.set_parallel(1)
  local a, b = sh("sleep 0.2"), sh("true")
  eq(a.status, "running"); eq(b.status, "queued")
  mico.wait_all({ a, b }); mico.set_parallel(4)
  assert(b.result.ok)
end)

test("wait_any returns the first", function()
  local slow, fast = sh("sleep 5"), sh("echo fast")
  local r, w = mico.wait_any({ slow, fast })
  eq(w, fast); eq(r.text, "fast"); slow:cancel()
  eq(slow:wait().status, "cancelled")
end)

test("wait with timeout does not kill the worker", function()
  local w = sh("sleep 0.4; echo end")
  local r, why = w:wait(0.05); eq(r, nil); eq(why, "timeout")
  local rs, all = mico.wait_all({ w }, { timeout = 0.05 }); eq(all, false); eq(rs[1].status, "running")
  eq(w:wait().text, "end")
end)

test("timeout stops the whole tree", function()
  local pidfile = os.tmpname()
  local r = sh("sleep 30 & echo $! > " .. pidfile .. "; wait", { timeout = 0.2 }):wait()
  eq(r.status, "timeout")
  local pid = tonumber(io.open(pidfile):read("*a")); os.remove(pidfile)
  mico.sleep(0.1)
  eq(core.alive(pid), false)
end)

test("process that ignores SIGTERM gets SIGKILL", function()
  local r = sh("trap '' TERM; while :; do sleep 0.1; done", { timeout = 0.1 }):wait()
  eq(r.status, "timeout"); assert(r.duration < 4)
end)

test("inactivity stops, activity renews", function()
  eq(sh("sleep 5", { idle_timeout = 0.2 }):wait().status, "idle_timeout")
  eq(sh("for i in 1 2 3 4 5; do sleep 0.1; echo $i; done", { idle_timeout = 0.4 }):wait().status, "succeeded")
end)

test("endless output is cut", function()
  eq(sh("cat /dev/zero", { max_output = 100000 }):wait().status, "output_limit")
end)

test("grandchild holding the pipe does not block the end", function()
  local r = sh("sleep 3 & echo ready"):wait()
  eq(r.text, "ready"); assert(r.duration < 2)
end)

test("cancel before starting", function()
  mico.set_parallel(1)
  local a, b = sh("sleep 0.1"), sh("echo never")
  b:cancel(); eq(b:wait().status, "cancelled"); eq(b.result.text, nil)
  a:wait(); mico.set_parallel(4)
end)

test("usage errors are clear", function()
  throws("unknown agent", mico.spawn, "does-not-exist", { prompt = "x" })
  throws("prompt", mico.spawn, "sh", {})
  throws("mode", mico.spawn, "sh", { prompt = "x", mode = "root" })
  assert(sh("true", { cwd = "/does/not/exist" }):wait().error:find("cwd"))
  assert(mico.exec({ "command-that-does-not-exist" }).error:find("cannot run"))
  throws("mico.go", coroutine.wrap(function() mico.sleep(0.01) end))
end)

test("mico.go: returns, errors and many tasks", function()
  local a, b, c = mico.go(function(x) mico.sleep(0.01); return x, nil, 3 end, 1):wait()
  eq(a, 1); eq(b, nil); eq(c, 3)
  throws("boom", function() mico.go(function() error("boom") end):wait() end)
  local ts, sum = {}, 0
  for i = 1, 2000 do ts[i] = mico.go(function() mico.sleep(0.001); return i end) end
  for _, t in ipairs(ts) do sum = sum + t:wait() end
  eq(sum, 2001000)
end)

test("environment: depth and override", function()
  eq(mico.exec({ "sh", "-c", "echo $MICO_DEPTH$FOO" }, { env = { FOO = "x" } }).stdout, (core.depth + 1) .. "x\n")
end)

local runlua = require("mico.runlua")
local Turn = require("mico.turn")
local function lua(code, o)
  o = o or {}
  return runlua.run(code, { cwd = o.cwd or core.cwd(), turn = o.turn or Turn.new(), notify = function() end,
    approve = o.approve or function() return false end })
end
local function value(code, o)
  local r = lua(code, o)
  if not r.ok then error(r.error, 2) end
  return r.value
end

test("run_lua: output, return value and errors", function()
  local r = lua('print("a", nil, 1); print("b"); return "end"')
  eq(r.ok, true); eq(r.output, "a\tnil\t1\nb"); eq(r.value, "end")
  eq(value("return {1,2}"):gsub("%s", ""), "[1,2]"); eq(value("local x = 1"), nil)
  r = lua('print("before"); error("boom")'); eq(r.ok, nil); eq(r.output, "before"); assert(r.error:find("script:1: boom"))
  assert(lua("this is not lua").error:find("script:1:"))
  assert(lua("coroutine.yield()").error:find("never happen"))
  eq(value('return "\255"'), "\239\191\189")
  eq(lua('print({ 1, "a" }, setmetatable({}, { __tostring = function() return "T" end }))').output, '[1,"a"]\tT')
  assert(#lua('for i = 1, 5000 do print(("x"):rep(100)) end').output < 30000)
end)
test("run_lua: orchestrates workers", function()
  eq(value([[
    local a, b = mico.spawn("sh", { prompt = "sleep 0.2; echo a" }), mico.spawn("sh", { prompt = "echo b" })
    local r, w = mico.wait_any({ a, b })
    assert(w == b and r.text == "b" and a.status == "running")
    local rs, all = mico.wait_all({ a, b })
    local n = 0
    repeat n = n + 1; local r = mico.spawn("sh", { prompt = "test " .. n .. " = 3" }):wait() until r.ok
    local slow = mico.spawn("sh", { prompt = "sleep 9" })
    assert(select(2, slow:wait(0.05)) == "timeout"); slow:cancel()
    return rs[1].text .. rs[2].text .. tostring(all) .. n .. slow:wait().status]]), "abtrue3cancelled")
end)
test("run_lua: whatever is left running is cancelled", function()
  value('mico.spawn("sh", { prompt = "sleep 30" }); return "x"')
  mico.sleep(0.05)
  eq(store.query("SELECT status FROM tasks ORDER BY id DESC LIMIT 1")[1].status, "cancelled")
  local turn = Turn.new()
  local t = mico.go(function() return lua('mico.spawn("sh", { prompt = "sleep 30" }):wait()', { turn = turn }) end)
  mico.sleep(0.2); turn:cancel()
  assert(t:wait().error:find("cancelled"))
  mico.sleep(0.05)
  eq(store.query("SELECT status FROM tasks ORDER BY id DESC LIMIT 1")[1].status, "cancelled")
end)
test("run_lua: same permissions as the tools", function()
  local asked = 0
  local function yes() asked = asked + 1; return true end
  assert(lua('return mico.read("/etc/hostname")').error:find("did not authorize"))
  assert(value('return mico.read("/etc/hostname")', { approve = yes })); eq(asked, 1)
  assert(lua('mico.spawn("sh", { prompt = "true", mode = "edit" })').error:find("did not authorize"))
  assert(lua('mico.spawn("sh", { prompt = "true", cwd = "/" })').error:find("did not authorize"))
  assert(lua('mico.spawn("sh", { prompt = "true", mode = "all" })').error:find("mode"))
  assert(lua('for i = 1, 40 do mico.spawn("sh", { prompt = "true" }) end').error:find("limit of 32"))
end)
test("run_lua: environment has no way out", function()
  eq(value([[
    local out = {}
    for _, k in ipairs({ "io", "require", "package", "debug", "ffi", "jit", "dofile", "loadfile", "getfenv", "setfenv", "newproxy" }) do
      if _G[k] ~= nil then out[#out + 1] = k end
    end
    for _, k in ipairs({ "execute", "remove", "getenv", "exit", "rename", "tmpname" }) do
      if os[k] ~= nil then out[#out + 1] = k end
    end
    local bc = ("").dump and ("").dump(function() end)
    if bc and load(bc) then out[#out + 1] = "bytecode" end
    if load("return mico")() ~= mico then out[#out + 1] = "load" end
    return table.concat(out, ",")]]), "")
end)
test("run_lua: memory and too many requests", function()
  assert(lua('local t = {} for i = 1, 1e4 do t[i] = ("x"):rep(1e7 + i) end').error:find("memory"))
  assert(lua('for i = 1, 3e4 do pcall(mico.agents) end').error:find("too many requests"))
end)

-- Real formats captured from each CLI.
local function parse(agent, lines)
  local p, r = require("mico.agents." .. agent), {}
  for _, l in ipairs(lines) do p.on_line(l, r) end
  return r
end
test("parser: claude", function()
  local r = parse("claude", { "junk", '{"type":"system","subtype":"init","session_id":"s1"}',
    '{"type":"result","subtype":"success","is_error":false,"result":"banana","session_id":"s1","total_cost_usd":0.5,"usage":{"input_tokens":4,"cache_read_input_tokens":6,"output_tokens":3}}' })
  eq(r.text, "banana"); eq(r.session_id, "s1"); eq(r.cost_usd, 0.5); eq(r.usage.input, 10); eq(r.error, nil)
  eq(parse("claude", { '{"type":"result","subtype":"error_max_budget_usd","is_error":true}' }).error, "error_max_budget_usd")
end)
test("parser: opencode", function()
  local r = parse("opencode", { '{"type":"step_start","sessionID":"s"}', '{"type":"text","part":{"text":"draft"}}',
    '{"type":"step_finish","part":{"cost":0.1,"tokens":{"input":5,"output":1,"cache":{"read":2,"write":0}}}}',
    '{"type":"step_start","sessionID":"s"}', '{"type":"text","part":{"text":"final"}}',
    '{"type":"step_finish","part":{"cost":0.2,"tokens":{"input":5,"output":1}}}' })
  eq(r.text, "final"); eq(r.usage.input, 12); assert(math.abs(r.cost_usd - 0.3) < 1e-9)
  assert(parse("opencode", { '{"type":"error","error":{"type":"x","message":"no credit"}}' }).error:find("no credit"))
end)
test("parser: codex", function()
  local r = parse("codex", { '{"type":"thread.started","thread_id":"t"}',
    '{"type":"item.completed","item":{"type":"agent_message","text":"banana"}}',
    '{"type":"turn.completed","usage":{"input_tokens":9,"output_tokens":2}}' })
  eq(r.text, "banana"); eq(r.session_id, "t"); eq(r.usage.input, 9)
end)

print(count .. " tests ok")
