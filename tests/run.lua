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
test("parser: pi", function()
  local r = parse("pi", { "junk",
    '{"type":"session","version":3,"id":"s-pi","timestamp":"2026-12-24T20:00:00.000Z","cwd":"/tmp"}',
    '{"type":"message_end","message":{"role":"assistant","stopReason":"toolUse","content":[{"type":"thinking","thinking":"plan"},{"type":"text","text":"draft"},{"type":"toolCall","id":"c1","name":"read","arguments":{}}],"usage":{"input":10,"output":5,"cacheRead":2,"cacheWrite":1,"reasoning":3,"cost":{"total":0.1}}}}',
    '{"type":"message_end","message":{"role":"assistant","stopReason":"error","errorMessage":"529 overloaded","content":[],"usage":{"input":0,"output":0,"cacheRead":0,"cacheWrite":0,"cost":{"total":0}}}}',
    '{"type":"message_end","message":{"role":"assistant","stopReason":"stop","content":[{"type":"text","text":"final"}],"usage":{"input":4,"output":3,"cacheRead":6,"cacheWrite":0,"cost":{"total":0.2}}}}' })
  eq(r.text, "final"); eq(r.session_id, "s-pi"); eq(r.error, nil)
  eq(r.usage.input, 23); eq(r.usage.output, 8); assert(math.abs(r.cost_usd - 0.3) < 1e-9)
  assert(parse("pi", { '{"type":"message_end","message":{"role":"assistant","stopReason":"error","errorMessage":"402: no credit"}}' }).error:find("no credit"))
  local trunc = parse("pi", { '{"type":"message_end","message":{"role":"assistant","stopReason":"length","content":[{"type":"text","text":"half"}]}}' })
  eq(trunc.text, "half"); assert(trunc.error:find("truncated"))
  eq(parse("pi", { '{"type":"agent_settled","aborted":true}' }).error, "pi aborted")
end)
test("command: pi", function()
  local pi = require("mico.agents.pi")
  local function has_pair(argv, flag, val)
    for i = 1, #argv - 1 do
      if argv[i] == flag and argv[i + 1] == val then return true end
    end
    return false
  end
  local function has(argv, flag)
    for i = 1, #argv do if argv[i] == flag then return true end end
    return false
  end
  local c = pi.command({ mode = "read", prompt = "@secret.txt hi" })
  eq(c.stdin, "@secret.txt hi")
  assert(has_pair(c.argv, "--mode", "json"))
  assert(has_pair(c.argv, "--tools", "read,grep,find,ls"))
  assert(has(c.argv, "--no-mcp"))
  assert(has_pair(c.argv, "--exclude-tools", "mcp__*"))
  local ce = pi.command({ mode = "edit", prompt = "edit" })
  assert(not has(ce.argv, "--tools") and not has(ce.argv, "--no-mcp"))
  local cr = pi.command({ mode = "edit", session = "s1", model = "provider/m", prompt = "cont" })
  assert(has_pair(cr.argv, "--session", "s1"))
  assert(has_pair(cr.argv, "--tools", "+read,+bash,+edit,+write"))
  assert(has_pair(cr.argv, "--model", "provider/m"))
  local ok, err = pcall(pi.command, { mode = "read", prompt = "hi", max_cost_usd = 1 })
  assert(not ok and tostring(err):find("max_cost_usd"))
end)

test("command and parser: agy", function()
  local agy = require("mico.agents.agy")
  local function has_pair(argv, flag, val)
    for i = 1, #argv - 1 do
      if argv[i] == flag and argv[i + 1] == val then return true end
    end
    return false
  end
  local function has(argv, flag)
    for i = 1, #argv do if argv[i] == flag then return true end end
    return false
  end

  local cr = agy.command({ mode = "read", prompt = "--flag-like hi", model = "gemini-4-neon-high", session = "c1" })
  eq(cr.stdin, nil)
  assert(has_pair(cr.argv, "--output-format", "stream-json"))
  assert(has(cr.argv, "--disable-slash-commands"))
  assert(has_pair(cr.argv, "--mode", "plan"))
  assert(has_pair(cr.argv, "--model", "gemini-4-neon-high"))
  assert(has_pair(cr.argv, "--resume", "c1"))
  assert(has(cr.argv, "-p=--flag-like hi"))

  local ce = agy.command({ mode = "edit", prompt = "fix it" })
  assert(has_pair(ce.argv, "--mode", "accept-edits"))
  assert(has(ce.argv, "-p=fix it"))
  throws("max_cost_usd", agy.command, { mode = "read", prompt = "hi", max_cost_usd = 1 })

  local r, evs = {}, {}
  local function emit(ev) evs[#evs + 1] = ev end
  for _, l in ipairs({
    "not json",
    '{"event":"init","conversation_id":"conv-1"}',
    '{"event":"step_update","step_update":{"step_index":1,"step_type":"tool","tool_name":"read_file","state":"ACTIVE","tool_info":{"name":"read_file","parameters":{"Path":"a.lua"}}}}',
    '{"event":"step_update","step_update":{"step_index":2,"step_type":"tool","tool_info":{"name":"replace_file_content","parameters":{"TargetFile":"b.lua"}},"state":"DONE"}}',
    '{"event":"step_update","step_update":{"step_index":3,"step_type":"tool","tool_name":"run_command","state":"FAILED","tool_info":{"parameters":{"CommandLine":"make test"}}}}',
    '{"event":"step_update","step_update":{"step_index":4,"step_type":"agent_response","text_delta":"working..."}}',
    '{"event":"result","result":{"conversation_id":"conv-1","status":"SUCCESS","response":"banana","usage":{"input_tokens":10,"cache_read_tokens":5,"output_tokens":4}}}',
  }) do agy.on_line(l, r, emit) end
  eq(r.session_id, "conv-1"); eq(r.text, "banana"); eq(r.error, nil)
  eq(r.usage.input, 15); eq(r.usage.output, 4)
  eq(#evs, 4)
  eq(evs[1].id, "1"); eq(evs[1].kind, "read"); eq(evs[1].title, "read_file"); eq(evs[1].detail, "a.lua"); eq(evs[1].status, "running")
  eq(evs[2].id, "2"); eq(evs[2].kind, "edit"); eq(evs[2].title, "replace_file_content"); eq(evs[2].detail, "b.lua"); eq(evs[2].status, "done")
  eq(evs[3].id, "3"); eq(evs[3].kind, "cmd"); eq(evs[3].detail, "make test"); eq(evs[3].status, "error")
  eq(evs[4].id, "4"); eq(evs[4].kind, "text"); eq(evs[4].detail, "working...")

  local r_err = {}
  agy.on_line('{"event":"result","result":{"status":"ERROR","error":"quota exceeded"}}', r_err)
  eq(r_err.error, "quota exceeded")
  local r_err2 = {}
  agy.on_line('{"event":"result","result":{"status":"CANCELLED"}}', r_err2)
  eq(r_err2.error, "CANCELLED")

  local am, ae = agy.parse_models("Fetching available models...\r\n\27[1mgemini-4-neon-high\tGemini Neon (High)\27[0m\r\ngemini-4-carbon-low\tGemini Carbon (Low)\r\ngemini-4-neon-high\tDuplicate\r\n")
  eq(#am, 2); eq(am[1], "gemini-4-neon-high"); eq(am[2], "gemini-4-carbon-low"); eq(ae, nil)
  local bad_am, bad_ae = agy.parse_models("Fetching available models...\n")
  eq(bad_am, nil); eq(bad_ae, "agy listed no models")

  local au, aue = agy.parse_usage([[{
    "command":{"name":"usage","data":{"groups":[
      {"name":"Gemini Models","buckets":[
        {"window":"weekly","remaining_fraction":0.4,"reset_time":"2026-12-28T21:23:05Z"},
        {"window":"5h","remaining_fraction":0.25,"reset_time":"2026-12-25T01:35:43Z"}
      ]},
      {"name":"Claude and GPT models","buckets":[
        {"window":"weekly","remaining_fraction":1},
        {"window":"5h","remaining_fraction":0.9}
      ]}
    ]}}
  }]])
  eq(aue, nil); eq(au.label, "Antigravity"); eq(#au.windows, 4)
  eq(au.windows[1].label, "Gemini 7d"); assert(math.abs(au.windows[1].used_pct - 60) < 1e-9); eq(au.windows[1].resets_at, "2026-12-28T21:23:05Z")
  eq(au.windows[2].label, "Gemini 5h"); assert(math.abs(au.windows[2].used_pct - 75) < 1e-9)
  eq(au.windows[3].label, "Claude/GPT 7d"); eq(au.windows[3].used_pct, 0); eq(au.windows[3].resets_at, nil)
  eq(au.windows[4].label, "Claude/GPT 5h"); assert(math.abs(au.windows[4].used_pct - 10) < 1e-9)
  local bad_au, bad_aue = agy.parse_usage("{}")
  eq(bad_au, nil); assert(bad_aue:find("unrecognized"))
end)

test("command and parser: hermes", function()
  local hermes = require("mico.agents.hermes")
  local function has_pair(argv, flag, val)
    for i = 1, #argv - 1 do
      if argv[i] == flag and argv[i + 1] == val then return true end
    end
    return false
  end
  local function has(argv, flag)
    for i = 1, #argv do if argv[i] == flag then return true end end
    return false
  end

  throws("read%-only", hermes.command, { mode = "read", prompt = "hi" })
  throws("max_cost_usd", hermes.command, { mode = "edit", prompt = "hi", max_cost_usd = 1 })

  local ce = hermes.command({ mode = "edit", prompt = "hello", model = "openai/gpt-5", session = "hs1" })
  eq(ce.stdin, "hello")
  assert(has_pair(ce.argv, "--query-file", "-"))
  assert(has(ce.argv, "--oneshot"))
  assert(has_pair(ce.argv, "--format", "stream-json"))
  assert(has(ce.argv, "--yolo"))
  assert(has_pair(ce.argv, "-m", "openai/gpt-5"))
  assert(has_pair(ce.argv, "--resume", "hs1"))
  assert(has(ce.argv, "--no-restore-cwd"))

  local r, evs = {}, {}
  local function emit(ev) evs[#evs + 1] = ev end
  for _, l in ipairs({
    "Session: 20261224_1234",
    "session_id: hs1",
    '{"type":"tool_start","id":"t1","tool":"write_file","args":{"path":"x.lua"}}',
    '{"type":"tool_end","id":"t1","tool":"write_file"}',
    '{"type":"text","session_id":"hs1","text":"draft"}',
    '{"type":"result","session_id":"hs1","text":"done","tokens":{"input":8,"cache_read":2,"cache_write":1,"output":5},"exit_code":0}',
  }) do hermes.on_line(l, r, emit) end
  eq(r.session_id, "hs1"); eq(r.text, "done"); eq(r.error, nil)
  eq(r.usage.input, 11); eq(r.usage.output, 5)
  eq(#evs, 3)
  eq(evs[1].kind, "edit"); eq(evs[1].detail, "x.lua"); eq(evs[1].status, "running")
  eq(evs[2].id, "t1"); eq(evs[2].status, "done")
  eq(evs[3].kind, "text"); eq(evs[3].detail, "draft")

  local r_err = {}
  hermes.on_line('{"type":"result","exit_code":2,"error":"boom"}', r_err)
  eq(r_err.error, "boom")
  local r_err2 = {}
  hermes.on_line('{"type":"result","exit_code":3}', r_err2)
  eq(r_err2.error, "exited with code 3")
  local r_err3 = {}
  hermes.on_line('{"type":"error","message":"auth failed"}', r_err3)
  eq(r_err3.error, "auth failed")
end)

test("models: agent parsers", function()
  local pi = require("mico.agents.pi")
  local pm, pe = pi.parse_models("\27[1mprovider    model                  context\27[0m\r\nclinepass   cline-pass/deepseek    1M\r\nanthropic   claude-sonnet-4        200K\r\nclinepass   cline-pass/deepseek    1M\r\n")
  eq(#pm, 2); eq(pm[1], "clinepass/cline-pass/deepseek"); eq(pm[2], "anthropic/claude-sonnet-4"); eq(pe, nil)
  local bad_pm, bad_pe = pi.parse_models("no header here")
  eq(bad_pm, nil); assert(bad_pe:find("no header"))
  local empty_pm, empty_pe = pi.parse_models("")
  eq(empty_pm, nil); eq(empty_pe, "pi listed no models")

  local opencode = require("mico.agents.opencode")
  local om, oe = opencode.parse_models("\27[32manthropic/claude-test\27[0m\r\n  clinepass/glm-test  \r\nanthropic/claude-test\r\njunk line\r\n")
  eq(#om, 2); eq(om[1], "anthropic/claude-test"); eq(om[2], "clinepass/glm-test"); eq(oe, nil)
  local bad_om, bad_oe = opencode.parse_models("no slashes")
  eq(bad_om, nil); eq(bad_oe, "opencode listed no models")

  local codex = require("mico.agents.codex")
  local cm, ce = codex.parse_models('{"models":[{"slug":"gpt-hidden","visibility":"hide"},{"slug":"gpt-5","visibility":"list"},{"slug":"gpt-5","visibility":"list"}]}')
  eq(#cm, 1); eq(cm[1], "gpt-5"); eq(ce, nil)
  local cm_all = codex.parse_models('{"models":[{"slug":"gpt-hidden","visibility":"hide"}]}')
  eq(#cm_all, 1); eq(cm_all[1], "gpt-hidden")
  local bad_cm, bad_ce = codex.parse_models("{}")
  eq(bad_cm, nil); assert(bad_ce:find("unrecognized"))

  local claude = require("mico.agents.claude")
  local clm = claude.parse_models('{"catalog":{"config":{"models":[{"id":"claude-opus-5","short_name":"Opus","section":"main"},{"id":"claude-sonnet-5","short_name":"Sonnet","section":"main"},{"id":"claude-old","short_name":"Old","section":"deprecated"}]}}}')
  eq(#clm, 4); eq(clm[1], "opus"); eq(clm[2], "sonnet"); eq(clm[3], "claude-opus-5"); eq(clm[4], "claude-sonnet-5")
  eq(claude.parse_models("{}"), nil)
end)

test("models: subproviders and filter", function()
  local models = require("mico.models")
  local ids = { "anthropic/claude-a", "clinepass/glm-1", "clinepass/glm-2", "anthropic/claude-b" }
  local subs = models.subproviders(ids)
  eq(#subs, 2); eq(subs[1].name, "anthropic"); eq(subs[1].count, 2); eq(subs[2].name, "clinepass"); eq(subs[2].count, 2)

  local f1, i1 = models.filter(ids, "CLINEPASS", "glm-2")
  eq(#f1, 1); eq(f1[1], "clinepass/glm-2"); eq(i1.provider_missing, nil); eq(i1.provider_ignored, nil)

  local f2, i2 = models.filter(ids, "missing")
  eq(#f2, 0); eq(i2.provider_missing, true); eq(#i2.subproviders, 2)

  local flat, i3 = models.filter({ "opus", "sonnet", "claude-opus-5" }, "anthropic", "opus")
  eq(#flat, 2); eq(flat[1], "opus"); eq(flat[2], "claude-opus-5"); eq(i3.provider_ignored, true)
end)

test("worker: reload preserves live tasks and rejects broken maps", function()
  local config = require("mico.config")
  local worker = require("mico.worker")
  local builtins = config.builtin_agents()
  assert(builtins.opencode and builtins.pi and builtins.codex and builtins.claude and builtins.agy and builtins.hermes)
  local w = mico.spawn("sh", { prompt = "sleep 0.2; echo still-alive" })
  local ok = pcall(worker.reload, {
    good = { command = function() return { argv = { "echo", "ok" } } end },
    broken = {},
  })
  assert(not ok)
  assert(worker.profile("sh") ~= nil, "existing profiles kept on failed reload")
  worker.reload({
    sh = worker.profile("sh"),
    helper = { command = function(o) return { argv = { "echo", o.prompt } } end },
  })
  assert(worker.profile("helper") ~= nil)
  assert(worker.live[w.id] == w, "live worker preserved across reload")
  local r = w:wait()
  eq(r.status, "succeeded"); assert(r.text:find("still%-alive"))
  worker.reload({ sh = worker.profile("sh") })
end)

test("changes: peek is non-destructive and since cleans up", function()
  local changes = require("mico.changes")
  local util = require("mico.util")
  local dir = (os.getenv("TMPDIR") or "/tmp") .. "/mico-test-peek-" .. util.random_hex()
  assert(core.mkdir(dir))
  local function git(...)
    local argv = { "git", "-C", dir, "-c", "user.name=t", "-c", "user.email=t@t" }
    for _, a in ipairs({ ... }) do argv[#argv + 1] = a end
    local r = mico.exec(argv)
    assert(r.ok, r.stderr)
    return r
  end
  git("init", "-q")
  util.write_file(dir .. "/a.txt", "before\n")
  git("add", "a.txt")
  git("commit", "-qm", "init")

  local snap = changes.snapshot(dir)
  assert(snap and core.stat(snap.tmp))

  local s0, d0 = changes.peek(snap)
  eq(s0, "no files changed"); eq(d0, nil)

  util.write_file(dir .. "/a.txt", "edited1\n")
  local s1, d1 = changes.peek(snap)
  eq(s1, "1 file, +1 -1"); assert(d1:find("+edited1"))
  assert(core.stat(snap.tmp), "peek must keep snapshot temp dir")

  util.write_file(dir .. "/b.txt", "added\n")
  local s2, d2 = changes.peek(snap)
  eq(s2, "2 files, +2 -1"); assert(d2:find("b%.txt"))
  assert(core.stat(snap.tmp), "second peek must keep snapshot temp dir")

  local s3, d3 = changes.since(snap)
  eq(s3, "2 files, +2 -1"); assert(d3:find("b%.txt"))
  eq(core.stat(snap.tmp), nil)
  eq(changes.peek(snap), nil)

  local function rm(p)
    for _, e in ipairs(core.scandir(p) or {}) do
      if e.type == "dir" then rm(p .. "/" .. e.name) else os.remove(p .. "/" .. e.name) end
    end
    os.remove(p)
  end
  rm(dir)
end)

test("parser activity: pi, claude, codex, opencode", function()
  local function collect(agent, lines)
    local p, r, evs = require("mico.agents." .. agent), {}, {}
    local function emit(ev) evs[#evs + 1] = ev end
    for _, l in ipairs(lines) do p.on_line(l, r, emit) end
    return r, evs
  end

  local _, pev = collect("pi", {
    '{"type":"tool_execution_start","toolCallId":"p1","toolName":"read","args":{"path":"a.lua"}}',
    '{"type":"tool_execution_end","toolCallId":"p1","toolName":"read","isError":false}',
    '{"type":"tool_execution_start","toolCallId":"p2","toolName":"edit","args":{"path":"b.lua"}}',
    '{"type":"tool_execution_end","toolCallId":"p2","toolName":"edit","isError":true}',
    '{"type":"tool_execution_start","toolCallId":"p3","toolName":"bash","args":{"command":"ls"}}',
    '{"type":"message_end","message":{"role":"assistant","stopReason":"stop","content":[{"type":"text","text":"done"}]}}',
  })
  eq(#pev, 6)
  eq(pev[1].kind, "read"); eq(pev[1].detail, "a.lua"); eq(pev[1].status, "running")
  eq(pev[2].id, "p1"); eq(pev[2].status, "done")
  eq(pev[3].kind, "edit"); eq(pev[4].status, "error")
  eq(pev[5].kind, "cmd"); eq(pev[5].detail, "ls")
  eq(pev[6].kind, "text"); eq(pev[6].detail, "done")

  local _, cev = collect("claude", {
    '{"type":"assistant","message":{"content":[{"type":"tool_use","id":"c1","name":"Edit","input":{"file_path":"x.lua"}},{"type":"tool_use","id":"c2","name":"Bash","input":{"command":"pwd"}},{"type":"tool_use","id":"c3","name":"Grep","input":{"pattern":"foo"}},{"type":"text","text":"ok"}]}}',
    '{"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"c1","is_error":false},{"type":"tool_result","tool_use_id":"c2","is_error":true}]}}',
  })
  eq(#cev, 6)
  eq(cev[1].kind, "edit"); eq(cev[1].detail, "x.lua"); eq(cev[1].status, "running")
  eq(cev[2].kind, "cmd"); eq(cev[2].detail, "pwd")
  eq(cev[3].kind, "read"); eq(cev[3].detail, "foo")
  eq(cev[4].kind, "text"); eq(cev[4].detail, "ok")
  eq(cev[5].id, "c1"); eq(cev[5].status, "done")
  eq(cev[6].id, "c2"); eq(cev[6].status, "error")

  local _, xev = collect("codex", {
    '{"type":"item.started","item":{"id":"x1","type":"command_execution","command":"git status"}}',
    '{"type":"item.completed","item":{"id":"x1","type":"command_execution","command":"git status","status":"completed"}}',
    '{"type":"item.completed","item":{"id":"x2","type":"file_change","changes":[{"path":"f1.lua"},{"path":"f2.lua"}],"status":"failed"}}',
    '{"type":"item.completed","item":{"id":"x3","type":"agent_message","text":"finished"}}',
  })
  eq(#xev, 4)
  eq(xev[1].kind, "cmd"); eq(xev[1].status, "running"); eq(xev[1].detail, "git status")
  eq(xev[2].status, "done")
  eq(xev[3].kind, "edit"); eq(xev[3].detail, "f1.lua, f2.lua"); eq(xev[3].status, "error")
  eq(xev[4].kind, "text"); eq(xev[4].detail, "finished")

  local _, oev = collect("opencode", {
    '{"type":"tool_use","part":{"callID":"o1","tool":"write","state":{"status":"running","input":{"filePath":"out.txt"}}}}',
    '{"type":"tool_use","part":{"callID":"o1","tool":"write","state":{"status":"completed","input":{"filePath":"out.txt"}}}}',
    '{"type":"tool_use","part":{"id":"o2","tool":"bash","state":{"status":"error","input":{"command":"false"}}}}',
    '{"type":"text","part":{"text":"all good"}}',
  })
  eq(#oev, 4)
  eq(oev[1].kind, "edit"); eq(oev[1].detail, "out.txt"); eq(oev[1].status, "running")
  eq(oev[2].status, "done")
  eq(oev[3].kind, "cmd"); eq(oev[3].status, "error"); eq(oev[3].detail, "false")
  eq(oev[4].kind, "text"); eq(oev[4].detail, "all good")
end)

test("usage: parse_usage for claude, codex, opencode, openrouter", function()
  local claude = require("mico.agents.claude")
  local cu, ce = claude.parse_usage([[{
    "five_hour":{"utilization":64.5,"resets_at":"2026-12-24T22:00:00Z"},
    "seven_day":{"utilization":28,"resets_at":"2026-12-30T00:00:00Z"},
    "seven_day_opus":{"utilization":12,"resets_at":"2026-12-30T00:00:00Z"},
    "seven_day_sonnet":{"utilization":35.2,"resets_at":"2026-12-30T00:00:00Z"},
    "extra_usage":{"is_enabled":true,"utilization":40,"used_credits":20,"monthly_limit":50}
  }]])
  eq(ce, nil); eq(cu.label, "Claude"); eq(#cu.windows, 5)
  eq(cu.windows[1].label, "5h"); eq(cu.windows[1].used_pct, 64.5); eq(cu.windows[1].resets_at, "2026-12-24T22:00:00Z")
  eq(cu.windows[2].label, "7d"); eq(cu.windows[2].used_pct, 28)
  eq(cu.windows[3].label, "7d Opus"); eq(cu.windows[4].label, "7d Sonnet")
  eq(cu.windows[5].label, "Extra"); eq(cu.windows[5].used_pct, 40)
  eq(cu.metrics[1].value, "20 / 50")
  local cu_disabled = claude.parse_usage('{"five_hour":{"utilization":10},"extra_usage":{"is_enabled":false,"utilization":99}}')
  eq(#cu_disabled.windows, 1); eq(#cu_disabled.metrics, 0)
  local bad_c, bad_ce = claude.parse_usage("{}")
  eq(bad_c, nil); assert(bad_ce:find("unrecognized"))

  local codex = require("mico.agents.codex")
  local xu, xe = codex.parse_usage([[{
    "plan_type":"pro",
    "rate_limit":{
      "primary_window":{"used_percent":42,"limit_window_seconds":18000,"reset_at":1798156800},
      "secondary_window":{"used_percent":15,"limit_window_seconds":604800,"reset_at":"2026-12-31T00:00:00Z"}
    },
    "credits":{"has_credits":true,"balance":"12.50"}
  }]])
  eq(xe, nil); eq(xu.label, "Codex"); eq(xu.plan, "pro"); eq(#xu.windows, 2)
  eq(xu.windows[1].label, "5h"); eq(xu.windows[1].used_pct, 42); eq(xu.windows[1].resets_at, 1798156800 * 1000)
  eq(xu.windows[2].label, "7d"); eq(xu.windows[2].used_pct, 15); eq(xu.windows[2].resets_at, "2026-12-31T00:00:00Z")
  eq(xu.metrics[1].label, "Credits"); eq(xu.metrics[1].value, "12.50")
  local xu2 = codex.parse_usage('{"rate_limit":{"primary_window":{"used_percent":5,"limit_window_seconds":86400},"secondary_window":{"used_percent":8,"limit_window_seconds":3600}}}')
  eq(xu2.windows[1].label, "1d"); eq(xu2.windows[2].label, "1h")
  local bad_x, bad_xe = codex.parse_usage("{}")
  eq(bad_x, nil); assert(bad_xe:find("unrecognized"))

  local opencode = require("mico.agents.opencode")
  local ou, oe = opencode.parse_usage([[{
    "sessions":16,"prompts":18,"cost":0.02561426,
    "tokens":{"input":223223,"output":7255,"cache":{"read":3736704,"write":0}}
  }]])
  eq(oe, nil); eq(ou.label, "OpenCode (24h)"); eq(#ou.metrics, 2)
  eq(ou.metrics[1].label, "Today"); eq(ou.metrics[1].value, "$0.0256 · 16 sessions · 18 prompts")
  eq(ou.metrics[2].label, "Tokens"); eq(ou.metrics[2].value, "223k in · 7.3k out · 3.7M cached")
  local bad_o, bad_oe = opencode.parse_usage("not json")
  eq(bad_o, nil); assert(bad_oe:find("unrecognized"))

  local openrouter = require("mico.providers.openrouter")
  local ru, re = openrouter.parse_usage([[{
    "data":{"usage":2.5,"limit":10,"limit_remaining":7.5,"is_free_tier":true}
  }]])
  eq(re, nil); eq(ru.label, "OpenRouter"); eq(#ru.windows, 1)
  eq(ru.windows[1].label, "Credit limit"); eq(ru.windows[1].used_pct, 25)
  eq(ru.metrics[1].label, "Remaining"); eq(ru.metrics[1].value, "$7.5000")
  eq(ru.metrics[2].label, "Used"); eq(ru.metrics[2].value, "$2.5000")
  eq(ru.metrics[3].label, "Tier"); eq(ru.metrics[3].value, "free")
  local bad_r, bad_re = openrouter.parse_usage("{}")
  eq(bad_r, nil); assert(bad_re:find("unrecognized"))
end)

test("usage: profile inheritance and local_stats", function()
  local worker = require("mico.worker")
  local usage = require("mico.usage")
  local fn = function() return { label = "Custom" } end
  local pfn = function() return { label = "Parsed" } end
  worker.configure("custom-u", {
    command = function() return { argv = { "true" } } end,
    usage = fn,
    parse_usage = pfn,
    model = "m1",
  })
  local prof = worker.profile("custom-u")
  eq(prof.usage, fn); eq(prof.parse_usage, pfn)
  eq(prof.defaults.usage, nil); eq(prof.defaults.parse_usage, nil)
  eq(prof.defaults.model, "m1")

  local stats = usage.local_stats("5h")
  eq(stats.window, "5h")
  assert(stats.totals.tasks >= 1)
  assert(#stats.agents >= 1)
  throws("invalid usage window", usage.local_stats, "bad")
end)

print(count .. " tests ok")
