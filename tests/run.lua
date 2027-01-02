-- Runtime tests with fake agents (sh). Run: teia tests/run.lua
local store = require("teia.store")
local core = require("teia.core")
local util = require("teia.util")
local tmp_root = (util.tmpdir()):gsub("\\", "/"):gsub("/+$", "")
local function rm_tree(p)
  for _, e in ipairs(core.scandir(p) or {}) do
    if e.type == "dir" then rm_tree(p .. "/" .. e.name) else os.remove(p .. "/" .. e.name) end
  end
  core.rmdir(p)
end
-- os.tmpname() names a file in the root of the drive on Windows, which cannot be written to.
local function scratch(tag) return tmp_root .. "/teia-test-" .. tag .. "-" .. util.random_hex() end
-- Isolate the whole suite from the user's real config directory and database
-- (a direct run without TEIA_DB once wrote fixtures into the user's real DB).
local suite_cfg = tmp_root .. "/teia-suite-cfg-" .. util.random_hex()
assert(core.mkdir(suite_cfg))
local suite_getenv = os.getenv
os.getenv = function(k)
  if k == "TEIA_CONFIG_DIR" then return suite_cfg end
  if k == "MICO_CONFIG_DIR" then return nil end
  if k == "TEIA_DB" then
    local v = suite_getenv(k)
    return (v and v ~= "") and v or ":memory:"
  end
  return suite_getenv(k)
end
local count, failed = 0, {}
local function test(name, fn)
  local t0 = core.hrtime()
  local ok, err = xpcall(fn, function(e)
    if type(e) ~= "string" then e = (core.json_encode(e) or tostring(e)) end
    return debug.traceback(e)
  end)
  if not ok then -- the others still run; the suite fails at the end
    failed[#failed + 1] = name
    print("FAILED: " .. name .. "\n" .. (type(err) == "string" and err or (core.json_encode(err) or tostring(err))))
    return
  end
  count = count + 1
  print(("ok  %-52s %5.0f ms"):format(name, core.hrtime() - t0))
end
local function eq(a, b) if a ~= b then error(("expected %s, got %s"):format(tostring(b), tostring(a)), 2) end end
local function throws(pat, fn, ...)
  local ok, err = pcall(fn, ...)
  if ok or not tostring(err):find(pat) then error("expected an error with '" .. pat .. "', got " .. tostring(err), 2) end
end
-- realpath() uses \ on Windows and files.resolve() returns /: compare in one form.
local function fwd(p) return (tostring(p):gsub("\\", "/")) end
-- stamp is ISO 8601; POSIX only. The check is on the result: os.execute does not raise.
local function set_mtime(path, stamp, ms)
  os.execute(("touch -d %s %q"):format(stamp, path))
  eq(core.stat(path).mtime, ms)
end

-- The prompt is the sh script itself.
teia.agent.register("sh", { command = function(o) return { argv = { "sh", "-c", o.prompt }, stdin = o.input } end })
local function sh(prompt, o) o = o or {}; o.prompt = prompt; return teia.spawn("sh", o) end

test("runtime: the tree on disk and the files read from it", function()
  eq(core.stat(core.runtime .. "/teia/boot.lua").type, "file")
  assert(util.runtime_file("extensions.md"):find("filter", 1, true))
  assert(util.runtime_file("preact.js"):find("export", 1, true))
  throws("unknown runtime file", util.runtime_file, "boot.lua")
end)

test("json: round trip", function()
  local s = [[{"a":[],"b":{},"c":null,"d":[1,2.5,"\u00e7"],"e":true}]]
  local v = teia.json.decode(s)
  eq(v.c, teia.json.null); eq(v.d[3], "ç")
  eq(teia.json.encode(v.a), "[]"); eq(teia.json.encode(v.b), "{}"); eq(teia.json.encode(v.d), '[1,2.5,"ç"]')
  eq((teia.json.decode("{")), nil)
  local cyc = {}; cyc.x = cyc
  for _, bad in ipairs({ cyc, { 1, x = 2 }, { [10] = 1 }, { f = print }, 0 / 0, "\255" }) do
    local r, e = teia.json.encode(bad); eq(r, nil); assert(e)
  end
  eq((teia.json.decode(("["):rep(5000) .. ("]"):rep(5000))), nil)
end)

test("worker: success, text and record", function()
  local r = sh("echo one; echo two"):wait()
  eq(r.ok, true); eq(r.status, "succeeded"); eq(r.text, "one\ntwo")
  local t = store.query("SELECT * FROM tasks WHERE id = ?", r.id)[1]
  eq(t.status, "succeeded"); eq(t.text, "one\ntwo")
  eq(store.query("SELECT count(*) n FROM events WHERE task_id = ?", r.id)[1].n, 2)
end)

test("worker: detected model saved live and on finish", function()
  teia.agent.register("sh_model", {
    command = function(o) return { argv = { "sh", "-c", o.prompt } } end,
    on_line = function(line, res)
      if line:sub(1, 6) == "model:" then res.model = line:sub(7) else res.text = line end
    end,
  })
  local seen_live
  local w = teia.spawn("sh_model", {
    prompt = "echo model:detected/m1; sleep 0.1; echo ok",
    on_line = function(line)
      if line == "model:detected/m1" then
        seen_live = store.query("SELECT model FROM tasks ORDER BY id DESC LIMIT 1")[1].model
      end
    end,
  })
  local r = w:wait()
  eq(seen_live, "detected/m1")
  eq(r.model, "detected/m1")
  eq(store.query("SELECT model FROM tasks WHERE id = ?", r.id)[1].model, "detected/m1")
end)

test("worker: failure carries code and stderr", function()
  local r = sh("echo bad >&2; exit 3"):wait()
  eq(r.ok, false); eq(r.status, "failed"); eq(r.exit_code, 3); eq(r.stderr, "bad\n")
end)

test("worker: large stdin and output without newline", function()
  eq(#sh("cat", { input = ("x"):rep(3e6) }):wait().text, 3e6)
end)

test("worker: child that ignores stdin does not crash teia", function()
  eq(sh("exec 0<&-; echo ok", { input = ("x"):rep(3e6) }):wait().text, "ok")
end)

test("wait_all runs in parallel and keeps order", function()
  local t0 = core.hrtime()
  local r, all = teia.wait_all({ sh("sleep 0.4; echo a"), sh("sleep 0.2; echo b"), sh("echo c") })
  eq(all, true); eq(r[1].text .. r[2].text .. r[3].text, "abc")
  assert(core.hrtime() - t0 < 700, "did not run in parallel")
end)

test("parallelism limit queues", function()
  teia.set_parallel(1)
  local a, b = sh("sleep 0.2"), sh("true")
  eq(a.status, "running"); eq(b.status, "queued")
  teia.wait_all({ a, b }); teia.set_parallel(4)
  assert(b.result.ok)
end)

test("wait_any returns the first", function()
  local slow, fast = sh("sleep 5"), sh("echo fast")
  local r, w = teia.wait_any({ slow, fast })
  eq(w, fast); eq(r.text, "fast"); slow:cancel()
  eq(slow:wait().status, "cancelled")
end)

test("wait with timeout does not kill the worker", function()
  local w = sh("sleep 0.4; echo end")
  local r, why = w:wait(0.05); eq(r, nil); eq(why, "timeout")
  local rs, all = teia.wait_all({ w }, { timeout = 0.05 }); eq(all, false); eq(rs[1].status, "running")
  eq(w:wait().text, "end")
end)

if not util.is_windows then
test("timeout stops the whole tree", function()
  local pidfile = os.tmpname()
  local r = sh("sleep 30 & echo $! > " .. pidfile .. "; wait", { timeout = 0.2 }):wait()
  eq(r.status, "timeout")
  local pid = tonumber(io.open(pidfile):read("*a")); os.remove(pidfile)
  teia.sleep(0.1)
  eq(core.alive(pid), false)
end)

test("process that ignores SIGTERM gets SIGKILL", function()
  local r = sh("trap '' TERM; while :; do sleep 0.1; done", { timeout = 0.1 }):wait()
  eq(r.status, "timeout"); assert(r.duration < 4)
end)
end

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
  teia.set_parallel(1)
  local a, b = sh("sleep 0.1"), sh("echo never")
  b:cancel(); eq(b:wait().status, "cancelled"); eq(b.result.text, nil)
  a:wait(); teia.set_parallel(4)
end)

teia.agent.register("bad_argv", { command = function() return { argv = { "sh", "-c", 1 } } end })

-- With one slot, a leak leaves the good worker queued forever.
local function slot_survives(agent, mode, text)
  teia.set_parallel(1)
  local bad = teia.spawn(agent, { prompt = "true", mode = mode })
  local good = sh("echo good", { mode = mode })
  local r = assert(bad:wait(5), "the bad worker never finished")
  eq(r.status, "failed"); assert(r.error:find(text, 1, true), r.error)
  eq(store.query("SELECT status FROM tasks WHERE id = ?", r.id)[1].status, "failed")
  eq(require("teia.worker").live[r.id], nil)
  eq(assert(good:wait(5), "the slot leaked").text, "good")
  -- released once, not twice: the limit still holds
  local a, b = sh("sleep 0.1"), sh("true")
  eq(a.status, "running"); eq(b.status, "queued")
  teia.wait_all({ a, b }); teia.set_parallel(4)
end

test("worker: a launch that raises frees its slot (read)", function()
  slot_survives("bad_argv", "read", "argv must contain only strings")
end)

test("worker: a launch that raises frees its slot (edit)", function()
  local changes = require("teia.changes")
  local snapshot, taken = changes.snapshot, {}
  changes.snapshot = function(cwd)
    local snap = snapshot(cwd)
    taken[#taken + 1] = snap
    return snap
  end
  slot_survives("bad_argv", "edit", "argv must contain only strings")
  changes.snapshot = snapshot
  for _, snap in ipairs(taken) do eq(core.stat(snap.tmp), nil) end
end)

test("worker: a snapshot that raises frees its slot", function()
  local changes = require("teia.changes")
  local snapshot = changes.snapshot
  changes.snapshot = function()
    changes.snapshot = snapshot
    error("no space left", 0)
  end
  slot_survives("sh", "edit", "no space left")
end)

test("worker: acp failing after the release frees one slot only", function()
  teia.agent.register("bad_acp", { acp = { "teia-no-such-acp-server" }, command = function() return { argv = { "true" } } end })
  teia.set_parallel(1)
  local end_task, raised = store.end_task, false
  store.end_task = function()
    store.end_task, raised = end_task, true
    error("disk full", 0)
  end
  local w = teia.spawn("bad_acp", { prompt = "x", acp = true })
  for _ = 1, 100 do
    if raised then break end
    teia.sleep(0.01)
  end
  assert(raised)
  assert(w:wait(5), "worker future must resolve when end_task throws")
  local a, b = sh("sleep 0.1"), sh("true")
  eq(a.status, "running"); eq(b.status, "queued")
  teia.wait_all({ a, b }); teia.set_parallel(4)
end)

test("worker: resolves future when store.end_task or set_changes throws", function()
  local worker = require("teia.worker")
  local end_task = store.end_task
  store.end_task = function()
    store.end_task = end_task
    error("disk full", 0)
  end
  local w1 = sh("echo ok-end-task")
  local r1 = assert(w1:wait(5), "worker future stuck when store.end_task threw")
  store.end_task = end_task
  eq(r1.ok, true); eq(r1.text, "ok-end-task")
  eq(worker.live[r1.id], nil)

  local dir = tmp_root .. "/teia-test-set-changes-" .. util.random_hex()
  assert(core.mkdir(dir))
  local git = function(...)
    local argv = { "git", "-C", dir, "-c", "user.name=t", "-c", "user.email=t@t" }
    for _, a in ipairs({ ... }) do argv[#argv + 1] = a end
    assert(teia.exec(argv).ok)
  end
  git("init", "-q")
  util.write_file(dir .. "/a.txt", "before\n")
  git("add", "a.txt")
  git("commit", "-qm", "init")

  local set_changes = store.set_changes
  store.set_changes = function()
    store.set_changes = set_changes
    error("changes write failed", 0)
  end
  local w2 = sh("echo after > a.txt && echo ok-changes", { cwd = dir, mode = "edit" })
  local r2 = assert(w2:wait(5), "worker future stuck when store.set_changes threw")
  store.set_changes = set_changes
  eq(r2.ok, true); eq(r2.text, "ok-changes")
  eq(worker.live[r2.id], nil)

  local function rm(p)
    for _, e in ipairs(core.scandir(p) or {}) do
      if e.type == "dir" then rm(p .. "/" .. e.name) else os.remove(p .. "/" .. e.name) end
    end
    os.remove(p)
  end
  rm(dir)
end)

test("scheduler: an error in a callback does not stop it", function()
  local future = require("teia.future")
  local done, order = future.new(), {}
  core.timer(0, function() -- outside any drain, like a request of `teia ui`
    local f = future.new()
    f:on_done(function() order[#order + 1] = "first"; error("callback boom", 0) end)
    f:on_done(function() order[#order + 1] = "second" end)
    local ok, err = pcall(f.resolve, f, true)
    future.go(function() order[#order + 1] = "third" end)
    done:resolve({ ok = ok, err = err })
  end)
  done:wait_done()
  eq(done.value.ok, false); eq(done.value.err, "callback boom")
  eq(table.concat(order, ","), "first,second,third")
end)

test("usage errors are clear", function()
  throws("unknown agent", teia.spawn, "does-not-exist", { prompt = "x" })
  throws("prompt", teia.spawn, "sh", {})
  throws("mode", teia.spawn, "sh", { prompt = "x", mode = "root" })
  assert(sh("true", { cwd = "/does/not/exist" }):wait().error:find("cwd"))
  assert(teia.exec({ "command-that-does-not-exist" }).error:find("cannot run"))
  throws("teia.go", coroutine.wrap(function() teia.sleep(0.01) end))
end)

test("teia.go: returns, errors and many tasks", function()
  local a, b, c = teia.go(function(x) teia.sleep(0.01); return x, nil, 3 end, 1):wait()
  eq(a, 1); eq(b, nil); eq(c, 3)
  throws("boom", function() teia.go(function() error("boom") end):wait() end)
  local ts, sum = {}, 0
  for i = 1, 2000 do ts[i] = teia.go(function() teia.sleep(0.001); return i end) end
  for _, t in ipairs(ts) do sum = sum + t:wait() end
  eq(sum, 2001000)
end)

test("environment: depth and override", function()
  eq(teia.exec({ "sh", "-c", "echo $TEIA_DEPTH$FOO" }, { env = { FOO = "x" } }).stdout, (core.depth + 1) .. "x\n")
  if util.is_windows then
    eq(teia.exec({ "cmd.exe", "/c", "echo %OS%" }, { env = { os = "custom" } }).stdout:gsub("\r", ""), "custom\n")
    eq(teia.exec({ "cmd.exe", "/c", "if defined OS (echo %OS%) else (echo unset)" }, { env = { os = false } }).stdout:gsub("\r", ""), "unset\n")
  end
end)

test("fs: utf-8 mkdir and rmdir", function()
  local base = tmp_root .. "/teia-test-utf8-" .. util.random_hex()
  local dir = base .. "/café"
  assert(core.mkdir(dir))
  local st = core.stat(dir)
  assert(st and st.type == "dir")
  eq(util.rmdir(dir), true)
  eq(core.stat(dir), nil)
  eq(util.rmdir(base), true)
  eq(core.stat(base), nil)
end)

local runlua = require("teia.runlua")
local Turn = require("teia.turn")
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

if not util.is_macos and not util.is_windows then
test("run_lua: output, return value and errors", function()
  local r = lua('print("a", nil, 1); print("b"); return "end"')
  eq(r.ok, true); eq(r.output, "a\tnil\t1\nb"); eq(r.value, "end")
  eq(value("return {1,2}"):gsub("%s", ""), "[1,2]"); eq(value("local x = 1"), nil)
  r = lua('print("before"); error("boom")'); eq(r.ok, nil); eq(r.output, "before"); assert(r.error:find("script:1: boom"))
  eq(r.syntax, false)
  local ok_rt, err_rt = pcall(runlua.text, r)
  eq(ok_rt, false); eq(err_rt:find("@skills/lua/SKILL.md", 1, true), nil)

  local rsyn = lua("local x = 1 // 2")
  eq(rsyn.ok, nil); eq(rsyn.syntax, true)
  local ok_syn, err_syn = pcall(runlua.text, rsyn)
  eq(ok_syn, false); assert(err_syn:find("@skills/lua/SKILL.md", 1, true), err_syn)
  require("teia.tools_lua")
  assert(require("teia.tools").get("run_lua").advice:find("@skills/lua/SKILL.md", 1, true))

  assert(lua("this is not lua").error:find("script:1:"))
  assert(lua("coroutine.yield()").error:find("never happen"))
  eq(value('return "\255"'), "\239\191\189")
  eq(lua('print({ 1, "a" }, setmetatable({}, { __tostring = function() return "T" end }))').output, '[1,"a"]\tT')
  assert(#lua('for i = 1, 5000 do print(("x"):rep(100)) end').output < 30000)
end)
test("run_lua: orchestrates workers", function()
  eq(value([[
    local a, b = teia.spawn("sh", { prompt = "sleep 0.2; echo a" }), teia.spawn("sh", { prompt = "echo b" })
    local r, w = teia.wait_any({ a, b })
    assert(w == b and r.text == "b" and a.status == "running")
    local rs, all = teia.wait_all({ a, b })
    local n = 0
    repeat n = n + 1; local r = teia.spawn("sh", { prompt = "test " .. n .. " = 3" }):wait() until r.ok
    local slow = teia.spawn("sh", { prompt = "sleep 9" })
    assert(select(2, slow:wait(0.05)) == "timeout"); slow:cancel()
    return rs[1].text .. rs[2].text .. tostring(all) .. n .. slow:wait().status]]), "abtrue3cancelled")
end)
test("run_lua: whatever is left running is cancelled", function()
  value('teia.spawn("sh", { prompt = "sleep 30" }); return "x"')
  teia.sleep(0.05)
  eq(store.query("SELECT status FROM tasks ORDER BY id DESC LIMIT 1")[1].status, "cancelled")
  local turn = Turn.new()
  local t = teia.go(function() return lua('teia.spawn("sh", { prompt = "sleep 30" }):wait()', { turn = turn }) end)
  teia.sleep(0.2); turn:cancel()
  assert(t:wait().error:find("cancelled"))
  teia.sleep(0.05)
  eq(store.query("SELECT status FROM tasks ORDER BY id DESC LIMIT 1")[1].status, "cancelled")
end)
test("run_lua: same permissions as the tools", function()
  local asked = 0
  local function yes() asked = asked + 1; return true end
  assert(lua('return teia.read("/etc/hostname")').error:find("did not authorize"))
  assert(value('return teia.read("/etc/hostname")', { approve = yes })); eq(asked, 1)
  assert(value('return teia.read("@skills/lua/SKILL.md")'):find("name: lua", 1, true))
  assert(lua('return teia.read("@skills/../config.lua")').error:find("invalid skill path", 1, true))
  assert(lua('teia.spawn("sh", { prompt = "true", mode = "edit" })').error:find("did not authorize"))
  assert(lua('teia.spawn("sh", { prompt = "true", cwd = "/" })').error:find("did not authorize"))
  assert(lua('teia.spawn("sh", { prompt = "true", mode = "all" })').error:find("mode"))
  assert(lua('for i = 1, 40 do teia.spawn("sh", { prompt = "true" }) end').error:find("limit of 32"))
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
    if load("return teia")() ~= teia then out[#out + 1] = "load" end
    return table.concat(out, ",")]]), "")
end)
test("run_lua: memory and too many requests", function()
  assert(lua('local t = {} for i = 1, 1e4 do t[i] = ("x"):rep(1e7 + i) end').error:find("memory"))
  assert(lua('for i = 1, 3e4 do pcall(teia.agents) end').error:find("too many requests"))
end)
test("run_lua: job.allow names the methods a script may call", function()
  local function go(code, allow)
    return runlua.run({ code = code, allow = allow },
      { cwd = core.cwd(), turn = Turn.new(), notify = function() end, approve = function() return true end })
  end
  -- nil keeps today's behaviour: every method, read included.
  local r = go('return tostring(#teia.list(".") > 0)')
  eq(r.ok, true); eq(r.value, "true")
  -- {} is pure: the child is told, the host method never runs.
  r = go('return teia.list(".")', {})
  eq(r.ok, nil); assert(r.error:find("may not call list", 1, true), r.error)
  -- Only the named methods work; a set instead of a list works too.
  r = go('local n = #teia.list("."); teia.spawn("sh", { prompt = "true" }); return tostring(n)', { "list" })
  eq(r.ok, nil); assert(r.error:find("may not call spawn", 1, true), r.error)
  r = go('return tostring(#teia.list(".") > 0)', { list = true })
  eq(r.ok, true); eq(r.value, "true")
end)
test("run_lua: search, outline, and symbols parity", function()
  local dir = tmp_root .. "/teia-lua-search-" .. util.random_hex()
  assert(core.mkdir(dir .. "/src"))
  util.write_file(dir .. "/src/mod.lua", "local function alpha()\n  return 1\nend\nlocal function beta_fn()\n  return 2\nend\n")
  local function run_dir(code, pol)
    return runlua.run(code, {
      cwd = dir, turn = Turn.new(), notify = function() end,
      policy = pol, approve = function() return true end,
    })
  end

  local r_re = run_dir('return teia.search("alpha|beta_fn", { regex = true })')
  eq(r_re.ok, true)
  local m_re = core.json_decode(r_re.value)
  eq(#m_re, 2)

  local r_qs = run_dir('return teia.search({ queries = { "alpha", "return 2" }, context = 1 })')
  eq(r_qs.ok, true)
  local m_qs = core.json_decode(r_qs.value)
  assert(#m_qs >= 4, "expected matches + context lines")
  local has_ctx = false
  for _, it in ipairs(m_qs) do if it.context then has_ctx = true end end
  assert(has_ctx, "expected context = true on context line")

  local r_cnt = run_dir('return teia.search("function", { count = true })')
  eq(r_cnt.ok, true)
  local m_cnt = core.json_decode(r_cnt.value)
  eq(#m_cnt, 1); eq(m_cnt[1].count, 2)

  local r_out = run_dir('return teia.outline("src/mod.lua")')
  eq(r_out.ok, true)
  local out = core.json_decode(r_out.value)
  eq(out.lines, 6)
  assert(#out.items >= 2, "expected outline items")
  assert(out.text:find("alpha", 1, true), out.text)

  local r_sk = run_dir('return teia.outline("@skills/lua/SKILL.md")')
  eq(r_sk.ok, nil); assert(r_sk.error:find("@skills/", 1, true), r_sk.error)

  local r_sym = run_dir('return teia.symbols("alpha")')
  eq(r_sym.ok, true)
  local syms = core.json_decode(r_sym.value)
  assert(#syms >= 1 and syms[1].name == "alpha", r_sym.value)

  local r_map = run_dir('return teia.symbols({ map = true, path = "src" })')
  eq(r_map.ok, true)
  assert(r_map.value:find("alpha", 1, true), r_map.value)

  local r_ask = run_dir('return teia.symbols("alpha")', { read_project = "ask" })
  eq(r_ask.ok, nil); assert(r_ask.error:find("policy", 1, true), r_ask.error)
  local r_deny = run_dir('return teia.symbols({ map = true })', { read_project = "deny" })
  eq(r_deny.ok, nil); assert(r_deny.error:find("policy", 1, true), r_deny.error)

  rm_tree(dir)
end)
test("run_lua: edit, write, edit_batch, and exec", function()
  local dir = tmp_root .. "/teia-lua-code-" .. util.random_hex()
  assert(core.mkdir(dir))
  util.write_file(dir .. "/a.txt", "one\ntwo\nthree\n")
  util.write_file(dir .. "/b.txt", "hello world\n")

  local asked, last_msg, last_kind = 0, nil, nil
  local function run_dir(code, approve_val, pol)
    asked, last_msg, last_kind = 0, nil, nil
    return runlua.run(code, {
      cwd = dir, turn = Turn.new(), notify = function() end, policy = pol,
      approve = function(msg, kind)
        asked = asked + 1; last_msg = msg; last_kind = kind
        return approve_val == true
      end,
    })
  end

  -- Refusal leaves files untouched
  local r1 = run_dir('return teia.edit("a.txt", "one", "ONE")', false)
  eq(r1.ok, nil); eq(asked, 1); eq(util.read_file(dir .. "/a.txt", 1024), "one\ntwo\nthree\n")

  -- Single edit + edits[] batch
  local r2 = run_dir('return teia.edit("a.txt", "one", "ONE")', true)
  eq(r2.ok, true); eq(asked, 1); assert(r2.value:find("edited a.txt", 1, true))
  local r3 = run_dir('return teia.edit("a.txt", { { old_text = "two", new_text = "TWO" }, { old_text = "three", new_text = "THREE" } })', true)
  eq(r3.ok, true); eq(util.read_file(dir .. "/a.txt", 1024), "ONE\nTWO\nTHREE\n")

  -- Write refusal & approval
  local r4 = run_dir('return teia.write("new.txt", "abc")', false)
  eq(r4.ok, nil); eq(core.stat(dir .. "/new.txt"), nil)
  local r5 = run_dir('return teia.write("new.txt", "abc")', true)
  eq(r5.ok, true); eq(util.read_file(dir .. "/new.txt", 1024), "abc")

  -- edit_batch: single combined approval, denial leaves ALL untouched, approval applies ALL
  local batch_code = [[
    return teia.edit_batch({
      { path = "b.txt", old_text = "hello", new_text = "hi" },
      { path = "sub/c.txt", content = "created\n" },
    })
  ]]
  local r6 = run_dir(batch_code, false)
  eq(r6.ok, nil); eq(asked, 1)
  assert(last_msg:find("b.txt", 1, true) and last_msg:find("sub/c.txt", 1, true), last_msg)
  eq(util.read_file(dir .. "/b.txt", 1024), "hello world\n")
  eq(core.stat(dir .. "/sub/c.txt"), nil)

  local r7 = run_dir(batch_code, true)
  eq(r7.ok, true); eq(asked, 1)
  local res7 = core.json_decode(r7.value)
  eq(res7.count, 2); eq(#res7.results, 2)
  eq(util.read_file(dir .. "/b.txt", 1024), "hi world\n")
  eq(util.read_file(dir .. "/sub/c.txt", 1024), "created\n")

  -- Validation failure on item 2 aborts before asking and leaves item 1 untouched
  local r8 = run_dir([[
    return teia.edit_batch({
      { path = "b.txt", old_text = "hi", new_text = "bye" },
      { path = "missing.txt", old_text = "x", new_text = "y" },
    })
  ]], true)
  eq(r8.ok, nil); eq(asked, 0); eq(util.read_file(dir .. "/b.txt", 1024), "hi world\n")

  -- Multiple edit ops on the same target path merge cleanly in order
  local r9 = run_dir([[
    return teia.edit_batch({
      { path = "b.txt", old_text = "hi", new_text = "a" },
      { path = "b.txt", old_text = "world", new_text = "b" },
    })
  ]], true)
  eq(r9.ok, true); eq(asked, 1)
  local res9 = core.json_decode(r9.value)
  eq(res9.count, 1); eq(#res9.results, 1)
  eq(util.read_file(dir .. "/b.txt", 1024), "a b\n")

  -- Mixing write + edit (or two writes) on the same path in one batch is refused before asking
  local r9_mix = run_dir([[
    return teia.edit_batch({
      { path = "b.txt", content = "overwrite\n" },
      { path = "b.txt", old_text = "a", new_text = "x" },
    })
  ]], true)
  eq(r9_mix.ok, nil); eq(asked, 0); assert(r9_mix.error:find("duplicate", 1, true), r9_mix.error)
  eq(util.read_file(dir .. "/b.txt", 1024), "a b\n")

  local r9_writes = run_dir([[
    return teia.edit_batch({
      { path = "b.txt", content = "first\n" },
      { path = "b.txt", content = "second\n" },
    })
  ]], true)
  eq(r9_writes.ok, nil); eq(asked, 0); assert(r9_writes.error:find("duplicate", 1, true), r9_writes.error)
  eq(util.read_file(dir .. "/b.txt", 1024), "a b\n")

  -- teia.exec structured output + approval + policy
  local r10 = run_dir('return teia.exec("echo out; echo err >&2; exit 2")', false)
  eq(r10.ok, nil); eq(asked, 1)
  local r11 = run_dir('return teia.exec("echo out; echo err >&2; exit 2")', true)
  eq(r11.ok, true)
  local ex = core.json_decode(r11.value)
  eq(ex.ok, false); eq(ex.code, 2)
  assert(ex.stdout:find("out", 1, true) and ex.stderr:find("err", 1, true))
  local r12 = run_dir('return teia.exec("echo ok")', true, { run_command = "deny" })
  eq(r12.ok, nil); eq(asked, 0); assert(r12.error:find("run_command", 1, true), r12.error)

  rm_tree(dir)
end)
test("run_lua: code ops security invariants", function()
  local tools = require("teia.tools")
  local dir = tmp_root .. "/teia-lua-sec-" .. util.random_hex()
  local bot_home = tmp_root .. "/teia-lua-bot-" .. util.random_hex()
  assert(core.mkdir(dir))
  assert(core.mkdir(bot_home))
  util.write_file(dir .. "/a.txt", "abc\n")
  util.write_file(dir .. "/real.txt", "real\n")
  os.execute(("ln -s %q %q"):format(dir .. "/real.txt", dir .. "/link.txt"))

  local asked, last_kind = 0, nil
  local function run_sec(code, o)
    o = o or {}
    asked, last_kind = 0, nil
    return runlua.run({
      code = code, test = o.test, workflow = o.workflow, allow = o.allow,
    }, {
      cwd = dir, turn = Turn.new(), notify = function() end,
      policy = o.policy, home = o.home, roots = o.roots,
      approve = function(_, kind) asked = asked + 1; last_kind = kind; return true end,
    })
  end

  -- Policy deny
  local p_deny = { write_project = "deny", run_command = "deny" }
  assert(run_sec('teia.edit("a.txt", "abc", "xyz")', { policy = p_deny }).error:find("write_project", 1, true))
  assert(run_sec('teia.write("b.txt", "x")', { policy = p_deny }).error:find("write_project", 1, true))
  assert(run_sec('teia.edit_batch({{ path = "a.txt", old_text = "abc", new_text = "xyz" }})', { policy = p_deny }).error:find("write_project", 1, true))
  assert(run_sec('teia.exec("true")', { policy = p_deny }).error:find("run_command", 1, true))

  -- tools.register_check (guardrail hook) blocks edit, write, edit_batch, exec
  local check_id = "test_runlua_guard"
  tools.register_check(check_id, function(name, args)
    if (name == "edit_file" or name == "write_file") and args.path == "blocked.txt" then
      error("guardrail blocked path", 0)
    end
    if name == "run_command" and args.command:find("rm ", 1, true) then
      error("guardrail blocked command", 0)
    end
  end)
  util.write_file(dir .. "/blocked.txt", "1\n")
  local ok_chk, err_chk = pcall(function()
    assert(run_sec('teia.edit("blocked.txt", "1", "2")').error:find("guardrail blocked path", 1, true))
    assert(run_sec('teia.write("blocked.txt", "2")').error:find("guardrail blocked path", 1, true))
    assert(run_sec('teia.edit_batch({{ path = "a.txt", old_text = "abc", new_text = "xyz" }, { path = "blocked.txt", old_text = "1", new_text = "2" }})').error:find("guardrail blocked path", 1, true))
    assert(run_sec('teia.exec("rm -rf /tmp/x")').error:find("guardrail blocked command", 1, true))
  end)
  tools.unregister_check(check_id)
  if not ok_chk then error(err_chk) end

  -- job.test cannot mutate or exec
  for _, code in ipairs({
    'teia.edit("a.txt", "abc", "xyz")',
    'teia.write("b.txt", "x")',
    'teia.edit_batch({{ path = "a.txt", old_text = "abc", new_text = "xyz" }})',
    'teia.exec("true")',
  }) do
    local rt = run_sec('return 1', { test = code .. '; tool({})' })
    eq(rt.ok, nil); assert(rt.error:find("tests cannot modify files or run commands", 1, true), rt.error)
  end

  -- job.workflow cannot mutate or exec directly
  for _, code in ipairs({
    'teia.edit("a.txt", "abc", "xyz")',
    'teia.write("b.txt", "x")',
    'teia.edit_batch({{ path = "a.txt", old_text = "abc", new_text = "xyz" }})',
    'teia.exec("true")',
  }) do
    local rw = run_sec(code, { workflow = { methods = {} } })
    eq(rw.ok, nil); assert(rw.error:find("workflows cannot modify files or run commands directly", 1, true), rw.error)
  end

  -- job.allow restricts edit, write, edit_batch, exec, outline, symbols
  for _, code in ipairs({
    'teia.edit("a.txt", "abc", "xyz")',
    'teia.write("b.txt", "x")',
    'teia.edit_batch({{ path = "a.txt", old_text = "abc", new_text = "xyz" }})',
    'teia.exec("true")',
    'teia.outline("a.txt")',
    'teia.symbols("a")',
  }) do
    local ra = run_sec(code, { allow = { "read" } })
    eq(ra.ok, nil); assert(ra.error:find("may not call", 1, true), ra.error)
  end

  -- @skills/..., @me/..., and symlinks refused
  assert(run_sec('teia.write("@skills/x.md", "hi")').error:find("@skills/", 1, true))
  assert(run_sec('teia.edit("@skills/lua/SKILL.md", "lua", "x")').error:find("@skills/", 1, true))
  assert(run_sec('teia.write("@me/note.md", "hi")', {
    home = bot_home, roots = function() return { { name = "proj", path = dir } } end,
  }).error:find("write_own_file", 1, true))
  assert(run_sec('teia.write("link.txt", "x")').error:find("symlink", 1, true))

  -- <config>/runtime/ inside edit_batch forces kind == "interface" even when write_project == "allow"
  assert(core.mkdir(suite_cfg .. "/runtime"))
  util.write_file(suite_cfg .. "/runtime/ui_test.js", "export const x = 1;\n")
  local ri = run_sec(('return teia.edit_batch({{ path = %q, old_text = "x = 1", new_text = "x = 2" }})'):format(suite_cfg .. "/runtime/ui_test.js"),
    { policy = { write_project = "allow", read_outside = "allow" } })
  eq(ri.ok, true); eq(asked, 1); eq(last_kind, "interface")

  rm_tree(dir); rm_tree(bot_home)
end)
end

-- Real formats captured from each CLI.
local function parse(agent, lines)
  local p, r = require("teia.agents." .. agent), {}
  for _, l in ipairs(lines) do p.on_line(l, r) end
  return r
end
test("parser: claude", function()
  local r = parse("claude", { "junk", '{"type":"system","subtype":"init","session_id":"s1","model":"claude-sonnet-4-5"}',
    '{"type":"assistant","message":{"model":"claude-opus-4-6","content":[]}}',
    '{"type":"result","subtype":"success","is_error":false,"result":"banana","session_id":"s1","total_cost_usd":0.5,"usage":{"input_tokens":4,"cache_read_input_tokens":6,"output_tokens":3}}' })
  eq(r.text, "banana"); eq(r.session_id, "s1"); eq(r.model, "claude-opus-4-6"); eq(r.cost_usd, 0.5); eq(r.usage.input, 10); eq(r.error, nil)
  eq(parse("claude", { '{"type":"system","subtype":"init","model":"claude-haiku-4-5"}' }).model, "claude-haiku-4-5")
  eq(parse("claude", { '{"type":"result","subtype":"error_max_budget_usd","is_error":true}' }).error, "error_max_budget_usd")
end)
test("parser: calls to the model of claude and aranha", function()
  local function msg(id, parent, input)
    return ('{"type":"assistant","parent_tool_use_id":%s,"message":{"id":"%s","model":"m","usage":{"input_tokens":%d},"content":[]}}')
      :format(parent and '"tu1"' or "null", id, input or 5)
  end
  -- One answer comes in several messages; those of a subagent and those Claude Code makes up do not count.
  eq(parse("claude", { msg("a"), msg("a"), msg("s", true), msg("a"), msg("b"), msg("x", false, 0) }).requests, 2)
  local r = parse("aranha", { '{"type":"usage","usage":{"input":7,"output":2,"requests":1}}', '{"type":"usage","usage":{"input":20,"output":5,"requests":2}}' })
  eq(r.requests, 2); eq(r.usage.input, 20)
  eq(parse("aranha", { '{"type":"init","session_id":"1","model":"a/b","effort":"high"}' }).effort, "high")
end)
test("parser: cached tokens and context of the agents", function()
  local r = parse("claude", { '{"type":"assistant","message":{"id":"a","model":"m","usage":{"input_tokens":5,"cache_read_input_tokens":20},"content":[]}}',
    '{"type":"assistant","message":{"id":"b","model":"m","usage":{"input_tokens":1,"cache_read_input_tokens":30},"content":[]}}' })
  eq(r.usage.input, 56); eq(r.usage.cache_hit, 50); eq(r.usage.output, nil); eq(r.context.input, 31)
  r = parse("codex", { '{"type":"turn.completed","usage":{"input_tokens":9,"cached_input_tokens":4,"output_tokens":2}}' })
  eq(r.usage.cache_hit, 4)
  r = parse("opencode", { '{"type":"step_finish","part":{"tokens":{"input":3,"output":1,"cache":{"read":7,"write":2}}}}' })
  eq(r.cost_usd, nil); eq(r.usage.input, 12); eq(r.usage.cache_hit, 7); eq(r.context.input, 12); eq(r.context.output, 1)
  local function aranha(extra) return parse("aranha", { '{"type":"usage","usage":{"input":20,"output":5,"cache_hit":0,"requests":2' .. extra .. '},"context":{"input":9,"output":1,"size":100}}' }) end
  r = aranha(""); eq(r.usage.cache_hit, 0); eq(r.context.size, 100); eq(r.cost_usd, nil)
  eq(aranha(',"cost":0.02').cost_usd, 0.02)
  eq(aranha(',"cost":0').cost_usd, 0)
  eq(aranha(',"cost":0.02,"cost_untold":true').cost_usd, nil)
  eq(parse("aranha", { '{"type":"usage","usage":{"input":0,"output":0,"requests":0,"cost":0}}' }).cost_usd, nil)
  eq(aranha(',"cache_untold":true').usage.cache_hit, nil)
  r = aranha(',"untold":true'); eq(r.usage, nil); eq(r.requests, 2)
end)
test("prices: published ones, the cached part, and none made up", function()
  local prices, catalog, store = require("teia.prices"), require("teia.catalog"), require("teia.store")
  local worker, usage = require("teia.worker"), require("teia.usage")
  local function near(a, b) assert(a and math.abs(a - b) < 1e-9, tostring(a) .. " is not " .. b) end
  local list = prices.parse({
    { id = "openai/m", pricing = { prompt = "0.000002", completion = "0.00001", input_cache_read = "0.0000002", input_cache_write = "0.000003" } },
    { id = "openai/plain", pricing = { prompt = "0.000002", completion = "0.00001" } },
    { id = "auto", pricing = { prompt = "-1", completion = "-1" } }, { id = "none" }, { id = "unit", pricing = { prompt = "2.5", completion = "10" } } })
  eq(list.auto, nil); eq(list.unit, nil); eq(list.none, nil)
  prices.remember("openrouter", list)
  near(prices.estimate("openrouter/openai/m", { input = 1000, output = 100, cache_hit = 600, cache_write = 100 }), 300 * 2e-6 + 600 * 2e-7 + 100 * 3e-6 + 100 * 1e-5)
  near(prices.estimate("openai/plain", { input = 1000, output = 100, cache_hit = 600 }), 0.003)
  eq(prices.estimate("openai/other", { input = 1, output = 1 }), nil); eq(prices.estimate("groq/openai/m", { input = 1, output = 1 }), nil)
  eq(prices.estimate("openai/m", { input = 1 }), nil); eq(prices.estimate("nobody/m", { input = 1, output = 1 }), nil)

  worker.configure("priced", { command = function(o) return { argv = { "printf", o.prompt } } end, resumed_total = true,
    price_ref = function(m) return "openai/" .. m end, on_line = function(line, r)
      r.usage, r.cost_usd, r.text = { input = 1000, output = 100, cache_hit = 0 }, tonumber(line), "ok"
      r.context, r.requests = { input = 40, output = 2, size = 200 }, 1
    end })
  local function run(o)
    o.mode = "read"
    local r = assert(worker.spawn("priced", o):wait(30))
    return r, store.query("SELECT * FROM tasks WHERE id = ?", r.id)[1]
  end
  local r, t = run({ prompt = "x", model = "m", effort = "high" })
  near(r.cost_estimated, 0.003); near(t.cost_estimated, 0.003); eq(t.cost_usd, nil)
  eq(t.tokens_cached, 0); eq(t.context_used, 42); eq(t.context_size, 200)
  r, t = run({ prompt = "0.5", model = "m", effort = "high" }) -- the agent told it
  eq(t.cost_usd, 0.5); eq(t.cost_estimated, nil)
  r, t = run({ prompt = "x", model = "other" }); eq(t.cost_estimated, nil); eq(t.cost_usd, nil)
  r, t = run({ prompt = "x", model = "m", session = "s", effort = "low" }); eq(t.cost_estimated, nil) -- counts the earlier turns again

  local stats, groups = usage.local_stats("5h"), {}
  for _, g in ipairs(stats.groups) do if g.agent == "priced" then groups[g.model .. " " .. g.effort] = g end end
  local g = groups["m high"]
  eq(g.ended, 2); eq(g.succeeded, 2); eq(g.cost_usd, 0.5); eq(g.cost_told, 1); near(g.cost_estimated, 0.003); eq(g.cost_guessed, 1); eq(g.tokens_in, 1000)
  eq(groups["other "].cost_usd, nil); eq(groups["other "].cost_estimated, nil)
  for _, a in ipairs(stats.agents) do
    if a.agent == "priced" then eq(a.tasks, 4); eq(a.cost_usd, 0.5); near(a.cost_estimated, 0.003); eq(a.cost_untold, 2) end
  end
  catalog.forget("prices")
end)
test("prices: Synthetic's format and the reference ids of a direct provider", function()
  local prices, catalog = require("teia.prices"), require("teia.catalog")
  local function near(a, b) assert(a and math.abs(a - b) < 1e-9, tostring(a) .. " is not " .. b) end
  -- Synthetic writes prices per token as text with a dollar sign, and its cached ones as plurals.
  local syn = prices.parse({
    { id = "syn:large:text", pricing = { prompt = "$0.0000006", completion = "$0.0000012", image = "0", request = "0",
      input_cache_reads = "$0.00000003", input_cache_writes = "0" } },
    { id = "infinite:small:vision", pricing = { prompt = "0", completion = "0", image = "0", request = "0",
      input_cache_reads = "0", input_cache_writes = "0" } },
    { id = "bad", pricing = { prompt = "$-1", completion = "$-1" } },
  })
  eq(syn.bad, nil); eq(syn.none, nil)
  prices.remember("synthetic", syn)
  near(prices.estimate("synthetic/syn:large:text", { input = 1000, output = 100, cache_hit = 600 }), 400 * 6e-7 + 600 * 3e-8 + 100 * 1.2e-6)
  near(prices.estimate("synthetic/infinite:small:vision", { input = 1000, output = 100 }), 0)
  eq(prices.estimate("synthetic/unknown", { input = 1, output = 1 }), nil); eq(prices.of("synthetic/syn:other"), nil)

  -- OpenCode's catalog prices in dollars per million tokens, under cost.text.
  local go = prices.parse({
    { id = "kimi-k3", cost = { text = { input = { price = 0.15, cache = { read = 0.03 } }, output = { price = 0.6 } } } },
    { id = "free", cost = { text = { input = { price = 0, cache = { read = 0 } }, output = { price = 0 } } } },
    { id = "bad", cost = { text = { input = { price = 0.15 }, output = { price = "0.6" } } } },
  })
  eq(go.bad, nil)
  prices.remember("opencode_go", go)
  near(prices.estimate("opencode_go/kimi-k3", { input = 1000, output = 100, cache_hit = 600 }), 400 * 0.15e-6 + 600 * 0.03e-6 + 100 * 0.6e-6)
  eq(prices.estimate("opencode_go/free", { input = 1000, output = 100 }), 0)
  eq(prices.of("opencode_go/none"), nil)
  catalog.forget("prices")

  -- DeepSeek's direct API publishes no prices: its provider file points each model at the reference catalog.
  prices.remember("openrouter", prices.parse({
    { id = "deepseek/deepseek-v4.1-flash-1214", pricing = { prompt = "0.0000003", completion = "0.0000012", input_cache_read = "0.000000006" } },
    { id = "deepseek/deepseek-v4-pro-0813", pricing = { prompt = "0.00000132", completion = "0.00000396", input_cache_read = "0.000000044" } },
  }))
  for _, model in ipairs({ "deepseek-flash", "deepseek-v4-flash", "deepseek-v4-flash-vision-exp" }) do
    local p = assert(prices.of("deepseek/" .. model))
    near(p.input, 3e-7); near(p.output, 1.2e-6); near(p.cache_read, 6e-9)
  end
  local pro = assert(prices.of("deepseek/deepseek-v4-pro"))
  near(pro.input, 1.32e-6); near(pro.output, 3.96e-6); near(pro.cache_read, 4.4e-8)
  near(prices.estimate("deepseek/deepseek-flash", { input = 1000, output = 100, cache_hit = 600 }), 400 * 3e-7 + 600 * 6e-9 + 100 * 1.2e-6)
  eq(prices.of("deepseek/unknown-model"), nil); eq(prices.of("deepseek/deepseek-chat"), nil)
  catalog.forget("prices")
end)
test("prices: Anthropic direct is priced by the reference ids of its provider file", function()
  local prices, catalog = require("teia.prices"), require("teia.catalog")
  local function near(a, b) assert(a and math.abs(a - b) < 1e-9, tostring(a) .. " is not " .. b) end
  -- The catalog of Anthropic publishes no prices: the reference one prices each model the provider file names.
  prices.remember("openrouter", prices.parse({
    { id = "anthropic/claude-opus-5.6", pricing = { prompt = "0.000004", completion = "0.00002",
      input_cache_read = "0.0000002", input_cache_write = "0.000005" } },
    { id = "anthropic/claude-haiku-4.5", pricing = { prompt = "0.000001", completion = "0.000005",
      input_cache_read = "0.0000001", input_cache_write = "0.00000125" } },
  }))
  local opus = assert(prices.of("anthropic/claude-opus-5-6"))
  near(opus.input, 4e-6); near(opus.output, 2e-5); near(opus.cache_read, 2e-7); near(opus.cache_write, 5e-6)
  near(prices.estimate("anthropic/claude-opus-5-6", { input = 1000, output = 100, cache_hit = 600 }), 400 * 4e-6 + 600 * 2e-7 + 100 * 2e-5)
  -- The dated snapshot and the dateless alias of a model before the 4.6 generation are one price.
  for _, model in ipairs({ "claude-haiku-4-5", "claude-haiku-4-5-20251001" }) do
    near(assert(prices.of("anthropic/" .. model)).input, 1e-6)
  end
  eq(prices.of("anthropic/claude-opus-4-20250514"), nil) -- no entry in the reference catalog: no price
  catalog.forget("prices")
end)
test("prices: Requesty, Chutes, NanoGPT, DeepInfra and Vercel catalogs", function()
  local prices, catalog = require("teia.prices"), require("teia.catalog")
  local function near(a, b) assert(a and math.abs(a - b) < 1e-9, tostring(a) .. " is not " .. b) end
  -- Requesty: a list of tiers, the base first, in dollars for token; cached_price reads, caching_price writes.
  local req = prices.parse({
    { id = "tencent/hy4.1-flash", pricing = {
      { prompt_tokens_threshold = 0, input_price = 7e-08, caching_price = 7e-08, cached_price = 3e-09, output_price = 2.81e-07 },
      { prompt_tokens_threshold = 272000, input_price = 2e-07, output_price = 8e-07 } } },
    { id = "typesafe/jev-1.16.0", pricing = { { prompt_tokens_threshold = 0, input_price = 0, output_price = 0 } } },
    { id = "unit", pricing = { { input_price = 5, output_price = 10 } } },
  })
  eq(req.unit, nil)
  prices.remember("requesty", req)
  near(prices.estimate("requesty/tencent/hy4.1-flash", { input = 1000, output = 100, cache_hit = 600 }), 400 * 7e-8 + 600 * 3e-9 + 100 * 2.81e-7)
  eq(prices.estimate("requesty/typesafe/jev-1.16.0", { input = 1000, output = 100 }), 0)
  eq(prices.of("requesty/none"), nil)
  catalog.forget("prices")

  -- Chutes and NanoGPT write numbers for a MILLION tokens under pricing.prompt/completion; OpenRouter writes text.
  local chutes = prices.parse({
    { id = "deepseek-ai/DeepSeek-V3.2-TEE", pricing = { prompt = 1.42, completion = 4.7, input_cache_read = 0.2982 } },
    { id = "google/gemma-4-26B-A4B-it-TEE", pricing = { prompt = 0.04, completion = 0.146, input_cache_read = 0.0108 } },
  })
  prices.remember("chutes", chutes)
  near(prices.estimate("chutes/deepseek-ai/DeepSeek-V3.2-TEE", { input = 1000, output = 100, cache_hit = 600 }), 400 * 1.42e-6 + 600 * 0.2982e-6 + 100 * 4.7e-6)
  catalog.forget("prices")

  local nano = prices.parse({
    { id = "particle-ai/particle-1", pricing = { prompt = 0.25, completion = 1, cacheReadInputPer1kTokens = 3e-05,
      currency = "USD", unit = "per_million_tokens" } },
    { id = "anthropic/claude-sonnet-5.6", pricing = { prompt = 2, completion = 10, cacheReadInputPer1kTokens = 0.0002,
      cacheWriteInputPer1kTokens = 0.0025, currency = "USD", unit = "per_million_tokens" } },
    { id = "qwen/qwen3.5-omni-flash", pricing = { currency = "USD", unit = "per_million_tokens", note = "varies_by_modality" } },
  })
  eq(nano["qwen/qwen3.5-omni-flash"], nil)
  prices.remember("nanogpt", nano)
  near(prices.estimate("nanogpt/particle-ai/particle-1", { input = 1000, output = 100, cache_hit = 600 }), 400 * 0.25e-6 + 600 * 0.03e-6 + 100 * 1e-6)
  near(prices.estimate("nanogpt/anthropic/claude-sonnet-5.6", { input = 1000, output = 100, cache_hit = 600, cache_write = 100 }),
    300 * 2e-6 + 600 * 0.2e-6 + 100 * 2.5e-6 + 100 * 10e-6)
  catalog.forget("prices")

  -- DeepInfra: metadata.pricing, in dollars for a million tokens.
  local deep = prices.parse({
    { id = "zai-org/GLM-5.3", metadata = { pricing = { input_tokens = 0.5625, output_tokens = 2.5, cache_read_tokens = 0.125 } } },
    { id = "anthropic/claude-opus-4-7", metadata = { pricing = { input_tokens = 5.0, output_tokens = 25.0 } } },
    { id = "sentence-transformers/all-MiniLM-L12-v2", metadata = { pricing = { input_tokens = 0.005 } } },
  })
  eq(deep["sentence-transformers/all-MiniLM-L12-v2"], nil)
  prices.remember("deepinfra", deep)
  near(prices.estimate("deepinfra/zai-org/GLM-5.3", { input = 1000, output = 100, cache_hit = 600 }), 400 * 0.5625e-6 + 600 * 0.125e-6 + 100 * 2.5e-6)
  near(prices.estimate("deepinfra/anthropic/claude-opus-4-7", { input = 1000, output = 100 }), 1000 * 5e-6 + 100 * 25e-6)
  catalog.forget("prices")

  -- Vercel: per-token text strings under input/output, with the cached ones in input_cache_read/input_cache_write.
  local vercel = prices.parse({
    { id = "alibaba/qwen3.5-plus", pricing = { input = "0.0000004", output = "0.0000024", input_cache_read = "0.00000004",
      input_cache_write = "0.0000005", input_tiers = { { cost = "0.0000004", min = 0, max = 256001 }, { cost = "0.0000005", min = 256001 } } } },
    { id = "alibaba/qwen3.7-flash", pricing = { input = "0.00000003", output = "0.00000013", input_cache_read = "0.000000006",
      input_cache_write = "0.000000038" } },
    { id = "vercel/auto", pricing = core.null },
  })
  eq(vercel["vercel/auto"], nil)
  prices.remember("vercel", vercel)
  near(prices.estimate("vercel/alibaba/qwen3.5-plus", { input = 1000, output = 100, cache_hit = 600, cache_write = 100 }),
    300 * 4e-7 + 600 * 4e-8 + 100 * 5e-7 + 100 * 2.4e-6)
  near(prices.estimate("vercel/alibaba/qwen3.7-flash", { input = 1000, output = 100, cache_hit = 600 }), 400 * 3e-8 + 600 * 6e-9 + 100 * 1.3e-7)
  catalog.forget("prices")
end)
test("workers: the effort, the calls to the model and the wait are written down", function()
  local worker = require("teia.worker")
  local function agent(name, extra)
    local p = { command = function(o) return { argv = { "sh", "-c", o.prompt } } end,
      on_line = function(line, r) r.text = line; r.requests = tonumber(line) or r.requests end }
    for k, v in pairs(extra or {}) do p[k] = v end
    worker.register(name, p)
  end
  local function row(id) return store.query("SELECT effort, requests, waited_ms FROM tasks WHERE id = ?", id)[1] end
  agent("measured", { effort_in_model = function(m) return m == "odd" or m:match(":(%l+)$") end })
  local w = worker.spawn("measured", { prompt = "echo 1; echo 2; sleep 30", effort = "high" })
  for _ = 1, 600 do if row(w.id).requests == 2 then break end teia.sleep(0.05) end
  eq(row(w.id).requests, 2); eq(row(w.id).effort, "high") -- while it works
  w:cancel(); local r = w:wait()
  eq(r.requests, 2); eq(r.effort, "high"); eq(row(w.id).requests, 2); eq(row(w.id).waited_ms, nil)
  local function effort_of(o) o.prompt = "echo done"; local x = worker.spawn("measured", o); x:wait(); return row(x.id), x.result end
  local none, res = effort_of({})
  eq(none.effort, ""); eq(res.effort, nil); eq(none.requests, nil)
  eq(effort_of({ model = "m:low" }).effort, "low") -- the name of the model sets it
  eq(effort_of({ model = "odd" }).effort, nil) -- it sets one, and nobody says which
end)
test("parser: opencode", function()
  local r = parse("opencode", { '{"type":"step_start","sessionID":"s","model":"anthropic/claude-test"}', '{"type":"text","part":{"text":"draft"}}',
    '{"type":"step_finish","part":{"cost":0.1,"tokens":{"input":5,"output":1,"cache":{"read":2,"write":0}}}}',
    '{"type":"step_start","sessionID":"s"}', '{"type":"text","part":{"text":"final"}}',
    '{"type":"step_finish","part":{"providerID":"openai","modelID":"gpt-5","cost":0.2,"tokens":{"input":5,"output":1}}}' })
  eq(r.text, "final"); eq(r.model, "openai/gpt-5"); eq(r.usage.input, 12); assert(math.abs(r.cost_usd - 0.3) < 1e-9); eq(r.requests, 2)
  eq(parse("opencode", { '{"type":"text","part":{"model":"custom/m","text":"ok"}}' }).model, "custom/m")
  eq(parse("opencode", { '{"type":"step_finish","part":{"providerID":"openai","modelID":"openai/gpt-5-mini"}}' }).model, "openai/gpt-5-mini")
  assert(parse("opencode", { '{"type":"error","error":{"type":"x","message":"no credit"}}' }).error:find("no credit"))
end)
test("parser: codex", function()
  local r = parse("codex", { '{"type":"thread.started","thread_id":"t","model":"gpt-5.3-codex"}',
    '{"type":"item.completed","item":{"type":"agent_message","text":"banana"}}',
    '{"type":"turn.completed","usage":{"input_tokens":9,"output_tokens":2}}' })
  eq(r.text, "banana"); eq(r.session_id, "t"); eq(r.model, "gpt-5.3-codex"); eq(r.usage.input, 9); eq(r.requests, nil) -- it does not tell
  eq(parse("codex", { '{"type":"item.completed","item":{"type":"agent_message","model":"gpt-5.4","text":"ok"}}' }).model, "gpt-5.4")
end)
test("parser: pi", function()
  local r = parse("pi", { "junk",
    '{"type":"session","version":3,"id":"s-pi","timestamp":"2026-12-24T20:00:00.000Z","cwd":"/tmp"}',
    '{"type":"message_start","message":{"role":"assistant","provider":"anthropic","model":"claude-sonnet-4"}}',
    '{"type":"message_end","message":{"role":"assistant","provider":"anthropic","model":"claude-sonnet-4","stopReason":"toolUse","content":[{"type":"thinking","thinking":"plan"},{"type":"text","text":"draft"},{"type":"toolCall","id":"c1","name":"read","arguments":{}}],"usage":{"input":10,"output":5,"cacheRead":2,"cacheWrite":1,"reasoning":3,"cost":{"total":0.1}}}}',
    '{"type":"message_end","message":{"role":"assistant","stopReason":"error","errorMessage":"529 overloaded","content":[],"usage":{"input":0,"output":0,"cacheRead":0,"cacheWrite":0,"cost":{"total":0}}}}',
    '{"type":"message_end","message":{"role":"assistant","provider":"cline-pass","model":"cline-pass/deepseek","stopReason":"stop","content":[{"type":"text","text":"final"}],"usage":{"input":4,"output":3,"cacheRead":6,"cacheWrite":0,"cost":{"total":0.2}}}}' })
  eq(r.text, "final"); eq(r.session_id, "s-pi"); eq(r.model, "cline-pass/deepseek"); eq(r.error, nil)
  eq(r.usage.input, 23); eq(r.usage.output, 8); assert(math.abs(r.cost_usd - 0.3) < 1e-9)
  eq(r.requests, 2) -- not the one that failed
  eq(parse("pi", { '{"type":"message_start","message":{"role":"assistant","provider":"anthropic","model":"claude-sonnet-4"}}' }).model, "anthropic/claude-sonnet-4")
  eq(parse("pi", { '{"type":"message_end","message":{"role":"assistant","model":"gpt-5","stopReason":"stop","content":[]}}' }).model, "gpt-5")
  assert(parse("pi", { '{"type":"message_end","message":{"role":"assistant","stopReason":"error","errorMessage":"402: no credit"}}' }).error:find("no credit"))
  local trunc = parse("pi", { '{"type":"message_end","message":{"role":"assistant","stopReason":"length","content":[{"type":"text","text":"half"}]}}' })
  eq(trunc.text, "half"); assert(trunc.error:find("truncated"))
  eq(parse("pi", { '{"type":"agent_settled","aborted":true}' }).error, "pi aborted")

  local pi = require("teia.agents.pi")
  local r_rpc, evs = {}, {}
  local function emit(ev) evs[#evs + 1] = ev end
  pi.on_line('{"id":"teia-state","type":"response","command":"get_state","success":true,"data":{"sessionId":"pi-s99"}}', r_rpc, emit)
  eq(r_rpc.session_id, "pi-s99")
  pi.on_line('{"type":"message_update","assistantMessageEvent":{"type":"text_delta","delta":"hel"}}', r_rpc, emit)
  pi.on_line('{"type":"message_update","assistantMessageEvent":{"type":"text_delta","delta":"lo"}}', r_rpc, emit)
  eq(#evs, 2)
  eq(evs[1].kind, "text"); eq(evs[1].detail, "hel"); eq(evs[1].input, "hel"); eq(evs[1].append, true)
  eq(evs[2].kind, "text"); eq(evs[2].detail, "lo"); eq(evs[2].append, true)
  pi.on_line('{"type":"message_end","message":{"role":"assistant","stopReason":"stop","content":[{"type":"text","text":"hello"}]}}', r_rpc, emit)
  eq(r_rpc.text, "hello"); eq(evs[3].kind, "text"); eq(evs[3].append, nil); eq(evs[3].detail, "hello")
  local r_perr = {}
  pi.on_line('{"id":"teia-prompt","type":"response","command":"prompt","success":false,"error":"bad prompt"}', r_perr)
  eq(r_perr.error, "bad prompt")
end)
test("command: claude", function()
  local claude = require("teia.agents.claude")
  local function argv(o)
    o.prompt = "hi"
    return table.concat(claude.command(o).argv, " ")
  end
  local base = "claude -p --output-format stream-json --verbose "
  local read = base .. "--permission-mode dontAsk --tools Read,Grep,Glob --strict-mcp-config"
  local edit = base .. "--permission-mode acceptEdits"
  local asking = base .. "--input-format stream-json --permission-prompt-tool stdio --permission-mode "
  eq(argv({ mode = "read" }), read)
  eq(argv({ mode = "edit" }), edit)
  eq(argv({ mode = "edit", ask = "ask" }), asking .. "manual")
  eq(argv({ mode = "edit", ask = "edits" }), asking .. "acceptEdits")
  eq(argv({ mode = "edit", model = "opus", session = "s1", max_cost_usd = 2 }),
    edit .. " --model opus --resume s1 --max-budget-usd 2")

  -- The whole argv: --effort appears once, after --model, and nothing else moves.
  eq(argv({ mode = "read", model = "opus", effort = "high", session = "s1" }),
    read .. " --model opus --effort high --resume s1")
  eq(argv({ mode = "edit", ask = "ask", effort = "high" }), asking .. "manual --effort high")
  for _, level in ipairs({ "low", "medium", "high", "xhigh", "max" }) do
    eq(argv({ mode = "edit", effort = level }), edit .. " --effort " .. level)
  end
  for _, bad in ipairs({ "extreme", "High", "", 3 }) do
    throws("effort must be low, medium, high, xhigh or max", claude.command, { mode = "read", prompt = "hi", effort = bad })
  end
end)

test("command: claude chooses its authentication", function()
  local claude = require("teia.agents.claude")
  local tmp = tmp_root .. "/teia-claude-auth-" .. util.random_hex()
  assert(core.mkdir(tmp .. "/claude"))
  local creds = tmp .. "/claude/.credentials.json"
  util.write_file(creds, '{"claudeAiOauth":{"accessToken":"oauth-token"}}')
  local orig_getenv, fake = os.getenv, {}
  os.getenv = function(k)
    if k == "CLAUDE_CONFIG_DIR" then return tmp .. "/claude" end
    if k == "ANTHROPIC_API_KEY" or k == "ANTHROPIC_AUTH_TOKEN" or k == "CLAUDE_CODE_OAUTH_TOKEN" then return fake[k] end
    return orig_getenv(k)
  end
  local ok, err = xpcall(function()
    local function env(o) o.prompt, o.mode = "x", "read"; return claude.command(o).env end
    local function removed(e) eq(e.ANTHROPIC_API_KEY, false); eq(e.ANTHROPIC_AUTH_TOKEN, false) end
    -- The subscription login, even with the key exported.
    fake.ANTHROPIC_API_KEY = "sk-test"
    removed(env({ auth = "subscription" }))
    -- The key the child takes, without the token that would outrank it.
    local e = env({ auth = "api" })
    eq(e.ANTHROPIC_API_KEY, "sk-test"); eq(e.ANTHROPIC_AUTH_TOKEN, false)
    -- Both return paths carry it: the one with a question or an image, and the plain one.
    eq(claude.command({ prompt = "x", mode = "read", auth = "api", ask = "ask" }).env.ANTHROPIC_API_KEY, "sk-test")
    eq(claude.command({ prompt = "x", mode = "read", auth = "api", images = { { mime = "image/png", data = "AA" } } }).env.ANTHROPIC_API_KEY, "sk-test")
    -- auto: the login while the credentials file has one, even with the key set...
    removed(env({ auth = "auto" })); removed(env({}))
    -- ...and the key when it does not.
    os.remove(creds)
    eq(env({ auth = "auto" }).ANTHROPIC_API_KEY, "sk-test")
    -- Neither: the environment of the child stays as it is.
    fake.ANTHROPIC_API_KEY = nil
    eq(env({ auth = "auto" }), nil); eq(env({}), nil)
    -- A token in the environment is a login too, and it keeps auto from taking the key.
    fake.ANTHROPIC_API_KEY, fake.CLAUDE_CODE_OAUTH_TOKEN = "sk-test", "oauth-token"
    removed(env({ auth = "auto" }))
    fake.CLAUDE_CODE_OAUTH_TOKEN = nil
    fake.ANTHROPIC_API_KEY = nil
    throws("claude auth api needs ANTHROPIC_API_KEY", claude.command, { prompt = "x", mode = "read", auth = "api" })
    for _, bad in ipairs({ "key", "Subscription", "", 3 }) do
      throws("claude auth must be subscription, api or auto", claude.command, { prompt = "x", mode = "read", auth = bad })
    end
  end, debug.traceback)
  os.getenv = orig_getenv
  os.remove(creds)
  util.rmdir(tmp .. "/claude")
  util.rmdir(tmp)
  if not ok then error(err, 0) end
end)

test("command: claude takes effort from an agent file", function()
  local config = require("teia.config")
  local worker = require("teia.worker")
  local orig_dir = config.dir
  local saved_profiles = {}
  for _, name in ipairs(worker.names()) do saved_profiles[name] = worker.profile(name) end
  local tmp = tmp_root .. "/teia-effort-" .. util.random_hex()
  assert(core.mkdir(tmp .. "/agents"))
  util.write_file(tmp .. "/agents/thinker.lua", 'return { base = "claude", effort = "high" }\n')
  config.dir = function() return tmp end

  local ok, err = pcall(function()
    worker.reload(config.reload_agents())
    local o, _, cmd = worker.validate("thinker", { prompt = "hi" })
    eq(o.effort, "high")
    assert(table.concat(cmd.argv, " "):find(" --effort high", 1, true))
  end)

  config.dir = orig_dir
  config.reload_agents()
  worker.reload(saved_profiles)
  os.remove(tmp .. "/agents/thinker.lua")
  util.rmdir(tmp .. "/agents")
  util.rmdir(tmp)
  if not ok then error(err, 0) end
end)

test("command: pi", function()
  local pi = require("teia.agents.pi")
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
  assert(not c.approvals and not c.cleanup)
  local ce = pi.command({ mode = "edit", prompt = "edit" })
  assert(not has(ce.argv, "--tools") and not has(ce.argv, "--no-mcp"))
  local cr = pi.command({ mode = "edit", session = "s1", model = "provider/m", prompt = "cont" })
  assert(has_pair(cr.argv, "--session", "s1"))
  assert(has_pair(cr.argv, "--tools", "+read,+bash,+edit,+write"))
  assert(has_pair(cr.argv, "--model", "provider/m"))
  local ok, err = pcall(pi.command, { mode = "read", prompt = "hi", max_cost_usd = 1 })
  assert(not ok and tostring(err):find("max_cost_usd"))

  local ca = pi.command({ mode = "edit", ask = "ask", prompt = "hello rpc", model = "anthropic/claude-sonnet", session = "s2" })
  eq(ca.approvals, true)
  assert(type(ca.cleanup) == "function")
  assert(has_pair(ca.argv, "--mode", "rpc"))
  assert(has_pair(ca.argv, "--tools", "+read,+bash,+edit,+write"))
  assert(has_pair(ca.argv, "--model", "anthropic/claude-sonnet"))
  assert(has_pair(ca.argv, "--session", "s2"))
  local ext_path
  for i = 1, #ca.argv - 1 do
    if ca.argv[i] == "-e" then ext_path = ca.argv[i + 1] end
  end
  assert(ext_path and ext_path:find("pi_approval%.js$"))
  local ext_dir = ext_path:match("^(.*)/[^/]+$")
  assert(core.stat(ext_path) and core.stat(ext_path).type == "file")
  assert(util.read_file(ext_path, 8192):find("ctx.ui.confirm", 1, true))
  local lines = {}
  for l in ca.stdin:gmatch("([^\n]+)\n") do lines[#lines + 1] = core.json_decode(l) end
  eq(#lines, 2)
  eq(lines[1].id, "teia-state"); eq(lines[1].type, "get_state")
  eq(lines[2].id, "teia-prompt"); eq(lines[2].type, "prompt"); eq(lines[2].message, "hello rpc")
  ca.cleanup()
  eq(core.stat(ext_path), nil)
  eq(core.stat(ext_dir), nil)
end)

test("approvals: pi", function()
  local pi = require("teia.agents.pi")
  local ap = pi.approvals

  -- read() lifecycle, methods, classification, and answer()
  eq(ap.read('{"type":"agent_settled"}').finished, true)
  eq(ap.read('{"type":"response","command":"prompt","success":true,"data":{"disposition":"handled"}}').finished, true)
  eq(ap.read('{"type":"response","command":"prompt","success":false,"error":"nope"}').finished, true)
  eq(ap.read('{"type":"response","command":"prompt","success":true}'), nil)
  eq(ap.read('{"type":"extension_ui_request","id":"u1","method":"notify","message":"hi"}'), nil)
  eq(ap.read('{"type":"extension_ui_request","id":"u2","method":"setStatus","statusText":"ok"}'), nil)
  eq(ap.read('{"type":"extension_ui_request","id":"u3","method":"setWidget"}'), nil)
  eq(ap.read('{"type":"extension_ui_request","id":"u4","method":"setTitle"}'), nil)
  eq(ap.read('{"type":"extension_ui_request","id":"u5","method":"set_editor_text"}'), nil)
  eq(ap.read('not json'), nil)

  local q_edit = ap.read('{"type":"extension_ui_request","id":"c1","method":"confirm","title":"edit","message":"{\\"path\\":\\"a.lua\\",\\"oldText\\":\\"a\\",\\"newText\\":\\"b\\"}"}')
  eq(q_edit.id, "c1"); eq(q_edit.name, "edit"); eq(q_edit.kind, "edit"); eq(q_edit.input.path, "a.lua")
  assert(q_edit.text:find("a.lua", 1, true) and q_edit.text:find("--- old\na", 1, true) and q_edit.text:find("+++ new\nb", 1, true))
  local ans_yes = core.json_decode(ap.answer(q_edit, true))
  eq(ans_yes.type, "extension_ui_response"); eq(ans_yes.id, "c1"); eq(ans_yes.confirmed, true)
  local ans_no = core.json_decode(ap.answer(q_edit, false))
  eq(ans_no.type, "extension_ui_response"); eq(ans_no.id, "c1"); eq(ans_no.confirmed, false)

  local q_mcp = ap.read('{"type":"extension_ui_request","id":"c2","method":"confirm","title":"mcp__foo__bar","message":"{\\"x\\":1}"}')
  eq(q_mcp.kind, "tool")
  local q_bash = ap.read('{"type":"extension_ui_request","id":"c3","method":"confirm","title":"bash","message":"{\\"command\\":\\"ls\\"}"}')
  eq(q_bash.kind, "cmd")
  local q_read = ap.read('{"type":"extension_ui_request","id":"c4","method":"confirm","title":"read","message":"{\\"path\\":\\"a.txt\\"}"}')
  eq(q_read.kind, "read")

  for _, m in ipairs({ "select", "input", "editor" }) do
    local qu = ap.read(('{"type":"extension_ui_request","id":"u_%s","method":"%s","title":"x"}'):format(m, m))
    eq(qu.unsupported, true); assert(qu.refuse)
    local au = core.json_decode(ap.answer(qu, true))
    eq(au.type, "extension_ui_response"); eq(au.id, "u_" .. m); eq(au.cancelled, true)
  end

  -- auto_approve() matrix and path safety
  local root = tmp_root .. "/teia-pi-ap-" .. util.random_hex()
  local outside = tmp_root .. "/teia-pi-out-" .. util.random_hex()
  assert(core.mkdir(root .. "/sub"))
  assert(core.mkdir(root .. "/.ssh"))
  assert(core.mkdir(outside))
  util.write_file(root .. "/ok.txt", "ok\n")
  util.write_file(root .. "/.env", "SECRET=1\n")
  util.write_file(root .. "/.env.example", "SECRET=demo\n")
  util.write_file(root .. "/key.pem", "pem\n")
  util.write_file(root .. "/secret.key", "key\n")
  util.write_file(root .. "/id_rsa", "id\n")
  util.write_file(root .. "/credentials.json", "{}\n")
  util.write_file(root .. "/.ssh/config", "host\n")
  util.write_file(outside .. "/ext.txt", "ext\n")
  local sym_ok = true
  if not util.is_windows then
    assert(os.execute(("ln -s %q %q"):format(outside .. "/ext.txt", root .. "/sym_file")))
    assert(os.execute(("ln -s %q %q"):format(outside, root .. "/sym_dir")))
  else
    sym_ok = false
  end

  local function rq(name, input)
    return { id = "q", method = "confirm", name = name, kind = name == "edit" and "edit" or name == "bash" and "cmd" or "read", input = input }
  end
  -- Read tools
  eq(ap.auto_approve(rq("read", { path = "ok.txt" }), "ask", root), true)
  eq(ap.auto_approve(rq("read", { path = root .. "/ok.txt" }), "ask", root), true)
  eq(ap.auto_approve(rq("read", { path = ".env.example" }), "ask", root), true)
  eq(ap.auto_approve(rq("ls", {}), "ask", root), true)
  eq(ap.auto_approve(rq("find", { pattern = "*.lua" }), "ask", root), true)
  eq(ap.auto_approve(rq("grep", { pattern = "x" }), "ask", root), true)
  eq(ap.auto_approve(rq("read", {}), "ask", root), false)
  eq(ap.auto_approve(rq("read", { path = "ok\0.txt" }), "ask", root), false)
  eq(ap.auto_approve(rq("read", { path = "@ok.txt" }), "ask", root), false)
  eq(ap.auto_approve(rq("read", { path = "../" .. util.basename(outside) .. "/ext.txt" }), "commands", root), false)
  eq(ap.auto_approve(rq("read", { path = "sub/../../" .. util.basename(outside) .. "/new.txt" }), "commands", root), false)
  eq(ap.auto_approve(rq("read", { path = ".env" }), "commands", root), false)
  eq(ap.auto_approve(rq("read", { path = "key.pem" }), "commands", root), false)
  eq(ap.auto_approve(rq("read", { path = "secret.key" }), "commands", root), false)
  eq(ap.auto_approve(rq("read", { path = "id_rsa" }), "commands", root), false)
  eq(ap.auto_approve(rq("read", { path = "credentials.json" }), "commands", root), false)
  eq(ap.auto_approve(rq("read", { path = ".ssh/config" }), "commands", root), false)
  eq(ap.auto_approve(rq("ls", { path = ".ssh" }), "commands", root), false)
  eq(ap.auto_approve(rq("read", { path = ".gnupg/pubring.kbx" }), "commands", root), false)
  eq(ap.auto_approve(rq("read", { path = ".aws/credentials" }), "commands", root), false)
  if sym_ok then
    eq(ap.auto_approve(rq("read", { path = "sym_file" }), "commands", root), false)
    eq(ap.auto_approve(rq("write", { path = "sym_dir/new.txt" }), "commands", root), false)
  end

  -- Edit/write tools
  eq(ap.auto_approve(rq("edit", { path = "ok.txt" }), "ask", root), false)
  eq(ap.auto_approve(rq("write", { path = "new_dir/new.txt" }), "edits", root), true)
  eq(ap.auto_approve(rq("edit", { path = "ok.txt" }), "edits", root), true)
  eq(ap.auto_approve(rq("write", { path = "../escape.txt" }), "commands", root), false)
  eq(ap.auto_approve(rq("write", { path = ".env" }), "commands", root), false)
  eq(ap.auto_approve(rq("edit", { path = "ok.txt" }), "full", root), true)
  eq(ap.auto_approve(rq("write", { path = "../escape.txt" }), "full", root), true)

  -- Command & MCP/custom tools
  eq(ap.auto_approve(rq("bash", { command = "ls" }), "ask", root), false)
  eq(ap.auto_approve(rq("bash", { command = "ls" }), "edits", root), false)
  eq(ap.auto_approve(rq("bash", { command = "ls" }), "commands", root), true)
  eq(ap.auto_approve(rq("powershell", { command = "dir" }), "commands", root), true)
  eq(ap.auto_approve({ id = "m1", method = "confirm", name = "mcp__foo__bar", kind = "tool", input = {} }, "commands", root), false)
  eq(ap.auto_approve({ id = "m1", method = "confirm", name = "mcp__foo__bar", kind = "tool", input = {} }, "full", root), true)

  local function rm_tree(p)
    for _, e in ipairs(core.scandir(p) or {}) do
      if e.type == "dir" then rm_tree(p .. "/" .. e.name) else os.remove(p .. "/" .. e.name) end
    end
    util.rmdir(p)
  end
  rm_tree(root); rm_tree(outside)
end)

test("models.overview: pi asks = true and override approvals = false", function()
  local config = require("teia.config")
  local models = require("teia.models")
  local worker = require("teia.worker")
  local orig_dir = config.dir
  local orig_which = util.which
  local saved_profiles = {}
  for _, name in ipairs(worker.names()) do saved_profiles[name] = worker.profile(name) end
  local tmp = tmp_root .. "/teia-pi-ov-" .. util.random_hex()
  assert(core.mkdir(tmp .. "/agents"))
  util.write_file(tmp .. "/agents/pi-mute.lua", 'return { base = "pi", approvals = false }\n')
  config.dir = function() return tmp end
  util.which = function(bin) return bin == "pi" and "/usr/bin/pi" or orig_which(bin) end

  local ok, err = pcall(function()
    worker.reload(config.reload_agents())
    local ov = models.overview()
    local by_name = {}
    for _, a in ipairs(ov.agents) do by_name[a.name] = a end
    assert(by_name.pi, "pi present in overview")
    eq(by_name.pi.asks, true)
    assert(by_name["pi-mute"], "pi-mute present in overview")
    eq(by_name["pi-mute"].asks, false)
  end)

  util.which = orig_which
  config.dir = orig_dir
  config.reload_agents()
  worker.reload(saved_profiles)
  os.remove(tmp .. "/agents/pi-mute.lua")
  util.rmdir(tmp .. "/agents")
  util.rmdir(tmp)
  if not ok then error(err, 0) end
end)

test("webchat_codex.policy: approval mode mapping and fallback", function()
  local webchat_codex = require("teia.service.webchat_codex")
  local p_ask = webchat_codex.policy("ask")
  eq(p_ask.approvalPolicy, "untrusted"); eq(p_ask.sandbox, "workspace-write"); eq(p_ask.sandboxPolicy.type, "workspaceWrite")
  local p_edits = webchat_codex.policy("edits")
  eq(p_edits.approvalPolicy, "untrusted"); eq(p_edits.sandbox, "workspace-write"); eq(p_edits.sandboxPolicy.type, "workspaceWrite")
  local p_cmd = webchat_codex.policy("commands")
  eq(p_cmd.approvalPolicy, "on-request"); eq(p_cmd.sandbox, "workspace-write"); eq(p_cmd.sandboxPolicy.type, "workspaceWrite")
  local p_full = webchat_codex.policy("full")
  eq(p_full.approvalPolicy, "never"); eq(p_full.sandbox, "danger-full-access"); eq(p_full.sandboxPolicy.type, "dangerFullAccess")
  for _, bad in ipairs({ nil, "", "bogus", 123 }) do
    local p_fb = webchat_codex.policy(bad)
    eq(p_fb.approvalPolicy, "untrusted"); eq(p_fb.sandbox, "workspace-write"); eq(p_fb.sandboxPolicy.type, "workspaceWrite")
  end
  -- Each call returns a fresh table so mutations do not leak.
  p_ask.sandboxPolicy.type = "mutated"
  eq(webchat_codex.policy("ask").sandboxPolicy.type, "workspaceWrite")
end)

test("webchat_codex.supported and models.overview: codex asks = true and override approvals = false", function()
  local config = require("teia.config")
  local models = require("teia.models")
  local webchat_codex = require("teia.service.webchat_codex")
  local worker = require("teia.worker")
  local orig_dir = config.dir
  local orig_which = util.which
  local saved_profiles = {}
  for _, name in ipairs(worker.names()) do saved_profiles[name] = worker.profile(name) end
  local tmp = tmp_root .. "/teia-codex-ov-" .. util.random_hex()
  assert(core.mkdir(tmp .. "/agents"))
  util.write_file(tmp .. "/agents/codex-mute.lua", 'return { base = "codex", approvals = false }\n')
  config.dir = function() return tmp end
  util.which = function(bin) return bin == "codex" and "/usr/bin/codex" or orig_which(bin) end

  local ok, err = pcall(function()
    worker.reload(config.reload_agents())
    eq(webchat_codex.supported("codex"), true)
    eq(webchat_codex.supported("codex-mute"), false)
    eq(webchat_codex.supported("claude"), false)
    eq(webchat_codex.supported("no-such-agent"), false)
    local ov = models.overview()
    local by_name = {}
    for _, a in ipairs(ov.agents) do by_name[a.name] = a end
    assert(by_name.codex, "codex present in overview")
    eq(by_name.codex.asks, true)
    assert(by_name["codex-mute"], "codex-mute present in overview")
    eq(by_name["codex-mute"].asks, false)
  end)

  util.which = orig_which
  config.dir = orig_dir
  config.reload_agents()
  worker.reload(saved_profiles)
  os.remove(tmp .. "/agents/codex-mute.lua")
  util.rmdir(tmp .. "/agents")
  util.rmdir(tmp)
  if not ok then error(err, 0) end
end)

test("command and parser: agy", function()
  local agy = require("teia.agents.agy")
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
    '{"event":"init","conversation_id":"conv-1","init":{"model":"gemini-4-neon-high"}}',
    '{"event":"step_update","step_update":{"step_index":1,"step_type":"tool","tool_name":"read_file","state":"ACTIVE","tool_info":{"name":"read_file","parameters":{"Path":"a.lua"}}}}',
    '{"event":"step_update","step_update":{"step_index":2,"step_type":"tool","tool_info":{"name":"replace_file_content","parameters":{"TargetFile":"b.lua"},"output":"replaced"},"state":"DONE"}}',
    '{"event":"step_update","step_update":{"step_index":3,"step_type":"tool","tool_name":"run_command","state":"FAILED","error":"exit 1","tool_info":{"parameters":{"CommandLine":"make test"}}}}',
    '{"event":"step_update","step_update":{"step_index":4,"step_type":"agent_response","text_delta":"working..."}}',
    '{"event":"result","result":{"conversation_id":"conv-1","status":"SUCCESS","response":"banana","usage":{"input_tokens":10,"cache_read_tokens":5,"output_tokens":4}}}',
  }) do agy.on_line(l, r, emit) end
  eq(r.session_id, "conv-1"); eq(r.model, "gemini-4-neon-high"); eq(r.text, "banana"); eq(r.error, nil)
  eq(r.usage.input, 15); eq(r.usage.output, 4)
  eq(#evs, 4)
  eq(evs[1].id, "1"); eq(evs[1].kind, "read"); eq(evs[1].title, "read_file"); eq(evs[1].detail, "a.lua"); eq(evs[1].input.Path, "a.lua"); eq(evs[1].status, "running")
  eq(evs[2].id, "2"); eq(evs[2].kind, "edit"); eq(evs[2].title, "replace_file_content"); eq(evs[2].detail, "b.lua"); eq(evs[2].input.TargetFile, "b.lua"); eq(evs[2].output, "replaced"); eq(evs[2].status, "done")
  eq(evs[3].id, "3"); eq(evs[3].kind, "cmd"); eq(evs[3].detail, "make test"); eq(evs[3].input.CommandLine, "make test"); eq(evs[3].output, "exit 1"); eq(evs[3].status, "error")
  eq(evs[4].id, "4"); eq(evs[4].kind, "text"); eq(evs[4].detail, "working..."); eq(evs[4].input, "working..."); eq(evs[4].append, true)

  local r_err = {}
  agy.on_line('{"event":"result","result":{"status":"ERROR","error":"quota exceeded"}}', r_err)
  eq(r_err.error, "quota exceeded")
  local r_err2 = {}
  agy.on_line('{"event":"result","result":{"status":"CANCELLED"}}', r_err2)
  eq(r_err2.error, "CANCELLED")

  local am, ae = agy.parse_models("Fetching available models...\r\n\27[1mgemini-4-neon-high\tGemini Neon (High)\27[0m\r\ngemini-4-carbon-low\tGemini Carbon (Low)\r\ngemini-4-neon-high\tDuplicate\r\n")
  eq(#am, 2); eq(am[1], "gemini-4-neon"); eq(am[2], "gemini-4-carbon"); eq(#ae["gemini-4-neon"].levels, 1)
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
  local hermes = require("teia.agents.hermes")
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
    '{"type":"system","subtype":"init","session_id":"hs1","model":"openai/gpt-5"}',
    '{"type":"tool_start","id":"t1","tool":"write_file","args":{"path":"x.lua","content":"abc"}}',
    '{"type":"tool_end","id":"t1","tool":"write_file","output":"wrote x.lua"}',
    '{"type":"text","session_id":"hs1","text":"draft"}',
    '{"type":"result","session_id":"hs1","text":"done","tokens":{"input":8,"cache_read":2,"cache_write":1,"output":5},"exit_code":0}',
  }) do hermes.on_line(l, r, emit) end
  eq(r.session_id, "hs1"); eq(r.model, "openai/gpt-5"); eq(r.text, "done"); eq(r.error, nil)
  eq(r.usage.input, 11); eq(r.usage.output, 5)
  eq(#evs, 3)
  eq(evs[1].kind, "edit"); eq(evs[1].detail, "x.lua"); eq(evs[1].input.content, "abc"); eq(evs[1].status, "running")
  eq(evs[2].id, "t1"); eq(evs[2].output, "wrote x.lua"); eq(evs[2].status, "done")
  eq(evs[3].kind, "text"); eq(evs[3].detail, "draft"); eq(evs[3].input, "draft")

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

test("command and parser: aranha", function()
  local aranha = require("teia.agents.aranha")
  local config = require("teia.config")
  local worker = require("teia.worker")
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

  assert(config.builtin_agents().aranha, "aranha must be in builtin_agents")
  assert(config.agents().aranha, "aranha must be in config.agents()")
  assert(aranha.bin == nil, "aranha must not define bin so it is always available")
  local saved_profiles = {}
  for _, n in ipairs(worker.names()) do saved_profiles[n] = worker.profile(n) end
  worker.configure("aranha", config.agents().aranha)
  local avail = false
  for _, a in ipairs(worker.available()) do
    if a.name == "aranha" then avail = true end
  end
  assert(avail, "worker.available() must include aranha")
  worker.reload(saved_profiles)

  throws("max_cost_usd", aranha.command, { mode = "read", prompt = "hi", max_cost_usd = 1 })

  local cr = aranha.command({ mode = "read", prompt = "check files" })
  eq(cr.stdin, "check files")
  eq(cr.argv[1], core.exepath())
  assert(has(cr.argv, "ask"))
  assert(has(cr.argv, "--json"))
  assert(has(cr.argv, "--stdin"))
  assert(has(cr.argv, "--read-only"))
  assert(not has(cr.argv, "--edit"))

  local ce = aranha.command({ mode = "edit", prompt = "fix bug", model = "openai/gpt-5", session = "42" })
  eq(ce.stdin, "fix bug")
  assert(has(ce.argv, "--edit"))
  assert(not has(ce.argv, "--read-only"))
  assert(has_pair(ce.argv, "-m", "openai/gpt-5"))
  assert(has_pair(ce.argv, "--session", "42"))

  local cc = aranha.command({ mode = "edit", level = "commands", prompt = "fix" })
  assert(has(cc.argv, "--commands"))
  assert(not has(cc.argv, "--edit"))
  assert(not has(cc.argv, "--approvals"))

  local ca = aranha.command({ mode = "edit", ask = "commands", level = "commands", prompt = "fix" })
  assert(has(ca.argv, "--approvals"))
  assert(has(ca.argv, "--edit"))
  assert(not has(ca.argv, "--commands"))

  local r, evs = {}, {}
  local function emit(ev) evs[#evs + 1] = ev end
  for _, l in ipairs({
    "not json",
    '{"type":"init","session_id":"42","model":"openai/gpt-5"}',
    '{"type":"retry","error":"HTTP 503: busy","wait":1.5}',
    '{"type":"tool","name":"read_file","args":"{\\"path\\":\\"a.lua\\"}"}',
    '{"type":"tool_error","name":"edit_file","error":"permission denied"}',
    '{"type":"result","ok":true,"text":"all done","session_id":"42","model":"openai/gpt-5","usage":{"input":10,"output":4}}',
  }) do aranha.on_line(l, r, emit) end
  eq(r.session_id, "42"); eq(r.model, "openai/gpt-5"); eq(r.text, "all done"); eq(r.error, nil)
  eq(r.usage.input, 10); eq(r.usage.output, 4)
  eq(#evs, 3)
  eq(evs[1].kind, "error"); eq(evs[1].title, "retry"); eq(evs[1].status, "error"); assert(evs[1].detail:find("retrying in 2s", 1, true))
  eq(evs[2].kind, "tool"); eq(evs[2].name, "read_file"); assert(evs[2].detail:find("a.lua", 1, true))
  eq(evs[3].kind, "error"); eq(evs[3].text, "edit_file: permission denied")

  local r_err = {}
  aranha.on_line('{"type":"result","ok":false,"text":"","error":"provider failed"}', r_err)
  eq(r_err.error, "provider failed")
end)

test("models: agent parsers", function()
  local pi = require("teia.agents.pi")
  local pm, pe = pi.parse_models("\27[1mprovider    model                  context\27[0m\r\nclinepass   cline-pass/deepseek    1M\r\nanthropic   claude-sonnet-4        200K\r\nclinepass   cline-pass/deepseek    1M\r\n")
  eq(#pm, 2); eq(pm[1], "clinepass/cline-pass/deepseek"); eq(pm[2], "anthropic/claude-sonnet-4"); eq(pe, nil)
  local bad_pm, bad_pe = pi.parse_models("no header here")
  eq(bad_pm, nil); assert(bad_pe:find("no header"))
  local empty_pm, empty_pe = pi.parse_models("")
  eq(empty_pm, nil); eq(empty_pe, "pi listed no models")

  local opencode = require("teia.agents.opencode")
  local om, oe = opencode.parse_models("\27[32manthropic/claude-test\27[0m\r\n  clinepass/glm-test  \r\nanthropic/claude-test\r\njunk line\r\n")
  eq(#om, 2); eq(om[1], "anthropic/claude-test"); eq(om[2], "clinepass/glm-test"); eq(oe, nil)
  local bad_om, bad_oe = opencode.parse_models("no slashes")
  eq(bad_om, nil); eq(bad_oe, "opencode listed no models")

  local codex = require("teia.agents.codex")
  local cm, ce = codex.parse_models('{"models":[{"slug":"gpt-hidden","visibility":"hide"},{"slug":"gpt-5","visibility":"list"},{"slug":"gpt-5","visibility":"list"}]}')
  eq(#cm, 1); eq(cm[1], "gpt-5"); eq(ce, nil)
  local cm_all = codex.parse_models('{"models":[{"slug":"gpt-hidden","visibility":"hide"}]}')
  eq(#cm_all, 1); eq(cm_all[1], "gpt-hidden")
  local bad_cm, bad_ce = codex.parse_models("{}")
  eq(bad_cm, nil); assert(bad_ce:find("unrecognized"))

  local claude = require("teia.agents.claude")
  local clm = claude.parse_models('{"catalog":{"config":{"models":[{"id":"claude-opus-5","short_name":"Opus","section":"main"},{"id":"claude-sonnet-5","short_name":"Sonnet","section":"main"},{"id":"claude-old","short_name":"Old","section":"deprecated"}]}}}')
  eq(#clm, 4); eq(clm[1], "opus"); eq(clm[2], "sonnet"); eq(clm[3], "claude-opus-5"); eq(clm[4], "claude-sonnet-5")
  eq(claude.parse_models("{}"), nil)
end)

test("models: subproviders and filter", function()
  local models = require("teia.models")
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

test("models: aranha fans out in parallel and publishes partial progress", function()
  local config = require("teia.config")
  local future = require("teia.future")
  local models = require("teia.models")
  local worker = require("teia.worker")
  local aranha = require("teia.agents.aranha")
  local prev_aranha = worker.profile("aranha")
  worker.configure("aranha", config.agents().aranha)
  models.clear_cache()

  local orig_providers, orig_of_provider = config.providers, models.of_provider
  local got_idle_s
  config.providers = function()
    return { { name = "fast", ready = true }, { name = "slow", ready = true } }
  end
  models.of_provider = function(name, opts)
    got_idle_s = opts and opts.idle_s
    if name == "fast" then return { "fast/m1", "fast/m2" } end
    future.sleep(0.08)
    return { "slow/m1" }
  end

  local ok, err = pcall(function()
    local listing = future.go(models.of_agent, "aranha", { refresh = true })
    future.sleep(0.02)
    assert(not listing.done, "slow provider should still be pending")
    local partial = models.progress_of_agent("aranha")
    eq(#partial, 2); eq(partial[1], "fast/m1"); eq(partial[2], "fast/m2")
    local res = future.wait(listing)
    assert(res[1], res[2])
    eq(#res[2], 3)
    eq(models.progress_of_agent("aranha"), nil)
    eq(got_idle_s, 8)
    eq(aranha.models_progress(), nil)
  end)

  config.providers, models.of_provider = orig_providers, orig_of_provider
  if prev_aranha then worker.configure("aranha", prev_aranha) end
  models.clear_cache()
  assert(ok, err)
end)

test("worker: reload preserves live tasks and rejects broken maps", function()
  local config = require("teia.config")
  local worker = require("teia.worker")
  local builtins = config.builtin_agents()
  assert(builtins.opencode and builtins.pi and builtins.codex and builtins.claude and builtins.agy and builtins.hermes)
  local w = teia.spawn("sh", { prompt = "sleep 0.2; echo still-alive" })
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
  local changes = require("teia.changes")
  local util = require("teia.util")
  local dir = tmp_root .. "/teia-test-peek-" .. util.random_hex()
  assert(core.mkdir(dir))
  local function git(...)
    local argv = { "git", "-C", dir, "-c", "user.name=t", "-c", "user.email=t@t" }
    for _, a in ipairs({ ... }) do argv[#argv + 1] = a end
    local r = teia.exec(argv)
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

test("changes: state tells what the tree holds and never writes the index", function()
  local changes = require("teia.changes")
  local dir = tmp_root .. "/teia-test-state-" .. util.random_hex()
  local plain = dir .. "-plain"
  assert(core.mkdir(dir)); assert(core.mkdir(plain))
  local function git(...)
    local argv = { "git", "-C", dir, "-c", "user.name=t", "-c", "user.email=t@t" }
    for _, a in ipairs({ ... }) do argv[#argv + 1] = a end
    local r = teia.exec(argv)
    assert(r.ok, r.stderr)
  end
  local ok, err = xpcall(function()
    git("init", "-q")
    util.write_file(dir .. "/a.txt", "before\n")
    util.write_file(dir .. "/same.txt", "same\n")
    git("add", "a.txt", "same.txt")
    git("commit", "-qm", "init")
    util.write_file(dir .. "/a.txt", "after, longer\n")
    util.write_file(dir .. "/new.txt", "new\n")
    util.write_file(dir .. "/.env", "KEY=1\n")
    set_mtime(dir .. "/same.txt", "2001-01-01T00:00:00Z", 978307200000) -- stale in the index
    local index = util.read_file(dir .. "/.git/index", 1024 * 1024)
    local state = changes.state(dir)
    assert(state and state:find("a.txt", 1, true) and state:find("new.txt", 1, true), state)
    assert(not state:find(".env", 1, true), state)
    eq(util.read_file(dir .. "/.git/index", 1024 * 1024), index)
    -- A broken .git file keeps git from finding a repository above the temporary directory.
    util.write_file(plain .. "/.git", "gitdir: /nonexistent\n")
    eq(changes.state(plain), nil)
  end, debug.traceback)
  rm_tree(dir); rm_tree(plain)
  if not ok then error(err, 0) end
end)

test("changes: snapshot cleans up temp dir on failure or error", function()
  local changes = require("teia.changes")
  local dir = tmp_root .. "/teia-test-snap-cleanup-" .. util.random_hex()
  assert(core.mkdir(dir))
  local function git(...)
    local argv = { "git", "-C", dir, "-c", "user.name=t", "-c", "user.email=t@t" }
    for _, a in ipairs({ ... }) do argv[#argv + 1] = a end
    local r = teia.exec(argv)
    assert(r.ok, r.stderr)
    return r
  end
  git("init", "-q")
  util.write_file(dir .. "/a.txt", "before\n")
  git("add", "a.txt")
  git("commit", "-qm", "init")

  local orig_write = util.write_file
  local orig_mkdir = core.mkdir
  local seen_tmp_write, seen_tmp_mkdir
  local ok, err = xpcall(function()
    util.write_file = function(path, s)
      seen_tmp_write = path:match("^(.*)/index$")
      error("simulated write failure", 0)
    end
    local ok_w, err_w = pcall(changes.snapshot, dir)
    util.write_file = orig_write
    eq(ok_w, false)
    assert(tostring(err_w):find("simulated write failure", 1, true), tostring(err_w))
    assert(seen_tmp_write and seen_tmp_write ~= "")
    eq(core.stat(seen_tmp_write), nil)

    core.mkdir = function(path)
      local base = path:match("^(.*)/objects$")
      if base then
        seen_tmp_mkdir = base
        orig_mkdir(base)
        return nil, "simulated mkdir failure"
      end
      return orig_mkdir(path)
    end
    local snap = changes.snapshot(dir)
    core.mkdir = orig_mkdir
    eq(snap, nil)
    assert(seen_tmp_mkdir and seen_tmp_mkdir ~= "")
    eq(core.stat(seen_tmp_mkdir), nil)
  end, debug.traceback)
  util.write_file = orig_write
  core.mkdir = orig_mkdir

  local function rm(p)
    for _, e in ipairs(core.scandir(p) or {}) do
      if e.type == "dir" then rm(p .. "/" .. e.name) else os.remove(p .. "/" .. e.name) end
    end
    os.remove(p)
  end
  rm(dir)
  if not ok then error(err, 0) end
end)

test("changes: parse_worktrees and worktrees", function()
  local changes = require("teia.changes")
  local util = require("teia.util")

  eq(#changes.parse_worktrees(""), 0)
  eq(#changes.parse_worktrees("not a worktree\n\n"), 0)

  local parsed = changes.parse_worktrees(table.concat({
    "worktree /repo/main\r",
    "HEAD 1234567890abcdef1234567890abcdef12345678\r",
    "branch refs/heads/main\r",
    "\r",
    "worktree /repo/feat\r",
    "HEAD abcdef1234567890\r",
    "branch refs/heads/feat/ui\r",
    "locked reason here\r",
    "\r",
    "worktree /repo/detached\r",
    "HEAD 001122334455\r",
    "detached\r",
    "prunable gitdir missing\r",
    "\r",
    "worktree /repo/bare.git\r",
    "bare\r",
    "\r",
    "worktree /repo/tag\r",
    "HEAD fedcba987654\r",
    "branch refs/tags/v1.0\r",
  }, "\n"))
  eq(#parsed, 5)
  eq(parsed[1].path, "/repo/main"); eq(parsed[1].head, "1234567"); eq(parsed[1].branch, "main"); eq(parsed[1].main, true)
  eq(parsed[2].path, "/repo/feat"); eq(parsed[2].head, "abcdef1"); eq(parsed[2].branch, "feat/ui"); eq(parsed[2].main, false); eq(parsed[2].locked, true)
  eq(parsed[3].path, "/repo/detached"); eq(parsed[3].head, "0011223"); eq(parsed[3].detached, true); eq(parsed[3].prunable, true); eq(parsed[3].main, false)
  eq(parsed[4].path, "/repo/bare.git"); eq(parsed[4].bare, true); eq(parsed[4].main, false)
  eq(parsed[5].path, "/repo/tag"); eq(parsed[5].branch, "tags/v1.0"); eq(parsed[5].main, false)

  local tmp = tmp_root .. "/teia-test-wt-" .. util.random_hex()
  local repo = tmp .. "/repo"
  local wt2 = tmp .. "/wt-feat"
  assert(core.mkdir(repo))
  local function git(...)
    local argv = { "git", "-C", repo, "-c", "user.name=t", "-c", "user.email=t@t" }
    for _, a in ipairs({ ... }) do argv[#argv + 1] = a end
    local r = teia.exec(argv)
    assert(r.ok, r.stderr)
    return r
  end
  git("init", "-q", "-b", "main")
  util.write_file(repo .. "/a.txt", "hi\n")
  git("add", "a.txt")
  git("commit", "-qm", "init")
  git("worktree", "add", "-q", "-b", "feat/wt", wt2)

  local r_repo = assert(core.realpath(repo))
  local r_wt2 = assert(core.realpath(wt2))
  local wts = changes.worktrees(repo)
  eq(#wts, 2)
  eq(wts[1].path, r_repo); eq(wts[1].main, true); eq(wts[1].branch, "main"); assert(wts[1].head and #wts[1].head == 7)
  eq(wts[2].path, r_wt2); eq(wts[2].main, false); eq(wts[2].branch, "feat/wt"); assert(wts[2].head and #wts[2].head == 7)

  eq(#changes.worktrees(tmp .. "/does-not-exist"), 0)
  local nongit = tmp .. "/nongit"
  assert(core.mkdir(nongit))
  eq(#changes.worktrees(nongit), 0)

  local function rm(p)
    for _, e in ipairs(core.scandir(p) or {}) do
      if e.type == "dir" then rm(p .. "/" .. e.name) else os.remove(p .. "/" .. e.name) end
    end
    os.remove(p)
  end
  rm(tmp)
end)

test("parser activity: pi, claude, codex, opencode", function()
  local function collect(agent, lines)
    local p, r, evs = require("teia.agents." .. agent), {}, {}
    local function emit(ev) evs[#evs + 1] = ev end
    for _, l in ipairs(lines) do p.on_line(l, r, emit) end
    return r, evs
  end

  local _, pev = collect("pi", {
    '{"type":"tool_execution_start","toolCallId":"p1","toolName":"read","args":{"path":"a.lua"}}',
    '{"type":"tool_execution_end","toolCallId":"p1","toolName":"read","isError":false,"result":{"content":[{"type":"text","text":"l1"},{"type":"text","text":"l2"}]}}',
    '{"type":"tool_execution_start","toolCallId":"p2","toolName":"edit","args":{"path":"b.lua"}}',
    '{"type":"tool_execution_end","toolCallId":"p2","toolName":"edit","isError":true,"result":"nope"}',
    '{"type":"tool_execution_start","toolCallId":"p3","toolName":"bash","args":{"command":"ls"}}',
    '{"type":"message_end","message":{"role":"assistant","stopReason":"stop","content":[{"type":"text","text":"done"}]}}',
  })
  eq(#pev, 6)
  eq(pev[1].kind, "read"); eq(pev[1].detail, "a.lua"); eq(pev[1].input.path, "a.lua"); eq(pev[1].status, "running")
  eq(pev[2].id, "p1"); eq(pev[2].output, "l1\nl2"); eq(pev[2].status, "done")
  eq(pev[3].kind, "edit"); eq(pev[4].output, "nope"); eq(pev[4].status, "error")
  eq(pev[5].kind, "cmd"); eq(pev[5].detail, "ls"); eq(pev[5].input.command, "ls")
  eq(pev[6].kind, "text"); eq(pev[6].detail, "done"); eq(pev[6].input, "done")

  local _, cev = collect("claude", {
    '{"type":"assistant","message":{"content":[{"type":"tool_use","id":"c1","name":"Edit","input":{"file_path":"x.lua","old_string":"a"}},{"type":"tool_use","id":"c2","name":"Bash","input":{"command":"pwd"}},{"type":"tool_use","id":"c3","name":"Grep","input":{"pattern":"foo"}},{"type":"text","text":"ok"}]}}',
    '{"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"c1","content":"saved","is_error":false},{"type":"tool_result","tool_use_id":"c2","content":[{"type":"text","text":"err1"},{"type":"text","text":"err2"}],"is_error":true},{"type":"tool_result","tool_use_id":"c3","content":{"matches":2}}]}}',
  })
  eq(#cev, 7)
  eq(cev[1].kind, "edit"); eq(cev[1].detail, "x.lua"); eq(cev[1].input.old_string, "a"); eq(cev[1].status, "running")
  eq(cev[2].kind, "cmd"); eq(cev[2].detail, "pwd")
  eq(cev[3].kind, "read"); eq(cev[3].detail, "foo")
  eq(cev[4].kind, "text"); eq(cev[4].detail, "ok"); eq(cev[4].input, "ok")
  eq(cev[5].id, "c1"); eq(cev[5].output, "saved"); eq(cev[5].status, "done")
  eq(cev[6].id, "c2"); eq(cev[6].output, "err1\nerr2"); eq(cev[6].status, "error")
  eq(cev[7].id, "c3"); eq(cev[7].output.matches, 2)

  local _, xev = collect("codex", {
    '{"type":"item.started","item":{"id":"x1","type":"command_execution","command":"git status"}}',
    '{"type":"item.completed","item":{"id":"x1","type":"command_execution","command":"git status","aggregated_output":"clean","status":"completed"}}',
    '{"type":"item.completed","item":{"id":"x1b","type":"command_execution","command":"false","exit_code":1,"status":"failed"}}',
    '{"type":"item.completed","item":{"id":"x2","type":"file_change","changes":[{"path":"f1.lua"},{"path":"f2.lua"}],"status":"failed"}}',
    '{"type":"item.completed","item":{"id":"x3","type":"agent_message","text":"finished"}}',
  })
  eq(#xev, 5)
  eq(xev[1].kind, "cmd"); eq(xev[1].status, "running"); eq(xev[1].detail, "git status"); eq(xev[1].input, "git status")
  eq(xev[2].status, "done"); eq(xev[2].output, "clean")
  eq(xev[3].status, "error"); eq(xev[3].output, "exit code: 1")
  eq(xev[4].kind, "edit"); eq(xev[4].detail, "f1.lua, f2.lua"); eq(#xev[4].input, 2); eq(xev[4].status, "error")
  eq(xev[5].kind, "text"); eq(xev[5].detail, "finished"); eq(xev[5].input, "finished")

  local _, oev = collect("opencode", {
    '{"type":"tool_use","part":{"callID":"o1","tool":"write","state":{"status":"running","input":{"filePath":"out.txt"}}}}',
    '{"type":"tool_use","part":{"callID":"o1","tool":"write","state":{"status":"completed","input":{"filePath":"out.txt"},"output":"wrote 3B"}}}',
    '{"type":"tool_use","part":{"id":"o2","tool":"bash","state":{"status":"error","input":{"command":"false"},"error":"failed"}}}',
    '{"type":"text","part":{"text":"all good"}}',
  })
  eq(#oev, 4)
  eq(oev[1].kind, "edit"); eq(oev[1].detail, "out.txt"); eq(oev[1].input.filePath, "out.txt"); eq(oev[1].status, "running")
  eq(oev[2].status, "done"); eq(oev[2].output, "wrote 3B")
  eq(oev[3].kind, "cmd"); eq(oev[3].status, "error"); eq(oev[3].detail, "false"); eq(oev[3].output, "failed")
  eq(oev[4].kind, "text"); eq(oev[4].detail, "all good"); eq(oev[4].input, "all good")
end)

test("worker: replay_activity and clean_body", function()
  local worker = require("teia.worker")
  local sh_prof = worker.profile("sh")
  for _, name in ipairs({ "claude", "pi", "codex", "opencode", "agy", "hermes" }) do
    worker.register(name, require("teia.agents." .. name))
  end

  eq(worker.replay_activity("missing", { "{}" }), nil)
  eq(worker.replay_activity("sh", { "{}" }), nil)
  eq(worker.replay_activity("unknown-agent", { "not json" }), nil)

  local claude_lines = {
    '{"type":"assistant","message":{"content":[{"type":"tool_use","id":"c1","name":"Bash","input":{"command":"echo hi"}},{"type":"tool_use","id":"c2","name":"Read","input":{}}]}}',
    '{"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"c1","content":"hi\\n","is_error":false}]}}',
  }
  local c_act = worker.replay_activity("claude", claude_lines)
  eq(#c_act, 2)
  eq(c_act[1].id, "c1"); eq(c_act[1].status, "done")
  assert(c_act[1].input:find('"command":"echo hi"'))
  eq(c_act[1].output, "hi\n")
  eq(c_act[2].id, "c2"); eq(c_act[2].input, nil)

  local prefix_act = worker.replay_activity("claude-sonnet-high", claude_lines)
  eq(#prefix_act, 2)
  eq(prefix_act[1].id, "c1"); eq(prefix_act[1].status, "done")
  eq(prefix_act[1].output, "hi\n")
  eq(prefix_act[2].id, "c2"); eq(prefix_act[2].input, nil)
  eq(#worker.replay_activity("claude-sonnet-high", { "{}" }), 0)

  local auto_act = worker.replay_activity("ephemeral-reviewer", claude_lines)
  eq(#auto_act, 2)
  eq(auto_act[1].id, "c1"); eq(auto_act[1].status, "done")
  eq(auto_act[1].output, "hi\n")
  eq(auto_act[2].id, "c2"); eq(auto_act[2].input, nil)

  local codex_lines = {
    '{"type":"item.completed","item":{"id":"x1","type":"command_execution","command":"ls","aggregated_output":"a\\n","exit_code":0,"status":"completed"}}',
  }
  local codex_prefix = worker.replay_activity("codex_fast", codex_lines)
  eq(#codex_prefix, 1)
  eq(codex_prefix[1].id, "x1"); eq(codex_prefix[1].kind, "cmd"); eq(codex_prefix[1].status, "done")

  -- Longest prefix wins when both a shorter and longer profile match.
  local claude_prof = worker.profile("claude")
  worker.register("claude-sonnet", {
    command = claude_prof.command,
    on_line = function(line, _, emit)
      if line == "custom" then emit({ kind = "text", title = "sonnet", detail = "hit", status = "done" }) end
    end,
  })
  local longest_act = worker.replay_activity("claude-sonnet:high", { "custom" })
  eq(#longest_act, 1)
  eq(longest_act[1].title, "sonnet")

  local big = ("ç"):rep(4500) -- 9000 UTF-8 bytes
  local a_act = worker.replay_activity("agy", {
    '{"event":"step_update","step_update":{"step_index":1,"step_type":"agent_response","text_delta":"hello "}}',
    '{"event":"step_update","step_update":{"step_index":1,"step_type":"agent_response","text_delta":"world"}}',
    ('{"event":"step_update","step_update":{"step_index":2,"step_type":"agent_response","text_delta":"%s"}}'):format(big),
  })
  eq(#a_act, 2)
  eq(a_act[1].input, "hello world")
  assert(#a_act[2].input <= 8192 + 16)
  assert(a_act[2].input:sub(-16) == "\n... (truncated)")
  assert(core.json_encode(a_act[2].input) ~= nil, "truncated UTF-8 must stay valid")

  worker.reload({ sh = sh_prof })
end)

test("usage: parse_usage for claude, codex, opencode, openrouter, synthetic", function()
  local claude = require("teia.agents.claude")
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

  local codex = require("teia.agents.codex")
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

  local opencode = require("teia.agents.opencode")
  local ou, oe = opencode.parse_usage([[{
    "sessions":16,"prompts":18,"cost":0.02561426,
    "tokens":{"input":223223,"output":7255,"cache":{"read":3736704,"write":0}}
  }]])
  eq(oe, nil); eq(ou.label, "OpenCode (24h)"); eq(#ou.metrics, 2)
  eq(ou.metrics[1].label, "Today"); eq(ou.metrics[1].value, "$0.0256 · 16 sessions · 18 prompts")
  eq(ou.metrics[2].label, "Tokens"); eq(ou.metrics[2].value, "223k in · 7.3k out · 3.7M cached")
  local bad_o, bad_oe = opencode.parse_usage("not json")
  eq(bad_o, nil); assert(bad_oe:find("unrecognized"))

  local openrouter = require("teia.providers.openrouter")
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

  local synthetic = require("teia.providers.synthetic")
  local su, se = synthetic.parse_usage('{"subscription":{"limit":135,"requests":27,"renewsAt":"2026-12-30T00:00:00Z"}}')
  eq(se, nil); eq(su.label, "Synthetic"); eq(#su.windows, 1)
  eq(su.windows[1].label, "Subscription"); eq(su.windows[1].used_pct, 20); eq(su.windows[1].resets_at, "2026-12-30T00:00:00Z")
  eq(su.metrics[1].label, "Requests"); eq(su.metrics[1].value, "27")
  eq(su.metrics[2].label, "Limit"); eq(su.metrics[2].value, "135")
  local bad_s, bad_se = synthetic.parse_usage("{}")
  eq(bad_s, nil); assert(bad_se:find("unrecognized"))

  local go = require("teia.providers.opencode_go")
  local gu, ge = go.parse_usage([[{
    "usage":{
      "rolling":{"status":"ok","percent":30,"resetsAt":"2026-11-21T15:00:00.000Z"},
      "weekly":{"status":"rate-limited","percent":100,"resetsAt":"2026-11-23T00:00:00.000Z"},
      "monthly":{"status":"ok","percent":50,"resetsAt":"2026-12-01T00:00:00.000Z"}
    }
  }]])
  eq(ge, nil); eq(gu.label, "OpenCode Go"); eq(#gu.windows, 3)
  eq(gu.windows[1].label, "5h"); eq(gu.windows[1].used_pct, 30); eq(gu.windows[1].resets_at, "2026-11-21T15:00:00.000Z")
  eq(gu.windows[2].label, "7d"); eq(gu.windows[2].used_pct, 100)
  eq(gu.windows[3].label, "Monthly"); eq(gu.windows[3].used_pct, 50)
  local bad_g, bad_ge = go.parse_usage("{}")
  eq(bad_g, nil); assert(bad_ge:find("unrecognized"))
end)

test("providers: litellm defaults and base_url normalization", function()
  local config = require("teia.config")
  local found
  for _, p in ipairs(config.providers()) do
    if p.name == "litellm" then found = p; break end
  end
  assert(found, "litellm must be in built-in providers")
  eq(found.key_env, "LITELLM_API_KEY")
  eq(found.description, "LiteLLM")
  assert(found.base_url:match("/v1$"), "expected /v1 suffix in " .. tostring(found.base_url))

  local orig_getenv = os.getenv
  local orig_loaded = package.loaded["teia.providers.litellm"]
  local fake_base
  os.getenv = function(k)
    if k == "LITELLM_API_BASE" then return fake_base end
    return orig_getenv(k)
  end
  local function load_litellm(val)
    fake_base = val
    package.loaded["teia.providers.litellm"] = nil
    return require("teia.providers.litellm")
  end
  local ok, err = xpcall(function()
    local def = load_litellm(nil)
    eq(def.base_url, "http://localhost:4000/v1")
    eq(def.api_key_env, "LITELLM_API_KEY")
    eq(def.description, "LiteLLM")
    eq(load_litellm("").base_url, "http://localhost:4000/v1")
    eq(load_litellm("http://proxy.test:4000").base_url, "http://proxy.test:4000/v1")
    eq(load_litellm("http://proxy.test:4000/").base_url, "http://proxy.test:4000/v1")
    eq(load_litellm("http://proxy.test:4000/v1").base_url, "http://proxy.test:4000/v1")
    eq(load_litellm("http://proxy.test:4000/v1/").base_url, "http://proxy.test:4000/v1")
    eq(load_litellm("/").base_url, "/v1")
  end, debug.traceback)
  os.getenv = orig_getenv
  package.loaded["teia.providers.litellm"] = orig_loaded
  if not ok then error(err, 0) end
end)

test("providers: magnitude defaults and base_url normalization", function()
  local config = require("teia.config")
  local found
  for _, p in ipairs(config.providers()) do
    if p.name == "magnitude" then found = p; break end
  end
  assert(found, "magnitude must be in built-in providers")
  eq(found.key_env, nil)
  eq(found.description, "Magnitude")
  assert(found.base_url:match("/v1$"), "expected /v1 suffix in " .. tostring(found.base_url))

  local orig_getenv = os.getenv
  local orig_loaded = package.loaded["teia.providers.magnitude"]
  local fake_base
  os.getenv = function(k)
    if k == "TEIA_MAGNITUDE_API_BASE" then return fake_base end
    return orig_getenv(k)
  end
  local function load_magnitude(val)
    fake_base = val
    package.loaded["teia.providers.magnitude"] = nil
    return require("teia.providers.magnitude")
  end
  local ok, err = xpcall(function()
    local def = load_magnitude(nil)
    eq(def.base_url, "http://localhost:10100/inference/v1")
    eq(def.api_key_env, nil)
    eq(def.description, "Magnitude")
    eq(load_magnitude("").base_url, "http://localhost:10100/inference/v1")
    eq(load_magnitude("http://mag.test:10100/inference").base_url, "http://mag.test:10100/inference/v1")
    eq(load_magnitude("http://mag.test/inference").base_url, "http://mag.test/inference/v1")
    eq(load_magnitude("http://mag.test:10100/inference/").base_url, "http://mag.test:10100/inference/v1")
    eq(load_magnitude("http://mag.test").base_url, "http://mag.test/v1")
    eq(load_magnitude("http://mag.test:10100/inference/v1").base_url, "http://mag.test:10100/inference/v1")
    eq(load_magnitude("http://mag.test:10100/inference/v1/").base_url, "http://mag.test:10100/inference/v1")
  end, debug.traceback)
  os.getenv = orig_getenv
  package.loaded["teia.providers.magnitude"] = orig_loaded
  if not ok then error(err, 0) end
end)

test("providers: synthetic is built in", function()
  local found
  for _, p in ipairs(require("teia.config").providers()) do
    if p.name == "synthetic" then found = p; break end
  end
  assert(found, "synthetic must be in built-in providers")
  eq(found.key_env, "SYNTHETIC_API_KEY")
  eq(found.description, "Synthetic")
  assert(found.base_url:match("/openai/v1$"), "expected /openai/v1 suffix in " .. tostring(found.base_url))
end)

test("providers: opencode_go is built in", function()
  local found
  for _, p in ipairs(require("teia.config").providers()) do
    if p.name == "opencode_go" then found = p; break end
  end
  assert(found, "opencode_go must be in built-in providers")
  eq(found.key_env, "OPENCODE_API_KEY")
  eq(found.description, "OpenCode Go")
  assert(found.base_url:match("/inference/go/openai/v1$"), "expected /inference/go/openai/v1 suffix in " .. tostring(found.base_url))
  local go = require("teia.providers.opencode_go")
  eq(go.models_url, "https://opencode.ai/inference/go/v1/models")
  eq(go.session_header, "x-opencode-session")
  eq(go.headers["User-Agent"], "teia/" .. core.version)
end)

test("providers: opencode_console is built in", function()
  local found
  for _, p in ipairs(require("teia.config").providers()) do
    if p.name == "opencode_console" then found = p; break end
  end
  assert(found, "opencode_console must be in built-in providers")
  eq(found.key_env, "OPENCODE_API_KEY")
  eq(found.description, "OpenCode Console")
  assert(found.base_url:match("/inference/openai/v1$"), "expected /inference/openai/v1 suffix in " .. tostring(found.base_url))
  local console = require("teia.providers.opencode_console")
  eq(console.models_url, "https://opencode.ai/inference/v1/models")
  eq(console.session_header, "x-opencode-session")
  eq(console.headers["User-Agent"], "teia/" .. core.version)
  eq(console.parse_usage, nil); eq(console.usage, nil) -- this plan has no quota endpoint
end)

test("providers: requesty, nanogpt, chutes, deepinfra and vercel are built in", function()
  local config = require("teia.config")
  -- name, key env, description, base URL and the public catalog that lists models, context and prices.
  local want = {
    { "chutes", "CHUTES_API_KEY", "Chutes", "https://llm.chutes.ai/v1", "https://llm.chutes.ai/v1/models" },
    { "deepinfra", "DEEPINFRA_API_KEY", "DeepInfra", "https://api.deepinfra.com/v1/openai", "https://api.deepinfra.com/v1/openai/models" },
    { "nanogpt", "NANOGPT_API_KEY", "NanoGPT", "https://nano-gpt.com/api/v1", "https://nano-gpt.com/api/v1/models?detailed=true" },
    { "requesty", "REQUESTY_API_KEY", "Requesty", "https://router.requesty.ai/v1", "https://router.requesty.ai/v1/models" },
    { "vercel", "AI_GATEWAY_API_KEY", "Vercel AI Gateway", "https://ai-gateway.vercel.sh/v1", "https://ai-gateway.vercel.sh/v1/models" },
  }
  local listed = {}
  for _, p in ipairs(config.providers()) do listed[p.name] = p end
  for _, w in ipairs(want) do
    local p = assert(listed[w[1]], w[1] .. " must be in built-in providers")
    eq(p.key_env, w[2]); eq(p.description, w[3]); eq(p.base_url, w[4])
    local full = config.provider(w[1], true) -- lists its models without a key
    eq(full.models_url, w[5]); eq(full.context_url, w[5])
    eq(full.parse_usage, nil); eq(full.usage, nil) -- no quota endpoint
  end
end)

test("providers: anthropic is built in", function()
  local config = require("teia.config")
  local found
  for _, p in ipairs(config.providers()) do
    if p.name == "anthropic" then found = p; break end
  end
  assert(found, "anthropic must be in built-in providers")
  eq(found.key_env, "ANTHROPIC_API_KEY"); eq(found.description, "Anthropic")
  eq(found.base_url, "https://api.anthropic.com/v1")
  -- The compatible layer ignores reasoning_effort: no levels, so the page hides the choice.
  assert(type(found.efforts) == "table"); eq(next(found.efforts), nil)
  -- Its catalog needs the key, so no models_url: listing its models says which variable is missing.
  local file = require("teia.providers.anthropic")
  eq(file.context_url, "https://api.anthropic.com/v1/models"); eq(file.models_url, nil)
  -- Anthropic publishes no prices: each model names its entry in the reference catalog.
  local refs = assert(found.price_refs)
  eq(refs["claude-opus-5-6"], "anthropic/claude-opus-5.6")
  eq(refs["claude-sonnet-4-6"], "anthropic/claude-sonnet-4.6")
  eq(refs["claude-haiku-4-5"], "anthropic/claude-haiku-4.5")
  eq(refs["claude-haiku-4-5-20251001"], "anthropic/claude-haiku-4.5")
  for model, ref in pairs(refs) do assert(ref:match("^anthropic/claude%-"), model .. " -> " .. ref) end
  local orig_getenv = os.getenv
  local ok, err = xpcall(function()
    os.getenv = function(k) if k == "ANTHROPIC_API_KEY" then return nil end return orig_getenv(k) end
    throws("needs the environment variable ANTHROPIC_API_KEY", config.provider, "anthropic", true)
    os.getenv = function(k) if k == "ANTHROPIC_API_KEY" then return "sk-test" end return orig_getenv(k) end
    eq(config.provider("anthropic", true).api_key, "sk-test")
  end, debug.traceback)
  os.getenv = orig_getenv
  if not ok then error(err, 0) end
end)

test("providers: disabled in prefs hides them, and Settings still lists them", function()
  local config, prefs = require("teia.config"), require("teia.prefs")
  local orig_dir, tmp = config.dir, scratch("providers")
  config.dir = function() return tmp end
  local function find(list, name)
    for _, p in ipairs(list) do if p.name == name then return p end end
  end
  local function has(list, name) return find(list, name) ~= nil end
  local ok, err = xpcall(function()
    local saved = prefs.save({ providers = { disabled = { opencode_go = true, opencode_console = true } } })
    eq(saved.providers.disabled.opencode_go, true)
    eq(prefs.get("providers").disabled.opencode_console, true)
    throws("invalid provider name in providers.disabled", prefs.save, { providers = { disabled = { ["bad name"] = true } } })
    throws("invalid provider name in providers.disabled", prefs.save, { providers = { disabled = { [string.rep("a", 65)] = true } } })
    throws("invalid providers.disabled.opencode_go", prefs.save, { providers = { disabled = { opencode_go = 1 } } })
    throws("invalid providers.disabled.opencode_go", prefs.save, { providers = { disabled = { opencode_go = false } } })
    throws("invalid providers.disabled", prefs.save, { providers = { disabled = "opencode_go" } })
    throws("unknown providers preference", prefs.save, { providers = { other = true } })

    -- A provider with enabled = false in its file stays hidden in both views.
    assert(core.mkdir(tmp .. "/providers"))
    util.write_file(tmp .. "/providers/gone.lua", 'return { base_url = "http://127.0.0.1:9/v1", enabled = false }')

    config.reload_providers()
    local live = config.providers()
    assert(not has(live, "opencode_go") and not has(live, "opencode_console"), "disabled ones are hidden")
    assert(has(live, "openai") and not has(live, "gone"), "the others show, enabled = false does not")
    local all = config.providers(true)
    eq(find(all, "opencode_go").disabled, true)
    eq(find(all, "opencode_console").disabled, true)
    eq(find(all, "openai").disabled, nil)
    eq(find(all, "opencode_go").key_env, "OPENCODE_API_KEY") -- the usual summary fields are still there
    assert(has(all, "openai") and not has(all, "gone"), "enabled = false stays hidden in Settings too")
    local p_ok, p_err = pcall(config.provider, "opencode_go")
    assert(not p_ok and tostring(p_err):find("unknown provider: opencode_go", 1, true), tostring(p_err))
    assert(not tostring(p_err):find("opencode_console", 1, true), "nor listed as available: " .. tostring(p_err))
    local listed
    for _, p in ipairs(require("teia.models").overview().providers) do if p.name == "opencode_go" then listed = p end end
    eq(listed, nil) -- what the model picker is told follows too

    -- An empty map drops the preference and the providers come back.
    eq(prefs.save({ providers = { disabled = {} } }).providers.disabled, nil)
    eq(next(prefs.get("providers")), nil)
    config.reload_providers()
    local back = config.providers()
    assert(has(back, "opencode_go") and has(back, "opencode_console"), "back in the list")
    eq(find(back, "opencode_go").disabled, nil)
    eq(config.provider("opencode_go", true).name, "opencode_go")
  end, debug.traceback)
  config.dir = orig_dir
  config.reload_providers()
  local removed = false
  for _ = 1, 5 do
    local cmd
    if util.is_windows then cmd = "rmdir /s /q " .. tmp:gsub("/", "\\") else cmd = "rm -rf " .. tmp end
    local status = os.execute(cmd)
    if status then removed = true break end
  end
  if not removed then error(err, 0) end
end)

test("usage: profile inheritance and local_stats", function()
  local worker = require("teia.worker")
  local usage = require("teia.usage")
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

test("acp: client, streaming, permissions, cancel, pool", function()
  local acp = require("teia.acp")
  local worker = require("teia.worker")
  local config = require("teia.config")

  -- Profile inheritance: acp stays on profile, not in defaults.
  local builtins = config.agents()
  assert(type(builtins.agy.acp) == "table" and builtins.agy.acp[2] == "acp")
  assert(type(builtins.opencode.acp) == "table" and builtins.opencode.acp[2] == "acp")
  assert(type(builtins.hermes.acp) == "table" and builtins.hermes.acp[2] == "acp")
  worker.configure("custom-acp", {
    bin = "python3",
    acp = { "python3", "-V" },
    command = function() return { argv = { "true" } } end,
    model = "m-acp",
  })
  local cprof = worker.profile("custom-acp")
  eq(cprof.acp[1], "python3")
  eq(cprof.defaults.acp, nil)
  eq(cprof.defaults.model, "m-acp")
  assert(acp.supported("custom-acp") ~= nil)
  eq(acp.supported("missing-acp"), nil)

  local server_py = [[
import json, sys

def send(obj):
    sys.stdout.write(json.dumps(obj) + "\n")
    sys.stdout.flush()

def read_msg():
    while True:
        line = sys.stdin.readline()
        if not line:
            return None
        line = line.strip()
        if not line:
            continue
        return json.loads(line)

last_model = None
last_mode = None

while True:
    msg = read_msg()
    if msg is None:
        break
    mid = msg.get("id")
    method = msg.get("method")
    params = msg.get("params") or {}

    if method == "initialize":
        sys.stdout.write("non-json banner line\n")
        sys.stdout.flush()
        send({"jsonrpc": "2.0", "id": mid, "result": {
            "protocolVersion": 1,
            "agentCapabilities": {"loadSession": True},
        }})
    elif method == "session/new":
        send({"jsonrpc": "2.0", "id": mid, "result": {"sessionId": "sess-1", "mcpServers": params.get("mcpServers")}})
    elif method == "session/load":
        send({"jsonrpc": "2.0", "id": mid, "result": {"loaded": params.get("sessionId"), "mcpServers": params.get("mcpServers")}})
    elif method == "session/set_model":
        last_model = params.get("modelId")
        send({"jsonrpc": "2.0", "id": mid, "result": {"modelId": last_model}})
    elif method == "session/set_mode":
        last_mode = params.get("modeId")
        send({"jsonrpc": "2.0", "id": mid, "result": {"modeId": last_mode}})
    elif method == "session/prompt":
        sid = params.get("sessionId")
        text = params.get("prompt", [{}])[0].get("text", "")
        if text == "stream":
            send({"jsonrpc": "2.0", "method": "session/update", "params": {
                "sessionId": sid,
                "update": {"sessionUpdate": "agent_thought_chunk", "content": {"type": "text", "text": "plan"}}
            }})
            send({"jsonrpc": "2.0", "method": "session/update", "params": {
                "sessionId": sid,
                "update": {"sessionUpdate": "tool_call", "toolCallId": "tc1", "title": "read_file", "kind": "read", "status": "in_progress", "rawInput": {"path": "a.lua"}}
            }})
            send({"jsonrpc": "2.0", "method": "session/update", "params": {
                "sessionId": sid,
                "update": {"sessionUpdate": "tool_call_update", "toolCallId": "tc1", "status": "completed", "rawOutput": {"ok": True}}
            }})
            send({"jsonrpc": "2.0", "method": "session/update", "params": {
                "sessionId": sid,
                "update": {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "hello "}}
            }})
            send({"jsonrpc": "2.0", "method": "session/update", "params": {
                "sessionId": sid,
                "update": {"sessionUpdate": "agent_message_chunk", "content": [{"type": "text", "text": "world"}]}
            }})
            send({"jsonrpc": "2.0", "id": mid, "result": {"stopReason": "end_turn", "usage": {"inputTokens": 10, "outputTokens": 4}}})
        elif text == "perm":
            send({"jsonrpc": "2.0", "id": "srv-perm", "method": "session/request_permission", "params": {
                "sessionId": sid,
                "options": [
                    {"optionId": "opt-reject", "name": "Reject", "kind": "reject_once"},
                    {"optionId": "opt-allow", "name": "Allow", "kind": "allow_once"},
                    {"optionId": "allow_always", "name": "Allow always", "kind": "allow_always"},
                ],
            }})
            # Keep emitting while the client is deciding on permission.
            send({"jsonrpc": "2.0", "method": "session/update", "params": {
                "sessionId": sid,
                "update": {"sessionUpdate": "agent_thought_chunk", "content": {"type": "text", "text": "waiting"}}
            }})
            resp = read_msg()
            chosen = resp["result"]["outcome"]["optionId"]
            send({"jsonrpc": "2.0", "id": "srv-unk", "method": "unknown/method", "params": {}})
            uresp = read_msg()
            ucode = uresp["error"]["code"]
            send({"jsonrpc": "2.0", "method": "session/update", "params": {
                "sessionId": sid,
                "update": {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": f"{chosen}:{ucode}:{last_model}:{last_mode}"}}
            }})
            send({"jsonrpc": "2.0", "id": mid, "result": {"stopReason": "end_turn"}})
        elif text == "cancel":
            send({"jsonrpc": "2.0", "method": "session/update", "params": {
                "sessionId": sid,
                "update": {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "partial"}}
            }})
            while True:
                n = read_msg()
                if n is None or n.get("method") == "session/cancel":
                    break
            send({"jsonrpc": "2.0", "id": mid, "result": {"stopReason": "cancelled"}})
    elif mid is not None:
        send({"jsonrpc": "2.0", "id": mid, "error": {"code": -32601, "message": "Method not found"}})
]]

  local argv = { "python3", "-u", "-c", server_py }
  local client, err = acp.connect(argv, { cwd = core.cwd() })
  assert(client, err)

  local init_res, ierr = client:initialize()
  assert(init_res, ierr)
  eq(client.initialized, true)
  eq(client.capabilities.loadSession, true)

  local sid, nres = client:new_session(core.cwd())
  eq(sid, "sess-1")
  eq(nres.sessionId, "sess-1")
  eq(#nres.mcpServers, 0)

  local sid2, nres2 = client:new_session(core.cwd(), { { name = "teia", command = "teia", args = core.json_array({ "mcp" }) } })
  eq(sid2, "sess-1")
  eq(#nres2.mcpServers, 1)
  eq(nres2.mcpServers[1].name, "teia")

  -- 1. Streaming prompt: text, thought, tool_call, tool_call_update.
  local texts, thoughts, tools = {}, {}, {}
  local pres, perr = client:prompt(sid, "stream", {
    on_text = function(s) texts[#texts + 1] = s end,
    on_thought = function(s) thoughts[#thoughts + 1] = s end,
    on_tool = function(ev) tools[#tools + 1] = ev end,
  })
  assert(pres, perr)
  eq(pres.text, "hello world")
  eq(pres.stop_reason, "end_turn")
  eq(pres.usage.inputTokens, 10)
  eq(table.concat(texts), "hello world")
  eq(table.concat(thoughts), "plan")
  eq(#tools, 2)
  eq(tools[1].id, "tc1"); eq(tools[1].title, "read_file"); eq(tools[1].kind, "read"); eq(tools[1].status, "in_progress"); eq(tools[1].input.path, "a.lua")
  eq(tools[2].id, "tc1"); eq(tools[2].status, "completed"); eq(tools[2].output.ok, true)

  -- 2. load_session, set_model, set_mode.
  local lres, lerr = client:load_session("sess-prev", core.cwd(), { { name = "teia" } })
  assert(lres, lerr); eq(lres.loaded, "sess-prev")
  eq(#lres.mcpServers, 1); eq(lres.mcpServers[1].name, "teia")
  local mres, merr = client:set_model(sid, "m-2")
  assert(mres, merr); eq(mres.modelId, "m-2")
  local mdres, mderr = client:set_mode(sid, "code")
  assert(mdres, mderr); eq(mdres.modeId, "code")

  -- 3. session/request_permission: allow -> allow_once, deny -> reject_once; async non-blocking.
  local perm_thoughts = {}
  local allow_res, allow_err = client:prompt(sid, "perm", {
    on_thought = function(s) perm_thoughts[#perm_thoughts + 1] = s end,
    on_permission = function(params)
      eq(params.sessionId, sid)
      teia.sleep(0.02)
      return true
    end,
  })
  assert(allow_res, allow_err)
  eq(perm_thoughts[1], "waiting")
  eq(allow_res.text, "opt-allow:-32601:m-2:code")

  local deny_res, deny_err = client:prompt(sid, "perm", {
    on_permission = function() return false end,
  })
  assert(deny_res, deny_err)
  eq(deny_res.text, "opt-reject:-32601:m-2:code")

  local exact_res, exact_err = client:prompt(sid, "perm", {
    on_permission = function() return "allow_always" end,
  })
  assert(exact_res, exact_err)
  eq(exact_res.text, "allow_always:-32601:m-2:code")

  -- 4. session/cancel via Turn:cancel().
  local turn = Turn.new()
  local c_texts = {}
  local cancel_task = teia.go(function()
    return client:prompt(sid, "cancel", {
      turn = turn,
      on_text = function(s)
        c_texts[#c_texts + 1] = s
        turn:cancel()
      end,
    })
  end)
  local cres, cerr = cancel_task:wait()
  assert(cres, cerr)
  eq(cres.stop_reason, "cancelled")
  eq(cres.text, "partial")
  eq(c_texts[1], "partial")

  -- 5. Clean close rejects new requests and marks client dead.
  client:close()
  eq(client.dead, true)
  local _, dead_err = client:request("session/new", { cwd = core.cwd() })
  assert(dead_err)

  -- 6. Pool acquire reuses warm connection and close_all shuts it down.
  worker.configure("fake-pool-acp", {
    bin = "python3",
    acp = argv,
    command = function() return { argv = { "true" } } end,
  })
  local c1, e1 = acp.acquire("fake-pool-acp", core.cwd())
  assert(c1, e1)
  local c2, e2 = acp.acquire("fake-pool-acp", core.cwd())
  assert(c2, e2)
  assert(c1 == c2, "acquire should reuse warm pooled client")
  acp.close_all()
  eq(c1.dead, true)
end)

test("worker: acp transport, activity replay, cancel, permissions, validation", function()
  local acp = require("teia.acp")
  local delegation = require("teia.delegation")
  local worker = require("teia.worker")

  local worker_py = [[
import json, sys, time

def send(obj):
    sys.stdout.write(json.dumps(obj) + "\n")
    sys.stdout.flush()

def read_msg():
    while True:
        line = sys.stdin.readline()
        if not line:
            return None
        line = line.strip()
        if not line:
            continue
        return json.loads(line)

next_sid = 0
while True:
    msg = read_msg()
    if msg is None:
        break
    mid = msg.get("id")
    method = msg.get("method")
    params = msg.get("params") or {}

    if method == "initialize":
        send({"jsonrpc": "2.0", "id": mid, "result": {
            "protocolVersion": 1,
            "agentCapabilities": {"loadSession": True},
        }})
    elif method == "session/new":
        next_sid += 1
        send({"jsonrpc": "2.0", "id": mid, "result": {
            "sessionId": "acp-w%d" % next_sid,
            "models": {"currentModelId": "server-default"},
        }})
    elif method == "session/load":
        if params.get("sessionId") == "bad-sess":
            send({"jsonrpc": "2.0", "id": mid, "error": {"code": -32000, "message": "not found"}})
        else:
            send({"jsonrpc": "2.0", "id": mid, "result": {"sessionId": params.get("sessionId")}})
    elif method == "session/set_model":
        send({"jsonrpc": "2.0", "id": mid, "result": {"modelId": params.get("modelId")}})
    elif method == "session/prompt":
        sid = params.get("sessionId")
        text = params.get("prompt", [{}])[0].get("text", "")
        if text == "work":
            send({"jsonrpc": "2.0", "method": "session/update", "params": {
                "sessionId": sid,
                "update": {"sessionUpdate": "agent_thought_chunk", "content": {"type": "text", "text": "thinking"}}
            }})
            send({"jsonrpc": "2.0", "method": "session/update", "params": {
                "sessionId": sid,
                "update": {"sessionUpdate": "tool_call", "toolCallId": "tc1", "title": "read_file", "kind": "read", "status": "in_progress", "rawInput": {"path": "a.lua"}}
            }})
            send({"jsonrpc": "2.0", "method": "session/update", "params": {
                "sessionId": sid,
                "update": {"sessionUpdate": "tool_call_update", "toolCallId": "tc1", "status": "completed", "rawOutput": {"ok": True}}
            }})
            send({"jsonrpc": "2.0", "method": "session/update", "params": {
                "sessionId": sid,
                "update": {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "hello "}}
            }})
            send({"jsonrpc": "2.0", "method": "session/update", "params": {
                "sessionId": sid,
                "update": {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "acp"}}
            }})
            send({"jsonrpc": "2.0", "id": mid, "result": {"stopReason": "end_turn", "usage": {"inputTokens": 12, "outputTokens": 5}}})
        elif text == "perm":
            outcomes = []
            for kind, title in [("edit", "write_file"), ("read", "read_file")]:
                rid = "p-" + kind
                send({"jsonrpc": "2.0", "id": rid, "method": "session/request_permission", "params": {
                    "sessionId": sid,
                    "toolCall": {"toolCallId": "tc-" + kind, "title": title, "kind": kind},
                    "options": [
                        {"optionId": "opt-reject", "name": "Reject", "kind": "reject_once"},
                        {"optionId": "opt-allow", "name": "Allow", "kind": "allow_once"},
                    ],
                }})
                resp = read_msg()
                outcomes.append(kind + "=" + resp["result"]["outcome"]["optionId"])
            send({"jsonrpc": "2.0", "method": "session/update", "params": {
                "sessionId": sid,
                "update": {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": ",".join(outcomes)}}
            }})
            send({"jsonrpc": "2.0", "id": mid, "result": {"stopReason": "end_turn"}})
        elif text == "cancel-me":
            send({"jsonrpc": "2.0", "method": "session/update", "params": {
                "sessionId": sid,
                "update": {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "partial"}}
            }})
            while True:
                n = read_msg()
                if n is None or n.get("method") == "session/cancel":
                    break
            send({"jsonrpc": "2.0", "id": mid, "result": {"stopReason": "cancelled"}})
    elif mid is not None:
        send({"jsonrpc": "2.0", "id": mid, "error": {"code": -32601, "message": "Method not found"}})
]]

  local argv = { "python3", "-u", "-c", worker_py }
  worker.configure("fake-worker-acp", {
    bin = "python3",
    acp = argv,
    command = function() error("CLI command should not be called when acp = true") end,
  })
  worker.configure("default-worker-acp", {
    bin = "python3",
    acp = argv,
    defaults = { acp = true },
    command = function() error("CLI command should not be called when defaults.acp = true") end,
  })

  -- 1. Validation checks.
  throws("does not support ACP", worker.validate, "sh", { prompt = "hi", acp = true })
  throws("no cost limit", worker.validate, "fake-worker-acp", { prompt = "hi", acp = true, max_cost_usd = 1 })
  local vo, _, vcmd = worker.validate("fake-worker-acp", { prompt = "work", acp = true })
  eq(vo.acp, true)
  eq(vcmd, nil)
  local dp = delegation.plan({ agent = "fake-worker-acp", prompt = "work", acp = true }, { cwd = core.cwd() })
  eq(dp.acp, true)

  -- 2. Spawn with acp = true: text, session_id, model, usage, activity, replay_activity.
  local w = worker.spawn("fake-worker-acp", { prompt = "work", acp = true })
  local r = w:wait()
  eq(r.ok, true)
  eq(r.status, "succeeded")
  eq(r.text, "hello acp")
  eq(r.session_id, "acp-w1")
  eq(r.model, "server-default")
  eq(r.usage.input, 12)
  eq(r.usage.output, 5)
  local trow = store.query("SELECT model, session_id, tokens_in, tokens_out FROM tasks WHERE id = ?", w.id)[1]
  eq(trow.model, "server-default")
  eq(trow.session_id, "acp-w1")
  eq(trow.tokens_in, 12)
  eq(trow.tokens_out, 5)

  local live_act = worker.activity(w.id)
  eq(#live_act, 2)
  eq(live_act[1].kind, "read")
  eq(live_act[1].title, "read_file")
  eq(live_act[1].detail, "a.lua")
  eq(live_act[1].status, "done")
  assert(live_act[1].input and live_act[1].input:find("a.lua", 1, true))
  assert(live_act[1].output and live_act[1].output:find("ok", 1, true))
  eq(live_act[2].kind, "text")
  eq(live_act[2].title, "response")
  eq(live_act[2].input, "hello acp")

  local ev_rows = store.query("SELECT line FROM events WHERE task_id = ? AND stream = 'stdout' ORDER BY id", w.id)
  local lines = {}
  for i = 1, #ev_rows do lines[i] = ev_rows[i].line end
  local replayed = worker.replay_activity("fake-worker-acp", lines)
  eq(#replayed, 2)
  eq(replayed[1].kind, live_act[1].kind)
  eq(replayed[1].title, live_act[1].title)
  eq(replayed[1].detail, live_act[1].detail)
  eq(replayed[1].input, live_act[1].input)
  eq(replayed[1].output, live_act[1].output)
  eq(replayed[1].status, live_act[1].status)
  eq(replayed[2].input, "hello acp")

  -- 3. defaults = { acp = true } + session load fallback.
  local wd = worker.spawn("default-worker-acp", { prompt = "work", session = "bad-sess" })
  local rd = wd:wait()
  eq(rd.ok, true)
  eq(rd.text, "hello acp")
  assert(rd.session_id and rd.session_id ~= "bad-sess")

  -- 4. Permissions: read mode denies edit and allows read; edit mode allows edit.
  local wr = worker.spawn("fake-worker-acp", { prompt = "perm", mode = "read", acp = true }):wait()
  eq(wr.ok, true)
  eq(wr.text, "edit=opt-reject,read=opt-allow")
  local we = worker.spawn("fake-worker-acp", { prompt = "perm", mode = "edit", acp = true }):wait()
  eq(we.ok, true)
  eq(we.text, "edit=opt-allow,read=opt-allow")

  -- 5. Cancellation and silence.
  local wc = worker.spawn("fake-worker-acp", { prompt = "cancel-me", acp = true })
  while not (worker.activity(wc.id) and #worker.activity(wc.id) > 0) do teia.sleep(0.01) end
  assert(wc:silence() ~= nil)
  eq(wc:cancel("stop now"), true)
  local rc = wc:wait()
  eq(rc.ok, false)
  eq(rc.status, "cancelled")
  eq(rc.error, "stop now")

  acp.close_all()
end)

test("acp: model selection through config options", function()
  local acp = require("teia.acp")
  local worker = require("teia.worker")

  -- argv[1] = "config": only session/set_config_option exists; "none": neither method exists.
  local server_py = [[
import json, sys

mode = sys.argv[1]
model = "default-m"

def send(obj):
    sys.stdout.write(json.dumps(obj) + "\n")
    sys.stdout.flush()

def options():
    return [{"id": "model", "name": "Model", "type": "select", "currentValue": model,
             "options": [{"value": "default-m", "name": "D"}, {"value": "m-x", "name": "X"}]}]

def not_found(mid, method):
    send({"jsonrpc": "2.0", "id": mid, "error": {"code": -32601, "message": '"Method not found": ' + method}})

for line in sys.stdin:
    line = line.strip()
    if not line:
        continue
    msg = json.loads(line)
    mid = msg.get("id")
    method = msg.get("method")
    params = msg.get("params") or {}
    if method == "initialize":
        send({"jsonrpc": "2.0", "id": mid, "result": {"protocolVersion": 1, "agentCapabilities": {}}})
    elif method == "session/new":
        send({"jsonrpc": "2.0", "id": mid, "result": {"sessionId": "cfg-1", "configOptions": options()}})
    elif method == "session/set_model":
        not_found(mid, method)
    elif method == "session/set_config_option":
        if mode != "config":
            not_found(mid, method)
        elif params.get("configId") == "model":
            model = params.get("value")
            send({"jsonrpc": "2.0", "id": mid, "result": {"configOptions": options()}})
        else:
            send({"jsonrpc": "2.0", "id": mid, "error": {"code": -32602, "message": "unknown option"}})
    elif method == "session/prompt":
        sid = params.get("sessionId")
        send({"jsonrpc": "2.0", "method": "session/update", "params": {
            "sessionId": sid,
            "update": {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "model=" + model}}
        }})
        send({"jsonrpc": "2.0", "id": mid, "result": {"stopReason": "end_turn"}})
    elif mid is not None:
        send({"jsonrpc": "2.0", "id": mid, "error": {"code": -32601, "message": "Method not found"}})
]]

  -- 1. Pure helper.
  eq(acp.config_model({ { id = "mode", currentValue = "x" }, { id = "model", currentValue = "a/b" } }), "a/b")
  eq(acp.config_model({ configOptions = { { id = "model", currentValue = "c" } } }), "c")
  eq(acp.config_model({ { id = "mode", currentValue = "x" } }), nil)
  eq(acp.config_model("nope"), nil)

  -- 2. Fallback applies the model and session/new reports configOptions.
  local client, err = acp.connect({ "python3", "-u", "-c", server_py, "config" }, { cwd = core.cwd() })
  assert(client, err)
  assert(client:initialize())
  local sid, nres = client:new_session(core.cwd())
  eq(sid, "cfg-1")
  eq(acp.config_model(nres), "default-m")
  local ok, merr = client:set_model(sid, "m-x")
  assert(ok, merr)
  eq(acp.config_model(ok), "m-x")
  local pres = assert(client:prompt(sid, "who"))
  eq(pres.text, "model=m-x")
  local ores, oerr = client:set_config_option(sid, "other", "v")
  eq(ores, nil)
  assert(oerr:find("unknown option", 1, true))
  client:close()

  -- 3. Neither method exists: an error naming both, never success.
  local c2, e2 = acp.connect({ "python3", "-u", "-c", server_py, "none" }, { cwd = core.cwd() })
  assert(c2, e2)
  assert(c2:initialize())
  local sid2 = assert(c2:new_session(core.cwd()))
  local r2, err2 = c2:set_model(sid2, "m-x")
  eq(r2, nil)
  assert(err2:find("session/set_model", 1, true) and err2:find("session/set_config_option", 1, true), err2)
  c2:close()

  -- 4. Worker: the model is applied, or the task fails; configOptions give the session model.
  worker.configure("cfg-worker-acp", {
    bin = "python3",
    acp = { "python3", "-u", "-c", server_py, "config" },
    command = function() error("CLI command should not be called when acp = true") end,
  })
  worker.configure("nocfg-worker-acp", {
    bin = "python3",
    acp = { "python3", "-u", "-c", server_py, "none" },
    command = function() error("CLI command should not be called when acp = true") end,
  })
  local r_def = worker.spawn("cfg-worker-acp", { prompt = "who", acp = true }):wait()
  eq(r_def.ok, true)
  eq(r_def.model, "default-m")
  eq(r_def.text, "model=default-m")
  local r_set = worker.spawn("cfg-worker-acp", { prompt = "who", acp = true, model = "m-x" }):wait()
  eq(r_set.ok, true)
  eq(r_set.text, "model=m-x")
  local r_bad = worker.spawn("nocfg-worker-acp", { prompt = "who", acp = true, model = "m-x" }):wait()
  eq(r_bad.ok, false)
  assert(r_bad.error and r_bad.error:find("session/set_config_option", 1, true), tostring(r_bad.error))

  acp.close_all()
end)

do
  -- argv[1] says how a session's mode can be set: "method" (session/set_mode only), "config" (the
  -- "mode" config option only), "none" (neither), "refuse" (set_mode fails for another reason).
  -- A new session is in "initial" and a loaded one in "plan". Every prompt is answered with the mode
  -- in force and the number of requests to set it that arrived since the previous prompt.
  local server_py = [[
import json, sys

kind = sys.argv[1]
offer = sys.argv[2] if len(sys.argv) > 2 else ""
modes = {}
asked = 0
sessions = 0

def send(obj):
    sys.stdout.write(json.dumps(obj) + "\n")
    sys.stdout.flush()

def fail(mid, code, message):
    send({"jsonrpc": "2.0", "id": mid, "error": {"code": code, "message": message}})

# argv[2] says how the modes are advertised: "modes", "option" (the "mode" config option), "both" or not.
def opened(sid):
    res = {"sessionId": sid}
    if offer in ("modes", "both"):
        res["modes"] = {"currentModeId": "build", "availableModes": [{"id": "build"}, {"id": "plan"}]}
    if offer in ("option", "both"):
        value = "plan" if offer == "option" else "other"
        res["configOptions"] = [
            {"id": "model", "currentValue": "m", "options": [{"value": "m"}]},
            {"id": "mode", "currentValue": value, "options": [{"value": value}, {"value": "build"}]}]
    return res

def say(sid, text):
    send({"jsonrpc": "2.0", "method": "session/update", "params": {
        "sessionId": sid,
        "update": {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": text}}}})

for line in sys.stdin:
    line = line.strip()
    if not line:
        continue
    msg = json.loads(line)
    mid = msg.get("id")
    method = msg.get("method")
    params = msg.get("params") or {}
    sid = params.get("sessionId")
    if method == "initialize":
        send({"jsonrpc": "2.0", "id": mid, "result": {"protocolVersion": 1, "agentCapabilities": {"loadSession": True}}})
    elif method == "session/new":
        sessions += 1
        sid = "mode-%d" % sessions
        modes[sid] = "initial"
        send({"jsonrpc": "2.0", "id": mid, "result": opened(sid)})
    elif method == "session/load":
        modes[sid] = "plan"
        send({"jsonrpc": "2.0", "id": mid, "result": opened(sid)})
    elif method == "session/set_mode":
        asked += 1
        if kind == "method":
            modes[sid] = params.get("modeId")
            send({"jsonrpc": "2.0", "id": mid, "result": {}})
        elif kind == "refuse":
            fail(mid, -32602, "unknown mode")
        else:
            fail(mid, -32601, "Method not found")
    elif method == "session/set_config_option" and params.get("configId") == "mode":
        asked += 1
        if kind in ("config", "refuse"):
            modes[sid] = params.get("value")
            send({"jsonrpc": "2.0", "id": mid, "result": {"configOptions": []}})
        else:
            fail(mid, -32601, "Method not found")
    elif method == "session/prompt":
        if params.get("prompt", [{}])[0].get("text", "") == "patch":
            def tool(**update):
                send({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": sid, "update": update}})
            tool(sessionUpdate="tool_call", toolCallId="tc", title="patch", kind="edit", status="pending")
            send({"jsonrpc": "2.0", "id": "perm", "method": "session/request_permission", "params": {
                "sessionId": sid,
                "toolCall": {"toolCallId": "tc", "title": "patch", "kind": "edit"},
                "options": [
                    {"optionId": "opt-reject", "name": "Reject", "kind": "reject_once"},
                    {"optionId": "opt-allow", "name": "Allow", "kind": "allow_once"}]}})
            allowed = json.loads(sys.stdin.readline())["result"]["outcome"]["optionId"] == "opt-allow"
            tool(sessionUpdate="tool_call_update", toolCallId="tc", status="completed" if allowed else "failed")
            say(sid, "written " if allowed else "refused ")
        elif params.get("prompt", [{}])[0].get("text", "") == "write":
            send({"jsonrpc": "2.0", "id": "perm", "method": "session/request_permission", "params": {
                "sessionId": sid,
                "toolCall": {"toolCallId": "tc", "title": "write_file", "kind": "edit"},
                "options": [
                    {"optionId": "opt-reject", "name": "Reject", "kind": "reject_once"},
                    {"optionId": "opt-allow", "name": "Allow", "kind": "allow_once"}]}})
            say(sid, json.loads(sys.stdin.readline())["result"]["outcome"]["optionId"] + " ")
        say(sid, "mode=%s asked=%d" % (modes.get(sid), asked))
        asked = 0
        send({"jsonrpc": "2.0", "id": mid, "result": {"stopReason": "end_turn"}})
    elif mid is not None:
        fail(mid, -32601, "Method not found")
]]
  local acp = require("teia.acp")
  local worker = require("teia.worker")
  local MODES = { read = "plan", edit = "build" }

  local function agent(name, kind, extra)
    local conf = {
      bin = "python3",
      acp = { "python3", "-u", "-c", server_py, kind },
      command = function() error("CLI command should not be called when acp = true") end,
    }
    for k, v in pairs(extra or {}) do conf[k] = v end
    worker.configure(name, conf)
    return name
  end
  local function run(name, mode, o)
    o = o or {}
    o.mode, o.acp, o.prompt = mode, true, o.prompt or "who"
    local w = worker.spawn(name, o)
    local r = w:wait()
    eq(r.error, nil)
    eq(r.status, "succeeded")
    return r, w
  end
  local function logged(w)
    local out = {}
    for i, row in ipairs(store.query("SELECT line FROM events WHERE task_id = ? AND stream = 'stderr' ORDER BY id", w.id)) do
      out[i] = row.line
    end
    return table.concat(out, "\n")
  end

  test("acp: the worker's mode sets the agent's own mode", function()
    local name = agent("mode-method-acp", "method", { modes = MODES })
    eq(worker.profile(name).modes, MODES)
    eq(worker.profile(name).defaults.modes, nil)
    local r, w = run(name, "read")
    eq(r.text, "mode=plan asked=1")
    eq(logged(w), "teia: agent mode: plan")
    eq(run(name, "edit").text, "mode=build asked=1")
    local opencode = require("teia.config").agents().opencode
    eq(worker.mode_id(opencode, "read"), "plan")
    eq(worker.mode_id(opencode, "edit"), "build")
    acp.close_all()
  end)

  test("acp: the mode falls back to the config option", function()
    local name = agent("mode-config-acp", "config", { modes = MODES })
    eq(run(name, "read").text, "mode=plan asked=2")
    eq(run(name, "edit").text, "mode=build asked=2")
    acp.close_all()
  end)

  test("acp: a mode the agent cannot set does not fail a turn", function()
    local none = agent("mode-none-acp", "none", { modes = MODES })
    local r, w = run(none, "read", { prompt = "write" })
    eq(r.text, "opt-reject mode=initial asked=2") -- read stays guarded by the permission answers
    assert(logged(w):find("agent mode plan not applied", 1, true), logged(w))
    assert(logged(w):find("session/set_mode and session/set_config_option both failed", 1, true), logged(w))
    eq(run(none, "edit", { prompt = "write" }).text, "opt-allow mode=initial asked=2")

    -- A refusal that is not "method not found" is final: no fallback.
    local refuse = agent("mode-refuse-acp", "refuse", { modes = MODES })
    local rr, wr = run(refuse, "read")
    eq(rr.text, "mode=initial asked=1")
    assert(logged(wr):find("unknown mode", 1, true), logged(wr))
    acp.close_all()
  end)

  test("acp: a resumed session gets the mode applied again", function()
    local name = agent("mode-resume-acp", "method", { modes = MODES })
    local first = run(name, "read")
    eq(first.text, "mode=plan asked=1")
    local second = run(name, "edit", { session = first.session_id })
    eq(second.session_id, first.session_id)
    eq(second.text, "mode=build asked=1")
    -- Loaded in "plan" again after teia itself last chose "build".
    eq(run(name, "edit", { session = first.session_id }).text, "mode=build asked=1")
    acp.close_all()
  end)

  test("acp: an agent without modes is not switched", function()
    local name = agent("mode-absent-acp", "method")
    local r, w = run(name, "read")
    eq(r.text, "mode=initial asked=0")
    eq(logged(w), "")
    eq(run(name, "edit").text, "mode=initial asked=0")
    -- A teia mode the table does not map is left alone too.
    local partial = agent("mode-partial-acp", "method", { modes = { read = "plan" } })
    eq(run(partial, "edit").text, "mode=initial asked=0")
    acp.close_all()
  end)

  test("acp: read is refused without a read-only mode", function()
    local name = agent("mode-noread-acp", "method", { no_read_only = true })
    eq(worker.profile(name).defaults.no_read_only, nil)
    local refusal = 'no read%-only mode over ACP; use mode = "edit"'
    worker.configure("builtin-hermes-acp", require("teia.config").agents().hermes)
    for _, a in ipairs({ name, "builtin-hermes-acp" }) do
      throws(refusal, worker.validate, a, { prompt = "x", acp = true, mode = "read" })
      throws(refusal, worker.validate, a, { prompt = "x", acp = true }) -- read is the default
      throws(refusal, worker.spawn, a, { prompt = "x", acp = true })
      eq(worker.validate(a, { prompt = "x", acp = true, mode = "edit" }).mode, "edit")
    end
    eq(run(name, "edit").text, "mode=initial asked=0")
    acp.close_all()
  end)

  test("acp: a refused edit is not recorded as done", function()
    local name = agent("mode-refused-edit-acp", "method", { modes = MODES })
    local function patch(mode)
      local r, w = run(name, mode, { prompt = "patch" })
      local edits = {}
      for _, a in ipairs(worker.activity(w.id)) do
        if a.kind == "edit" then edits[#edits + 1] = a.status end
      end
      return r.text, table.concat(edits, ",")
    end
    local text, status = patch("read")
    eq(text, "refused mode=plan asked=1")
    eq(status, "error")
    -- Allowed in edit mode, so the refusal above is teia's answer and not the fake's.
    text, status = patch("edit")
    eq(text, "written mode=build asked=1")
    eq(status, "done")
    acp.close_all()
  end)

  local function open(kind, offer)
    local client = assert(acp.connect({ "python3", "-u", "-c", server_py, kind, offer }, { cwd = core.cwd() }))
    assert(client:initialize())
    local sid, res = client:new_session(core.cwd())
    assert(sid, res)
    return client, sid, res
  end
  local function listed(ids, current) return table.concat(ids, ",") .. " " .. tostring(current) end

  test("acp: the agent's modes are discovered", function()
    for offer, want in pairs({ modes = "build,plan build", option = "plan,build plan", both = "build,plan build", [""] = " nil" }) do
      local client, sid, res = open("method", offer)
      eq(listed(acp.native_modes(res)), want)
      local kept = client.session_modes[sid]
      eq(listed(kept.ids, kept.current), want)
      assert(client:load_session("earlier", core.cwd()))
      kept = client.session_modes.earlier
      eq(listed(kept.ids, kept.current), want)
      client:close()
    end
    eq(listed(acp.native_modes(true)), " nil")
    eq(listed(acp.native_modes({ modes = core.null, configOptions = core.null })), " nil")
  end)

  test("acp: set_mode refuses a mode the agent does not offer", function()
    for _, c in ipairs({ { "method", "modes", 1 }, { "config", "option", 2 } }) do
      local client, sid = open(c[1], c[2])
      local res, err = client:set_mode(sid, "nope")
      eq(res, nil)
      assert(err:find("does not offer mode nope", 1, true) and err:find("plan", 1, true), err)
      eq(client:prompt(sid, "who").text, "mode=initial asked=0") -- nothing was sent
      assert(client:set_mode(sid, "plan"))
      eq(client:prompt(sid, "who").text, "mode=plan asked=" .. c[3])
      client:close()
    end
    -- Nothing advertised: there is nothing to check against, so the agent decides.
    local client, sid = open("method", "")
    assert(client:set_mode(sid, "nope"))
    eq(client:prompt(sid, "who").text, "mode=nope asked=1")
    client:close()
  end)

  test("acp: modes map teia's levels and the old read/edit keys", function()
    local agents = require("teia.config").agents()
    local function ids(profile)
      local out = {}
      for i, level in ipairs({ "read", "edit", "ask", "edits", "commands", "full" }) do
        out[i] = tostring(worker.mode_id(profile, level))
      end
      return table.concat(out, " ")
    end
    eq(ids({ modes = MODES }), "plan build plan build build build")
    eq(ids(agents.opencode), "plan build plan build build build")
    eq(ids(agents.agy), "plan accept-edits default accept-edits auto auto")
    eq(ids(agents.hermes), "nil accept_edits default accept_edits dont_ask dont_ask")
    eq(ids({ modes = { read = "r", edit = "e", ask = "a", full = "f" } }), "r e a e e f") -- a level key wins
    eq(ids({}), "nil nil nil nil nil nil")
    eq(worker.mode_id({ modes = MODES }, "bogus"), nil)
  end)

  test("acp: the worker maps read and edit through a table of levels", function()
    local modes = require("teia.config").agents().opencode.modes
    local name = agent("mode-levels-acp", "method", { modes = modes })
    local r, w = run(name, "read")
    eq(r.text, "mode=plan asked=1")
    eq(logged(w), "teia: agent mode: plan")
    eq(run(name, "edit").text, "mode=build asked=1")
    -- An advertised list without the mapped id: logged, not sent, and the task still runs.
    local odd = agent("mode-unoffered-acp", "method", { modes = { read = "nope" },
      acp = { "python3", "-u", "-c", server_py, "method", "modes" } })
    r, w = run(odd, "read")
    eq(r.text, "mode=initial asked=0")
    assert(logged(w):find("agent mode nope not applied: the agent does not offer mode nope", 1, true), logged(w))
    acp.close_all()
  end)
end

test("acp: cancel grace ends a prompt the agent ignores", function()
  local acp = require("teia.acp")
  local worker = require("teia.worker")

  -- "hang" never answers, not even after session/cancel; "polite" answers the cancel; any other
  -- prompt answers at once. Every prompt is first answered with a chunk naming the process.
  local server_py = [[
import json, os, sys

def send(obj):
    sys.stdout.write(json.dumps(obj) + "\n")
    sys.stdout.flush()

polite = None
sessions = 0
for line in sys.stdin:
    line = line.strip()
    if not line:
        continue
    msg = json.loads(line)
    mid = msg.get("id")
    method = msg.get("method")
    params = msg.get("params") or {}
    if method == "initialize":
        send({"jsonrpc": "2.0", "id": mid, "result": {"protocolVersion": 1, "agentCapabilities": {}}})
    elif method == "session/new":
        sessions += 1
        send({"jsonrpc": "2.0", "id": mid, "result": {"sessionId": "g-%d-%d" % (os.getpid(), sessions)}})
    elif method == "session/prompt":
        text = params.get("prompt", [{}])[0].get("text", "")
        send({"jsonrpc": "2.0", "method": "session/update", "params": {
            "sessionId": params.get("sessionId"),
            "update": {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": str(os.getpid())}}}})
        if text == "polite":
            polite = mid
        elif text != "hang":
            send({"jsonrpc": "2.0", "id": mid, "result": {"stopReason": "end_turn"}})
    elif method == "session/cancel":
        if polite is not None:
            send({"jsonrpc": "2.0", "id": polite, "result": {"stopReason": "cancelled"}})
            polite = None
    elif mid is not None:
        send({"jsonrpc": "2.0", "id": mid, "error": {"code": -32601, "message": "Method not found"}})
]]
  worker.configure("grace-acp", {
    bin = "python3",
    acp = { "python3", "-u", "-c", server_py },
    command = function() return { argv = { "true" } } end,
  })
  local function acquire() return assert(acp.acquire("grace-acp", core.cwd())) end

  -- Prompts in a task and returns once the agent has the prompt (its first chunk).
  local function start(client, sid, text, opts)
    local p = {}
    local started = require("teia.future").new()
    opts.on_text = function(s) p.pid = s; started:resolve(true) end
    p.task = teia.go(function()
      local res, err = client:prompt(sid, text, opts)
      p.done = true
      return res, err
    end)
    assert(started:wait_done(10), "the fake agent did not get the prompt")
    return p
  end

  -- 1. Cancel ignored: the prompt ends locally and the client is dropped with its process.
  local c1 = acquire()
  local sid = assert(c1:new_session(core.cwd()))
  local turn = Turn.new()
  local p1 = start(c1, sid, "hang", { turn = turn, cancel_grace = 0.2 })
  local t0 = core.hrtime()
  turn:cancel()
  local r1, e1 = p1.task:wait()
  eq(r1, nil); eq(e1, "cancelled")
  local waited = core.hrtime() - t0
  assert(waited >= 150 and waited < 3000, "waited " .. waited .. " ms")
  eq(next(c1.handlers), nil); eq(next(c1.pending), nil); eq(next(turn.hooks), nil)
  eq(c1.dead, true)

  -- 2. The same session on a re-acquired client is answered by a fresh process.
  local c2 = acquire()
  assert(c2 ~= c1, "the abandoned client must not be reused")
  local p2 = start(c2, sid, "again", {})
  local r2, e2 = p2.task:wait()
  assert(r2, e2)
  eq(r2.stop_reason, "end_turn")
  assert(p2.pid ~= p1.pid, "same process")

  -- 3. An answer within the grace is returned as usual and the client stays pooled.
  turn = Turn.new()
  local p3 = start(c2, sid, "polite", { turn = turn, cancel_grace = 0.2 })
  turn:cancel()
  local r3, e3 = p3.task:wait()
  assert(r3, e3)
  eq(r3.stop_reason, "cancelled")
  eq(next(c2.handlers), nil); eq(next(turn.hooks), nil)
  teia.sleep(0.4) -- past the grace
  eq(c2.dead, false)
  assert(acquire() == c2, "an answered cancel must not drop the client")

  -- 4. abort() with another reason; a client with a busy session outlives the forced end of one.
  eq(c2:abort(sid, "idle_timeout"), false)
  local other = assert(c2:new_session(core.cwd()))
  local pa = start(c2, sid, "hang", { cancel_grace = 0.2 })
  local pb = start(c2, other, "hang", { cancel_grace = 0.2 })
  eq(c2:abort(sid, "idle_timeout"), true)
  local ra, ea = pa.task:wait()
  eq(ra, nil); eq(ea, "idle_timeout")
  eq(c2.dead, false); eq(pb.done, nil)
  local c3 = acquire()
  assert(c3 ~= c2, "a client with an abandoned prompt must not be reused")
  eq(c2:abort(other, "idle_timeout"), true)
  local rb, eb = pb.task:wait()
  eq(rb, nil); eq(eb, "idle_timeout")
  eq(c2.dead, true); eq(c3.dead, false)

  -- 5. cancel_grace = false keeps waiting for the agent.
  local sid3 = assert(c3:new_session(core.cwd()))
  turn = Turn.new()
  local p5 = start(c3, sid3, "hang", { turn = turn, cancel_grace = false })
  turn:cancel()
  teia.sleep(0.4)
  eq(p5.done, nil)
  acp.close_all()
  local r5, e5 = p5.task:wait()
  eq(r5, nil)
  assert(e5:find("ACP process exited", 1, true), e5)

  -- 6. close_all also stops a client that already left the pool.
  local c4 = acquire()
  local sa, sb = assert(c4:new_session(core.cwd())), assert(c4:new_session(core.cwd()))
  local p6 = start(c4, sa, "hang", { cancel_grace = 0.05 })
  local p7 = start(c4, sb, "hang", {})
  c4:abort(sa, "cancelled")
  p6.task:wait()
  eq(c4.dead, false)
  acp.close_all()
  eq(c4.dead, true)
  p7.task:wait()
end)

do
  -- Never answers a prompt, not even after session/cancel, except "now".
  local server_py = [[
import json, sys

def send(obj):
    sys.stdout.write(json.dumps(obj) + "\n")
    sys.stdout.flush()

for line in sys.stdin:
    line = line.strip()
    if not line:
        continue
    msg = json.loads(line)
    mid = msg.get("id")
    method = msg.get("method")
    params = msg.get("params") or {}
    if method == "initialize":
        send({"jsonrpc": "2.0", "id": mid, "result": {"protocolVersion": 1, "agentCapabilities": {}}})
    elif method == "session/new":
        send({"jsonrpc": "2.0", "id": mid, "result": {"sessionId": "deaf-1"}})
    elif method == "session/prompt":
        send({"jsonrpc": "2.0", "method": "session/update", "params": {
            "sessionId": params.get("sessionId"),
            "update": {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "got it"}}}})
        if params.get("prompt", [{}])[0].get("text", "") == "now":
            send({"jsonrpc": "2.0", "id": mid, "result": {"stopReason": "end_turn"}})
    elif mid is not None:
        send({"jsonrpc": "2.0", "id": mid, "error": {"code": -32601, "message": "Method not found"}})
]]
  local acp = require("teia.acp")
  local worker = require("teia.worker")
  local argv = { "python3", "-u", "-c", server_py }

  local function agent(name, grace)
    worker.configure(name, {
      bin = "python3",
      acp = argv,
      cancel_grace = grace,
      command = function() return { argv = { "true" } } end,
    })
    return name
  end
  -- Returns once the agent has the prompt.
  local function spawn(name, o)
    o = o or {}
    o.prompt, o.acp = o.prompt or "hang", true
    local w = worker.spawn(name, o)
    local deadline = core.hrtime() + 10000
    while not worker.activity(w.id)[1] and not w.result and core.hrtime() < deadline do teia.sleep(0.01) end
    assert(worker.activity(w.id)[1], "the fake agent did not get the prompt")
    return w
  end
  -- Milliseconds from cancel() to the result.
  local function cancel(w)
    local t0 = core.hrtime()
    eq(w:cancel("stop"), true)
    local r = assert(w:wait(3), "the worker did not end")
    eq(r.status, "cancelled")
    return core.hrtime() - t0
  end

  test("acp: a worker takes cancel_grace from its profile", function()
    local waited = cancel(spawn(agent("grace-profile-acp", 0.2)))
    assert(waited >= 150 and waited < 1000, "waited " .. waited .. " ms")
    acp.close_all()
  end)

  test("acp: cancel_grace of the spawn wins over the profile", function()
    local waited = cancel(spawn(agent("grace-override-acp", 1), { cancel_grace = 0.1 }))
    assert(waited >= 50 and waited < 800, "waited " .. waited .. " ms")
    acp.close_all()
  end)

  test("acp: cancel_grace = false keeps a worker waiting", function()
    local w = spawn(agent("grace-false-acp", 0.1), { cancel_grace = false })
    eq(w:cancel("stop"), true)
    teia.sleep(0.4) -- well past the profile's grace
    eq(w.result, nil)
    acp.close_all()
    eq(assert(w:wait(3), "the worker did not end").status, "cancelled")
  end)

  test("acp: a bad cancel_grace is refused or ignored", function()
    local name = agent("grace-valid-acp")
    for _, bad in ipairs({ "soon", "1", -1, true, 0 / 0 }) do
      throws("cancel_grace must be", worker.spawn, name, { prompt = "x", acp = true, cancel_grace = bad })
      local from_profile = agent("grace-bad-acp", bad)
      eq(worker.profile(from_profile).defaults.cancel_grace, nil) -- what the page reads
      eq(worker.validate(from_profile, { prompt = "x", acp = true }).cancel_grace, nil)
    end
    eq(worker.validate(name, { prompt = "x", acp = true, cancel_grace = 0 }).cancel_grace, 0)
    -- A profile registered directly skips the build: validate() still drops the value.
    worker.register("grace-raw-acp", {
      acp = argv,
      defaults = { cancel_grace = "soon" },
      command = function() return { argv = { "true" } } end,
    })
    eq(worker.validate("grace-raw-acp", { prompt = "x", acp = true }).cancel_grace, nil)
    local r = assert(spawn("grace-raw-acp", { prompt = "now" }):wait(3))
    eq(r.error, nil)
    eq(r.status, "succeeded")
    acp.close_all()
  end)

  -- The same as the client-level test, but through a worker and its turn: cancelling the task must
  -- close what the cancelled prompt was using, not leave the process for the 10-minute idle eviction.
  test("acp: a cancelled worker drops the client it was using", function()
    local name = agent("grace-drop-acp", 0.2)
    local w = spawn(name)
    local client = assert(acp.acquire(name, w.opts.cwd))
    assert(cancel(w) >= 150, "the client's grace was not honoured")
    eq(client.dead, true)
    eq(next(client.handlers), nil)
    eq(next(client.pending), nil)
    acp.close_all()
  end)
end

do
  -- The prompt names what the agent sends before it answers. argv[1] is a file that holds the
  -- answer of "switch" back until the test has looked at the running task.
  local server_py = [[
import json, os, sys, time

gate = sys.argv[1]

def send(obj):
    sys.stdout.write(json.dumps(obj) + "\n")
    sys.stdout.flush()

def update(sid, u):
    send({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": sid, "update": u}})

def say(sid, text):
    update(sid, {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": text}})

def config(sid, options):
    update(sid, {"sessionUpdate": "config_option_update", "configOptions": options})

for line in sys.stdin:
    line = line.strip()
    if not line:
        continue
    msg = json.loads(line)
    mid = msg.get("id")
    method = msg.get("method")
    params = msg.get("params") or {}
    sid = params.get("sessionId")
    if method == "initialize":
        send({"jsonrpc": "2.0", "id": mid, "result": {"protocolVersion": 1, "agentCapabilities": {}}})
    elif method == "session/new":
        send({"jsonrpc": "2.0", "id": mid, "result": {"sessionId": "u-1", "models": {"currentModelId": "server-default"}}})
    elif method == "session/set_model":
        send({"jsonrpc": "2.0", "id": mid, "result": {}})
    elif method == "session/prompt":
        text = params.get("prompt", [{}])[0].get("text", "")
        if text == "switch":
            config(sid, [{"id": "mode", "currentValue": "build"}, {"id": "model", "currentValue": "switched-m"}])
            for _ in range(1000):
                if os.path.exists(gate):
                    break
                time.sleep(0.01)
            say(sid, "done")
        elif text == "busy":
            update(sid, {"sessionUpdate": "something_new"})
            for _ in range(7):
                time.sleep(0.25)
                update(sid, {"sessionUpdate": "something_new"})
        elif text == "unknown":
            update(sid, {"sessionUpdate": "something_new"})
            update(sid, {})
            update(sid, "not a table")
            say(sid, "fine")
        elif text == "malformed":
            update(sid, {"sessionUpdate": "config_option_update"})
            config(sid, None)
            config(sid, "model")
            config(sid, ["model", 7])
            config(sid, [{"id": "model"}])
            config(sid, [{"id": "model", "currentValue": ""}])
            config(sid, [{"id": "model", "currentValue": 7}])
            say(sid, "fine")
        send({"jsonrpc": "2.0", "id": mid, "result": {"stopReason": "end_turn"}})
    elif mid is not None:
        send({"jsonrpc": "2.0", "id": mid, "error": {"code": -32601, "message": "Method not found"}})
]]
  local acp = require("teia.acp")
  local worker = require("teia.worker")
  local gate = scratch("acp-gate")
  os.remove(gate)
  local argv = { "python3", "-u", "-c", server_py, gate }
  worker.configure("updates-acp", {
    bin = "python3",
    acp = argv,
    command = function() error("CLI command should not be called when acp = true") end,
  })
  local function spawn(prompt, o)
    o = o or {}
    o.prompt, o.acp = prompt, true
    return worker.spawn("updates-acp", o)
  end
  local function task_model(w) return store.query("SELECT model FROM tasks WHERE id = ?", w.id)[1].model end

  test("acp: a model changed mid-prompt is recorded", function()
    for _, requested in ipairs({ false, "asked-m" }) do
      local w = spawn("switch", { model = requested or nil })
      local deadline = core.hrtime() + 10000
      while task_model(w) ~= "switched-m" and not w.result and core.hrtime() < deadline do teia.sleep(0.01) end
      eq(w.result, nil) -- the task shows it while the agent still works
      eq(task_model(w), "switched-m")
      assert(io.open(gate, "w")):close()
      local r = w:wait()
      os.remove(gate)
      eq(r.error, nil)
      eq(r.text, "done")
      eq(r.model, "switched-m")
      eq(task_model(w), "switched-m")
    end
    acp.close_all()
  end)

  test("acp: an unknown update counts as a sign of life", function()
    -- One update at once and then every 0.25 s for 1.75 s: the turn outlives the 1 s idle limit.
    local r = spawn("busy", { idle_timeout = 1 }):wait()
    eq(r.error, nil)
    eq(r.status, "succeeded")
    acp.close_all()
  end)

  test("acp: an unknown update does not break a turn", function()
    local r = spawn("unknown"):wait()
    eq(r.error, nil)
    eq(r.status, "succeeded")
    eq(r.text, "fine")
    acp.close_all()
  end)

  test("acp: a malformed config update is ignored", function()
    local w = spawn("malformed")
    local r = w:wait()
    eq(r.error, nil)
    eq(r.status, "succeeded")
    eq(r.text, "fine")
    eq(r.model, "server-default")
    eq(task_model(w), "server-default")
    acp.close_all()
  end)

  test("acp: a failing update hook does not break a turn", function()
    local client = assert(acp.connect(argv, { cwd = core.cwd() }))
    assert(client:initialize())
    local sid = assert(client:new_session(core.cwd()))
    local seen, models = 0, 0
    local res = assert(client:prompt(sid, "unknown", {
      on_any_update = function() seen = seen + 1; error("broken hook") end,
    }))
    eq(res.text, "fine")
    eq(seen, 4) -- every update, whatever its shape
    res = assert(client:prompt(sid, "malformed", { on_config = function() models = models + 1 end }))
    eq(res.text, "fine")
    eq(models, 0)
    client:close()
  end)
end

test("bots: ensure_default_skills and acp_context", function()
  local bots = require("teia.bots")
  local config = require("teia.config")
  local util = require("teia.util")
  local tmp = tmp_root .. "/teia-test-bots-" .. util.random_hex()
  local proj = tmp .. "/proj"
  assert(core.mkdir(tmp .. "/conf"))
  assert(core.mkdir(proj))
  local real_proj = assert(core.realpath(proj))
  local orig_dir = config.dir
  config.dir = function() return tmp .. "/conf" end

  local function rm(p)
    for _, e in ipairs(core.scandir(p) or {}) do
      if e.type == "dir" then rm(p .. "/" .. e.name) else os.remove(p .. "/" .. e.name) end
    end
    os.remove(p)
  end

  local ok, err = xpcall(function()
    local ws = store.workspaces()[1].id
    local bid = bots.create(ws, "HelperBot")
    local bot = store.bot(bid)
    local bdir = assert(core.realpath(bots.dir(bot)))

    -- Empty projects before linking.
    local ctx0 = bots.acp_context(bot)
    assert(ctx0:find('HelperBot', 1, true))
    assert(ctx0:find('(none connected yet)', 1, true))
    -- A command stays at the start of the first message; anything else comes after what the bot is.
    eq(bots.first_prompt(bot, "/greet all"):sub(1, 10), "/greet all")
    assert(bots.first_prompt(bot, "/greet"):find(ctx0, 1, true))
    eq(bots.first_prompt(bot, "/tmp/x is wrong"):sub(-15), "/tmp/x is wrong")

    -- Default skills are created and user edits are preserved.
    bots.ensure_default_skills(bot)
    local mem_skill = util.read_file(bdir .. "/skills/bot-memory/SKILL.md", 64000)
    local soul_skill = util.read_file(bdir .. "/skills/bot-soul/SKILL.md", 64000)
    assert(mem_skill and mem_skill:find("name: bot-memory", 1, true))
    assert(soul_skill and soul_skill:find("name: bot-soul", 1, true))

    util.write_file(bdir .. "/skills/bot-memory/SKILL.md", "---\nname: bot-memory\ndescription: Custom memory rule.\n---\ncustom\n")
    bots.ensure_default_skills(bot)
    local after = util.read_file(bdir .. "/skills/bot-memory/SKILL.md", 64000)
    eq(after:find("Custom memory rule.", 1, true) ~= nil, true)

    -- Link project, write soul/memory and docs/history files, check acp_context.
    local pid = store.add_project(real_proj)
    store.place_project(pid, ws)
    store.link_bot(bid, pid, true)
    bots.write(bot, "soul", "Concise engineer.")
    bots.write(bot, "memory", "- prefers luajit")
    assert(core.mkdir(bdir .. "/docs"))
    assert(core.mkdir(bdir .. "/history"))
    util.write_file(bdir .. "/docs/private-doc.md", "SECRET_DOC_CONTENT")
    util.write_file(bdir .. "/history/2025-01.md", "SECRET_HISTORY_CONTENT")

    local ctx = bots.acp_context(bot)
    assert(ctx:find("HelperBot", 1, true))
    assert(ctx:find(real_proj, 1, true))
    assert(ctx:find(bdir, 1, true))
    assert(ctx:find("Concise engineer.", 1, true))
    assert(ctx:find("- prefers luajit", 1, true))
    assert(ctx:find(bdir .. "/skills/bot-memory/SKILL.md", 1, true))
    assert(ctx:find("Custom memory rule.", 1, true))
    assert(ctx:find(bdir .. "/skills/bot-soul/SKILL.md", 1, true))
    eq(ctx:find("private-doc.md", 1, true), nil)
    eq(ctx:find("SECRET_DOC_CONTENT", 1, true), nil)
    eq(ctx:find("2025-01.md", 1, true), nil)
    eq(ctx:find("SECRET_HISTORY_CONTENT", 1, true), nil)

    if not util.is_windows then
      -- Symlink protection: refuse writing default skills through a symlinked skills dir.
      local bid2 = bots.create(ws, "LinkBot")
      local bot2 = store.bot(bid2)
      local outside = tmp .. "/outside"
      assert(core.mkdir(outside))
      assert(os.execute(("ln -s %q %q"):format(outside, bots.dir(bot2) .. "/skills")))
      throws("is a link", bots.ensure_default_skills, bot2)
      eq(core.stat(outside .. "/bot-memory"), nil)

      -- Symlink protection: refuse writing soul.md, memory.md, or history/YYYY-MM.md through symlinks.
      local outside_file = outside .. "/target.md"
      util.write_file(outside_file, "KEEP_ME")
      assert(os.execute(("ln -s %q %q"):format(outside_file, bots.dir(bot2) .. "/soul.md")))
      assert(os.execute(("ln -s %q %q"):format(outside_file, bots.dir(bot2) .. "/memory.md")))
      assert(core.mkdir(bots.dir(bot2) .. "/history"))
      assert(os.execute(("ln -s %q %q"):format(outside_file, bots.dir(bot2) .. "/history/2026-01.md")))
      throws("is a link", bots.write, bot2, "soul", "OVERWRITE")
      throws("is a link", bots.write, bot2, "memory", "OVERWRITE")
      throws("is a link", bots.save_doc, bot2, "history/2026-01.md", "OVERWRITE")
      eq(util.read_file(outside_file, 1024), "KEEP_ME")
    end
  end, debug.traceback)

  config.dir = orig_dir
  rm(tmp)
  if not ok then error(err, 0) end
end)

test("store: worktree chats stay under parent project", function()
  local store = require("teia.store")
  local util = require("teia.util")
  local main = "/tmp/teia-wt-main-" .. util.random_hex()
  local wt = "/tmp/teia-wt-sec-" .. util.random_hex()
  local ws = store.workspaces()[1].id
  local pid = store.add_project(main)
  store.place_project(pid, ws)
  local before = #store.projects()
  local c1 = store.create_chat(main, "m", ws, nil, nil, main)
  local c2 = store.create_chat(wt, "m", ws, nil, nil, main)
  store.add_message(c1, core.json_encode({ role = "user", content = "in main" }))
  store.add_message(c2, core.json_encode({ role = "user", content = "in wt" }))
  eq(#store.projects(), before)
  local rows = store.chats_in({ main, wt }, ws, 50)
  eq(#rows, 2)
  eq(rows[1].id, c2); eq(rows[1].cwd, wt)
  eq(rows[2].id, c1); eq(rows[2].cwd, main)
  local only_main = store.chats(main, ws, 50)
  eq(#only_main, 1); eq(only_main[1].id, c1); eq(only_main[1].cwd, main)
end)

test("store: recent_chats lists terminal and page chats without bots or external agents", function()
  local store = require("teia.store")
  local util = require("teia.util")
  local cwd_a = "/tmp/teia-rc-a-" .. util.random_hex()
  local cwd_b = "/tmp/teia-rc-b-" .. util.random_hex()
  local ws = store.workspaces()[1].id
  local c_ws = store.create_chat(cwd_a, "fake/m1", ws, nil, nil)
  local c_null = store.create_chat(cwd_b, "fake/m2", nil, nil, nil)
  local c_bot = store.create_chat(cwd_a, "fake/m1", ws, 999, nil)
  local c_ext = store.create_chat(cwd_a, "fake/m1", ws, nil, "claude")
  local c_empty = store.create_chat(cwd_a, "fake/m1", ws, nil, nil)
  local t0 = core.now() + 100000
  store.add_message(c_ws, core.json_encode({ role = "user", content = "in ws" }), t0)
  store.add_message(c_ws, core.json_encode({ role = "assistant", content = "ok" }), t0 + 10)
  store.add_message(c_null, core.json_encode({ role = "user", content = "in term" }), t0 + 20)

  local all = store.recent_chats(nil, 50)
  local pos = {}
  for idx, row in ipairs(all) do pos[row.id] = { idx = idx, row = row } end
  assert(pos[c_ws], "workspace chat should appear")
  assert(pos[c_null], "null-workspace chat should appear")
  assert(pos[c_null].idx < pos[c_ws].idx, "newer updated_at should come first")
  eq(pos[c_ws].row.messages, 2)
  eq(pos[c_null].row.messages, 1)
  assert(not pos[c_bot], "bot chat should not appear")
  assert(not pos[c_ext], "external-engine chat should not appear")
  assert(not pos[c_empty], "empty chat should not appear")

  local only_a = store.recent_chats(cwd_a, 50)
  eq(#only_a, 1)
  eq(only_a[1].id, c_ws)
  eq(only_a[1].messages, 2)
end)

test("store: input history keeps the last lines and dedupes", function()
  local store = require("teia.store")
  local orig_path = store.path
  store.path = function() return ":memory:" end
  local ok, err = xpcall(function()
    store.add_input_history("", 3)
    store.add_input_history("   \n\t", 3)
    store.add_input_history("first", 3)
    store.add_input_history("first", 3) -- dedupes consecutive identical
    store.add_input_history("second", 3)
    store.add_input_history("first", 3) -- non-consecutive identical is kept
    store.add_input_history("third", 3)  -- prunes oldest ("first")
    local h = store.input_history(10)
    eq(#h, 3)
    eq(h[1], "second")
    eq(h[2], "first")
    eq(h[3], "third")
    local tail = store.input_history(2)
    eq(#tail, 2)
    eq(tail[1], "first")
    eq(tail[2], "third")
  end, debug.traceback)
  store.path = orig_path
  if not ok then error(err, 0) end
end)

test("bots: roots, files.resolve, prompt and acp_context include linked worktrees", function()
  local bots = require("teia.bots")
  local config = require("teia.config")
  local files = require("teia.files")
  local util = require("teia.util")
  local tmp = tmp_root .. "/teia-test-bot-wt-" .. util.random_hex()
  local repo, wt2, outside = tmp .. "/repo", tmp .. "/wt-side", tmp .. "/outside"
  assert(core.mkdir(tmp .. "/conf"))
  assert(core.mkdir(repo))
  assert(core.mkdir(outside))
  local orig_dir = config.dir
  config.dir = function() return tmp .. "/conf" end

  local function rm(p)
    for _, e in ipairs(core.scandir(p) or {}) do
      if e.type == "dir" then rm(p .. "/" .. e.name) else os.remove(p .. "/" .. e.name) end
    end
    os.remove(p)
  end

  local ok, err = xpcall(function()
    local function git(...)
      local argv = { "git", "-C", repo, "-c", "user.name=t", "-c", "user.email=t@t" }
      for _, a in ipairs({ ... }) do argv[#argv + 1] = a end
      local r = teia.exec(argv)
      assert(r.ok, r.stderr)
      return r
    end
    git("init", "-q", "-b", "main")
    util.write_file(repo .. "/main.txt", "main\n")
    git("add", "main.txt")
    git("commit", "-qm", "init")
    git("worktree", "add", "-q", "-b", "feat/bot-wt", wt2)
    util.write_file(wt2 .. "/wt.txt", "wt\n")
    util.write_file(outside .. "/secret.txt", "nope\n")

    local real_repo = assert(core.realpath(repo))
    local real_wt2 = assert(core.realpath(wt2))
    local real_outside = assert(core.realpath(outside))

    local ws = store.workspaces()[1].id
    local bid = bots.create(ws, "WorktreeBot")
    local bot = store.bot(bid)
    local pid = store.add_project(real_repo)
    store.place_project(pid, ws)
    store.link_bot(bid, pid, true)

    local roots = bots.roots(bot)
    eq(#roots, 2)
    eq(roots[1].name, "repo"); eq(roots[1].path, real_repo)
    eq(roots[2].name, "repo@feat-bot-wt"); eq(roots[2].path, real_wt2)
    eq(roots[2].worktree, true); eq(roots[2].branch, "feat/bot-wt")

    local ctx = {
      bot = bot,
      home = bots.dir(bot),
      roots = function() return bots.roots(bot) end,
      approve = function() return false end,
    }
    eq(files.resolve(real_wt2 .. "/wt.txt", ctx), fwd(real_wt2) .. "/wt.txt")
    eq(files.resolve("repo@feat-bot-wt/wt.txt", ctx), fwd(real_wt2) .. "/wt.txt")
    throws("is not in a project connected to you", files.resolve, real_outside .. "/secret.txt", ctx)

    local p = bots.prompt(bot)
    assert(p:find(real_repo, 1, true))
    assert(p:find(real_wt2, 1, true))
    assert(p:find("repo@feat-bot-wt", 1, true))

    local acp = bots.acp_context(bot)
    assert(acp:find(real_repo, 1, true))
    assert(acp:find(real_wt2, 1, true))
    assert(acp:find("repo@feat-bot-wt", 1, true))
  end, debug.traceback)

  config.dir = orig_dir
  rm(tmp)
  if not ok then error(err, 0) end
end)

test("bots: plan storage helpers, symlinks, and prompt isolation", function()
  local bots = require("teia.bots")
  local config = require("teia.config")
  local util = require("teia.util")

  eq(bots.slugify("  Hello, World!! 2026 "), "hello-world-2026")
  eq(bots.slugify("___---"), "plan")
  eq(bots.slugify(""), "plan")
  eq(#bots.slugify(string.rep("ab ", 30)), 50)
  assert(not bots.slugify(string.rep("a-", 30)):match("%-$"))

  eq(bots.plan_title("#   My Release Plan  \n\n## Goal\nShip it\n", "fallback-slug"), "My Release Plan")
  eq(bots.plan_title("## Not H1\nBody text", "my-release-plan"), "my release plan")
  eq(bots.plan_title("# " .. string.rep("x", 150), "fallback"), string.rep("x", 120) .. "...")

  local tmp = tmp_root .. "/teia-test-plans-" .. util.random_hex()
  assert(core.mkdir(tmp .. "/conf"))
  assert(core.mkdir(tmp .. "/outside"))
  local orig_dir = config.dir
  config.dir = function() return tmp .. "/conf" end

  local function rm(p)
    for _, e in ipairs(core.scandir(p) or {}) do
      if e.type == "dir" then rm(p .. "/" .. e.name) else os.remove(p .. "/" .. e.name) end
    end
    os.remove(p)
  end

  local ok, err = xpcall(function()
    local ws = store.workspaces()[1].id
    local bid = bots.create(ws, "PlanBot")
    local bot = store.bot(bid)
    local bdir = assert(core.realpath(bots.dir(bot)))

    local missing = bots.read_plan(bot, "not-yet")
    eq(missing.slug, "not-yet")
    eq(missing.path, "docs/plans/not-yet.md")
    eq(missing.title, "not yet")
    eq(missing.text, "")
    eq(missing.exists, false)

    throws("invalid plan slug", bots.read_plan, bot, "../escape")
    throws("invalid plan slug", bots.save_plan, bot, "bad/slug", "x")
    throws("up to", bots.save_plan, bot, "too-big", string.rep("x", 64001))

    local s1 = bots.unique_plan_slug(bot, "Auth Refactor")
    eq(s1, "auth-refactor")
    local saved1 = bots.save_plan(bot, s1, "# Auth Refactor\n\n## Goal\nSECRET_PLAN_BODY\n")
    eq(saved1.slug, "auth-refactor")
    eq(saved1.path, "docs/plans/auth-refactor.md")
    eq(saved1.title, "Auth Refactor")

    local s2 = bots.unique_plan_slug(bot, "Auth Refactor")
    eq(s2, "auth-refactor-2")
    bots.save_plan(bot, s2, "# Second Auth\n\n## Steps\n1. Step one\n")

    local r1 = bots.read_plan(bot, "auth-refactor")
    eq(r1.exists, true)
    eq(r1.title, "Auth Refactor")
    assert(r1.text:find("SECRET_PLAN_BODY", 1, true))

    -- Hidden and symlinked plans are ignored by bots.plans and refused by read/save/remove.
    util.write_file(bdir .. "/docs/plans/.hidden.md", "# Hidden\n")
    util.write_file(tmp .. "/outside/leak.md", "# Leak\nSECRET_OUTSIDE\n")
    if not util.is_windows then
      assert(os.execute(("ln -s %q %q"):format(tmp .. "/outside/leak.md", bdir .. "/docs/plans/sym-plan.md")))
    end

    local list = bots.plans(bot)
    eq(#list, 2)
    assert(type(list[1].size) == "number" and list[1].size > 0)
    -- Milliseconds since the epoch, like core.now(); the slack covers coarse file system clocks.
    assert(math.abs(core.now() - list[1].mtime) < 60000, list[1].mtime)

    if not util.is_windows then
      -- Newest first, against the order of the slugs, down to fractions of a second.
      set_mtime(bdir .. "/docs/plans/auth-refactor.md", "2020-01-02T00:00:00.250Z", 1577923200250)
      set_mtime(bdir .. "/docs/plans/auth-refactor-2.md", "2020-01-02T00:00:00.500Z", 1577923200500)
      list = bots.plans(bot)
      eq(list[1].slug, "auth-refactor-2")
      eq(list[2].slug, "auth-refactor")
    end

    if not util.is_windows then
      throws("is a link", bots.read_plan, bot, "sym-plan")
      throws("is a link", bots.save_plan, bot, "sym-plan", "# Overwrite")
      throws("is a link", bots.remove_plan, bot, "sym-plan")
      assert(util.read_file(tmp .. "/outside/leak.md", 1024):find("SECRET_OUTSIDE", 1, true))
    end

    -- Security invariant: plans never leak into bots.prompt or bots.acp_context.
    local prompt = bots.prompt(bot)
    eq(prompt:find("auth-refactor", 1, true), nil)
    eq(prompt:find("Auth Refactor", 1, true), nil)
    eq(prompt:find("SECRET_PLAN_BODY", 1, true), nil)

    local acp_ctx = bots.acp_context(bot)
    eq(acp_ctx:find("auth-refactor", 1, true), nil)
    eq(acp_ctx:find("Auth Refactor", 1, true), nil)
    eq(acp_ctx:find("SECRET_PLAN_BODY", 1, true), nil)

    eq(bots.remove_plan(bot, "auth-refactor-2"), true)
    eq(#bots.plans(bot), 1)
    throws("no such file", bots.remove_plan, bot, "auth-refactor-2")

    -- Symlinked docs/plans directory is refused.
    if not util.is_windows then
      local bid2 = bots.create(ws, "LinkPlanBot")
      local bot2 = store.bot(bid2)
      assert(core.mkdir(bots.dir(bot2) .. "/docs"))
      assert(os.execute(("ln -s %q %q"):format(tmp .. "/outside", bots.dir(bot2) .. "/docs/plans")))
      throws("is a link", bots.save_plan, bot2, "bad", "# Bad")
      throws("is a link", bots.read_plan, bot2, "leak")
      eq(core.stat(tmp .. "/outside/bad.md"), nil)
    end
  end, debug.traceback)

  config.dir = orig_dir
  rm(tmp)
  if not ok then error(err, 0) end
end)

test("bots: save_plan tool registration, execution, and prompt isolation", function()
  local bots = require("teia.bots")
  local config = require("teia.config")
  local tools = require("teia.tools")
  local util = require("teia.util")

  local tmp = tmp_root .. "/teia-test-save-plan-" .. util.random_hex()
  assert(core.mkdir(tmp .. "/conf"))
  local orig_dir = config.dir
  config.dir = function() return tmp .. "/conf" end

  local function rm(p)
    for _, e in ipairs(core.scandir(p) or {}) do
      if e.type == "dir" then rm(p .. "/" .. e.name) else os.remove(p .. "/" .. e.name) end
    end
    os.remove(p)
  end

  local function has_tool(specs, name)
    for _, s in ipairs(specs) do
      if s["function"] and s["function"].name == name then return true end
    end
    return false
  end

  local ok, err = xpcall(function()
    local ws = store.workspaces()[1].id
    local bid = bots.create(ws, "ToolPlanBot")
    local bot = store.bot(bid)

    eq(has_tool(tools.specs({}), "save_plan"), false)
    eq(has_tool(tools.specs({}), "list_plans"), false)
    eq(has_tool(tools.specs({}), "read_plan"), false)
    eq(has_tool(tools.specs({ bot = bot }), "save_plan"), true)
    eq(has_tool(tools.specs({ bot = bot }), "list_plans"), true)
    eq(has_tool(tools.specs({ bot = bot }), "read_plan"), true)

    local non_bot_res, non_bot_ok = tools.call("save_plan",
      '{"slug":"oauth-login","content":"# OAuth Login\\n"}', {})
    eq(non_bot_ok, false)
    assert(non_bot_res:find("unknown tool", 1, true))

    local nb_lp_res, nb_lp_ok = tools.call("list_plans", "{}", {})
    eq(nb_lp_ok, false)
    assert(nb_lp_res:find("unknown tool", 1, true))

    local nb_rp_res, nb_rp_ok = tools.call("read_plan", '{"slug":"oauth-login"}', {})
    eq(nb_rp_ok, false)
    assert(nb_rp_res:find("unknown tool", 1, true))

    local empty_lp_res, empty_lp_ok = tools.call("list_plans", "{}", { bot = bot })
    eq(empty_lp_ok, true)
    eq(empty_lp_res, "(no plans yet)")

    local empty_res, empty_ok = tools.call("save_plan",
      '{"slug":"   ","content":"# Empty\\n"}', { bot = bot })
    eq(empty_ok, false)
    assert(empty_res:find("invalid plan slug", 1, true))

    local big_res, big_ok = tools.call("save_plan",
      core.json_encode({ slug = "too-big", content = string.rep("x", 64001) }), { bot = bot })
    eq(big_ok, false)
    assert(big_res:find("up to", 1, true))

    local res, call_ok = tools.call("save_plan",
      '{"slug":"OAuth Login!","content":"# OAuth Login\\n\\n## Goal\\nSECRET_TOOL_PLAN\\n"}', { bot = bot })
    eq(call_ok, true)
    eq(res, "saved plan @me/docs/plans/oauth-login.md")

    local saved = bots.read_plan(bot, "oauth-login")
    eq(saved.exists, true)
    eq(saved.title, "OAuth Login")
    assert(saved.text:find("SECRET_TOOL_PLAN", 1, true))

    local lp_res, lp_ok = tools.call("list_plans", "{}", { bot = bot })
    eq(lp_ok, true)
    assert(lp_res:find("oauth-login: OAuth Login (@me/docs/plans/oauth-login.md)", 1, true))

    local rp_res, rp_ok = tools.call("read_plan", '{"slug":"oauth-login"}', { bot = bot })
    eq(rp_ok, true)
    assert(rp_res:find("SECRET_TOOL_PLAN", 1, true))

    local miss_rp_res, miss_rp_ok = tools.call("read_plan", '{"slug":"missing-plan"}', { bot = bot })
    eq(miss_rp_ok, false)
    assert(miss_rp_res:find("plan not found", 1, true))

    local prompt = bots.prompt(bot)
    assert(prompt:find("save_plan", 1, true))
    eq(prompt:find("oauth-login", 1, true), nil)
    eq(prompt:find("OAuth Login", 1, true), nil)
    eq(prompt:find("SECRET_TOOL_PLAN", 1, true), nil)

    local acp_ctx = bots.acp_context(bot)
    eq(acp_ctx:find("oauth-login", 1, true), nil)
    eq(acp_ctx:find("OAuth Login", 1, true), nil)
    eq(acp_ctx:find("SECRET_TOOL_PLAN", 1, true), nil)
  end, debug.traceback)

  config.dir = orig_dir
  rm(tmp)
  if not ok then error(err, 0) end
end)

test("bots: plan_progress checklist parsing", function()
  local bots = require("teia.bots")

  -- Empty / nil / no checkboxes.
  local p0 = bots.plan_progress("")
  eq(p0.total, 0); eq(p0.done, 0); eq(p0.current_section, nil)
  local p_nil = bots.plan_progress(nil)
  eq(p_nil.total, 0); eq(p_nil.done, 0); eq(p_nil.current_section, nil)
  local p_plain = bots.plan_progress("# Title\n\n## Goal\n- Plain bullet\n1. Numbered\n")
  eq(p_plain.total, 0); eq(p_plain.done, 0); eq(p_plain.current_section, nil)

  -- Mixed checked/unchecked, bullet markers (-, *, +), upper/lowercase X, fenced blocks ignored.
  local md = table.concat({
    "# Plan",
    "",
    "## 1. Setup",
    "- [x] Create schema",
    "* [X] Add parser",
    "",
    "```markdown",
    "## Fake Section",
    "- [ ] Ignored inside backtick fence",
    "- [x] Also ignored",
    "```",
    "",
    "~~~",
    "- [ ] Ignored inside tilde fence",
    "~~~",
    "",
    "## 2. UI",
    "  + [ ] Add checkbox",
    "- [x] Style pill",
    "",
    "## 3. Tests",
    "- [ ] Run ctest",
  }, "\n")
  local pm = bots.plan_progress(md)
  eq(pm.total, 5)
  eq(pm.done, 3)
  eq(pm.current_section, "2. UI")

  -- All done: current_section is nil.
  local done_md = "## 1. Setup\n- [x] One\n- [X] Two\n"
  local pd = bots.plan_progress(done_md)
  eq(pd.total, 2); eq(pd.done, 2); eq(pd.current_section, nil)
end)

test("bots: sketch storage helpers, symlinks, and prompt isolation", function()
  local bot_assets = require("teia.service.bot_assets")
  local bots = require("teia.bots")
  local config = require("teia.config")
  local util = require("teia.util")

  local tmp = tmp_root .. "/teia-test-sketches-" .. util.random_hex()
  assert(core.mkdir(tmp .. "/conf"))
  assert(core.mkdir(tmp .. "/outside"))
  local orig_dir = config.dir
  config.dir = function() return tmp .. "/conf" end

  local function rm(p)
    for _, e in ipairs(core.scandir(p) or {}) do
      if e.type == "dir" then rm(p .. "/" .. e.name) else os.remove(p .. "/" .. e.name) end
    end
    os.remove(p)
  end

  local ok, err = xpcall(function()
    local ws = store.workspaces()[1].id
    local bid = bots.create(ws, "SketchBot")
    local bot = store.bot(bid)
    local bdir = assert(core.realpath(bots.dir(bot)))

    local missing = bot_assets.read_sketch(bot, "not-yet")
    eq(missing.slug, "not-yet")
    eq(missing.path, "docs/sketches/not-yet.sketch.json")
    eq(missing.title, "not yet")
    eq(missing.exists, false)
    eq(#missing.data.elements, 0)

    throws("invalid sketch slug", bot_assets.read_sketch, bot, "../escape")
    throws("invalid sketch slug", bot_assets.save_sketch, bot, "bad/slug", { elements = {} })
    throws("must be an array", bot_assets.save_sketch, bot, "bad-el", { elements = { a = 1 } })
    throws("invalid sketch element type", bot_assets.save_sketch, bot, "bad-type", {
      elements = { { id = "x1", type = "circle", x = 1, y = 2 } },
    })
    throws("from and to", bot_assets.save_sketch, bot, "bad-arr", {
      elements = { { id = "a1", type = "arrow", from = "b1" } },
    })

    local too_many = {}
    for i = 1, 201 do too_many[i] = { id = "b" .. i, type = "box", x = i, y = i } end
    throws("up to 200", bot_assets.save_sketch, bot, "too-many", { elements = too_many })

    local s1 = bot_assets.unique_sketch_slug(bot, "Auth Flow")
    eq(s1, "auth-flow")
    local saved1 = bot_assets.save_sketch(bot, s1, {
      title = "Auth Flow",
      elements = {
        { id = "b1", type = "box", x = 40, y = 60, w = 180, h = 96, label = "SECRET_SKETCH_CLIENT", color = "blue" },
        { id = "b2", type = "box", x = 300, y = 60, label = "API", color = "emerald" },
        { id = "t1", type = "text", x = 40, y = 200, label = "JWT token note" },
        { id = "a1", type = "arrow", from = "b1", to = "b2", label = "POST /login" },
      },
    })
    eq(saved1.slug, "auth-flow")
    eq(saved1.path, "docs/sketches/auth-flow.sketch.json")
    eq(saved1.title, "Auth Flow")

    local s2 = bot_assets.unique_sketch_slug(bot, "Auth Flow")
    eq(s2, "auth-flow-2")
    bot_assets.save_sketch(bot, s2, { title = "Auth Flow v2", elements = { { id = "n1", type = "text", x = 10, y = 10, label = "v2" } } })

    local r1 = bot_assets.read_sketch(bot, "auth-flow")
    eq(r1.exists, true)
    eq(r1.title, "Auth Flow")
    eq(#r1.data.elements, 4)
    eq(r1.data.elements[2].w, 180)
    eq(r1.data.elements[2].h, 96)

    util.write_file(bdir .. "/docs/sketches/.hidden.sketch.json", '{"title":"Hidden","elements":[]}')
    util.write_file(tmp .. "/outside/leak.sketch.json", '{"title":"SECRET_OUTSIDE_SKETCH","elements":[]}')
    if not util.is_windows then
      assert(os.execute(("ln -s %q %q"):format(tmp .. "/outside/leak.sketch.json", bdir .. "/docs/sketches/sym-sketch.sketch.json")))
    end

    if not util.is_windows then
      set_mtime(bdir .. "/docs/sketches/auth-flow.sketch.json", "2020-01-01T00:00:00Z", 1577836800000)
      set_mtime(bdir .. "/docs/sketches/auth-flow-2.sketch.json", "2020-01-02T00:00:00Z", 1577923200000)
    end
    local list = bot_assets.sketches(bot)
    eq(#list, 2)
    if not util.is_windows then
      eq(list[1].slug, "auth-flow-2")
      eq(list[1].count, 1)
      eq(list[2].slug, "auth-flow")
      eq(list[2].count, 4)
    end

    if not util.is_windows then
      throws("is a link", bot_assets.read_sketch, bot, "sym-sketch")
      throws("is a link", bot_assets.save_sketch, bot, "sym-sketch", { title = "X", elements = {} })
      throws("is a link", bot_assets.remove_sketch, bot, "sym-sketch")
      assert(util.read_file(tmp .. "/outside/leak.sketch.json", 1024):find("SECRET_OUTSIDE_SKETCH", 1, true))
    end

    -- Security invariant: docs/sketches/ never leaks into bots.prompt or bots.acp_context.
    local prompt = bots.prompt(bot)
    eq(prompt:find("auth-flow", 1, true), nil)
    eq(prompt:find("Auth Flow", 1, true), nil)
    eq(prompt:find("SECRET_SKETCH_CLIENT", 1, true), nil)

    local acp_ctx = bots.acp_context(bot)
    eq(acp_ctx:find("auth-flow", 1, true), nil)
    eq(acp_ctx:find("Auth Flow", 1, true), nil)
    eq(acp_ctx:find("SECRET_SKETCH_CLIENT", 1, true), nil)

    eq(bot_assets.remove_sketch(bot, "auth-flow-2"), true)
    eq(#bot_assets.sketches(bot), 1)
    throws("no such file", bot_assets.remove_sketch, bot, "auth-flow-2")

    if not util.is_windows then
      local bid2 = bots.create(ws, "LinkSketchBot")
      local bot2 = store.bot(bid2)
      assert(core.mkdir(bots.dir(bot2) .. "/docs"))
      assert(os.execute(("ln -s %q %q"):format(tmp .. "/outside", bots.dir(bot2) .. "/docs/sketches")))
      throws("is a link", bot_assets.save_sketch, bot2, "bad", { title = "Bad", elements = {} })
      throws("is a link", bot_assets.read_sketch, bot2, "leak")
      eq(core.stat(tmp .. "/outside/bad.sketch.json"), nil)
    end
  end, debug.traceback)

  config.dir = orig_dir
  rm(tmp)
  if not ok then error(err, 0) end
end)

test("bots: save_sketch tool registration, execution, and prompt isolation", function()
  local bot_assets = require("teia.service.bot_assets")
  local bots = require("teia.bots")
  local config = require("teia.config")
  local tools = require("teia.tools")
  local util = require("teia.util")

  local tmp = tmp_root .. "/teia-test-save-sketch-" .. util.random_hex()
  assert(core.mkdir(tmp .. "/conf"))
  local orig_dir = config.dir
  config.dir = function() return tmp .. "/conf" end

  local function rm(p)
    for _, e in ipairs(core.scandir(p) or {}) do
      if e.type == "dir" then rm(p .. "/" .. e.name) else os.remove(p .. "/" .. e.name) end
    end
    os.remove(p)
  end

  local function has_tool(specs, name)
    for _, s in ipairs(specs) do
      if s["function"] and s["function"].name == name then return true end
    end
    return false
  end

  local ok, err = xpcall(function()
    local ws = store.workspaces()[1].id
    local bid = bots.create(ws, "ToolSketchBot")
    local bot = store.bot(bid)

    eq(has_tool(tools.specs({}), "save_sketch"), false)
    eq(has_tool(tools.specs({ bot = bot }), "save_sketch"), true)

    local non_bot_res, non_bot_ok = tools.call("save_sketch",
      '{"slug":"auth-flow","elements":[]}', {})
    eq(non_bot_ok, false)
    assert(non_bot_res:find("unknown tool", 1, true))

    local empty_res, empty_ok = tools.call("save_sketch",
      '{"slug":"   ","elements":[]}', { bot = bot })
    eq(empty_ok, false)
    assert(empty_res:find("invalid sketch slug", 1, true))

    local res, call_ok = tools.call("save_sketch", core.json_encode({
      slug = "Auth Flow!",
      title = "Auth Flow Diagram",
      elements = {
        { id = "b1", type = "box", x = 20, y = 40, label = "SECRET_TOOL_SKETCH", color = "purple" },
      },
    }), { bot = bot })
    eq(call_ok, true)
    eq(res, "saved sketch @me/docs/sketches/auth-flow.sketch.json")

    local saved = bot_assets.read_sketch(bot, "auth-flow")
    eq(saved.exists, true)
    eq(saved.title, "Auth Flow Diagram")
    eq(saved.data.elements[1].label, "SECRET_TOOL_SKETCH")

    local prompt = bots.prompt(bot)
    eq(prompt:find("auth-flow", 1, true), nil)
    eq(prompt:find("Auth Flow Diagram", 1, true), nil)
    eq(prompt:find("SECRET_TOOL_SKETCH", 1, true), nil)

    local acp_ctx = bots.acp_context(bot)
    eq(acp_ctx:find("auth-flow", 1, true), nil)
    eq(acp_ctx:find("Auth Flow Diagram", 1, true), nil)
    eq(acp_ctx:find("SECRET_TOOL_SKETCH", 1, true), nil)
  end, debug.traceback)

  config.dir = orig_dir
  rm(tmp)
  if not ok then error(err, 0) end
end)

test("bots: widgets CRUD, title extraction, symlink refusal, and prompt isolation", function()
  local bot_assets = require("teia.service.bot_assets")
  local bots = require("teia.bots")
  local config = require("teia.config")
  local util = require("teia.util")

  local tmp = tmp_root .. "/teia-test-widgets-" .. util.random_hex()
  assert(core.mkdir(tmp .. "/conf"))
  assert(core.mkdir(tmp .. "/outside"))
  local orig_dir = config.dir
  config.dir = function() return tmp .. "/conf" end

  local function rm(p)
    for _, e in ipairs(core.scandir(p) or {}) do
      if e.type == "dir" then rm(p .. "/" .. e.name) else os.remove(p .. "/" .. e.name) end
    end
    os.remove(p)
  end

  local ok, err = xpcall(function()
    local ws = store.workspaces()[1].id
    local bid = bots.create(ws, "WidgetBot")
    local bot = store.bot(bid)
    local bdir = bots.dir(bot)

    eq(#bot_assets.widgets(bot), 0)
    local missing = bot_assets.read_widget(bot, "metrics-board")
    eq(missing.exists, false)
    eq(missing.title, "metrics board")
    eq(missing.html, "")

    throws("invalid widget slug", bot_assets.save_widget, bot, "bad/slug", "<h1>x</h1>")
    throws("widget html must be a string", bot_assets.save_widget, bot, "bad-html", 123)
    throws("up to", bot_assets.save_widget, bot, "too-big", string.rep("a", 65000))

    eq(bot_assets.widget_title("<html><head><TITLE>  Live\n  Metrics  </TITLE></head></html>", "m"), "Live Metrics")
    eq(#bot_assets.widget_title("<title>" .. string.rep("x", 150) .. "</title>", "m") <= 120, true)

    local s1 = bot_assets.unique_widget_slug(bot, "Metrics Board")
    eq(s1, "metrics-board")
    local saved1 = bot_assets.save_widget(bot, s1, "<!doctype html><html><head><title>Metrics Board</title></head><body>SECRET_WIDGET_BODY</body></html>")
    eq(saved1.slug, "metrics-board")
    eq(saved1.path, "docs/widgets/metrics-board.html")
    eq(saved1.title, "Metrics Board")

    local s2 = bot_assets.unique_widget_slug(bot, "Metrics Board")
    eq(s2, "metrics-board-2")
    bot_assets.save_widget(bot, s2, "<h1>v2</h1>")

    local r1 = bot_assets.read_widget(bot, "metrics-board")
    eq(r1.exists, true)
    eq(r1.title, "Metrics Board")
    assert(r1.html:find("SECRET_WIDGET_BODY", 1, true))

    util.write_file(bdir .. "/docs/widgets/.hidden.html", "<title>Hidden</title>")
    util.write_file(tmp .. "/outside/leak.html", "<title>SECRET_OUTSIDE_WIDGET</title>")
    if not util.is_windows then
      assert(os.execute(("ln -s %q %q"):format(tmp .. "/outside/leak.html", bdir .. "/docs/widgets/sym-widget.html")))
    end

    if not util.is_windows then
      set_mtime(bdir .. "/docs/widgets/metrics-board.html", "2020-01-01T00:00:00Z", 1577836800000)
      set_mtime(bdir .. "/docs/widgets/metrics-board-2.html", "2020-01-02T00:00:00Z", 1577923200000)
    end
    local list = bot_assets.widgets(bot)
    eq(#list, 2)
    if not util.is_windows then
      eq(list[1].slug, "metrics-board-2")
      eq(list[2].slug, "metrics-board")
    end

    if not util.is_windows then
      throws("is a link", bot_assets.read_widget, bot, "sym-widget")
      throws("is a link", bot_assets.save_widget, bot, "sym-widget", "<h1>X</h1>")
      throws("is a link", bot_assets.remove_widget, bot, "sym-widget")
      assert(util.read_file(tmp .. "/outside/leak.html", 1024):find("SECRET_OUTSIDE_WIDGET", 1, true))
    end

    -- Security invariant: docs/widgets/ never leaks into bots.prompt or bots.acp_context.
    local prompt = bots.prompt(bot)
    eq(prompt:find("metrics-board", 1, true), nil)
    eq(prompt:find("Metrics Board", 1, true), nil)
    eq(prompt:find("SECRET_WIDGET_BODY", 1, true), nil)

    local acp_ctx = bots.acp_context(bot)
    eq(acp_ctx:find("metrics-board", 1, true), nil)
    eq(acp_ctx:find("Metrics Board", 1, true), nil)
    eq(acp_ctx:find("SECRET_WIDGET_BODY", 1, true), nil)

    eq(bot_assets.remove_widget(bot, "metrics-board-2"), true)
    eq(#bot_assets.widgets(bot), 1)
    throws("no such file", bot_assets.remove_widget, bot, "metrics-board-2")

    if not util.is_windows then
      local bid2 = bots.create(ws, "LinkWidgetBot")
      local bot2 = store.bot(bid2)
      assert(core.mkdir(bots.dir(bot2) .. "/docs"))
      assert(os.execute(("ln -s %q %q"):format(tmp .. "/outside", bots.dir(bot2) .. "/docs/widgets")))
      throws("is a link", bot_assets.save_widget, bot2, "bad", "<h1>Bad</h1>")
      throws("is a link", bot_assets.read_widget, bot2, "leak")
      eq(core.stat(tmp .. "/outside/bad.html"), nil)
    end
  end, debug.traceback)

  config.dir = orig_dir
  rm(tmp)
  if not ok then error(err, 0) end
end)

test("block_types: the artifact types the editor can show", function()
  local block_types = require("teia.service.block_types")
  local bots = require("teia.bots")
  require("teia.service.bot_assets") -- registers the built-ins

  local list = block_types.list()
  local ids = {}
  for i, t in ipairs(list) do ids[i] = t.id end
  eq(table.concat(ids, ","), "sketch,widget")

  local w = block_types.get("widget")
  eq(w.title, "Widget"); eq(w.modal, "widget"); eq(w.doc, "docs/widgets/<slug>.html")
  eq(w.builtin, true); eq(w.max_bytes, bots.max_file)
  eq(w.trust, "native"); eq(w.group, "widgets"); eq(w.skill, "widgets/SKILL.md"); eq(w.plugin, "widgets")
  eq(w.icon, "widget"); eq(w.description, "Small interactive HTML documents a bot builds and shows.")
  eq(#w.tools, 4); eq(w.tools[1], "list_widgets"); eq(w.tools[4], "edit_widget")

  local s = block_types.get("sketch")
  eq(s.title, "Sketch"); eq(s.modal, "sketch"); eq(s.doc, "docs/sketches/<slug>.sketch.json")
  eq(s.builtin, true); eq(s.max_bytes, bots.max_file)
  eq(s.trust, "native"); eq(s.group, "sketches"); eq(s.skill, "sketches/SKILL.md"); eq(s.plugin, "sketches")
  eq(s.icon, "sketch"); eq(s.description, "Simple diagrams a bot draws with boxes, text and arrows.")
  eq(#s.tools, 3); eq(s.tools[3], "save_sketch")

  eq(block_types.get("nope"), nil)
  throws("already registered", block_types.register, { id = "widget" })
  throws("needs an id", block_types.register, { title = "No id" })
  throws("icon must be a plain name", block_types.register, { id = "zzz-bad", title = "Bad", icon = "not a name" })

  local added = { id = "zzz-test", title = "Test", modal = "test", doc = "docs/tests/<slug>", tools = {}, max_bytes = 1, builtin = true }
  eq(block_types.register(added), added)
  eq(block_types.get("zzz-test"), added)
  eq(added.trust, "native", "a type without the new fields is trusted as native")
  eq(added.group, nil); eq(added.skill, nil); eq(added.plugin, nil); eq(added.icon, nil)
  local after = block_types.list()
  eq(#after, 3); eq(after[1].id, "sketch"); eq(after[2].id, "widget"); eq(after[3].id, "zzz-test")
end)

test("bots: save_widget tool registration, execution, and prompt isolation", function()
  local bot_assets = require("teia.service.bot_assets")
  local bots = require("teia.bots")
  local config = require("teia.config")
  local tools = require("teia.tools")
  local util = require("teia.util")

  local tmp = tmp_root .. "/teia-test-save-widget-" .. util.random_hex()
  assert(core.mkdir(tmp .. "/conf"))
  local orig_dir = config.dir
  config.dir = function() return tmp .. "/conf" end

  local function rm(p)
    for _, e in ipairs(core.scandir(p) or {}) do
      if e.type == "dir" then rm(p .. "/" .. e.name) else os.remove(p .. "/" .. e.name) end
    end
    os.remove(p)
  end

  local function has_tool(specs, name)
    for _, s in ipairs(specs) do
      if s["function"] and s["function"].name == name then return true end
    end
    return false
  end

  local ok, err = xpcall(function()
    local ws = store.workspaces()[1].id
    local bid = bots.create(ws, "ToolWidgetBot")
    local bot = store.bot(bid)

    eq(has_tool(tools.specs({}), "save_widget"), false)
    eq(has_tool(tools.specs({}), "list_widgets"), false)
    eq(has_tool(tools.specs({}), "read_widget"), false)
    eq(has_tool(tools.specs({}), "save_sketch"), false)
    eq(has_tool(tools.specs({}), "list_sketches"), false)
    eq(has_tool(tools.specs({}), "read_sketch"), false)
    eq(has_tool(tools.specs({ bot = bot }), "save_widget"), true)
    eq(has_tool(tools.specs({ bot = bot }), "list_widgets"), true)
    eq(has_tool(tools.specs({ bot = bot }), "read_widget"), true)
    eq(has_tool(tools.specs({ bot = bot }), "save_sketch"), true)
    eq(has_tool(tools.specs({ bot = bot }), "list_sketches"), true)
    eq(has_tool(tools.specs({ bot = bot }), "read_sketch"), true)

    local non_bot_res, non_bot_ok = tools.call("save_widget",
      '{"slug":"status-panel","html":"<h1>Hi</h1>"}', {})
    eq(non_bot_ok, false)
    assert(non_bot_res:find("unknown tool", 1, true))

    for _, name in ipairs({ "list_widgets", "read_widget", "list_sketches", "read_sketch" }) do
      local r, ok_call = tools.call(name, '{"slug":"x"}', {})
      eq(ok_call, false)
      assert(r:find("unknown tool", 1, true))
    end

    local lw0, lw0_ok = tools.call("list_widgets", "{}", { bot = bot })
    eq(lw0_ok, true)
    eq(lw0, "(no widgets yet)")

    local ls0, ls0_ok = tools.call("list_sketches", "{}", { bot = bot })
    eq(ls0_ok, true)
    eq(ls0, "(no sketches yet)")

    local empty_res, empty_ok = tools.call("save_widget",
      '{"slug":"   ","html":"<h1>Hi</h1>"}', { bot = bot })
    eq(empty_ok, false)
    assert(empty_res:find("invalid widget slug", 1, true))

    local res, call_ok = tools.call("save_widget", core.json_encode({
      slug = "Status Panel!",
      html = "<!doctype html><html><head><title>Status Panel</title></head><body>SECRET_TOOL_WIDGET</body></html>",
    }), { bot = bot })
    eq(call_ok, true)
    eq(res, "saved widget @me/docs/widgets/status-panel.html")

    local saved = bot_assets.read_widget(bot, "status-panel")
    eq(saved.exists, true)
    eq(saved.title, "Status Panel")
    assert(saved.html:find("SECRET_TOOL_WIDGET", 1, true))

    local lw_res, lw_ok = tools.call("list_widgets", "{}", { bot = bot })
    eq(lw_ok, true)
    assert(lw_res:find("status-panel: Status Panel (@me/docs/widgets/status-panel.html)", 1, true))

    local rw_res, rw_ok = tools.call("read_widget", '{"slug":"status-panel"}', { bot = bot })
    eq(rw_ok, true)
    assert(rw_res:find("SECRET_TOOL_WIDGET", 1, true))

    local rw_miss, rw_miss_ok = tools.call("read_widget", '{"slug":"missing-widget"}', { bot = bot })
    eq(rw_miss_ok, false)
    assert(rw_miss:find("widget not found", 1, true))

    local sk_res, sk_ok = tools.call("save_sketch", core.json_encode({
      slug = "auth-flow",
      title = "Auth Flow",
      elements = { { id = "b1", type = "box", x = 10, y = 20, label = "SECRET_TOOL_SKETCH" } },
    }), { bot = bot })
    eq(sk_ok, true)
    eq(sk_res, "saved sketch @me/docs/sketches/auth-flow.sketch.json")

    local ls_res, ls_ok = tools.call("list_sketches", "{}", { bot = bot })
    eq(ls_ok, true)
    assert(ls_res:find("auth-flow: Auth Flow (@me/docs/sketches/auth-flow.sketch.json)", 1, true))

    local rs_res, rs_ok = tools.call("read_sketch", '{"slug":"auth-flow"}', { bot = bot })
    eq(rs_ok, true)
    assert(rs_res:find("SECRET_TOOL_SKETCH", 1, true))

    local rs_miss, rs_miss_ok = tools.call("read_sketch", '{"slug":"missing-sketch"}', { bot = bot })
    eq(rs_miss_ok, false)
    assert(rs_miss:find("sketch not found", 1, true))

    local prompt = bots.prompt(bot)
    assert(prompt:find("Canvas tools available in this Web IDE:", 1, true))
    assert(prompt:find("save_widget", 1, true))
    assert(prompt:find("save_sketch", 1, true))
    assert(prompt:find("save_block", 1, true))
    eq(prompt:find("status-panel", 1, true), nil)
    eq(prompt:find("Status Panel", 1, true), nil)
    eq(prompt:find("SECRET_TOOL_WIDGET", 1, true), nil)
    eq(prompt:find("auth-flow", 1, true), nil)
    eq(prompt:find("Auth Flow", 1, true), nil)
    eq(prompt:find("SECRET_TOOL_SKETCH", 1, true), nil)

    local acp_ctx = bots.acp_context(bot)
    eq(acp_ctx:find("status-panel", 1, true), nil)
    eq(acp_ctx:find("Status Panel", 1, true), nil)
    eq(acp_ctx:find("SECRET_TOOL_WIDGET", 1, true), nil)
    eq(acp_ctx:find("auth-flow", 1, true), nil)
    eq(acp_ctx:find("Auth Flow", 1, true), nil)
    eq(acp_ctx:find("SECRET_TOOL_SKETCH", 1, true), nil)
  end, debug.traceback)

  config.dir = orig_dir
  rm(tmp)
  if not ok then error(err, 0) end
end)

test("web: blocks tool registration and execution", function()
  local blocks = require("teia.service.blocks")
  local bots = require("teia.bots")
  local config = require("teia.config")
  local tools = require("teia.tools")
  local util = require("teia.util")

  local tmp = tmp_root .. "/teia-test-blocks-tool-" .. util.random_hex()
  assert(core.mkdir(tmp .. "/conf"))
  local orig_dir = config.dir
  config.dir = function() return tmp .. "/conf" end

  local function rm(p)
    for _, e in ipairs(core.scandir(p) or {}) do
      if e.type == "dir" then rm(p .. "/" .. e.name) else os.remove(p .. "/" .. e.name) end
    end
    os.remove(p)
  end

  local function has_tool(specs, name)
    for _, s in ipairs(specs) do
      if s["function"] and s["function"].name == name then return true end
    end
    return false
  end

  local ok, err = xpcall(function()
    local ws1 = store.create_workspace("BlocksWS1")
    local ws2 = store.create_workspace("BlocksWS2")
    local bid = bots.create(ws1, "BlockBot")
    local bot = store.bot(bid)

    eq(has_tool(tools.specs({}), "list_blocks"), false)
    eq(has_tool(tools.specs({}), "save_block"), false)
    eq(has_tool(tools.specs({ bot = bot }), "list_blocks"), true)
    eq(has_tool(tools.specs({ bot = bot }), "save_block"), true)

    local nb_l, nb_l_ok = tools.call("list_blocks", "{}", {})
    eq(nb_l_ok, false)
    assert(nb_l:find("unknown tool", 1, true))

    local nb_s, nb_s_ok = tools.call("save_block", '{"title":"Nope"}', {})
    eq(nb_s_ok, false)
    assert(nb_s:find("unknown tool", 1, true))

    local l0, l0_ok = tools.call("list_blocks", "{}", { bot = bot })
    eq(l0_ok, true)
    eq(l0, "(no blocks yet)")

    local c_res, c_ok = tools.call("save_block", core.json_encode({
      kind = "link",
      title = "API Docs",
      body = "Read the docs",
      meta = { url = "https://example.com", tag = "ref" },
    }), { bot = bot })
    eq(c_ok, true)
    local created_id = tonumber(c_res:match("#(%d+)"))
    assert(created_id ~= nil)

    local l1, l1_ok = tools.call("list_blocks", "{}", { bot = bot })
    eq(l1_ok, true)
    assert(l1:find("#" .. created_id .. " (link, bot:" .. bid .. "): API Docs", 1, true))
    assert(l1:find("url=https://example.com", 1, true))
    assert(l1:find("tag=ref", 1, true))

    local u_res, u_ok = tools.call("save_block", core.json_encode({
      id = created_id,
      kind = "note",
      title = "API Notes",
      body = "Updated body",
    }), { bot = bot })
    eq(u_ok, true)
    assert(u_res:find("updated block #" .. created_id, 1, true))
    eq(store.block(created_id).title, "API Notes")

    local other_blk = blocks.create(ws2, { parent_key = "workspace:" .. ws2, title = "Other WS" })
    local cross_res, cross_ok = tools.call("save_block", core.json_encode({
      id = other_blk.id,
      title = "Hijack",
    }), { bot = bot })
    eq(cross_ok, false)
    assert(cross_res:find("block not found in workspace", 1, true))
  end, debug.traceback)

  config.dir = orig_dir
  rm(tmp)
  if not ok then error(err, 0) end
end)

test("web: show_pdf puts a pdf block on the canvas", function()
  local blocks = require("teia.service.blocks")
  local bots = require("teia.bots")
  local config = require("teia.config")
  local tools = require("teia.tools")
  local util = require("teia.util")

  local tmp = tmp_root .. "/teia-test-show-pdf-" .. util.random_hex()
  local proj = tmp .. "/proj"
  assert(core.mkdir(tmp .. "/conf"))
  assert(core.mkdir(proj))
  local orig_dir = config.dir
  config.dir = function() return tmp .. "/conf" end
  local function rm(p)
    for _, e in ipairs(core.scandir(p) or {}) do
      if e.type == "dir" then rm(p .. "/" .. e.name) else os.remove(p .. "/" .. e.name) end
    end
    os.remove(p)
  end

  local ok, err = xpcall(function()
    local ws = store.create_workspace("PdfWS")
    local pid = store.add_project(proj)
    local bid = bots.create(ws, "PdfBot")
    store.link_bot(bid, pid, true)
    local bot = store.bot(bid)

    util.write_file(proj .. "/manual.pdf", "%PDF-1.4\n% test\n%%EOF\n")
    util.write_file(proj .. "/notes.txt", "not a pdf")
    util.write_file(proj .. "/fake.pdf", "not really a pdf")
    util.write_file(tmp .. "/outside.pdf", "%PDF-1.4\n%%EOF\n")
    local bigf = assert(io.open(proj .. "/big.pdf", "wb"))
    bigf:write("%PDF-\n")
    bigf:seek("set", 512 * 1024 * 1024 + 1) -- sparse: past the policy cap of pdf_api, not written
    bigf:write("x")
    bigf:close()

    local asked, questions, kinds, allow = 0, {}, {}, true
    local function ctx(pol)
      asked, questions, kinds = 0, {}, {}
      return { bot = bot, home = bots.dir(bot), roots = function() return bots.roots(bot) end,
        turn = {}, policy = pol,
        approve = function(q, kind) asked = asked + 1; questions[#questions + 1] = q; kinds[#kinds + 1] = kind; return allow end }
    end
    local function has_tool(specs, name)
      for _, s in ipairs(specs) do if s["function"] and s["function"].name == name then return true end end
      return false
    end

    -- A real PDF in a connected project becomes a block that names its owner and relative path.
    local c_res, c_ok = tools.call("show_pdf", core.json_encode({ path = "manual.pdf" }), ctx(nil))
    eq(c_ok, true)
    assert(c_res:find("saved block #", 1, true), c_res)
    assert(c_res:find("the user opens it by clicking it on the canvas", 1, true), c_res)
    local pdf_id = tonumber(c_res:match("#(%d+)"))
    local row = store.block(pdf_id)
    eq(row.kind, "pdf")
    eq(row.parent_key, "bot:" .. bid)
    local meta = core.json_decode(row.meta)
    eq(meta.scope, "project"); eq(meta.id, pid); eq(meta.path, "manual.pdf")

    -- list_blocks shows where the pdf is.
    local l_res, l_ok = tools.call("list_blocks", "{}", { bot = bot })
    eq(l_ok, true)
    assert(l_res:find("path=manual.pdf", 1, true), l_res)

    -- An existing block is updated by id.
    local u_res, u_ok = tools.call("show_pdf", core.json_encode({ id = pdf_id, path = "manual.pdf", title = "The Manual" }), ctx(nil))
    eq(u_ok, true)
    assert(u_res:find("updated block #" .. pdf_id, 1, true), u_res)
    eq(store.block(pdf_id).title, "The Manual")
    local meta2 = core.json_decode(store.block(pdf_id).meta)
    eq(meta2.scope, "project"); eq(meta2.id, pid); eq(meta2.path, "manual.pdf")
    -- Updating another kind through show_pdf is refused: only a pdf block can be updated.
    local card = blocks.create(ws, { parent_key = "bot:" .. bid, title = "Card" })
    local cr, cro = tools.call("show_pdf", core.json_encode({ id = card.id, path = "manual.pdf" }), ctx(nil))
    eq(cro, false); assert(cr:find("not a pdf block", 1, true), cr)

    -- Refusals: not a .pdf, outside the roots, not really a PDF, too large.
    local r1, o1 = tools.call("show_pdf", core.json_encode({ path = "notes.txt" }), ctx(nil))
    eq(o1, false); assert(r1:find(".pdf", 1, true), r1)
    local r2, o2 = tools.call("show_pdf", core.json_encode({ path = tmp .. "/outside.pdf" }), ctx(nil))
    eq(o2, false); assert(r2:find("connected to you", 1, true), r2)
    local r3, o3 = tools.call("show_pdf", core.json_encode({ path = "fake.pdf" }), ctx(nil))
    eq(o3, false); assert(r3:find("not a PDF", 1, true), r3)
    local r4, o4 = tools.call("show_pdf", core.json_encode({ path = "big.pdf" }), ctx(nil))
    eq(o4, false); assert(r4:find("too large", 1, true), r4)

    -- save_block cannot make or change a pdf block; the tool is the only way in.
    local sb, sbo = tools.call("save_block", core.json_encode({ kind = "pdf", title = "x" }), { bot = bot })
    eq(sbo, false); assert(sb:find("show_pdf", 1, true), sb)
    local sb2, sbo2 = tools.call("save_block", core.json_encode({ id = pdf_id, title = "nope" }), { bot = bot })
    eq(sbo2, false); assert(sb2:find("show_pdf", 1, true), sb2)

    -- A bad meta is refused before any row exists.
    local okc, errc = pcall(blocks.create, ws, { parent_key = "bot:" .. bid, kind = "pdf", title = "bad",
      meta = { scope = "workspace", id = 1, path = "a.pdf" } })
    eq(okc, false); assert(tostring(errc):find("scope", 1, true), tostring(errc))

    -- write_home deny hides the tool and refuses the call without asking.
    local deny = ctx({ write_home = "deny", read_project = "allow" })
    eq(has_tool(tools.specs(deny), "show_pdf"), false)
    local dr, dro = tools.call("show_pdf", core.json_encode({ path = "manual.pdf" }), deny)
    eq(dro, false); eq(asked, 0); assert(dr:find("write_home", 1, true), dr)

    -- write_home ask prompts once with kind "write".
    local ask = ctx({ write_home = "ask", read_project = "allow" })
    eq(has_tool(tools.specs(ask), "show_pdf"), true)
    allow = false
    local ar, aro = tools.call("show_pdf", core.json_encode({ path = "manual.pdf" }), ask)
    eq(aro, false); eq(asked, 1); eq(kinds[1], "write")
    assert(questions[1]:find("Create PDF block", 1, true), questions[1])
    assert(questions[1]:find("bot:" .. bid, 1, true), questions[1])
    allow = true
  end, debug.traceback)

  config.dir = orig_dir
  rm(tmp)
  if not ok then error(err, 0) end
end)

test("diff: unified, context, and truncation", function()
  local diff = require("teia.diff")
  eq(diff.unified("a\nb\n", "a\nb\n", "f.txt"), "")

  local old = "1\n2\n3\n4\n5\n6\n7\n8\n9\n10\n"
  local new = "1\n2\n3\n4_edit\n5\n6\n7\n8\n9\n10\n"
  local d = diff.unified(old, new, "f.txt")
  assert(d:find("--- a/f.txt\n+++ b/f.txt\n@@ -1,7 +1,7 @@\n 1\n 2\n 3\n-4\n+4_edit\n 5\n 6\n 7", 1, true), d)

  local big_old, big_new = {}, {}
  for i = 1, 500 do
    big_old[i] = "old line " .. i
    big_new[i] = "new line " .. i
  end
  local trunc = diff.unified(table.concat(big_old, "\n"), table.concat(big_new, "\n"), "big.txt", { max_bytes = 300 })
  assert(#trunc <= 300, "expected <= 300 bytes, got " .. #trunc)
  assert(trunc:sub(-16) == "\n... (truncated)", trunc)
end)

test("tools_code: edit_file, write_file, run_command", function()
  local bots = require("teia.bots")
  local config = require("teia.config")
  local tools = require("teia.tools")
  local util = require("teia.util")
  require("teia.tools_code")

  local tmp = tmp_root .. "/teia-test-code-" .. util.random_hex()
  local proj = tmp .. "/proj"
  local outside = tmp .. "/outside"
  assert(core.mkdir(proj))
  assert(core.mkdir(outside))
  assert(core.mkdir(tmp .. "/conf"))
  local orig_dir = config.dir
  config.dir = function() return tmp .. "/conf" end

  local function rm(p)
    for _, e in ipairs(core.scandir(p) or {}) do
      if e.type == "dir" then rm(p .. "/" .. e.name) else os.remove(p .. "/" .. e.name) end
    end
    os.remove(p)
  end

  local ok, err = xpcall(function()
    local ws = store.workspaces()[1].id
    local bid = bots.create(ws, "CodeBot")
    local bot = store.bot(bid)
    local bdir = assert(core.realpath(bots.dir(bot)))
    util.write_file(bdir .. "/note.md", "hello\n")
    util.write_file(outside .. "/ext.txt", "outside\n")

    local allow, last_q, last_kind = true, nil, nil
    local ctx = {
      cwd = proj,
      turn = Turn.new(),
      approve = function(q, kind) last_q, last_kind = q, kind; return allow end,
    }
    local bot_ctx = {
      bot = bot,
      home = bots.dir(bot),
      roots = function() return { { name = "proj", path = proj } } end,
      turn = Turn.new(),
      approve = function(q, kind) last_q, last_kind = q, kind; return true end,
    }

    -- write_file: create nested file, denial, overwrite diff, symlinks, bot @me/ and outside refusals
    local res, call_ok = tools.call("write_file", core.json_encode({ path = "sub/a.txt", content = "one\ntwo\n" }), ctx)
    eq(call_ok, true)
    eq(last_kind, "edit")
    assert(last_q:find("Create ", 1, true) and last_q:find("one\ntwo", 1, true), last_q)
    eq(util.read_file(proj .. "/sub/a.txt", 1024), "one\ntwo\n")

    allow = false
    res, call_ok = tools.call("write_file", core.json_encode({ path = "sub/b.txt", content = "nope\n" }), ctx)
    eq(call_ok, false)
    assert(res:find("did not authorize", 1, true), res)
    eq(core.stat(proj .. "/sub/b.txt"), nil)

    allow = true
    res, call_ok = tools.call("write_file", core.json_encode({ path = "sub/a.txt", content = "one\nTWO\n" }), ctx)
    eq(call_ok, true)
    assert(last_q:find("Overwrite ", 1, true) and last_q:find("-two\n+TWO", 1, true), last_q)
    eq(util.read_file(proj .. "/sub/a.txt", 1024), "one\nTWO\n")

    if not util.is_windows then
      assert(os.execute(("ln -s %q %q"):format(proj .. "/sub/a.txt", proj .. "/sym.txt")))
      assert(os.execute(("ln -s %q %q"):format(proj .. "/missing.txt", proj .. "/dangling.txt")))
      assert(os.execute(("ln -s %q %q"):format(proj .. "/sub", proj .. "/symdir")))
      for _, bad in ipairs({ "sym.txt", "dangling.txt", "symdir/c.txt" }) do
        res, call_ok = tools.call("write_file", core.json_encode({ path = bad, content = "x" }), ctx)
        eq(call_ok, false)
        assert(res:find("symlink", 1, true), bad .. ": " .. res)
      end
    end

    res, call_ok = tools.call("write_file", core.json_encode({ path = "@me/note.md", content = "x" }), bot_ctx)
    eq(call_ok, false); assert(res:find("write_own_file", 1, true), res)
    res, call_ok = tools.call("write_file", core.json_encode({ path = outside .. "/ext.txt", content = "x" }), bot_ctx)
    eq(call_ok, false); assert(res:find("not in a project", 1, true), res)
    allow = false
    res, call_ok = tools.call("write_file", core.json_encode({ path = outside .. "/new.txt", content = "x" }), ctx)
    eq(call_ok, false); assert(res:find("did not authorize", 1, true), res)

    -- edit_file: unique, denial, missing, ambiguous, replace_all (literal %), concurrent edit, @me/, outside
    allow = true
    util.write_file(proj .. "/edit.txt", "alpha %1\nbeta\nalpha %1\n")
    res, call_ok = tools.call("edit_file", core.json_encode({ path = "edit.txt", old_text = "beta", new_text = "BETA" }), ctx)
    eq(call_ok, true)
    eq(last_kind, "edit")
    assert(last_q:find("-beta\n+BETA", 1, true), last_q)
    assert(res:find("edited edit.txt (1 replacement)", 1, true), res)
    eq(util.read_file(proj .. "/edit.txt", 1024), "alpha %1\nBETA\nalpha %1\n")

    allow = false
    res, call_ok = tools.call("edit_file", core.json_encode({ path = "edit.txt", old_text = "BETA", new_text = "NOPE" }), ctx)
    eq(call_ok, false); assert(res:find("did not authorize", 1, true), res)
    eq(util.read_file(proj .. "/edit.txt", 1024), "alpha %1\nBETA\nalpha %1\n")

    allow = true
    res, call_ok = tools.call("edit_file", core.json_encode({ path = "edit.txt", old_text = "missing", new_text = "x" }), ctx)
    eq(call_ok, false); assert(res:find("not found", 1, true), res)

    res, call_ok = tools.call("edit_file", core.json_encode({ path = "edit.txt", old_text = "alpha %1", new_text = "gamma %2" }), ctx)
    eq(call_ok, false); assert(res:find("2 times", 1, true), res)

    res, call_ok = tools.call("edit_file", core.json_encode({ path = "edit.txt", old_text = "alpha %1", new_text = "gamma %2", replace_all = true }), ctx)
    eq(call_ok, true)
    assert(res:find("2 replacements", 1, true), res)
    eq(util.read_file(proj .. "/edit.txt", 1024), "gamma %2\nBETA\ngamma %2\n")

    local race_ctx = {
      cwd = proj,
      turn = Turn.new(),
      approve = function() util.write_file(proj .. "/edit.txt", "concurrent\n"); return true end,
    }
    res, call_ok = tools.call("edit_file", core.json_encode({ path = "edit.txt", old_text = "BETA", new_text = "X" }), race_ctx)
    eq(call_ok, false); assert(res:find("changed while waiting", 1, true), res)
    eq(util.read_file(proj .. "/edit.txt", 1024), "concurrent\n")

    res, call_ok = tools.call("edit_file", core.json_encode({ path = "@me/note.md", old_text = "hello", new_text = "hi" }), bot_ctx)
    eq(call_ok, false); assert(res:find("write_own_file", 1, true), res)
    res, call_ok = tools.call("edit_file", core.json_encode({ path = outside .. "/ext.txt", old_text = "outside", new_text = "x" }), bot_ctx)
    eq(call_ok, false); assert(res:find("not in a project", 1, true), res)
    allow = false
    res, call_ok = tools.call("edit_file", core.json_encode({ path = outside .. "/ext.txt", old_text = "outside", new_text = "x" }), ctx)
    eq(call_ok, false); assert(res:find("did not authorize", 1, true), res)

    -- run_command: success, non-zero exit, denial, @me/ and outside refusals
    allow = true
    res, call_ok = tools.call("run_command", core.json_encode({ command = "echo hello" }), ctx)
    eq(call_ok, true)
    eq(last_kind, "cmd")
    assert(res:find("exit 0\nhello", 1, true), res)

    res, call_ok = tools.call("run_command", core.json_encode({ command = "echo oops >&2; exit 3" }), ctx)
    eq(call_ok, true)
    assert(res:find("exit 3", 1, true) and res:find("oops", 1, true), res)

    allow = false
    res, call_ok = tools.call("run_command", core.json_encode({ command = "touch denied.txt" }), ctx)
    eq(call_ok, false); assert(res:find("did not authorize", 1, true), res)
    eq(core.stat(proj .. "/denied.txt"), nil)

    res, call_ok = tools.call("run_command", core.json_encode({ command = "pwd", cwd = "@me" }), bot_ctx)
    eq(call_ok, false); assert(res:find("own directory", 1, true), res)
    res, call_ok = tools.call("run_command", core.json_encode({ command = "pwd", cwd = outside }), bot_ctx)
    eq(call_ok, false); assert(res:find("not in a project", 1, true), res)
    res, call_ok = tools.call("run_command", core.json_encode({ command = "pwd", cwd = outside }), ctx)
    eq(call_ok, false); assert(res:find("did not authorize", 1, true), res)
  end, debug.traceback)

  config.dir = orig_dir
  rm(tmp)
  if not ok then error(err, 0) end
end)

test("turn: on_cancel on a cancelled turn runs the hook at once", function()
  local turn, ran = Turn.new(), 0
  turn:cancel()
  local off = turn:on_cancel(function() ran = ran + 1 end)
  eq(ran, 1); off(); turn:cancel(); eq(ran, 1)
end)

test("util.write_file keeps the mode and leaves other files alone", function()
  local dir = tmp_root .. "/teia-test-replace-" .. util.random_hex()
  local out = dir .. "-outside"
  assert(core.mkdir(dir .. "/sub"))
  local function mode(p)
    local f = assert(io.popen(("stat -c %%a %q"):format(p)))
    local s = f:read("*l"); f:close()
    return s
  end
  local path = dir .. "/run.sh"
  local f = assert(io.open(path, "wb")); f:write("old"); f:close()
  f = assert(io.open(path .. ".tmp", "wb")); f:write("mine"); f:close()
  if not util.is_windows and not util.is_macos then
    f = assert(io.open(out, "wb")); f:write("outside"); f:close()
    assert(os.execute(("chmod 755 %q && ln -s %q %q"):format(path, out, dir .. "/a.tmp")))
    util.write_file(dir .. "/a", "x")
    eq(util.read_file(out, 100), "outside"); eq(util.read_file(dir .. "/a", 100), "x")
    util.write_file(path, "new")
    eq(mode(path), "755")
    f = assert(io.open(dir .. "/plain", "wb")); f:close()
    util.write_file(dir .. "/fresh", "")
    eq(mode(dir .. "/fresh"), mode(dir .. "/plain"))
  end
  local big = ("0123456789"):rep(3e5)
  util.write_file(path, big)
  eq(util.read_file(path, 4e6), big)
  eq(util.read_file(path .. ".tmp", 100), "mine")
  local ok, why = core.replace_file(dir .. "/sub", "x")
  eq(ok, nil); assert(why:find("sub", 1, true), why)
  throws("missing", util.write_file, dir .. "/missing/a", "x")
  for _, e in ipairs(core.scandir(dir)) do
    assert(not e.name:find("^%.teia%-"), "temporary left behind: " .. e.name)
    if e.type == "dir" then util.rmdir(dir .. "/" .. e.name) else os.remove(dir .. "/" .. e.name) end
  end
  util.rmdir(dir); os.remove(out)
end)

if not util.is_windows then
test("exec: keep holds only the start and the end of each stream", function()
  local exec = require("teia.exec")
  local r = exec({ "sh", "-c", "printf HEAD; i=0; while [ $i -lt 200 ]; do printf 0123456789; i=$((i+1)); done; printf TAIL; printf short >&2" },
    { keep = { head = 8, tail = 16 } })
  eq(r.stdout, "HEAD0123" .. "890123456789TAIL"); eq(r.stdout_total, 2008)
  eq(r.stderr, "short"); eq(r.stderr_total, 5)
  -- everything fits: nothing is lost or repeated between head and tail
  r = exec({ "sh", "-c", "printf abcd; sleep 0.05; printf efgh; sleep 0.05; printf ij" }, { keep = { head = 3, tail = 16 } })
  eq(r.stdout, "abcdefghij"); eq(r.stdout_total, 10)
end)

test("tools_code: run_command keeps the end of long output", function()
  local tools = require("teia.tools")
  require("teia.tools_code")
  local ctx = { cwd = tmp_root, turn = Turn.new(), approve = function() return true end }
  local function run(cmd)
    local res, ok = tools.call("run_command", core.json_encode({ command = cmd }), ctx)
    eq(ok, true)
    return res
  end
  local res = run("echo FIRST; head -c 400000 /dev/zero | tr '\\0' x; echo; echo FINAL; exit 1")
  assert(res:find("^exit 1\nFIRST\n"), res:sub(1, 100))
  assert(res:sub(-7) == "\nFINAL\n", res:sub(-100))
  local omitted = tonumber(res:match("\n%.%.%. %((%d+) bytes omitted%) %.%.%.\n"))
  eq(omitted, 400013 - 24000)
  assert(#res < 24000 + 60, #res)
  -- no character is split at either cut, whatever the alignment
  for pad = 0, 2 do
    res = run(("printf '%s'; yes '€' | head -n 20000 | tr -d '\\n'; printf '%s' >&2"):format(("a"):rep(pad), "err"))
    eq(util.utf8(res), res)
    assert(res:find("omitted", 1, true) and res:find("[stderr]\nerr", 1, true))
  end
  -- output that fits is untouched, also when one stream needs more than half
  res = run("head -c 20000 /dev/zero | tr '\\0' y; echo oops >&2")
  eq(res, "exit 0\n" .. ("y"):rep(20000) .. "\n[stderr]\noops\n")
end)
end

test("tools_code: calls on one file take turns", function()
  local tools = require("teia.tools")
  local future = require("teia.future")
  require("teia.tools_code")
  local dir = tmp_root .. "/teia-test-lock-" .. util.random_hex()
  assert(core.mkdir(dir))
  local asked = {}
  local ctx = { cwd = dir, turn = Turn.new(), approve = function()
    local f = future.new()
    asked[#asked + 1] = f
    f:wait_done()
    return f.value
  end }
  local function call(name, args)
    return future.go(tools.call, name, core.json_encode(args), ctx)
  end
  local function result(f) f:wait_done(); return f.value[2], f.value[3] end
  local function settle() teia.sleep(0.02) end -- tasks started from a task run when it yields
  util.write_file(dir .. "/a", "one two\n")
  util.write_file(dir .. "/b", "b\n")
  local x = call("edit_file", { path = "a", old_text = "one", new_text = "1" })
  local y = call("edit_file", { path = "./a", old_text = "two", new_text = "2" })
  local z = call("write_file", { path = "b", content = "B\n" })
  settle(); eq(#asked, 2) -- the other file does not wait
  asked[1]:resolve(true); asked[2]:resolve(true)
  settle(); eq(#asked, 3); asked[3]:resolve(true)
  eq(select(2, result(x)), true); eq(select(2, result(y)), true); eq(select(2, result(z)), true)
  eq(util.read_file(dir .. "/a", 100), "1 2\n")
  -- a refusal releases the file
  x = call("write_file", { path = "a", content = "no\n" })
  y = call("write_file", { path = "a", content = "yes\n" })
  settle(); asked[4]:resolve(false); settle(); asked[5]:resolve(true)
  eq(select(2, result(x)), false); eq(select(2, result(y)), true)
  -- whoever waited does not ask after the turn was cancelled
  x = call("write_file", { path = "a", content = "x\n" })
  y = call("write_file", { path = "a", content = "z\n" })
  settle(); ctx.turn:cancel(); asked[6]:resolve(false)
  local res, ok = result(y)
  eq(ok, false); assert(res:find("cancelled", 1, true), res); eq(#asked, 6)
  os.remove(dir .. "/a"); os.remove(dir .. "/b"); util.rmdir(dir)
end)

test("images: what claude and pi are given", function()
  local claude, pi = require("teia.agents.claude"), require("teia.agents.pi")
  local image = { mime = "image/png", data = "iVBORw0KGgoA" }
  for _, ask in ipairs({ "ask", false }) do
    local cmd = claude.command({ prompt = "/greet", mode = "read", ask = ask or nil, images = { image } })
    local content = core.json_decode(cmd.stdin).message.content
    eq(cmd.images, true); eq(content[1].source.data, image.data); eq(content[1].source.media_type, "image/png")
    eq(content[2].text, "/greet") -- a command only works in the last text
    assert(table.concat(cmd.argv, " "):find("--input-format stream-json", 1, true))
  end
  eq(claude.command({ prompt = "x", mode = "read" }).stdin, "x")
  local cmd = pi.command({ prompt = "x", ask = "ask", images = { image } })
  local sent = core.json_decode(cmd.stdin:match("\n(.-)\n"))
  eq(sent.images[1].data, image.data); eq(sent.images[1].mimeType, "image/png"); eq(cmd.images, true)
  cmd.cleanup()
  cmd = pi.command({ prompt = "x", mode = "read", images = { image } })
  local path = cmd.argv[#cmd.argv]:match("^@(.*%.png)$")
  eq(util.read_file(path, 100), "\137PNG\r\n\26\n\0")
  cmd.cleanup()
  eq(core.stat(path), nil); eq(core.stat((path:match("^(.*)/"))), nil)
end)

test("commands: what claude, pi and codex answer", function()
  local function names(list)
    local out = {}
    for i, c in ipairs(list or {}) do out[i] = c.name .. "=" .. tostring(c.description) end
    return table.concat(out, ",")
  end
  local claude, pi, codex = require("teia.agents.claude"), require("teia.agents.pi"), require("teia.agents.codex")
  eq(names(claude.parse_commands('noise\n{"type":"control_response","response":{"response":{"commands":[{"name":"greet","description":"Hi","source":"project"},'
    .. '{"name":"clear","description":"New","builtin":true},{"name":"model","description":"Mine"},{"name":"__x","builtin":true},7,'
    .. '{"name":"review","description":"Long","menuDescription":"Short","builtin":true}]}}}\n')), "greet=Hi,model=Mine,review=Short")
  eq(claude.parse_commands("{}"), nil)
  eq(names(pi.parse_commands('{"command":"get_commands","data":{"commands":[{"name":"skill:hi","description":"Hi","sourceInfo":{"source":"auto"}},'
    .. '{"name":"mcp","sourceInfo":{"source":"builtin"}}]}}')), "skill:hi=Hi")
  eq(pi.parse_commands(""), nil)
  eq(names(codex.parse_skills({ data = { { skills = { { name = "a", path = "/1", description = "A" }, { name = "a", path = "/2" },
    { name = "b", path = "/3", description = "B", interface = { shortDescription = "S" } }, { name = "c", path = "/4", enabled = false }, { name = "d" } } } } })), "a=A,b=S")
  eq(#codex.parse_skills(nil), 0)
end)

test("files_api: tree, read, write, scopes and confinement", function()
  local bots = require("teia.bots")
  local config = require("teia.config")
  local files_api = require("teia.service.files_api")
  local util = require("teia.util")

  local tmp = tmp_root .. "/teia-test-fapi-" .. util.random_hex()
  local proj = tmp .. "/proj"
  local wt = tmp .. "/proj-wt"
  local outside = tmp .. "/outside"
  assert(core.mkdir(proj .. "/.git/objects"))
  assert(core.mkdir(proj .. "/.agents"))
  assert(core.mkdir(proj .. "/Bdir"))
  assert(core.mkdir(proj .. "/adir"))
  assert(core.mkdir(outside))
  assert(core.mkdir(tmp .. "/conf"))
  local orig_dir = config.dir
  config.dir = function() return tmp .. "/conf" end

  local function rm(p)
    for _, e in ipairs(core.scandir(p) or {}) do
      if e.type == "dir" then rm(p .. "/" .. e.name) else os.remove(p .. "/" .. e.name) end
    end
    os.remove(p)
  end

  local function refuses(status, pat, fn, ...)
    local ok, err = pcall(fn, ...)
    if ok then error("expected refusal " .. status, 2) end
    if type(err) ~= "table" or err.status ~= status or not tostring(err.message):find(pat, 1, true) then
      error(("expected refusal %d (%s), got %s"):format(status, pat, core.json_encode(err) or tostring(err)), 2)
    end
  end

  local ok, err = xpcall(function()
    util.write_file(proj .. "/.git/HEAD", "ref: refs/heads/main\n")
    util.write_file(proj .. "/.gitignore", "*.tmp\n")
    util.write_file(proj .. "/.env.example", "KEY=demo\n")
    util.write_file(proj .. "/.agents/readme.md", "hi\n")
    util.write_file(proj .. "/b.txt", "b\n")
    util.write_file(proj .. "/A.txt", "a\n")
    util.write_file(proj .. "/adir/nested.txt", "nested\n")
    util.write_file(proj .. "/bin.dat", "abc\0def")
    util.write_file(proj .. "/big.txt", ("x"):rep(256 * 1024 + 1))
    util.write_file(outside .. "/secret.txt", "top-secret\n")
    if not util.is_windows then
      assert(os.execute(("ln -s %q %q"):format(outside .. "/secret.txt", proj .. "/esc-file")))
      assert(os.execute(("ln -s %q %q"):format(outside, proj .. "/esc-dir")))
      assert(os.execute(("ln -s %q %q"):format(proj .. "/A.txt", proj .. "/in-link.txt")))
      assert(os.execute(("ln -s %q %q"):format(proj .. "/missing.txt", proj .. "/dangling.txt")))
    end

    local pid = store.add_project(assert(core.realpath(proj)))
    local ws = store.workspaces()[1].id
    local bid = bots.create(ws, "ExplorerBot")
    local b = store.bot(bid)

    -- Tree sorting: dirs first (case-insensitive), then files (case-insensitive); .git and escaping/dangling links skipped; dotfiles kept.
    local tr = files_api.tree("project", pid)
    eq(tr.path, "")
    local names = {}
    for i, e in ipairs(tr.entries) do names[i] = e.type .. ":" .. e.name end
    local expected_names = "dir:.agents,dir:adir,dir:Bdir,file:.env.example,file:.gitignore,file:A.txt,file:b.txt,file:big.txt,file:bin.dat"
    if not util.is_windows then expected_names = expected_names .. ",file:in-link.txt" end
    eq(table.concat(names, ","), expected_names)
    eq(tr.entries[1].path, ".agents")
    eq(tr.entries[1].size, nil)
    eq(tr.entries[6].size, 2)

    local sub = files_api.tree("project", pid, nil, "adir")
    eq(sub.path, "adir")
    eq(#sub.entries, 1)
    eq(sub.entries[1].path, "adir/nested.txt")

    -- Read: text, binary, too_large, directory refusal
    local rd = files_api.read("project", pid, nil, "adir/nested.txt")
    eq(rd.path, "adir/nested.txt"); eq(rd.text, "nested\n"); eq(rd.size, 7)

    local rbin = files_api.read("project", pid, nil, "bin.dat")
    eq(rbin.binary, true); eq(rbin.text, nil); eq(rbin.size, 7)

    local rbig = files_api.read("project", pid, nil, "big.txt")
    eq(rbig.too_large, true); eq(rbig.text, nil); eq(rbig.size, 256 * 1024 + 1)

    refuses(400, "not a regular file", files_api.read, "project", pid, nil, "adir")
    refuses(400, "path is required", files_api.read, "project", pid, nil, "")

    -- Write: create nested file, overwrite, reject >256KB
    local wr = files_api.write("project", pid, nil, "new/dir/note.txt", "hello world\n")
    eq(wr.ok, true); eq(wr.path, "new/dir/note.txt"); eq(wr.size, 12)
    eq(files_api.read("project", pid, nil, "new/dir/note.txt").text, "hello world\n")
    refuses(400, "maximum size", files_api.write, "project", pid, nil, "x.txt", ("a"):rep(256 * 1024 + 1))

    -- Security: traversal, absolute, NUL, symlink escape, write through symlink
    for _, bad in ipairs({ "..", "../outside", "adir/../../outside", "/etc/passwd", "a\0b" }) do
      refuses(400, "", files_api.tree, "project", pid, nil, bad)
      refuses(400, "", files_api.read, "project", pid, nil, bad)
      refuses(400, "", files_api.write, "project", pid, nil, bad, "x")
    end
    if not util.is_windows then
      refuses(403, "escapes root", files_api.read, "project", pid, nil, "esc-file")
      refuses(403, "escapes root", files_api.tree, "project", pid, nil, "esc-dir")
      refuses(403, "escapes root", files_api.read, "project", pid, nil, "esc-dir/secret.txt")
      refuses(403, "symlink", files_api.write, "project", pid, nil, "in-link.txt", "x")
      refuses(403, "symlink", files_api.write, "project", pid, nil, "esc-file", "x")
      refuses(403, "symlink", files_api.write, "project", pid, nil, "dangling.txt", "x")
      refuses(403, "symlink", files_api.write, "project", pid, nil, "esc-dir/pwn.txt", "x")
      assert(os.execute(("ln -s %q %q"):format(proj .. "/adir", proj .. "/in-dir")))
      refuses(403, "symlink", files_api.write, "project", pid, nil, "in-dir/pwn.txt", "x")
    end

    -- Worktree cwd validation
    assert(os.execute(("git -C %q init -q && git -C %q config user.email t@t && git -C %q config user.name t && git -C %q add .gitignore && git -C %q commit -q -m init"):format(proj, proj, proj, proj, proj)))
    assert(os.execute(("git -C %q worktree add -q -b wt1 %q"):format(proj, wt)))
    util.write_file(wt .. "/wt-only.txt", "from wt\n")
    eq(files_api.read("project", pid, wt, "wt-only.txt").text, "from wt\n")
    refuses(400, "worktree", files_api.tree, "project", pid, outside, "")

    -- Bot scope and soul/memory size limit
    local bw = files_api.write("bot", bid, nil, "soul.md", "Be concise.")
    eq(bw.ok, true); eq(bw.path, "soul.md")
    eq(files_api.read("bot", bid, nil, "soul.md").text, "Be concise.")
    refuses(400, "up to", files_api.write, "bot", bid, nil, "soul.md", ("s"):rep(bots.max_text + 1))
    refuses(400, "up to", files_api.write, "bot", bid, nil, "memory.md", ("m"):rep(bots.max_text + 1))
    eq(files_api.write("bot", bid, nil, "docs/big-note.md", ("d"):rep(bots.max_text + 100)).ok, true)
    local bt = files_api.tree("bot", bid)
    assert(#bt.entries >= 2)
    refuses(400, "invalid scope", files_api.tree, "workspace", 1)
    refuses(404, "not found", files_api.tree, "project", 99999)
    refuses(404, "not found", files_api.tree, "bot", 99999)

    -- Entry cap at 500
    assert(core.mkdir(proj .. "/many"))
    for i = 1, 510 do util.write_file(("%s/many/f%03d.txt"):format(proj, i), "x") end
    local many = files_api.tree("project", pid, nil, "many")
    eq(#many.entries, 500)
    eq(many.entries[1].name, "f001.txt")
    eq(many.entries[500].name, "f500.txt")
  end, debug.traceback)

  config.dir = orig_dir
  rm(tmp)
  if not ok then error(err, 0) end
end)

test("skills: builtins, overrides, security, read_file, and acp_context", function()
  local bots = require("teia.bots")
  local config = require("teia.config")
  require("teia.service.canvas_tools")
  local skills = require("teia.skills")
  local tools = require("teia.tools")
  local util = require("teia.util")
  require("teia.tools_fs")
  require("teia.tools_code")

  local tmp = tmp_root .. "/teia-test-skills-" .. util.random_hex()
  local conf = tmp .. "/conf"
  local proj = tmp .. "/proj"
  local outside = tmp .. "/outside"
  assert(core.mkdir(conf))
  assert(core.mkdir(proj))
  assert(core.mkdir(outside))
  local orig_dir = config.dir
  config.dir = function() return conf end

  local function rm(p)
    for _, e in ipairs(core.scandir(p) or {}) do
      if e.type == "dir" then rm(p .. "/" .. e.name) else os.remove(p .. "/" .. e.name) end
    end
    os.remove(p)
  end

  local ok, err = xpcall(function()
    eq(skills.dir(), conf .. "/skills")

    -- 1. Built-in defaults when skills dir does not exist yet
    local list0 = skills.list()
    eq(#list0, 7)
    eq(list0[1].path, "lua/SKILL.md"); eq(list0[1].name, "lua"); eq(list0[1].builtin, true); eq(list0[1].realpath, nil)
    eq(list0[2].path, "orchestration/SKILL.md"); eq(list0[2].name, "orchestration"); eq(list0[2].builtin, true); eq(list0[2].realpath, nil)
    eq(list0[3].path, "pdf/SKILL.md"); eq(list0[3].name, "pdf"); eq(list0[3].builtin, true); eq(list0[3].realpath, nil)
    eq(list0[4].path, "planning/SKILL.md"); eq(list0[4].name, "planning"); eq(list0[4].builtin, true); eq(list0[4].realpath, nil)
    eq(list0[5].path, "sketches/SKILL.md"); eq(list0[5].name, "sketches"); eq(list0[5].builtin, true); eq(list0[5].realpath, nil)
    eq(list0[6].path, "teia-self/SKILL.md"); eq(list0[6].name, "teia-self"); eq(list0[6].builtin, true); eq(list0[6].realpath, nil)
    eq(list0[7].path, "widgets/SKILL.md"); eq(list0[7].name, "widgets"); eq(list0[7].builtin, true); eq(list0[7].realpath, nil)

    local pb0 = skills.prompt_block()
    assert(pb0:find("- @skills/lua/SKILL.md:", 1, true), pb0)
    assert(pb0:find("- @skills/orchestration/SKILL.md:", 1, true), pb0)
    assert(pb0:find("- @skills/pdf/SKILL.md:", 1, true), pb0)
    assert(pb0:find("- @skills/planning/SKILL.md:", 1, true), pb0)
    assert(pb0:find("- @skills/sketches/SKILL.md:", 1, true), pb0)
    assert(pb0:find("- @skills/teia-self/SKILL.md:", 1, true), pb0)
    assert(pb0:find("- @skills/widgets/SKILL.md:", 1, true), pb0)
    eq(pb0:find("## 1. Goal & Scope", 1, true), nil)

    local lua_txt = skills.read("@skills/lua/SKILL.md")
    assert(lua_txt:find("name: lua", 1, true) and lua_txt:find("teia.json.array()", 1, true) and lua_txt:find("~=", 1, true))
    local plan_txt = skills.read("@skills/planning/SKILL.md")
    assert(plan_txt:find("name: planning", 1, true) and plan_txt:find("save_plan", 1, true) and plan_txt:find("## 1. Goal & Scope", 1, true))
    local pdf_txt = skills.read("@skills/pdf/SKILL.md")
    assert(pdf_txt:find("name: pdf", 1, true) and pdf_txt:find("read_pdf", 1, true) and pdf_txt:find("scanned", 1, true))
    local orch_txt = skills.read("orchestration/SKILL.md")
    assert(orch_txt:find("name: orchestration", 1, true) and orch_txt:find("list_models", 1, true) and orch_txt:find("continue_task", 1, true))
    assert(orch_txt:find("## Managing Tasks & Workers", 1, true) and orch_txt:find("delete_task(ids=[...])", 1, true))
    local sketch_txt = skills.read("@skills/sketches/SKILL.md")
    assert(sketch_txt:find("save_sketch", 1, true) and sketch_txt:find("arrow", 1, true))
    local self_txt = skills.read("@skills/teia-self/SKILL.md")
    assert(self_txt:find("themes/teia/bots/", 1, true) and self_txt:find("save_tool", 1, true))
    local widget_txt = skills.read("@skills/widgets/SKILL.md")
    assert(widget_txt:find("save_widget", 1, true) and widget_txt:find("window.teia", 1, true) and widget_txt:find("saveState", 1, true))
    assert(widget_txt:find("teia.fs.tree", 1, true) and widget_txt:find("teia.fs.read", 1, true) and widget_txt:find("teia.fs.write", 1, true) and widget_txt:find("teia.tasks()", 1, true))

    -- 2. read_file integration (numbered lines, offset/limit) and read-only enforcement
    local ctx = { cwd = proj, turn = Turn.new(), approve = function() return true end }
    local res, call_ok = tools.call("read_file", core.json_encode({ path = "@skills/planning/SKILL.md", offset = 1, limit = 5 }), ctx)
    eq(call_ok, true)
    assert(res:find("1\t---", 1, true) and res:find("name: planning", 1, true) and res:find("continues: use offset=6", 1, true), res)

    local lres, lok = tools.call("list_dir", core.json_encode({ path = "@skills/" }), ctx)
    eq(lok, false); assert(lres:find("@skills/", 1, true), lres)
    local wres, wok = tools.call("write_file", core.json_encode({ path = "@skills/x.md", content = "hi" }), ctx)
    eq(wok, false); assert(wres:find("read-only", 1, true), wres)
    local eres, eok = tools.call("edit_file", core.json_encode({ path = "@skills/planning/SKILL.md", old_text = "planning", new_text = "x" }), ctx)
    eq(eok, false); assert(eres:find("read-only", 1, true), eres)

    -- 3. User override, custom skill, dotfiles skipped, acp_context lists disk skills with realpath
    assert(core.mkdir(conf .. "/skills/orchestration"))
    util.write_file(conf .. "/skills/orchestration/SKILL.md", "---\nname: orchestration\ndescription: Custom team orchestration.\n---\n# Custom Orch\n")
    util.write_file(conf .. "/skills/custom.md", "# Custom Workflow\nUse tests.\n")
    util.write_file(conf .. "/skills/.hidden.md", "# Secret\n")

    local list1 = skills.list()
    eq(#list1, 8)
    eq(list1[1].path, "custom.md"); eq(list1[1].name, "custom"); eq(list1[1].description, "Custom Workflow"); eq(list1[1].builtin, false)
    eq(list1[2].path, "lua/SKILL.md"); eq(list1[2].builtin, true)
    eq(list1[3].path, "orchestration/SKILL.md"); eq(list1[3].description, "Custom team orchestration."); eq(list1[3].builtin, false)
    eq(list1[4].path, "pdf/SKILL.md"); eq(list1[4].builtin, true)
    eq(list1[5].path, "planning/SKILL.md"); eq(list1[5].builtin, true)
    eq(list1[6].path, "sketches/SKILL.md"); eq(list1[6].builtin, true)
    eq(list1[7].path, "teia-self/SKILL.md"); eq(list1[7].builtin, true)
    eq(list1[8].path, "widgets/SKILL.md"); eq(list1[8].builtin, true)
    assert(skills.read("@skills/orchestration/SKILL.md"):find("# Custom Orch", 1, true))
    assert(skills.read("@skills/custom.md"):find("Use tests.", 1, true))

    local ws = store.workspaces()[1].id
    local bid = bots.create(ws, "SkillBot")
    local bot = store.bot(bid)
    local acp = bots.acp_context(bot)
    assert(acp:find(list1[1].realpath, 1, true), acp)
    assert(acp:find(list1[3].realpath, 1, true), acp)
    eq(acp:find(".hidden.md", 1, true), nil)

    -- 4. Security: traversal, absolute paths, NUL, and symlinks escaping skills/
    util.write_file(conf .. "/config.lua", "return {}\n")
    util.write_file(outside .. "/secret.md", "TOP_SECRET\n")
    if not util.is_windows then
      assert(os.execute(("ln -s %q %q"):format(outside .. "/secret.md", conf .. "/skills/escape.md")))
      assert(os.execute(("ln -s %q %q"):format(outside, conf .. "/skills/escape-dir")))
      assert(os.execute(("ln -s %q %q"):format(outside .. "/missing.md", conf .. "/skills/dangling.md")))
    end

    for _, bad in ipairs({
      "@skills/../config.lua",
      "../config.lua",
      "/etc/passwd",
      "@skills//etc/passwd",
      "@skills/.hidden.md",
      "a\0b.md",
      "@skills/",
      "@skills",
      "@skills/escape.md",
      "@skills/escape-dir/secret.md",
      "@skills/dangling.md",
      "@skills/nonexistent.md",
    }) do
      local ok_r = pcall(skills.read, bad)
      eq(ok_r, false, "expected refusal for: " .. bad)
    end
    local list2 = skills.list()
    for _, s in ipairs(list2) do
      assert(s.path ~= "escape.md" and s.path ~= "dangling.md", s.path)
    end

    -- 5. read_info, save, remove (reset built-in override & delete custom), and save/remove security
    local info_plan = skills.read_info("planning/SKILL.md")
    eq(info_plan.path, "planning/SKILL.md"); eq(info_plan.builtin, true); eq(info_plan.overridden, false)
    local info_orch = skills.read_info("orchestration/SKILL.md")
    eq(info_orch.builtin, true); eq(info_orch.overridden, true)
    local info_cust = skills.read_info("custom.md")
    eq(info_cust.builtin, false); eq(info_cust.overridden, false)

    local sv1 = skills.save("planning/SKILL.md", "---\nname: planning\ndescription: Custom planning.\n---\n# Custom Plan\n")
    eq(sv1.ok, true); eq(sv1.path, "planning/SKILL.md")
    local info_plan2 = skills.read_info("planning/SKILL.md")
    eq(info_plan2.builtin, true); eq(info_plan2.overridden, true)
    assert(info_plan2.text:find("# Custom Plan", 1, true))
    local list_after_save = skills.list()
    local p_entry
    for _, s in ipairs(list_after_save) do if s.path == "planning/SKILL.md" then p_entry = s end end
    eq(p_entry.builtin, false); eq(p_entry.overridden, true)

    local sv2 = skills.save("fresh-skill/SKILL.md", "---\nname: fresh-skill\ndescription: Fresh.\n---\n# Fresh\n")
    eq(sv2.ok, true)
    assert(skills.read("fresh-skill/SKILL.md"):find("# Fresh", 1, true))

    local rm1 = skills.remove("planning/SKILL.md")
    eq(rm1.ok, true); eq(rm1.reset_to_builtin, true)
    eq(core.stat(conf .. "/skills/planning"), nil)
    local info_plan3 = skills.read_info("planning/SKILL.md")
    eq(info_plan3.builtin, true); eq(info_plan3.overridden, false)
    assert(info_plan3.text:find("## 1. Goal & Scope", 1, true))

    local rm2 = skills.remove("fresh-skill/SKILL.md")
    eq(rm2.ok, true); eq(rm2.reset_to_builtin, false)
    eq(core.stat(conf .. "/skills/fresh-skill"), nil)

    local bad_names = { "../evil.md", "/tmp/evil.md", "a/b/SKILL.md", "a/other.md", ".hidden.md",
      "bad\0.md", string.rep("a", 78) .. ".md" }
    if not util.is_windows then -- the escaping links above exist only where ln -s works
      for _, n in ipairs({ "escape.md", "escape-dir/SKILL.md", "dangling.md" }) do bad_names[#bad_names + 1] = n end
    end
    for _, bad in ipairs(bad_names) do
      eq(pcall(skills.save, bad, "x"), false, "save must refuse: " .. bad)
      eq(pcall(skills.remove, bad), false, "remove must refuse: " .. bad)
    end
    eq(pcall(skills.save, "ok.md", string.rep("a", 64 * 1024 + 1)), false, "save enforces 64KB cap")
    eq(pcall(skills.save, "ok.md", "a\0b"), false, "save refuses NUL bytes")
    eq(pcall(skills.remove, "missing.md"), false, "remove missing fails")

    -- Symlinked skills/ directory must be refused
    if not util.is_windows then
      assert(os.execute(("ln -s %q %q"):format(outside, conf .. "/skills-sym")))
      local sym_conf = tmp .. "/symconf"
      assert(core.mkdir(sym_conf))
      assert(os.execute(("ln -s %q %q"):format(outside, sym_conf .. "/skills")))
      config.dir = function() return sym_conf end
      eq(pcall(skills.save, "x.md", "x"), false, "save refuses symlinked skills dir")
      eq(pcall(skills.remove, "x.md"), false, "remove refuses symlinked skills dir")
      config.dir = function() return conf end
    end
  end, debug.traceback)

  config.dir = orig_dir
  rm(tmp)
  if not ok then error(err, 0) end
end)

-- A skill belongs to the tool groups that teach it: a conversation without them does not see it,
-- and an override of a built-in keeps them.
test("skills: active groups filter the list and survive a user override", function()
  local config = require("teia.config")
  require("teia.service.canvas_tools")
  local skills = require("teia.skills")
  local tools = require("teia.tools")
  local util = require("teia.util")

  local tmp = tmp_root .. "/teia-test-skill-groups-" .. util.random_hex()
  local conf = tmp .. "/conf"
  assert(core.mkdir(conf))
  local orig_dir = config.dir
  config.dir = function() return conf end

  local function by_path(list)
    local set = {}
    for _, s in ipairs(list) do set[s.path] = s end
    return set
  end

  local ok, err = xpcall(function()
    -- Unfiltered: every built-in, each with the groups it carries (nil: always on).
    local all = by_path(skills.list())
    assert(all["widgets/SKILL.md"] and all["sketches/SKILL.md"] and all["pdf/SKILL.md"])
    eq(all["widgets/SKILL.md"].groups[1], "widgets")
    eq(all["sketches/SKILL.md"].groups[1], "sketches")
    eq(all["pdf/SKILL.md"].groups[1], "search")
    eq(all["teia-self/SKILL.md"].groups, nil)

    -- allowed == nil: every group the surface offers; bot-only groups are not offered outside a bot.
    local project = tools.active_groups(nil, false)
    eq(project.bot, nil); eq(project.plans, nil); eq(project.search, true)
    local bot = tools.active_groups(nil, true)
    assert(bot.bot and bot.plans, "a bot gets the bot-only groups")

    -- A conversation that chose only the search group: the widgets skill is not there.
    local filter = tools.choose({ "search" })
    local only_search = tools.active_groups(filter, false)
    eq(only_search.widgets, nil); eq(only_search.sketches, nil); eq(only_search.search, true)
    local seen = by_path(skills.list({ active_groups = only_search }))
    assert(seen["pdf/SKILL.md"], "pdf belongs to search")
    eq(seen["lua/SKILL.md"], nil, "lua is not in search-only conversation")
    eq(seen["widgets/SKILL.md"], nil, "widgets is not in this conversation")
    eq(seen["sketches/SKILL.md"], nil, "sketches is not in this conversation")
    local block = skills.prompt_block({ active_groups = only_search })
    assert(block:find("@skills/pdf/SKILL.md", 1, true), block)
    eq(block:find("@skills/lua/SKILL.md", 1, true), nil, "lua skill is omitted without lua/workflows")
    eq(block:find("@skills/widgets/SKILL.md", 1, true), nil, "the model does not pay for a dropped group")

    local auto_groups = tools.active_groups(tools.choose({ "search", "code", "user" }), false)
    eq(by_path(skills.list({ active_groups = auto_groups }))["lua/SKILL.md"], nil, "auto-like search+code+user excludes lua")
    local lua_groups = tools.active_groups(tools.choose({ "lua" }), false)
    assert(by_path(skills.list({ active_groups = lua_groups }))["lua/SKILL.md"], "lua group includes lua skill")
    local wf_groups = { workflows = true }
    assert(by_path(skills.list({ active_groups = wf_groups }))["lua/SKILL.md"], "workflows group includes lua skill")

    -- An override keeps the built-in's groups: it does not leak into a conversation without them.
    assert(core.mkdir(conf .. "/skills/widgets"))
    util.write_file(conf .. "/skills/widgets/SKILL.md", "---\nname: widgets\ndescription: Mine.\n---\n# Mine\n")
    eq(by_path(skills.list({ active_groups = only_search }))["widgets/SKILL.md"], nil,
      "an override is still the widgets skill")
    local unfiltered = by_path(skills.list())["widgets/SKILL.md"]
    assert(unfiltered and unfiltered.overridden, "the override is listed when unfiltered")
    eq(unfiltered.groups[1], "widgets")
  end, debug.traceback)

  config.dir = orig_dir
  rm_tree(tmp)
  if not ok then error(err, 0) end
end)

test("ui_overrides: validation, round trip, rev, git and links", function()
  local config = require("teia.config")
  local ui_overrides = require("teia.service.ui_overrides")
  local util = require("teia.util")

  local tmp = tmp_root .. "/teia-test-ui-overrides-" .. util.random_hex()
  local conf = tmp .. "/conf"
  assert(core.mkdir(conf))
  local orig_dir = config.dir
  config.dir = function() return conf end

  local ok, err = xpcall(function()
    -- Every refusal the server makes and then some.
    throws("plain names", ui_overrides.write, "../x.js", "x")
    throws("plain names", ui_overrides.write, ".hidden.js", "x")
    throws("plain names", ui_overrides.write, "a/.git/HEAD", "x")
    throws("only text files", ui_overrides.write, "foo.lua", "x")
    throws("only text files", ui_overrides.write, "logo.png", "x")
    throws("sw.js", ui_overrides.write, "sw.js", "x")
    throws("up to", ui_overrides.write, "big.js", ("a"):rep(ui_overrides.MAX_WRITE + 1))
    throws("invalid JSON", ui_overrides.write, "theme.json", "{")
    throws("invalid directory", ui_overrides.list, "../x")

    -- The server reading stays as strict.
    eq(ui_overrides.plain("app.js"), true)
    eq(ui_overrides.plain("vendor/preact.js"), true)
    eq(ui_overrides.plain(".."), false)
    eq(ui_overrides.plain(".git/config"), false)
    eq(ui_overrides.read("app.js") ~= nil, true)
    eq(ui_overrides.read(".git/HEAD"), nil)

    -- A write, a read, its state, the rev and a revert.
    local before = ui_overrides.rev()
    assert(ui_overrides.write("my/extra.js", "export const x = 1;\n"))
    eq(ui_overrides.rev(), before + 1)
    eq(ui_overrides.read("my/extra.js"), "export const x = 1;\n")
    eq(ui_overrides.origin("my/extra.js"), "user")
    eq(ui_overrides.user_content("my/extra.js"), "export const x = 1;\n")
    local shipped = ui_overrides.read("app.js")
    assert(shipped and ui_overrides.origin("app.js") == "shipped")
    ui_overrides.write("app.js", shipped .. "\n// changed\n")
    eq(ui_overrides.origin("app.js"), "overridden")
    local mid = ui_overrides.rev()
    assert(ui_overrides.revert("my/extra.js"))
    eq(ui_overrides.rev(), mid + 1)
    eq(ui_overrides.read("my/extra.js"), nil)
    eq(core.stat(ui_overrides.root() .. "/my"), nil, "empty parent pruned")

    -- list() merges both trees and names the state.
    ui_overrides.write("lib/helpers.js", "export const helper = 1;\n")
    local files, truncated = ui_overrides.list("")
    eq(truncated, false)
    local by = {}
    for _, f in ipairs(files) do by[f.path] = f end
    assert(by["app.js"] and by["app.js"].state == "overridden", "the user copy wins")
    assert(by["index.html"] and by["index.html"].state == "shipped", "a shipped file is listed")
    assert(by["lib/helpers.js"] and by["lib/helpers.js"].state == "user", "a user-only file is listed")
    assert(by["lib/helpers.js"].size == #"export const helper = 1;\n", "the size of the file served, not nil")
    assert(by["app.js"].size > 0, "an overridden file reports the size of the user copy")
    ui_overrides.revert("app.js")

    -- git history: one commit per write, only the file touched.
    if util.which("git") then
      assert(ui_overrides.write("one.js", "1\n"))
      assert(ui_overrides.write("two.js", "2\n"))
      local function git(args)
        local p = io.popen(("git -C %q "):format(ui_overrides.root()) .. args .. (util.is_windows and " 2>NUL" or " 2>/dev/null")) -- cmd.exe has no /dev/null
        local out = p:read("*a"); p:close(); return out
      end
      assert(git("log -1 --format=%s"):find("Interface override: two.js", 1, true))
      eq((git("log -1 --name-only --format="):gsub("%s+$", "")), "two.js", "only the touched file is committed")
      assert(ui_overrides.revert("one.js"))
    end

    -- A link anywhere in the path is refused.
    if not util.is_windows then
      local outside = tmp .. "/outside"
      assert(core.mkdir(outside))
      local keep = config.dir
      -- The config chain itself is a link.
      local conf2 = tmp .. "/conf2"
      assert(core.mkdir(conf2))
      assert(os.execute(("ln -s %q %q"):format(outside, conf2 .. "/runtime")))
      config.dir = function() return conf2 end
      throws("is a link", ui_overrides.write, "x.js", "x")
      -- A parent of the file is a link.
      local conf3 = tmp .. "/conf3"
      assert(core.mkdir(conf3 .. "/runtime/teia/ui"))
      assert(os.execute(("ln -s %q %q"):format(outside, conf3 .. "/runtime/teia/ui/sub")))
      config.dir = function() return conf3 end
      throws("through a link", ui_overrides.write, "sub/x.js", "x")
      -- The file itself is a link, dangling included.
      local conf4 = tmp .. "/conf4"
      assert(core.mkdir(conf4 .. "/runtime/teia/ui"))
      assert(os.execute(("ln -s %q %q"):format(outside .. "/x.js", conf4 .. "/runtime/teia/ui/x.js")))
      config.dir = function() return conf4 end
      throws("through a link", ui_overrides.write, "x.js", "x")
      config.dir = keep
    end
  end, debug.traceback)

  config.dir = orig_dir
  rm_tree(tmp)
  if not ok then error(err, 0) end
end)

test("tools: an opt-in group stays out of Auto and enters when picked", function()
  local tools = require("teia.tools")
  require("teia.service.ui_tools")
  -- Auto leaves the opt-in group out.
  local auto = tools.auto_filter()
  eq(tools.allowed(tools.get("list_ui_files"), auto), false)
  eq(tools.allowed(tools.get("read_file"), auto), true)
  eq(tools.allowed(tools.get("edit_file"), auto), true)
  eq(tools.active_groups(auto, false).editor, nil)
  -- Picked by name, or "all", it is in.
  eq(tools.allowed(tools.get("list_ui_files"), tools.resolve_groups({ "editor" })), true)
  eq(tools.allowed(tools.get("list_ui_files"), nil), true)
  eq(tools.active_groups(tools.resolve_groups({ "editor" }), false).editor, true)
  -- Auto's specs do not carry it.
  local seen = {}
  for _, s in ipairs(tools.specs({ allowed_tools = auto })) do seen[s["function"].name] = true end
  eq(seen.list_ui_files, nil)
  eq(seen.read_file, true)
end)

test("ui editor tools: always ask and refuse under write_prompt_state deny", function()
  local config = require("teia.config")
  local policy = require("teia.policy")
  require("teia.service.ui_tools")
  local tools = require("teia.tools")
  local Turn = require("teia.turn")
  local ui_overrides = require("teia.service.ui_overrides")
  local util = require("teia.util")

  local tmp = tmp_root .. "/teia-test-ui-ask-" .. util.random_hex()
  local conf = tmp .. "/conf"
  assert(core.mkdir(conf))
  local orig_dir = config.dir
  config.dir = function() return conf end

  local ok, err = xpcall(function()
    local asked, allow = 0, true
    local function ctx(pol)
      asked = 0
      return { cwd = tmp, turn = Turn.new(), policy = pol,
        approve = function(_, kind) asked = asked + 1; eq(kind, "interface"); return allow end }
    end
    local function call(name, args, c)
      return tools.call(name, core.json_encode(args), c)
    end

    -- At full, which auto-answers edits and commands, the interface still asks.
    local c = ctx(policy.preset("full"))
    local res, call_ok = call("write_ui_file", { path = "ask-a.js", content = "export const a = 1;\n" }, c)
    eq(call_ok, true); eq(asked, 1)
    assert(res:find("created ask-a.js", 1, true), res)
    asked = 0
    call("edit_ui_file", { path = "ask-a.js", old_text = "a = 1", new_text = "a = 2" }, c)
    eq(asked, 1)
    asked = 0
    call("revert_ui_file", { path = "ask-a.js" }, c)
    eq(asked, 1)

    -- A deny policy refuses before asking.
    c = ctx({ write_prompt_state = "deny" })
    local denied, denied_ok = call("write_ui_file", { path = "ask-b.js", content = "x" }, c)
    eq(denied_ok, false); eq(asked, 0)
    assert(denied:find("denies", 1, true), denied)

    -- A refused approval writes nothing.
    allow = false
    c = ctx(policy.preset("ask"))
    local refused, refused_ok = call("write_ui_file", { path = "ask-c.js", content = "x" }, c)
    eq(refused_ok, false); eq(asked, 1)
    assert(refused:find("did not authorize", 1, true), refused)
    eq(ui_overrides.user_content("ask-c.js"), nil)
  end, debug.traceback)

  config.dir = orig_dir
  rm_tree(tmp)
  if not ok then error(err, 0) end
end)

test("tools_user: list_ui, read_source, remove, and symlink security", function()
  local config = require("teia.config")
  local tools = require("teia.tools")
  local tools_user = require("teia.tools_user")
  local util = require("teia.util")

  local tmp = tmp_root .. "/teia-test-tools-" .. util.random_hex()
  local conf = tmp .. "/conf"
  local outside = tmp .. "/outside"
  assert(core.mkdir(conf .. "/tools/my_tool"))
  assert(core.mkdir(outside))
  local orig_dir = config.dir
  config.dir = function() return conf end

  local function rm(p)
    for _, e in ipairs(core.scandir(p) or {}) do
      if e.type == "dir" then rm(p .. "/" .. e.name) else os.remove(p .. "/" .. e.name) end
    end
    os.remove(p)
  end

  local ok, err = xpcall(function()
    local marker = tmp .. "/executed.txt"
    util.write_file(conf .. "/tools/my_tool/tool.json", core.json_encode({
      description = "Sample user tool",
      parameters = { q = { type = "string", description = "query" } },
      required = { "q" },
    }))
    util.write_file(conf .. "/tools/my_tool/run.lua", ("io.open(%q, 'w'):write('ran')\nreturn args.q\n"):format(marker))
    util.write_file(conf .. "/tools/my_tool/test.lua", ("io.open(%q, 'w'):write('ran')\nassert(tool({q='a'})=='a')\n"):format(marker))

    tools_user.load_all(function(w) error("unexpected warn: " .. w) end)
    assert(tools.get("my_tool") and tools.get("my_tool").user, "tool loaded")
    eq(core.stat(marker), nil, "load_all must not execute run.lua/test.lua")

    local listed = tools_user.list_ui()
    eq(#listed, 1)
    eq(listed[1].name, "my_tool")
    eq(listed[1].description, "Sample user tool")
    eq(listed[1].parameters.q.type, "string")

    local src = tools_user.read_source("my_tool")
    eq(src.name, "my_tool")
    assert(src.tool_json:find("Sample user tool", 1, true))
    assert(src.run_lua:find("return args.q", 1, true))
    assert(src.test_lua:find("assert%(tool"))
    eq(core.stat(marker), nil, "read_source/list_ui must never execute run.lua/test.lua")

    -- Security: traversal, missing, symlinks
    util.write_file(outside .. "/secret.lua", "return 'secret'\n")
    local bad_tools = { "../x", "a/b", ".git", "missing" }
    if not util.is_windows then
      assert(os.execute(("ln -s %q %q"):format(outside, conf .. "/tools/sym_tool")))
      assert(core.mkdir(conf .. "/tools/bad_file_tool"))
      assert(os.execute(("ln -s %q %q"):format(outside .. "/secret.lua", conf .. "/tools/bad_file_tool/run.lua")))
      bad_tools[#bad_tools + 1] = "sym_tool"
      bad_tools[#bad_tools + 1] = "bad_file_tool"
    end
    for _, bad in ipairs(bad_tools) do
      eq(pcall(tools_user.read_source, bad), false, "read_source refuses: " .. bad)
      eq(pcall(tools_user.remove, bad), false, "remove refuses: " .. bad)
    end

    local rm_res = tools_user.remove("my_tool")
    eq(rm_res.ok, true)
    eq(core.stat(conf .. "/tools/my_tool"), nil)
    eq(tools.get("my_tool"), nil, "remove unregisters loaded user tool")
    eq(#tools_user.list_ui(), 0)
  end, debug.traceback)

  tools.unregister("my_tool")
  config.dir = orig_dir
  rm(tmp)
  if not ok then error(err, 0) end
end)

test("outline: extract and format across languages", function()
  local outline = require("teia.outline")

  local lua_src = table.concat({
    "-- comment",
    "local function helper(a, b)",
    "  return a + b",
    "end",
    "function M.run(ctx)",
    "end",
    "M.extra = function(x)",
    "end",
  }, "\n")
  local r_lua = outline.extract(lua_src, "mod.lua")
  eq(r_lua.total_lines, 8)
  eq(r_lua.truncated, false)
  eq(#r_lua.symbols, 3)
  eq(r_lua.symbols[1].line, 2); eq(r_lua.symbols[1].kind, "fn"); eq(r_lua.symbols[1].sig, "local function helper(a, b)")
  eq(r_lua.symbols[2].line, 5); eq(r_lua.symbols[2].sig, "function M.run(ctx)")
  eq(r_lua.symbols[3].line, 7); eq(r_lua.symbols[3].sig, "M.extra = function(x)")
  eq(r_lua.symbols[1].name, "helper"); eq(r_lua.symbols[2].name, "M.run"); eq(r_lua.symbols[3].name, "M.extra")
  local fmt = outline.format(r_lua)
  assert(fmt:find("^8 lines, 3 symbols:\nL2  fn  local function helper%(a, b%)\nL5  fn  function M%.run%(ctx%)"))

  local js_src = table.concat({
    "export default async function initApp(cfg) {",
    "export class Store {",
    "export const load = async (id: string): Promise<void> => {",
    "const notFn = (1 + 2);",
    "export interface Config {",
    "type Item = string | number;",
  }, "\n")
  local r_js = outline.extract(js_src, "app.tsx")
  eq(#r_js.symbols, 5)
  eq(r_js.symbols[1].kind, "fn"); eq(r_js.symbols[1].line, 1)
  eq(r_js.symbols[2].kind, "class"); eq(r_js.symbols[2].line, 2)
  eq(r_js.symbols[3].kind, "fn"); eq(r_js.symbols[3].line, 3)
  eq(r_js.symbols[4].kind, "interface"); eq(r_js.symbols[4].line, 5)
  eq(r_js.symbols[5].kind, "type"); eq(r_js.symbols[5].line, 6)

  local py_src = "class Worker:\n    async def run(self, x):\n        pass\ndef top():\n    return 1\n"
  local r_py = outline.extract(py_src, "w.py")
  eq(#r_py.symbols, 3)
  eq(r_py.symbols[1].kind, "class"); eq(r_py.symbols[1].line, 1)
  eq(r_py.symbols[2].kind, "fn"); eq(r_py.symbols[2].line, 2)
  eq(r_py.symbols[3].kind, "fn"); eq(r_py.symbols[3].line, 4)

  local rs_src = table.concat({
    "pub(crate) async fn serve() {",
    "pub struct Server {",
    "enum Mode { Fast, Safe }",
    "pub trait Handler {",
    "impl Server {",
    "mod internal;",
  }, "\n")
  local r_rs = outline.extract(rs_src, "lib.rs")
  eq(#r_rs.symbols, 6)
  eq(r_rs.symbols[1].kind, "fn")
  eq(r_rs.symbols[2].kind, "struct")
  eq(r_rs.symbols[3].kind, "enum")
  eq(r_rs.symbols[4].kind, "trait")
  eq(r_rs.symbols[5].kind, "impl")
  eq(r_rs.symbols[6].kind, "mod")

  local c_src = table.concat({
    "#define MAX_LEN 64",
    "typedef struct Node {",
    "    int val;",
    "} Node;",
    "struct Forward;",
    "static int helper(int x);",
    "int main(int argc, char **argv) {",
    "    if (argc > 1) {",
    "        for (int i = 0; i < argc; i++) {",
    "        }",
    "    }",
    "    return 0;",
    "}",
  }, "\n")
  local r_c = outline.extract(c_src, "main.c")
  eq(#r_c.symbols, 3)
  eq(r_c.symbols[1].kind, "macro"); eq(r_c.symbols[1].line, 1)
  eq(r_c.symbols[2].kind, "struct"); eq(r_c.symbols[2].line, 2)
  eq(r_c.symbols[3].kind, "fn"); eq(r_c.symbols[3].line, 7)

  local md_src = table.concat({
    "# Title",
    "```bash",
    "# comment inside fence",
    "## not a heading",
    "```",
    "#### Details",
    "##### Too Deep",
  }, "\n")
  local r_md = outline.extract(md_src, "README.md")
  eq(#r_md.symbols, 2)
  eq(r_md.symbols[1].line, 1); eq(r_md.symbols[1].kind, "h1")
  eq(r_md.symbols[2].line, 6); eq(r_md.symbols[2].kind, "h4")

  local empty_res = outline.extract("plain text\nonly\n", "notes.txt")
  eq(outline.format(empty_res), "2 lines, no structural symbols found")

  local many = {}
  for i = 1, 210 do many[i] = ("local function f%d() end"):format(i) end
  local r_many = outline.extract(table.concat(many, "\n"), ".lua")
  eq(r_many.total_lines, 210)
  eq(#r_many.symbols, 200)
  eq(r_many.truncated, true)
end)

test("outline_file tool: valid file, binary, @skills, and outside-project refusal", function()
  local tools = require("teia.tools")
  local util = require("teia.util")
  require("teia.tools_fs")

  local tmp = tmp_root .. "/teia-test-outline-" .. util.random_hex()
  local proj = tmp .. "/proj"
  local outside = tmp .. "/outside"
  assert(core.mkdir(tmp))
  assert(core.mkdir(proj))
  assert(core.mkdir(outside))

  local function rm(p)
    for _, e in ipairs(core.scandir(p) or {}) do
      if e.type == "dir" then rm(p .. "/" .. e.name) else os.remove(p .. "/" .. e.name) end
    end
    os.remove(p)
  end

  local ok, err = xpcall(function()
    util.write_file(proj .. "/sample.go", "package main\ntype Config struct {\n}\nfunc run() {\n}\n")
    util.write_file(proj .. "/bin.dat", "abc\0def")
    util.write_file(outside .. "/secret.lua", "function leak() end\n")

    local deny_ctx = { cwd = proj, turn = Turn.new(), approve = function() return false end }
    local out, call_ok = tools.call("outline_file", core.json_encode({ path = "sample.go" }), deny_ctx)
    eq(call_ok, true)
    assert(out:find("5 lines, 2 symbols:", 1, true), out)
    assert(out:find("L2  struct  type Config struct", 1, true), out)
    assert(out:find("L4  fn  func run()", 1, true), out)

    local o_out, o_ok = tools.call("outline_file", core.json_encode({ path = outside .. "/secret.lua" }), deny_ctx)
    eq(o_ok, false)
    assert(o_out:find("did not authorize", 1, true), o_out)

    local s_out, s_ok = tools.call("outline_file", core.json_encode({ path = "@skills/planning/SKILL.md" }), deny_ctx)
    eq(s_ok, false)
    assert(s_out:find("@skills/", 1, true), s_out)

    local b_out, b_ok = tools.call("outline_file", core.json_encode({ path = "bin.dat" }), deny_ctx)
    eq(b_ok, false)
    assert(b_out:find("binary", 1, true), b_out)
  end, debug.traceback)

  rm(tmp)
  if not ok then error(err, 0) end
end)

test("agent.prune_messages: non-destructive pruning of old large tool outputs", function()
  local agent = require("teia.agent")
  local orig = {}
  local big1 = ("A"):rep(1500)
  local small_old = "short old output"
  orig[1] = { role = "user", content = "start" }
  orig[2] = { role = "assistant", tool_calls = { { id = "t1" }, { id = "t2" } } }
  orig[3] = { role = "tool", tool_call_id = "t1", content = big1 }
  orig[4] = { role = "tool", tool_call_id = "t2", content = small_old }
  for i = 1, 6 do
    orig[#orig + 1] = { role = "tool", tool_call_id = "r" .. i, content = ("R%d:"):format(i) .. ("x"):rep(1500) }
  end

  local pruned = agent.prune_messages(orig)
  eq(#pruned, #orig)
  -- Original table and messages must remain untouched
  eq(orig[3].content, big1)
  eq(orig[4].content, small_old)
  -- Old oversized tool output is pruned while preserving role and tool_call_id
  eq(pruned[3].role, "tool")
  eq(pruned[3].tool_call_id, "t1")
  assert(pruned[3].content:find("^%[pruned old tool output: 1500 bytes; preview: A+%.%.%.%]$"), pruned[3].content)
  -- Small old tool output is untouched
  eq(pruned[4].content, small_old)
  -- Last 6 tool outputs remain intact
  for i = 5, 10 do
    eq(pruned[i].content, orig[i].content)
  end
  -- With the call known, the marker says what was read.
  orig[2] = { role = "assistant", tool_calls = { { id = "t1", type = "function",
    ["function"] = { name = "read_file", arguments = '{"path":"big.txt","offset":20}' } } } }
  eq(agent.prune_messages(orig)[3].content, "[pruned: read_file big.txt offset=20; 1500 bytes]")
end)

test("search.build_fts_query: sanitizes operators and punctuation", function()
  local search = require("teia.search")
  local and_q, or_q = search.build_fts_query("foo-bar: (baz) NOT *")
  eq(and_q, '"foo" AND "bar" AND "baz" AND "NOT"')
  eq(or_q, '"foo" OR "bar" OR "baz" OR "NOT"')

  local q1, q1_or = search.build_fts_query('alpha "NEAR/2" + AND OR')
  eq(q1, '"alpha" AND "NEAR" AND "AND" AND "OR"')
  eq(q1_or, '"alpha" OR "NEAR" OR "AND" OR "OR"')

  local single, single_or = search.build_fts_query("x single !")
  eq(single, '"single"')
  eq(single_or, nil)

  eq(search.build_fts_query("a b !@#"), nil)
  eq(search.build_fts_query(""), nil)
  eq(search.build_fts_query(nil), nil)

  local many = search.build_fts_query("t1 t2 t3 t4 t5 t6 t7 t8 t9 t10 t11 t12 t13 t14")
  local count_terms = 0
  for _ in many:gmatch('"%w+"') do count_terms = count_terms + 1 end
  eq(count_terms, 12)
end)

test("search.search_roots: ranking, chunking, filters, symlinks, and cache", function()
  local search = require("teia.search")
  local util = require("teia.util")
  search.clear_cache()

  local tmp = tmp_root .. "/teia-test-search-" .. util.random_hex()
  local root1, root2, outside = tmp .. "/r1", tmp .. "/r2", tmp .. "/outside"
  assert(core.mkdir(root1 .. "/src"))
  assert(core.mkdir(root1 .. "/.git"))
  assert(core.mkdir(root1 .. "/node_modules/pkg"))
  assert(core.mkdir(root2))
  assert(core.mkdir(outside))

  local function rm(p)
    for _, e in ipairs(core.scandir(p) or {}) do
      if e.type == "dir" then rm(p .. "/" .. e.name) else os.remove(p .. "/" .. e.name) end
    end
    os.remove(p)
  end

  local ok, err = xpcall(function()
    -- Markdown with fenced code block and distinct heading sections
    local md = {
      "# Overview",
      "Intro paragraph.",
      "```lua",
      "# fake heading inside fence",
      "local ignore_me = true",
      "```",
      "## OAuth Session Exchange",
      "Token exchange exchanges an authorization code for oauth access tokens.",
      "OAuth token refresh and session rotation happen here.",
      "## Other Section",
      "Unrelated notes about builds.",
    }
    util.write_file(root1 .. "/guide.md", table.concat(md, "\n") .. "\n")

    -- Lua file > 50 lines to verify 50-line chunking with 10-line overlap
    local lua_lines = {}
    for i = 1, 65 do lua_lines[i] = ("local line_%d = %d"):format(i, i) end
    lua_lines[55] = "-- secondary oauth helper"
    util.write_file(root1 .. "/src/auth.lua", table.concat(lua_lines, "\n") .. "\n")

    -- Skipped entries: .git, node_modules, dotfile, binary, oversized, outside symlinks
    util.write_file(root1 .. "/.git/HEAD", "oauth token secret\n")
    util.write_file(root1 .. "/node_modules/pkg/index.js", "oauth token noise\n")
    util.write_file(root1 .. "/.hidden.md", "oauth token hidden\n")
    util.write_file(root1 .. "/bin.dat", "oauth\0binary\0payload")
    util.write_file(root1 .. "/huge.txt", ("oauth token\n"):rep(30000))
    util.write_file(outside .. "/secret.lua", "oauth token outside leak\n")
    if not util.is_windows then
      assert(os.execute(("ln -s %q %q"):format(outside .. "/secret.lua", root1 .. "/leak.lua")))
      assert(os.execute(("ln -s %q %q"):format(outside, root1 .. "/leak_dir")))
    end

    -- Second root for multi-root prefixing and OR fallback
    util.write_file(root2 .. "/notes.md", "# Session\nFallback hit for session only.\n")

    -- Long markdown section (> 80 lines) sub-splits into ~60-line windows
    local long_md = { "# Long Guide" }
    for i = 2, 95 do long_md[i] = ("Detail line %d"):format(i) end
    long_md[75] = "Detail line 75 LongSectionZirconia"
    util.write_file(root1 .. "/long.md", table.concat(long_md, "\n") .. "\n")

    local hits = search.search_roots({ { name = "proj", path = root1 } }, "oauth-token: (exchange) NOT *")
    assert(#hits >= 1, "expected at least 1 hit")
    eq(hits[1].path, "guide.md")
    eq(hits[1].start_line, 7)
    eq(hits[1].end_line, 9)
    assert(hits[1].snippet:find("»", 1, true), hits[1].snippet)
    for _, h in ipairs(hits) do
      assert(not h.path:find(".git", 1, true), h.path)
      assert(not h.path:find("node_modules", 1, true), h.path)
      assert(not h.path:find("hidden", 1, true), h.path)
      assert(not h.path:find("bin.dat", 1, true), h.path)
      assert(not h.path:find("huge.txt", 1, true), h.path)
      assert(not h.path:find("leak", 1, true), h.path)
    end

    local lua_hits = search.search_roots({ { name = "proj", path = root1 } }, "secondary oauth helper")
    assert(#lua_hits >= 1)
    eq(lua_hits[1].path, "src/auth.lua")
    eq(lua_hits[1].start_line, 41)
    eq(lua_hits[1].end_line, 65)

    local long_hits = search.search_roots({ { name = "proj", path = root1 } }, "LongSectionZirconia")
    eq(#long_hits, 1)
    eq(long_hits[1].path, "long.md")
    eq(long_hits[1].start_line, 61)
    eq(long_hits[1].end_line, 95)

    local multi = search.search_roots({
      { name = "alpha", path = root1 },
      { name = "beta", path = root2 },
    }, "oauth session", { limit = 10 })
    assert(#multi >= 2)
    eq(multi[1].path, "alpha/guide.md")
    local saw_beta = false
    for _, h in ipairs(multi) do if h.path == "beta/notes.md" then saw_beta = true end end
    assert(saw_beta, "expected OR fallback hit from beta/notes.md")

    -- Cache refresh picks up new files
    util.write_file(root1 .. "/fresh.md", "# BrandNew\nUniqueZirconiaMarker here.\n")
    eq(#search.search_roots({ { name = "proj", path = root1 } }, "UniqueZirconiaMarker"), 0)
    local refreshed = search.search_roots({ { name = "proj", path = root1 } }, "UniqueZirconiaMarker", { refresh = true })
    eq(#refreshed, 1)
    eq(refreshed[1].path, "fresh.md")

    local formatted = search.format(hits, "oauth exchange")
    assert(formatted:find("1. guide.md:7-9\n   ", 1, true), formatted)
    eq(search.format({}, "nothing"), "no matches for nothing")
  end, debug.traceback)

  search.clear_cache()
  rm(tmp)
  if not ok then error(err, 0) end
end)

test("search.search_roots: incremental mtime/size indexing reuses unchanged files and updates/deletes", function()
  local search = require("teia.search")
  local util = require("teia.util")
  search.clear_cache()

  local tmp = tmp_root .. "/teia-test-search-inc-" .. util.random_hex()
  assert(core.mkdir(tmp))
  local function rm(p)
    for _, e in ipairs(core.scandir(p) or {}) do
      if e.type == "dir" then rm(p .. "/" .. e.name) else os.remove(p .. "/" .. e.name) end
    end
    os.remove(p)
  end
  local ok, err = xpcall(function()
    util.write_file(tmp .. "/keep.lua", "local function KeepTokenAlpha() return 1 end\n")
    util.write_file(tmp .. "/edit.lua", "local function EditTokenBefore() return 2 end\n")
    util.write_file(tmp .. "/drop.lua", "local function DropTokenGone() return 3 end\n")

    local h1, s1 = search.search_roots({ { path = tmp } }, "KeepTokenAlpha")
    eq(#h1, 1); eq(s1.files, 3); eq(s1.chunks, 3)

    -- Refresh when nothing changed: should not re-read unchanged files.
    local orig_read = util.read_file
    local reads = 0
    util.read_file = function(...)
      reads = reads + 1
      return orig_read(...)
    end
    local ok_ref, err_ref = xpcall(function()
      local h2, s2 = search.search_roots({ { path = tmp } }, "KeepTokenAlpha", { refresh = true })
      eq(#h2, 1); eq(s2.files, 3); eq(s2.chunks, 3)
      eq(reads, 0)
    end, debug.traceback)
    util.read_file = orig_read
    if not ok_ref then error(err_ref, 0) end

    -- Modify edit.lua, add add.lua, delete drop.lua; keep.lua should remain untouched.
    util.write_file(tmp .. "/edit.lua", "local function EditTokenAfter() return 22 end\nlocal function ExtraEdit() return 23 end\n")
    util.write_file(tmp .. "/add.lua", "local function AddedTokenNew() return 4 end\n")
    assert(os.remove(tmp .. "/drop.lua"))

    local h_old = search.search_roots({ { path = tmp } }, "EditTokenBefore", { refresh = true })
    eq(#h_old, 0)
    local h_new = search.search_roots({ { path = tmp } }, "EditTokenAfter")
    eq(#h_new, 1); eq(h_new[1].path, "edit.lua")
    local h_add = search.search_roots({ { path = tmp } }, "AddedTokenNew")
    eq(#h_add, 1); eq(h_add[1].path, "add.lua")
    local h_drop = search.search_roots({ { path = tmp } }, "DropTokenGone")
    eq(#h_drop, 0)
    local h_keep, s_keep = search.search_roots({ { path = tmp } }, "KeepTokenAlpha")
    eq(#h_keep, 1); eq(h_keep[1].path, "keep.lua"); eq(s_keep.files, 3)

    -- Concurrent refresh across >= 70 files (yields mid-update) must not collide on BEGIN/COMMIT.
    local future = require("teia.future")
    for i = 1, 70 do
      util.write_file(tmp .. ("/pad_%03d.lua"):format(i), ("local function PadFn%d() return %d end\n"):format(i, i))
    end
    local f1 = future.go(function()
      return search.search_roots({ { path = tmp } }, "PadFn65", { refresh = true })
    end)
    local f2 = future.go(function()
      return search.search_roots({ { path = tmp } }, "PadFn70", { refresh = true })
    end)
    local v1 = future.wait(f1)
    local v2 = future.wait(f2)
    assert(v1[1], tostring(v1[2]))
    assert(v2[1], tostring(v2[2]))
    eq(#v1[2], 1); eq(#v2[2], 1)
  end, debug.traceback)

  search.clear_cache()
  rm(tmp)
  if not ok then error(err, 0) end
end)

test("search_knowledge tool: project and bot scopes and confinement", function()
  local bots = require("teia.bots")
  local config = require("teia.config")
  local search = require("teia.search")
  local tools = require("teia.tools")
  local util = require("teia.util")
  require("teia.tools_search")
  search.clear_cache()

  local tmp = tmp_root .. "/teia-test-search-tool-" .. util.random_hex()
  local proj, outside = tmp .. "/proj", tmp .. "/outside"
  assert(core.mkdir(tmp .. "/conf"))
  assert(core.mkdir(proj))
  assert(core.mkdir(outside))
  local orig_dir = config.dir
  config.dir = function() return tmp .. "/conf" end

  local function rm(p)
    for _, e in ipairs(core.scandir(p) or {}) do
      if e.type == "dir" then rm(p .. "/" .. e.name) else os.remove(p .. "/" .. e.name) end
    end
    os.remove(p)
  end

  local ok, err = xpcall(function()
    util.write_file(proj .. "/engine.lua", "local function calibrate_flux() return 42 end\n")
    util.write_file(outside .. "/secret.md", "# Secret\ncalibrate_flux outside_leak_token\n")

    local proj_ctx = { cwd = proj, turn = Turn.new(), approve = function() return false end }
    local p_out, p_ok = tools.call("search_knowledge", core.json_encode({ query = "calibrate_flux", scope = "code" }), proj_ctx)
    eq(p_ok, true)
    assert(p_out:find("engine.lua:1-1", 1, true), p_out)
    assert(not p_out:find("outside_leak_token", 1, true), p_out)

    local bad_out, bad_ok = tools.call("search_knowledge", core.json_encode({ query = "calibrate_flux", scope = "bot" }), proj_ctx)
    eq(bad_ok, false)
    assert(bad_out:find("only available in bot conversations", 1, true), bad_out)

    local ws = store.workspaces()[1].id
    local bid = bots.create(ws, "SearchBot")
    local bot = store.bot(bid)
    local bdir = bots.dir(bot)
    assert(core.mkdir(bdir .. "/docs"))
    assert(core.mkdir(bdir .. "/history"))
    assert(core.mkdir(bdir .. "/skills/custom"))
    util.write_file(bdir .. "/memory.md", "- Remember calibrate_flux baseline 42\n")
    util.write_file(bdir .. "/docs/arch.md", "# Flux Architecture\nDesign notes for calibrate_flux.\n")
    util.write_file(bdir .. "/history/2026-01.md", "## Archived\nHistorical calibrate_flux incident.\n")
    util.write_file(bdir .. "/skills/custom/SKILL.md", "# Calibration\nSteps for calibrate_flux.\n")
    -- Symlink escaping bots.dir(bot) must be refused/skipped
    if not util.is_windows then
      assert(os.execute(("ln -s %q %q"):format(outside .. "/secret.md", bdir .. "/docs/escape.md")))
    end

    local real_proj = assert(core.realpath(proj))
    local pid = store.add_project(real_proj)
    store.place_project(pid, ws)
    store.link_bot(bid, pid, true)

    local bot_ctx = {
      bot = bot,
      home = bdir,
      roots = function() return bots.roots(bot) end,
      turn = Turn.new(),
      approve = function() return false end,
    }

    local b_out, b_ok = tools.call("search_knowledge", core.json_encode({ query = "calibrate_flux", scope = "bot" }), bot_ctx)
    eq(b_ok, true)
    assert(b_out:find("@me/docs/arch.md", 1, true), b_out)
    assert(b_out:find("@me/history/2026-01.md", 1, true), b_out)
    assert(not b_out:find("engine.lua", 1, true), b_out)
    assert(not b_out:find("escape.md", 1, true), b_out)
    assert(not b_out:find("outside_leak_token", 1, true), b_out)

    local a_out, a_ok = tools.call("search_knowledge", core.json_encode({ query = "calibrate_flux", scope = "all", limit = 10 }), bot_ctx)
    eq(a_ok, true)
    assert(a_out:find("engine.lua", 1, true), a_out)
    assert(a_out:find("@me/docs/arch.md", 1, true), a_out)
    assert(a_out:find("@me/history/2026-01.md", 1, true), a_out)
    assert(not a_out:find("outside_leak_token", 1, true), a_out)

    local c_out, c_ok = tools.call("search_knowledge", core.json_encode({ query = "calibrate_flux", scope = "code" }), bot_ctx)
    eq(c_ok, true)
    assert(c_out:find("engine.lua", 1, true), c_out)
    assert(not c_out:find("@me/", 1, true), c_out)

    -- A bot has no ctx.cwd: symbols and map come from its connected projects.
    local y_out, y_ok = tools.call("search_knowledge", core.json_encode({ query = "calibrate_flux", scope = "symbols" }), bot_ctx)
    eq(y_ok, true)
    assert(y_out:find("engine.lua:1 (fn) calibrate_flux", 1, true), y_out)
    local m_out, m_ok = tools.call("search_knowledge", core.json_encode({ scope = "map" }), bot_ctx)
    eq(m_ok, true)
    assert(m_out:find("engine.lua (1 lines): calibrate_flux:1", 1, true), m_out)
  end, debug.traceback)

  search.clear_cache()
  config.dir = orig_dir
  rm(tmp)
  if not ok then error(err, 0) end
end)

test("search: chunks are labelled by symbol and a capped index says so", function()
  local search = require("teia.search")
  local tools = require("teia.tools")
  require("teia.tools_search")
  local tmp = tmp_root .. "/teia-test-search-cap-" .. util.random_hex()
  assert(core.mkdir(tmp))
  local orig = {}
  for k, v in pairs(search.LIMITS) do orig[k] = v end
  local function ask()
    search.clear_cache()
    local out, ok = tools.call("search_knowledge", core.json_encode({ query = "zirconium_flux", scope = "code" }),
      { cwd = tmp, turn = require("teia.turn").new(), approve = function() return false end })
    eq(ok, true)
    return out
  end
  local ok, err = xpcall(function()
    -- Each function is long enough to be a chunk of its own.
    local pad = ("  -- padding\n"):rep(55)
    util.write_file(tmp .. "/a.lua", "local function first_one()\n" .. pad .. "end\n"
      .. "local function second_one()\n  return 'zirconium_flux'\nend\n")
    local whole = ask()
    assert(whole:find("(second_one)", 1, true), whole)
    assert(not whole:find("not indexed", 1, true), whole)

    util.write_file(tmp .. "/b.lua", "return 1\n")
    search.LIMITS.files = 1
    local capped = ask()
    assert(capped:find("(second_one)", 1, true), capped)
    assert(capped:find("[the index stopped at 1 files", 1, true), capped)

    search.LIMITS.files, search.LIMITS.file_bytes = orig.files, 64
    local big = ask()
    assert(big:find("no matches for zirconium_flux\n[1 file over", 1, true), big)
  end, debug.traceback)
  for k, v in pairs(orig) do search.LIMITS[k] = v end
  search.clear_cache()
  rm_tree(tmp)
  if not ok then error(err, 0) end
end)

test("symbols: search ranks names, skips secrets; map keeps its budget and limits", function()
  local symbols = require("teia.symbols")
  local tools = require("teia.tools")
  require("teia.tools_search")
  local tmp = tmp_root .. "/teia-test-symbols-" .. util.random_hex()
  assert(core.mkdir(tmp)); assert(core.mkdir(tmp .. "/lib"))
  local orig = {}
  for k, v in pairs(symbols.LIMITS) do orig[k] = v end
  local ok, err = xpcall(function()
    util.write_file(tmp .. "/a.lua", "local function load_all_flux()\nend\nlocal function flux_reset()\nend\n")
    util.write_file(tmp .. "/lib/b.lua", "local function flux()\nend\n")
    util.write_file(tmp .. "/secrets.lua", "local function flux_token()\nend\n")
    util.write_file(tmp .. "/credentials.py", "def flux_password():\n    pass\n")
    local roots = { { name = "project", path = tmp } }
    symbols.clear_cache()

    local names = {}
    for i, h in ipairs(symbols.search(roots, "flux")) do names[i] = h.path .. ":" .. h.name end
    -- Exact name, then prefix, then substring.
    eq(table.concat(names, " "), "lib/b.lua:flux a.lua:flux_reset a.lua:load_all_flux")

    local map = symbols.map(roots, 4000)
    eq(map, "a.lua (4 lines): load_all_flux:1, flux_reset:3\nlib/b.lua (2 lines): flux:1")
    symbols.clear_cache()
    eq(symbols.map(roots, 4000), map)
    eq(symbols.map(roots, 4000, { path = "lib/" }), "lib/b.lua (2 lines): flux:1")
    local small = symbols.map(roots, #map - 1)
    assert(#small <= #map - 1, small)
    assert(small:find("[map cut: ", 1, true), small)
    eq(symbols.map(roots, #map - 1), small)

    local ctx = { cwd = tmp, turn = require("teia.turn").new(), approve = function() return false end }
    local function call(args) return tools.call("search_knowledge", core.json_encode(args), ctx) end
    local out, call_ok = call({ query = "flux_reset", scope = "symbols" })
    eq(call_ok, true)
    assert(out:find("1. a.lua:3 (fn) flux_reset", 1, true), out)
    assert(not out:find("not indexed", 1, true), out)
    out, call_ok = call({ scope = "map" })
    eq(call_ok, true); eq(out, map)
    out, call_ok = call({ scope = "symbols" })
    eq(call_ok, false); assert(out:find("query is empty", 1, true), out)
    out, call_ok = call({ query = "flux", scope = "nope" })
    eq(call_ok, false); assert(out:find("scope must be one of", 1, true), out)

    symbols.LIMITS.files = 1
    symbols.clear_cache()
    eq(symbols.index(tmp).truncated, true)
    local note = "[the index stopped at 1 files / 8 MB; some files were not indexed — search_text scans the whole tree]"
    out = call({ scope = "map" })
    eq(out, "a.lua (4 lines): load_all_flux:1, flux_reset:3\n" .. note)
    local tight = symbols.map(roots, #note + 20)
    assert(#tight <= #note + 20 and tight:sub(-#note) == note, tight)
    -- A path that was never read is not reported as having no symbols without saying so.
    eq(call({ scope = "map", path = "lib" }), "no symbols found under lib\n" .. note)
    out = call({ query = "flux_reset", scope = "symbols" })
    assert(out:find("1. a.lua:3 (fn) flux_reset", 1, true), out)
    assert(out:find("\n[the index stopped at 1 files", 1, true), out)
    out = call({ query = "absent_name", scope = "symbols" })
    assert(out:find("no symbols matching absent_name\n[the index stopped at 1 files", 1, true), out)

    symbols.LIMITS.files, symbols.LIMITS.file_bytes = orig.files, 40
    symbols.clear_cache()
    eq(symbols.index(tmp).skipped_big, 1)
    local big = "[1 file over 0 KB were not indexed]"
    eq(call({ scope = "map" }), "lib/b.lua (2 lines): flux:1\n" .. big)
    local bounded = symbols.map(roots, #big + 10)
    assert(#bounded <= #big + 10 and bounded:sub(-#big) == big, bounded)
    -- Both notes apply: truncation first.
    util.write_file(tmp .. "/lib/c.lua", "local function c()\nend\n")
    symbols.LIMITS.files = 1
    symbols.clear_cache()
    eq(call({ scope = "map" }), "lib/b.lua (2 lines): flux:1\n" .. note .. "\n" .. big)
    assert(os.remove(tmp .. "/lib/c.lua"))
    symbols.LIMITS.files = orig.files
    symbols.clear_cache()
    out = call({ query = "flux_reset", scope = "symbols" })
    assert(out:find("no symbols matching flux_reset\n[1 file over", 1, true), out)
  end, debug.traceback)
  for k, v in pairs(orig) do symbols.LIMITS[k] = v end
  symbols.clear_cache()
  rm_tree(tmp)
  if not ok then error(err, 0) end
end)

test("voice: base64_decode and pick_model priority", function()
  local voice = require("teia.service.voice")
  local util = require("teia.util")

  eq(util.base64_decode(""), "")
  eq(util.base64_decode("Zg=="), "f")
  eq(util.base64_decode("Zm8="), "fo")
  eq(util.base64_decode("Zm9v"), "foo")
  eq(util.base64_decode("SGVsbG8sIHdvcmxkIQ=="), "Hello, world!")
  local bin = string.char(0, 1, 127, 128, 254, 255)
  eq(util.base64_decode("AAF/gP7/"), bin)
  for _, bad in ipairs({ "a", "abc", "ab=c", "a===", "====", "ab==cd==", "a!cd", "ab c" }) do
    throws("invalid base64", util.base64_decode, bad)
  end
  throws("invalid base64", util.base64_decode, 123)

  local tmp = tmp_root .. "/teia-test-voice-" .. util.random_hex()
  local d1, d2 = tmp .. "/d1", tmp .. "/d2"
  assert(core.mkdir(tmp))
  assert(core.mkdir(d1))
  assert(core.mkdir(d2))
  local function rm(p)
    for _, e in ipairs(core.scandir(p) or {}) do
      if e.type == "dir" then rm(p .. "/" .. e.name) else os.remove(p .. "/" .. e.name) end
    end
    os.remove(p)
  end
  local ok, err = xpcall(function()
    util.write_file(d1 .. "/ggml-silero-v5.1.2.bin", "vad")
    util.write_file(d1 .. "/ggml-vad-en.bin", "vad")
    util.write_file(d1 .. "/for-tests-ggml-large.bin", "test")
    eq(voice.pick_model({ d1 }), nil)

    util.write_file(d1 .. "/ggml-tiny.bin", "t")
    eq(voice.pick_model({ d1 }), d1 .. "/ggml-tiny.bin")
    util.write_file(d1 .. "/ggml-large-v3.bin", "l")
    eq(voice.pick_model({ d1, d2 }), d1 .. "/ggml-large-v3.bin")
    util.write_file(d2 .. "/ggml-medium.bin", "m")
    eq(voice.pick_model({ d1, d2 }), d2 .. "/ggml-medium.bin")
    util.write_file(d2 .. "/ggml-large-v3-turbo-q5_0.bin", "q5")
    eq(voice.pick_model({ d1, d2 }), d2 .. "/ggml-large-v3-turbo-q5_0.bin")
    util.write_file(d2 .. "/ggml-base.bin", "b")
    eq(voice.pick_model({ d1, d2 }), d2 .. "/ggml-base.bin")
    util.write_file(d1 .. "/ggml-base-q5_1.bin", "bq5")
    eq(voice.pick_model({ d1, d2 }), d1 .. "/ggml-base-q5_1.bin")
    util.write_file(d1 .. "/ggml-small.bin", "s")
    eq(voice.pick_model({ d1, d2 }), d1 .. "/ggml-small.bin")
    util.write_file(d2 .. "/ggml-small-q5_1.bin", "sq5")
    eq(voice.pick_model({ d1, d2 }), d2 .. "/ggml-small-q5_1.bin")
  end, debug.traceback)
  rm(tmp)
  if not ok then error(err, 0) end
end)

test("voice: terms come from the settings and the conversation, within a limit", function()
  local prefs, store, voice = require("teia.prefs"), require("teia.store"), require("teia.service.voice")
  local get, messages = prefs.get, store.messages
  prefs.get = function(s) return s == "voice" and { terms = "Aranha,  seccomp ,aranha" } or get(s) end
  store.messages = function()
    return { { json = core.json_encode({ role = "user", content = "Use LuaJIT and run_lua with sk_a1b2c3d4, please" }) },
      { json = core.json_encode({ role = "tool", content = "FromATool" }) }, { json = "broken" } }
  end
  local good, err = pcall(function()
    local t = voice.terms(1)
    eq(t:sub(1, 21), "Aranha, seccomp, Teia")
    assert(t:find("LuaJIT", 1, true) and t:find("run_lua", 1, true), t)
    assert(not t:find("sk_", 1, true) and not t:find("FromATool", 1, true) and not t:find("please", 1, true), t)
    assert(not voice.terms("1"):find("LuaJIT", 1, true), "only a number names a conversation")
    prefs.get = function() return { terms = ("abcdefghi,"):rep(40):gsub("abc", function() return tostring(math.random(1e9)) end) } end
    assert(#voice.terms(1) <= 501, "limit")
  end)
  prefs.get, store.messages = get, messages
  assert(good, err)
end)

test("voice: pieces of a live recording end at pauses", function()
  local live = require("teia.service.voice_live")
  -- 16 kHz, 16 bits: a square wave stands for speech, zeros for silence.
  local function speech(s) return (("\0\16"):rep(20) .. ("\0\240"):rep(20)):rep(math.floor(s * 400)) end
  local function pause(s) return ("\0\0"):rep(math.floor(s * 16000)) end
  local function cut(pcm)
    local at, silent = live.cut(pcm)
    return at and at / 32000 or (silent and "silent" or "wait")
  end
  eq(cut(""), "silent")
  eq(cut(pause(20)), "silent")
  eq(cut(pause(1) .. speech(0.05) .. pause(3)), "silent", "a click")
  eq(cut(speech(4)), "wait")
  eq(cut(speech(1) .. pause(0.6)), "wait", "short piece waits")
  local at = cut(speech(4) .. pause(0.6) .. speech(1))
  assert(at > 4 and at < 4.6, tostring(at))
  at = cut(speech(0.4) .. pause(8))
  assert(at > 0.4 and at < 8.4, "a word before a long silence is not lost")
  at = cut(speech(14))
  assert(at >= 6 and at <= 12, "no pause: " .. tostring(at))
  assert(at * 32000 % 2 == 0, "whole samples")
end)

test("prefs: load, save, validation, expansion and voice.list_models", function()
  local config = require("teia.config")
  local prefs = require("teia.prefs")
  local voice = require("teia.service.voice")
  local util = require("teia.util")

  local tmp = tmp_root .. "/teia-test-prefs-" .. util.random_hex()
  local conf = tmp .. "/conf"
  local mdir = tmp .. "/models"
  local mdir2 = tmp .. "/models2"
  assert(core.mkdir(tmp))
  assert(core.mkdir(mdir))
  assert(core.mkdir(mdir2))
  local orig_dir = config.dir
  config.dir = function() return conf end

  local function rm(p)
    for _, e in ipairs(core.scandir(p) or {}) do
      if e.type == "dir" then rm(p .. "/" .. e.name) else os.remove(p .. "/" .. e.name) end
    end
    os.remove(p)
  end

  local ok, err = xpcall(function()
    -- Missing prefs.json yields empty table
    eq(next(prefs.load()), nil)
    eq(next(prefs.get("voice")), nil)

    -- Invalid fields are refused without writing
    throws("invalid voice.threads", prefs.save, { voice = { threads = 0 } })
    throws("invalid voice.threads", prefs.save, { voice = { threads = 65 } })
    throws("invalid voice.threads", prefs.save, { voice = { threads = 2.5 } })
    throws("invalid voice.threads", prefs.save, { voice = { threads = "8" } })
    throws("invalid voice.lang", prefs.save, { voice = { lang = "pt;rm" } })
    throws("invalid voice.lang", prefs.save, { voice = { lang = string.rep("a", 17) } })
    throws("invalid voice.vad", prefs.save, { voice = { vad = "true" } })
    throws("invalid voice.model", prefs.save, { voice = { model = "bad\0path" } })
    throws("invalid voice.warm", prefs.save, { voice = { warm = 1 } })
    throws("invalid voice.terms", prefs.save, { voice = { terms = "a\nb" } })
    throws("invalid voice.terms", prefs.save, { voice = { terms = string.rep("a", 401) } })
    throws("unknown voice preference", prefs.save, { voice = { api_key = "secret" } })
    throws("invalid workers.close_minutes", prefs.save, { workers = { close_minutes = 1441 } })
    throws("invalid workers.max_finished", prefs.save, { workers = { max_finished = 0 / 0 } })
    throws("unknown workers preference", prefs.save, { workers = { other = 1 } })
    throws("unknown preference section", prefs.save, { secrets = {} })
    eq(core.stat(conf .. "/prefs.json"), nil)

    -- Save valid preferences, persist and merge
    local saved = prefs.save({
      voice = {
        model = mdir .. "/ggml-base.bin",
        models_dir = "~/custom-whisper-models",
        lang = "pt",
        threads = 4,
        vad = false,
      },
    })
    local home = util.home() or ""
    local expected_dir = home ~= "" and (home .. "/custom-whisper-models") or "~/custom-whisper-models"
    eq(saved.voice.model, mdir .. "/ggml-base.bin")
    eq(saved.voice.models_dir, expected_dir)
    eq(saved.voice.lang, "pt")
    eq(saved.voice.threads, 4)
    eq(saved.voice.vad, false)

    local reloaded = prefs.get("voice")
    eq(reloaded.model, mdir .. "/ggml-base.bin")
    eq(reloaded.models_dir, expected_dir)
    eq(reloaded.lang, "pt")
    eq(reloaded.threads, 4)
    eq(reloaded.vad, false)

    -- Partial patch preserves other keys and empty values clear keys
    local merged = prefs.save({ voice = { lang = "en", model = "", threads = "" } })
    eq(merged.voice.lang, "en")
    eq(merged.voice.model, nil)
    eq(merged.voice.threads, nil)
    eq(merged.voice.vad, false)
    eq(merged.voice.models_dir, expected_dir)

    -- voice.list_models scans extra_dir, excludes silero/vad, sorts by rank then name, deduplicates
    util.write_file(mdir .. "/ggml-silero-v5.1.2.bin", "vad")
    util.write_file(mdir .. "/ggml-vad-en.bin", "vad2")
    util.write_file(mdir .. "/ggml-tiny.bin", "t")
    util.write_file(mdir .. "/ggml-small-q5_1.bin", "sq5")
    util.write_file(mdir2 .. "/ggml-base.bin", "b")
    if not util.is_windows then
      assert(os.execute(("ln -s %q %q"):format(mdir .. "/ggml-tiny.bin", mdir2 .. "/ggml-tiny.bin")))
    end

    prefs.save({ voice = { models_dir = mdir2 } })
    local models = voice.list_models(mdir)
    local by_name = {}
    for i, m in ipairs(models) do
      assert(not m.name:find("silero", 1, true))
      assert(not m.name:find("vad", 1, true))
      if m.path:sub(1, #tmp) == tmp then
        by_name[m.name] = { idx = i, path = m.path, size = m.size }
      end
    end
    assert(by_name["ggml-small-q5_1.bin"] and by_name["ggml-base.bin"] and by_name["ggml-tiny.bin"])
    assert(by_name["ggml-small-q5_1.bin"].idx < by_name["ggml-base.bin"].idx)
    assert(by_name["ggml-base.bin"].idx < by_name["ggml-tiny.bin"].idx)
    eq(by_name["ggml-tiny.bin"].path, mdir .. "/ggml-tiny.bin")
    -- Confirm deduplication across mdir and mdir2
    local tiny_count = 0
    for _, m in ipairs(models) do
      if m.path:sub(1, #tmp) == tmp and m.name == "ggml-tiny.bin" then tiny_count = tiny_count + 1 end
    end
    eq(tiny_count, 1)

    -- voice.status reflects prefs threads and vad toggle when model is available
    prefs.save({ voice = { model = mdir .. "/ggml-small-q5_1.bin", threads = 6, vad = false } })
    local st_off = voice.status()
    eq(st_off.threads, 6)
    eq(st_off.vad_available, true)
    eq(st_off.vad_enabled, false)

    prefs.save({ voice = { vad = true } })
    local st_on = voice.status()
    eq(st_on.vad_available, true)
    eq(st_on.vad_enabled, true)

    -- Permissions section: save, reload, clear, and invalid rejection
    throws("invalid permissions.approval_mode", prefs.save, { permissions = { approval_mode = "bogus" } })
    throws("invalid permissions.approval_mode", prefs.save, { permissions = { approval_mode = 123 } })
    throws("unknown permissions preference", prefs.save, { permissions = { extra = "x" } })
    throws("permissions preferences must be an object", prefs.save, { permissions = "commands" })

    local psaved = prefs.save({ permissions = { approval_mode = "commands" } })
    eq(psaved.permissions.approval_mode, "commands")
    eq(psaved.voice.vad, true)
    eq(prefs.get("permissions").approval_mode, "commands")

    local pcleared = prefs.save({ permissions = { approval_mode = "" } })
    eq(pcleared.permissions.approval_mode, nil)
    eq(prefs.get("permissions").approval_mode, nil)
  end, debug.traceback)

  config.dir = orig_dir
  rm(tmp)
  if not ok then error(err, 0) end
end)

test("dev: a repository is a checkout, and never / or the home", function()
  local dev = require("teia.web.dev")
  local base = tmp_root .. "/teia-dev-repo-" .. util.random_hex()
  assert(core.mkdir(base .. "/runtime/teia"))
  util.write_file(base .. "/CMakeLists.txt", "project(teia C)\n")
  util.write_file(base .. "/runtime/teia/boot.lua", "return {}\n")
  eq(dev.repo(base), core.realpath(base))
  throws("absolute", dev.repo, "relative/path")
  throws("refusing", dev.repo, "/")
  local home = util.home()
  if home and home ~= "" then throws("refusing", dev.repo, home) end
  local plain = tmp_root .. "/teia-dev-plain-" .. util.random_hex()
  assert(core.mkdir(plain))
  throws("not a teia checkout", dev.repo, plain)
  if not util.is_windows then
    assert(os.execute(("ln -s %q %q"):format(base .. "/runtime", base .. "/build")))
    throws("is a link", dev.repo, base)
    os.remove(base .. "/build")
  end
  rm_tree(base); rm_tree(plain)
end)

test("dev: the install prefix comes from the binary or from the home", function()
  local dev = require("teia.web.dev")
  local base = tmp_root .. "/teia-dev-prefix-" .. util.random_hex()
  assert(core.mkdir(base .. "/bin"))
  util.write_file(base .. "/bin/teia", "x\n")
  local real = core.realpath(base .. "/bin/teia")
  eq(dev.derive_prefix(base .. "/bin/teia"), real:match("^(.*)[/\\]bin[/\\]teia$"))
  eq(dev.prefix(base .. "/bin/teia"), real:match("^(.*)[/\\]bin[/\\]teia$"))
  local home = util.home()
  eq(dev.derive_prefix(base .. "/other/teia"), (home and home ~= "" and home .. "/.local") or "/usr/local")
  rm_tree(base)
end)

test("prefs: dev paths are validated and ~ expands", function()
  local config = require("teia.config")
  local prefs = require("teia.prefs")
  local conf = tmp_root .. "/teia-dev-prefs-" .. util.random_hex()
  assert(core.mkdir(conf))
  local orig_dir = config.dir
  config.dir = function() return conf end
  local ok, err = xpcall(function()
    throws("invalid dev.repo", prefs.save, { dev = { repo = "a\0b" } })
    throws("invalid dev.repo", prefs.save, { dev = { repo = "a\nb" } })
    throws("invalid dev.prefix", prefs.save, { dev = { prefix = "a\tb" } })
    throws("unknown dev preference", prefs.save, { dev = { other = "x" } })
    local s = prefs.save({ dev = { repo = "~/teia", prefix = "~/out" } })
    local home = util.home() or ""
    eq(s.dev.repo, home .. "/teia")
    eq(s.dev.prefix, home .. "/out")
    eq(prefs.get("dev").repo, home .. "/teia")
    eq(prefs.save({ dev = { repo = "" } }).dev.repo, nil)
    eq(prefs.get("dev").prefix, home .. "/out")
  end, debug.traceback)
  config.dir = orig_dir
  rm_tree(conf)
  if not ok then error(err, 0) end
end)

-- A scratch project for the tests of what tool errors tell the model.
local function with_project(files_in, fn)
  local proj = scratch("hints")
  assert(core.mkdir(proj))
  for name, body in pairs(files_in) do
    local dir = name:match("^(.*)/")
    if dir then assert(core.mkdir(proj .. "/" .. dir)) end
    util.write_file(proj .. "/" .. name, body)
  end
  local ctx = { cwd = proj, turn = require("teia.turn").new(), approve = function() return true end }
  local function call(name, args, c)
    return require("teia.tools").call(name, type(args) == "string" and args or core.json_encode(args), c or ctx)
  end
  local ok, err = xpcall(function() fn(proj, call, ctx) end, debug.traceback)
  local removed = false
  for _ = 1, 5 do
    local cmd
    if util.is_windows then cmd = "rmdir /s /q " .. proj:gsub("/", "\\") else cmd = "rm -rf " .. proj end
    local status = os.execute(cmd)
    if status then removed = true break end
  end
  if not removed then error(err, 0) end
end

test("edit_file: a failed match shows the most similar place", function()
  local filler = ("local unrelated = 0\n"):rep(30)
  with_project({
    ["a.lua"] = filler .. "local function add(a, b)\n  local sum = a + b\n  return sum\nend\n",
    ["crlf.txt"] = "first line\r\nsecond line\r\n",
    ["ops.lua"] = "local x = {}\n  return a + b\nend\n\n  return a * b\nend\n",
    [".env"] = "TOKEN=hunter2hunter2\nTOKEN=hunter2hunter2\n",
  }, function(proj, call, ctx)
    local function edit(path, old, c)
      local res, ok = call("edit_file", { path = path, old_text = old, new_text = "zzz" }, c)
      eq(ok, false)
      assert(res:find("error: old_text not found in " .. path, 1, true), res)
      assert(#res < 1500, #res)
      return res
    end
    local res = edit("a.lua", "local function add(a, b)\n  local total = a + b\n  return sum\nend")
    assert(res:find("most similar place", 1, true), res)
    assert(res:find("\n31\tlocal function add(a, b)\n32\t  local sum = a + b\n", 1, true), res)
    res = edit("a.lua", "local sum = a - b")
    assert(res:find("\n32\t  local sum = a + b", 1, true), res)
    res = edit("a.lua", "    local sum = a + b\n    return sum")
    assert(res:find("only whitespace or indentation differs", 1, true), res)
    assert(res:find("\n32\t  local sum = a + b", 1, true), res)
    res = edit("a.lua", "32\t  local sum = a + b\n33\t  return sum")
    assert(res:find("line numbers: remove", 1, true), res)
    assert(not res:find("whitespace", 1, true), res) -- without the numbers it matches
    res = edit("ops.lua", "return a * b * c") -- the operator tells the two apart
    assert(res:find("\n5\t  return a * b", 1, true) and not res:find("a + b", 1, true), res)
    res = edit("crlf.txt", "first line\nwrong line")
    assert(res:find("1\tfirst line", 1, true), res)
    local ok
    res, ok = call("edit_file", { path = "crlf.txt", old_text = "first line\nsecond line", new_text = "FIRST\nSECOND" })
    eq(ok, true)
    eq(util.read_file(proj .. "/crlf.txt", 1024), "FIRST\r\nSECOND\r\n")
    res = edit("a.lua", "nothing of the kind here")
    assert(res:find("read the file again", 1, true) and not res:find("\t", 1, true), res)

    -- A secret file, or a project that may not be read without asking, is not quoted back.
    res = edit(".env", "TOKEN=hunter2hunter3")
    assert(not res:find("hunter2hunter2", 1, true), res)
    local asking = { cwd = ctx.cwd, turn = ctx.turn, approve = ctx.approve, policy = { read_project = "ask" } }
    res = edit("a.lua", "local sum = a - b", asking)
    assert(not res:find("a + b", 1, true), res)

    -- Duplicate matches show context when readable, and never when secret or read_project != allow.
    res, ok = call("edit_file", { path = "a.lua", old_text = "local unrelated = 0", new_text = "x" })
    eq(ok, false)
    assert(res:find("appears 30 times (lines 1, 2, 3, 4, 5, ...)", 1, true), res)
    assert(res:find("1\tlocal unrelated = 0", 1, true) and res:find("\n--\n", 1, true), res)

    res, ok = call("edit_file", { path = ".env", old_text = "TOKEN=hunter2hunter2", new_text = "x" })
    eq(ok, false)
    assert(res:find("appears 2 times (lines 1, 2)", 1, true), res)
    assert(not res:find("1\tTOKEN=", 1, true), res)

    res, ok = call("edit_file", { path = "a.lua", old_text = "local unrelated = 0", new_text = "x" }, asking)
    eq(ok, false)
    assert(res:find("appears 30 times (lines 1, 2, 3, 4, 5, ...)", 1, true), res)
    assert(not res:find("1\tlocal unrelated", 1, true), res)
  end)
end)

test("edit_file: batch edits are atomic and validate shapes", function()
  with_project({
    ["f.lua"] = "local a = 1\nlocal b = 2\nlocal c = 3\nlocal d = 4\n",
  }, function(proj, call, ctx)
    local asked, last_q = 0, nil
    local c = {
      cwd = ctx.cwd,
      turn = ctx.turn,
      approve = function(q) asked = asked + 1; last_q = q; return true end,
    }
    local res, ok = call("edit_file", {
      path = "f.lua",
      edits = {
        { old_text = "local a = 1", new_text = "local a = 10" },
        { old_text = "local d = 4", new_text = "local d = 40" },
      },
    }, c)
    eq(ok, true)
    eq(asked, 1)
    assert(last_q:find("-local a = 1\n+local a = 10", 1, true), last_q)
    assert(last_q:find("-local d = 4\n+local d = 40", 1, true), last_q)
    eq(res, "edited f.lua (2 replacements); lines 1, 4")
    eq(util.read_file(proj .. "/f.lua", 1024), "local a = 10\nlocal b = 2\nlocal c = 3\nlocal d = 40\n")

    -- Failure on edit 2 rolls back atomically and does not prompt for approval.
    local before = util.read_file(proj .. "/f.lua", 1024)
    res, ok = call("edit_file", {
      path = "f.lua",
      edits = {
        { old_text = "local a = 10", new_text = "local a = 99" },
        { old_text = "missing", new_text = "x" },
      },
    }, c)
    eq(ok, false)
    eq(asked, 1)
    assert(res:find("edit 2: old_text not found", 1, true), res)
    eq(util.read_file(proj .. "/f.lua", 1024), before)

    -- Invalid shapes.
    local bads = {
      { { path = "f.lua", old_text = "a", new_text = "b", edits = { { old_text = "a", new_text = "b" } } }, "not both" },
      { { path = "f.lua", replace_all = true, edits = { { old_text = "a", new_text = "b" } } }, "not both" },
      { { path = "f.lua", edits = {} }, "non-empty array" },
      { { path = "f.lua" }, "provide old_text and new_text, or edits" },
      { { path = "f.lua", edits = { { old_text = "", new_text = "b" } } }, "non-empty string" },
      { { path = "f.lua", edits = { { old_text = "a", new_text = "a" } } }, "identical" },
    }
    local big = {}
    for i = 1, 51 do big[i] = { old_text = "a", new_text = "b" } end
    bads[#bads + 1] = { { path = "f.lua", edits = big }, "too many edits" }
    for _, case in ipairs(bads) do
      res, ok = call("edit_file", case[1], c)
      eq(ok, false)
      assert(res:find(case[2], 1, true), res)
    end
    eq(asked, 1)
  end)
end)

test("edit_file: trailing whitespace fallback and compact return", function()
  with_project({
    ["ws.lua"] = "  local x = 1   \n  local y = 2\t\n",
    ["dup.lua"] = "  local x = 1  \n  local x = 1\t\n",
    ["crlf_ws.txt"] = "alpha   \r\nbeta\t\r\n",
  }, function(proj, call, ctx)
    local last_q
    local c = { cwd = ctx.cwd, turn = ctx.turn, approve = function(q) last_q = q; return true end }

    local res, ok = call("edit_file", {
      path = "ws.lua",
      old_text = "  local x = 1\n  local y = 2",
      new_text = "  local x = 10\n  local y = 20",
    }, c)
    eq(ok, true)
    eq(res, "edited ws.lua (1 replacement); lines 1-2")
    assert(not res:find("@@", 1, true) and not res:find("+  local x = 10", 1, true), res)
    assert(last_q:find("-  local x = 1   \n-  local y = 2\t\n+  local x = 10\n+  local y = 20", 1, true), last_q)
    eq(util.read_file(proj .. "/ws.lua", 1024), "  local x = 10\n  local y = 20\n")

    -- Trailing space in old_text must not match mid-line ("alpha " must not match "alpha_beta").
    res, ok = call("edit_file", { path = "ws.lua", old_text = "  local ", new_text = "x" }, c)
    eq(ok, false)

    -- Ambiguous trailing-whitespace match fails with duplicate error and context.
    res, ok = call("edit_file", { path = "dup.lua", old_text = "  local x = 1", new_text = "  local x = 2" }, c)
    eq(ok, false)
    assert(res:find("appears 2 times (lines 1, 2)", 1, true), res)
    assert(res:find("1\t  local x = 1", 1, true), res)

    -- CRLF + trailing whitespace preserves CRLF on replacement.
    res, ok = call("edit_file", { path = "crlf_ws.txt", old_text = "alpha\nbeta", new_text = "ALPHA\nBETA" }, c)
    eq(ok, true)
    eq(util.read_file(proj .. "/crlf_ws.txt", 1024), "ALPHA\r\nBETA\r\n")
  end)
end)

test("tools: a missing file suggests close paths", function()
  with_project({
    ["src/parser.lua"] = "x\n", ["src/utils.lua"] = "x\n", ["docs/Guide.md"] = "x\n",
    ["conf/.env"] = "A=1\n", ["node_modules/dep.lua"] = "x\n",
  }, function(proj, call, ctx)
    for tool, path in pairs({ read_file = "parser.lua", edit_file = "lib/parser.lua", outline_file = "parser.lua" }) do
      local res, ok = call(tool, { path = path, old_text = "x", new_text = "y" })
      if tool ~= "edit_file" then res, ok = call(tool, { path = path }) end
      eq(ok, false)
      assert(res:find("no such file", 1, true) and res:find("did you mean: src/parser.lua?", 1, true), res)
    end
    local res = call("read_file", { path = "guide.md" })
    assert(res:find("did you mean: docs/Guide.md?", 1, true), res)
    res = call("search_text", { query = "x", path = "src/util.lua" })
    assert(res:find("did you mean: src/utils.lua?", 1, true), res)
    res = call("list_dir", { path = "source/src" })
    assert(res:find("did you mean: src?", 1, true), res)
    for _, path in ipairs({ "zzz_none.c", "dep.lua", ".env.local2x" }) do
      res = call("read_file", { path = path })
      assert(not res:find("did you mean", 1, true), res)
    end
    assert(call("read_file", { path = "zzz_none.c" }):find("find_files or list_dir", 1, true))
    -- A file that looks secret is never named.
    res = call("read_file", { path = "other/.env" })
    assert(not res:find("conf/", 1, true), res)
    -- Outside the project: the plain error, as before.
    for _, path in ipairs({ "../parser.lua", proj .. "-elsewhere/parser.lua" }) do
      res = call("read_file", { path = path })
      assert(res:find("no such file", 1, true) and not res:find("\n", 1, true), res)
    end
    -- files.resolve is also used without a turn.
    local ok, err = pcall(require("teia.files").resolve, "parser.lua", { cwd = proj })
    assert(not ok and err:find("src/parser.lua", 1, true), tostring(err))
    local bot_ctx = { turn = ctx.turn, approve = ctx.approve,
      roots = function() return { { name = "one", path = proj }, { name = "two", path = proj .. "/docs" } } end }
    res = call("read_file", { path = "one/parser.lua" }, bot_ctx)
    assert(res:find("did you mean: one/src/parser.lua?", 1, true), res)

    res = call("read_file", { path = "src" })
    assert(res:find("not a regular file", 1, true) and res:find("list_dir", 1, true), res)
    res = call("list_dir", { path = "src/parser.lua" })
    assert(res:find("not a directory", 1, true) and res:find("read_file", 1, true), res)
  end)
end)

test("tools: argument errors and empty searches say what to do", function()
  with_project({ ["a.txt"] = "one\ntwo\n" }, function(_, call, ctx)
    local sig = "path (string, required), limit (integer), offset (integer)"
    local res = call("read_file", { pth = "a.txt", path = "a.txt" })
    assert(res:find("unknown argument: pth; valid arguments: " .. sig, 1, true), res)
    res = call("read_file", {})
    assert(res:find("missing required argument: path; valid arguments: " .. sig, 1, true), res)
    res = call("read_file", { path = 3 })
    assert(res:find("path must be of type string, got number", 1, true), res)
    res = call("read_file", "{not json")
    assert(res:find("not a valid JSON object; send one object with: " .. sig, 1, true), res)
    local ok
    res, ok = call("read_file", { path = "a.txt", offset = "2", limit = "1" })
    eq(ok, true); eq(res:match("^2\ttwo") ~= nil, true)
    res, ok = call("read_file", { path = "a.txt", offset = "2x" })
    eq(ok, false); assert(res:find("got string", 1, true), res)
    res, ok = call("search_text", { query = "ONE", ignore_case = "true" })
    eq(ok, true); assert(res:find("a.txt:1: one", 1, true), res)
    res = call("search_knowledge", { query = "one", scope = "nope" })
    assert(res:find("scope must be one of: all, code, bot, symbols, map", 1, true), res)

    res = call("search_text", { query = "ONE" })
    assert(res:find("^nothing found %(literal text, case%-sensitive unless ignore_case"), res)
    res = call("find_files", { name = "zzz" })
    assert(res:find("^no files found %("), res)

    res = call("nope", {})
    assert(res:find("unknown tool: nope; available tools: ", 1, true) and res:find("read_file", 1, true), res)
    assert(not res:find("update_memory", 1, true), res)
    local tools = require("teia.tools")
    local limited = { cwd = ctx.cwd, turn = ctx.turn, allowed_tools = tools.resolve_groups({ "search" }) }
    res = call("run_command", { command = "true" }, limited)
    assert(res:find("tool not allowed in this conversation: run_command; available tools: ", 1, true), res)
    assert(res:find("list_dir", 1, true) and not res:find("edit_file", 1, true), res)
    res = call("nope", {}, { cwd = ctx.cwd, turn = ctx.turn, policy = { run_command = "deny" } })
    assert(res:find("edit_file", 1, true) and not res:find("run_command", 1, true), res)
  end)
end)

test("pdf: parse_pages accepts pages, ranges and lists", function()
  local pdf = require("teia.pdf")
  local function pages(spec, total)
    local got, err = pdf.parse_pages(spec, total)
    assert(got, err)
    local out = {}
    for i, p in ipairs(got) do
      out[i] = p.first == p.last and tostring(p.first) or (p.first .. "-" .. p.last)
    end
    return table.concat(out, ",")
  end
  eq(pages("7"), "7")
  eq(pages("10-20"), "10-20")
  eq(pages("20-10"), "10-20") -- a reversed range is the same interval
  eq(pages("1,4,9-12"), "1,4,9-12")
  eq(pages(" 1 , 4 , 9 - 12 "), "1,4,9-12") -- whitespace is tolerated
  eq(pages("3-100", 10), "3-10") -- clamped to a known total
  eq(pages("1,2", nil), "1,2")
  eq(pages("1-1000000"), "1-1000000") -- the parser does not cap; the tool does

  local function refused(spec, total, pat)
    local got, err = pdf.parse_pages(spec, total)
    eq(got, nil)
    assert(err and err:find(pat, 1, true), ("%q: %s"):format(spec, tostring(err)))
  end
  refused("", 10, "no pages given")
  refused("   ", 10, "no pages given")
  refused("0", nil, "start at 1")
  refused("a-b", nil, "not a page")
  refused("-5", nil, "not a page")
  refused("1,", nil, "empty page")
  refused("100-200", 10, "only 10 pages") -- every page is past the total

  -- Text with fewer than ~20 non-whitespace characters is a scan, not a page.
  eq(pdf.looks_scanned(""), true)
  eq(pdf.looks_scanned("  \n\t "), true)
  eq(pdf.looks_scanned("short"), true)
  eq(pdf.looks_scanned("this has more than twenty non-space characters here"), false)
end)

-- A stub of the poppler programs, so no test needs the real ones installed: it echoes one line per
-- page it was asked for, and a second one prints nothing (a scanned page).
local function pdf_stub_dir()
  local dir = tmp_root .. "/teia-pdf-stub-" .. util.random_hex()
  assert(core.mkdir(dir))
  util.write_file(dir .. "/pdftotext", [[
#!/bin/sh
f=1; l=1
while [ $# -gt 0 ]; do
  case "$1" in
    -f) f=$2; shift 2;;
    -l) l=$2; shift 2;;
    *) shift;;
  esac
done
i=$f
while [ $i -le $l ]; do
  echo "PAGE $i text with enough words that look like a real page here."
  i=$((i+1))
done
]])
  util.write_file(dir .. "/pdftotext-empty", "#!/bin/sh\nexit 0\n")
  util.write_file(dir .. "/pdfinfo", "#!/bin/sh\necho 'Title: Stub PDF'\necho 'Pages:          42'\n")
  os.execute(("chmod +x %q %q %q"):format(dir .. "/pdftotext", dir .. "/pdftotext-empty", dir .. "/pdfinfo"))
  return dir
end

test("read_pdf: refusals, missing poppler and the scan note", function()
  if util.is_windows then return end
  require("teia.tools_pdf")
  local pdf = require("teia.pdf")
  local dir = pdf_stub_dir()
  local outside = tmp_root .. "/teia-pdf-outside-" .. util.random_hex()
  assert(core.mkdir(outside))
  util.write_file(outside .. "/x.pdf", "%PDF-1.4\n")
  with_project({ ["manual.pdf"] = "%PDF-1.4 not really a PDF\n", ["notes.txt"] = "hi\n", ["dir.pdf/x"] = "y" }, function(_, call, ctx)
    pdf.set_binaries({ pdftotext = dir .. "/pdftotext", pdfinfo = dir .. "/pdfinfo" })
    local res, ok = call("read_pdf", { path = "notes.txt" })
    eq(ok, false); assert(res:find("not a .pdf file", 1, true), res)
    res, ok = call("read_pdf", { path = "dir.pdf" }) -- a directory, even one named .pdf
    eq(ok, false); assert(res:find("not a regular file", 1, true), res)
    res, ok = call("read_pdf", { path = "missing.pdf" })
    eq(ok, false); assert(res:find("no such file", 1, true), res)
    -- Outside the project: files.resolve is the only way in, and it refuses without approval.
    local deny = { cwd = ctx.cwd, turn = ctx.turn, approve = function() return false end }
    res, ok = call("read_pdf", { path = outside .. "/x.pdf" }, deny)
    eq(ok, false); assert(res:find("did not authorize", 1, true) or res:find("outside the project", 1, true), res)
    -- A missing binary says exactly what to install.
    pdf.set_binaries({ pdftotext = nil, pdfinfo = nil })
    res, ok = call("read_pdf", { path = "manual.pdf" })
    eq(ok, false); assert(res:find("poppler-utils", 1, true) and res:find("pdftotext", 1, true), res)
    pdf.set_binaries(nil)
  end)
  os.execute("rm -rf " .. outside .. " " .. dir)
end)

test("read_pdf: pages, page count, cap and scan with a stub", function()
  if util.is_windows then return end
  require("teia.tools_pdf")
  local pdf = require("teia.pdf")
  local dir = pdf_stub_dir()
  with_project({ ["manual.pdf"] = "%PDF-1.4\n" }, function(_, call, ctx)
    pdf.set_binaries({ pdftotext = dir .. "/pdftotext", pdfinfo = dir .. "/pdfinfo" })
    local res, ok = call("read_pdf", { path = "manual.pdf", pages = "2-3" })
    eq(ok, true)
    assert(res:find("manual.pdf: pages 2-3 of 42", 1, true), res)
    assert(res:find("PAGE 2 text", 1, true) and res:find("PAGE 3 text", 1, true) and not res:find("PAGE 1 text", 1, true), res)

    -- Without pdfinfo the count is simply absent, and reading still works.
    pdf.set_binaries({ pdftotext = dir .. "/pdftotext", pdfinfo = nil })
    res, ok = call("read_pdf", { path = "manual.pdf", pages = "7" })
    eq(ok, true)
    assert(res:find("manual.pdf: page 7", 1, true) and not res:find(" of ", 1, true) and res:find("PAGE 7 text", 1, true), res)

    -- Too many pages at once: refused, with the way out.
    pdf.set_binaries({ pdftotext = dir .. "/pdftotext", pdfinfo = dir .. "/pdfinfo" })
    res, ok = call("read_pdf", { path = "manual.pdf", pages = "1-21" })
    eq(ok, false); assert(res:find("at most 20 pages", 1, true), res)

    -- The character cap comes from the model's budget, and says how much it dropped.
    local small = { cwd = ctx.cwd, turn = ctx.turn, approve = ctx.approve, max_output = 100 }
    res, ok = call("read_pdf", { path = "manual.pdf", pages = "1-3" }, small)
    eq(ok, true)
    assert(res:find("characters dropped", 1, true) and res:find("smaller page range", 1, true), res)

    -- A scanned image has no text: an explicit message, and the page count still shows.
    pdf.set_binaries({ pdftotext = dir .. "/pdftotext-empty", pdfinfo = dir .. "/pdfinfo" })
    res, ok = call("read_pdf", { path = "manual.pdf", pages = "1-2" })
    eq(ok, true)
    assert(res:find("no extractable text", 1, true) and res:find("scanned", 1, true) and res:find("of 42", 1, true), res)
    pdf.set_binaries(nil)
  end)
  os.execute("rm -rf " .. dir)
end)

test("pdf: TEIA_PDFTOTEXT and TEIA_PDFINFO override the PATH", function()
  local pdf = require("teia.pdf")
  local dir = tmp_root .. "/teia-pdf-bin-" .. util.random_hex()
  assert(core.mkdir(dir))
  util.write_file(dir .. "/fake-pdftotext", "#!/bin/sh\n")
  local orig = os.getenv
  os.getenv = function(k)
    if k == "TEIA_PDFTOTEXT" then return dir .. "/fake-pdftotext" end
    if k == "TEIA_PDFINFO" then return dir .. "/does-not-exist" end
    return orig(k)
  end
  local ok, err = pcall(function()
    pdf.set_binaries(nil)
    local bins = pdf.binaries()
    eq(bins.pdftotext, dir .. "/fake-pdftotext")
    -- An override that is not an existing file means missing, never a fallback to PATH.
    eq(bins.pdfinfo, nil)
  end)
  os.getenv = orig
  if not ok then error(err, 0) end
  os.execute("rm -rf " .. dir)
end)

test("search_text: queries, context, count, and single-file secret handling", function()
  local files = require("teia.files")
  local ctx_lines = {}
  for i = 1, 14 do ctx_lines[i] = ("line %02d"):format(i) end
  ctx_lines[4] = "line 04 NEEDLE_A"
  ctx_lines[6] = "line 06 NEEDLE_B"
  ctx_lines[12] = "line 12 NEEDLE_A"

  with_project({
    ["a.txt"] = table.concat(ctx_lines, "\n") .. "\n",
    ["b.txt"] = "first NEEDLE_B\nsecond\nthird NEEDLE_A\n",
    [".env"] = "SECRET_NEEDLE_A=1\n",
  }, function(proj, call, ctx)
    -- Backward compatibility of files.search plain shape
    local plain, partial, skipped = files.search("NEEDLE_A", { root = proj, limit = 50, max_bytes = 24000 }, ctx)
    eq(partial, false); eq(skipped, 1); eq(#plain, 3)
    eq(plain[1].file, "a.txt"); eq(plain[1].line, 4); eq(plain[1].text, "line 04 NEEDLE_A"); eq(plain[1].context, nil)

    -- queries with two terms in one call
    local res, ok = call("search_text", { queries = { "NEEDLE_A", "NEEDLE_B" } })
    eq(ok, true)
    assert(res:find("a.txt:4: line 04 NEEDLE_A", 1, true), res)
    assert(res:find("a.txt:6: line 06 NEEDLE_B", 1, true), res)
    assert(res:find("b.txt:1: first NEEDLE_B", 1, true), res)
    assert(res:find("[1 files that look secret were skipped]", 1, true), res)

    -- validation errors
    res, ok = call("search_text", { queries = {} })
    eq(ok, false); assert(res:find("non-empty array", 1, true), res)
    res, ok = call("search_text", { query = "x", queries = { "y" } })
    eq(ok, false); assert(res:find("not both", 1, true), res)
    res, ok = call("search_text", {})
    eq(ok, false); assert(res:find("required", 1, true), res)
    res, ok = call("search_text", { queries = { "a", "" } })
    eq(ok, false); assert(res:find("non-empty strings", 1, true), res)
    res, ok = call("search_text", { query = "x", context = -1 })
    eq(ok, false); assert(res:find("0 to 8", 1, true), res)
    res, ok = call("search_text", { query = "x", context = 1.5 })
    eq(ok, false); assert(res:find("0 to 8", 1, true), res)
    res, ok = call("search_text", { query = "x", count = true, context = 1 })
    eq(ok, false); assert(res:find("cannot be used together", 1, true), res)
    res, ok = call("search_text", { query = "NEEDLE_A", context = 8, path = "a.txt" })
    eq(ok, true); assert(res:find("a.txt:4: line 04 NEEDLE_A", 1, true), res)
    -- more context than there is: the most, and says so
    local most = res
    res, ok = call("search_text", { query = "NEEDLE_A", context = 20, path = "a.txt" })
    eq(ok, true); eq(res, most .. "\n[context cut to 8 lines, the most there is]")

    -- context = 2 merges overlapping hunks (lines 4 and 6 -> 2..8 with no duplicates) and separates non-adjacent with --
    res, ok = call("search_text", { queries = { "NEEDLE_A", "NEEDLE_B" }, context = 2, path = "a.txt" })
    eq(ok, true)
    local expected_a = table.concat({
      "a.txt-2- line 02",
      "a.txt-3- line 03",
      "a.txt:4: line 04 NEEDLE_A",
      "a.txt-5- line 05",
      "a.txt:6: line 06 NEEDLE_B",
      "a.txt-7- line 07",
      "a.txt-8- line 08",
      "--",
      "a.txt-10- line 10",
      "a.txt-11- line 11",
      "a.txt:12: line 12 NEEDLE_A",
      "a.txt-13- line 13",
      "a.txt-14- line 14",
    }, "\n")
    eq(res, expected_a)

    -- context lines count toward max_bytes and stop when exceeded
    local tight_rows, tight_partial = files.search("NEEDLE_A", { root = proj .. "/a.txt", context = 2, limit = 50, max_bytes = 90 }, ctx)
    eq(tight_partial, true)
    assert(#tight_rows < 10 and #tight_rows >= 3, #tight_rows)

    -- count mode: per-file counts, secret skipped and reported, limit caps matching files
    res, ok = call("search_text", { queries = { "NEEDLE_A", "NEEDLE_B" }, count = true })
    eq(ok, true)
    assert(res:find("a.txt: 3", 1, true) and res:find("b.txt: 2", 1, true), res)
    assert(res:find("[1 files that look secret were skipped]", 1, true), res)
    local cnt_rows, cnt_partial = files.search("NEEDLE_A", { root = proj, count = true, limit = 1, max_bytes = 24000 }, ctx)
    eq(#cnt_rows, 1); eq(cnt_partial, true)

    -- single-file path: secret() not applied after files.resolve approves
    res, ok = call("search_text", { query = "SECRET_NEEDLE_A", path = ".env" })
    eq(ok, true); eq(res, ".env:1: SECRET_NEEDLE_A=1")
  end)
end)

test("core.regex: extended regex, shorthands, limits, and binary safety", function()
  if util.is_windows then return end -- POSIX regex is not built on Windows
  local re, err = core.regex("foo|bar")
  assert(re, err)
  eq(re:match("xxfooyy"), true)
  eq(re:match("xxbaryy"), true)
  eq(re:match("xxbazyy"), false)

  local anc = assert(core.regex("^local"))
  eq(anc:match("local x = 1"), true)
  eq(anc:match("  local x = 1"), false)

  local sh = assert(core.regex("^\\w+\\s*=\\s*\\d+$"))
  eq(sh:match("abc_1 = 42"), true)
  eq(sh:match("abc-1 = 42"), false)

  local cls = assert(core.regex("^[\\d_]+$"))
  eq(cls:match("12_34"), true)
  eq(cls:match("12a34"), false)

  local ic = assert(core.regex("hello", true))
  eq(ic:match("HeLLo"), true)

  -- Binary safety: embedded NUL in input returns false
  eq(re:match("foo\0bar"), false)

  -- Validation & limits
  local bad, berr = core.regex("[unclosed")
  eq(bad, nil); assert(type(berr) == "string" and #berr > 0)
  local emp, eerr = core.regex("")
  eq(emp, nil); eq(eerr, "empty regex pattern")
  local big, lerr = core.regex(("a"):rep(513))
  eq(big, nil); eq(lerr, "regex pattern too long")
  local nul, nerr = core.regex("a\0b")
  eq(nul, nil); eq(nerr, "invalid regex pattern")
end)

test("find_files: glob patterns and substring fallback", function()
  with_project({}, function(proj, call)
    assert(core.mkdir(proj .. "/src"))
    assert(core.mkdir(proj .. "/src/deep"))
    util.write_file(proj .. "/top.lua", "return 1\n")
    util.write_file(proj .. "/src/a.c", "int a;\n")
    util.write_file(proj .. "/src/deep/b.c", "int b;\n")
    util.write_file(proj .. "/src/deep/c.lua", "return 2\n")
    util.write_file(proj .. "/a_1.txt", "x\n")
    util.write_file(proj .. "/a_12.txt", "x\n")
    util.write_file(proj .. "/parser_helper.txt", "x\n")

    local res, ok = call("find_files", { name = "*.lua" })
    eq(ok, true)
    assert(res:find("top.lua", 1, true) and res:find("src/deep/c.lua", 1, true), res)
    assert(not res:find("src/a.c", 1, true), res)

    res, ok = call("find_files", { name = "src/*.c" })
    eq(ok, true)
    assert(res:find("src/a.c", 1, true), res)
    assert(not res:find("src/deep/b.c", 1, true), res)

    res, ok = call("find_files", { name = "src/**/*.c" })
    eq(ok, true)
    assert(res:find("src/a.c", 1, true) and res:find("src/deep/b.c", 1, true), res)

    res, ok = call("find_files", { name = "a_?.txt" })
    eq(ok, true)
    assert(res:find("a_1.txt", 1, true), res)
    assert(not res:find("a_12.txt", 1, true), res)

    res, ok = call("find_files", { name = "parser" })
    eq(ok, true)
    assert(res:find("parser_helper.txt", 1, true), res)
  end)
end)

test("search_text: regex mode, queries, context, count, and secret skip", function()
  if util.is_windows then return end -- POSIX regex is not built on Windows
  with_project({}, function(proj, call)
    util.write_file(proj .. "/code.lua", "local alpha_1 = 10\nlocal beta_2 = 20\nlocal gamma = 30\nlocal ALPHA_3 = 40\n")
    util.write_file(proj .. "/.env", "SECRET_TOKEN=foo\n")

    local res, ok = call("search_text", { query = "alpha_1|beta_2", regex = true })
    eq(ok, true)
    assert(res:find("code.lua:1: local alpha_1 = 10", 1, true), res)
    assert(res:find("code.lua:2: local beta_2 = 20", 1, true), res)
    assert(not res:find("gamma", 1, true), res)

    res, ok = call("search_text", { query = "^local\\s+\\w+\\s*=\\s*\\d+$", regex = true, ignore_case = true })
    eq(ok, true)
    assert(res:find("code.lua:4: local ALPHA_3 = 40", 1, true), res)

    res, ok = call("search_text", { query = "beta_2", regex = true, context = 1 })
    eq(ok, true)
    assert(res:find("code.lua-1- local alpha_1 = 10", 1, true), res)
    assert(res:find("code.lua:2: local beta_2 = 20", 1, true), res)
    assert(res:find("code.lua-3- local gamma = 30", 1, true), res)

    res, ok = call("search_text", { queries = { "^local alpha", "gamma" }, regex = true, count = true })
    eq(ok, true)
    assert(res:find("code.lua: 2", 1, true), res)
    assert(res:find("[1 files that look secret were skipped]", 1, true), res)

    res, ok = call("search_text", { query = "[bad", regex = true })
    eq(ok, false)
    assert(res:find("invalid regex", 1, true), res)
  end)
end)

-- Runs one turn against a model that keeps calling list_dir; args(n) gives the arguments of call n.
local function loop_turn(opts, args, last_call, allow)
  local agent = require("teia.agent")
  local llm = require("teia.llm")
  local orig = llm.complete
  local r = { calls = 0, asked = {} }
  llm.complete = function()
    r.calls = r.calls + 1
    if r.calls > last_call then return { role = "assistant", content = "done" }, { finish = "stop" } end
    return { role = "assistant",
      tool_calls = { { id = "tc" .. r.calls, type = "function", ["function"] = { name = "list_dir", arguments = args(r.calls) } } } },
      { finish = "tool_calls" }
  end
  local ui = { text = function() end, tool = function() end, tool_error = function() end,
    notify = function() end, retry = function() end,
    approve = function(q, k) r.asked[#r.asked + 1] = { q = q, k = k }; return allow end }
  opts.provider, opts.cwd = { name = "fake", ref = "fake/m1" }, core.cwd()
  local ok, err = xpcall(function()
    r.session = agent.new(opts)
    r.answer, r.err = r.session:run("loop", require("teia.turn").new(), ui)
  end, debug.traceback)
  llm.complete = orig
  if not ok then error(err, 0) end
  r.notes = {}
  local n = 0
  for _, m in ipairs(r.session.messages) do
    if m.role == "tool" then
      n = n + 1
      if m.content:find("same call, same result", 1, true) then r.notes[#r.notes + 1] = n end
    end
  end
  return r
end

local function same_args() return "{}" end
local function new_args(n) return ('{"n":%d}'):format(n) end

test("agent: a repeated call is noted, then asked about", function()
  local r = loop_turn({ max_steps = 0 }, same_args, 100, false)
  eq(r.calls, 6); eq(#r.asked, 1); eq(r.asked[1].k, "steps"); eq(table.concat(r.notes, ","), "3")
  assert(r.err and r.err:find("kept repeating the same call", 1, true), tostring(r.err))
  r = loop_turn({ max_steps = 0 }, same_args, 13, true)
  eq(r.answer, "done"); eq(#r.asked, 2); eq(table.concat(r.notes, ","), "3,9")
  -- Different arguments, or a different result, is not a repetition.
  r = loop_turn({ max_steps = 0 }, new_args, 50, false)
  eq(r.answer, "done"); eq(#r.asked, 0); eq(#r.notes, 0)
  -- A, B, A, B is a cycle: the same note and the same question, though never twice in a row.
  r = loop_turn({ max_steps = 0 }, function(n) return n % 2 == 0 and "{}" or '{"path":"."}' end, 20, false)
  eq(r.calls, 11); eq(table.concat(r.notes, ","), "5,6"); eq(#r.asked, 1)
  assert(r.asked[1].q:find("6 times in this turn", 1, true), r.asked[1].q)
  assert(r.err:find("kept repeating the same call (6 times)", 1, true), r.err)
end)

test("agent: the step limit follows the session and the preference", function()
  local prefs = require("teia.prefs")
  local config = require("teia.config")
  local orig_dir, tmp = config.dir, scratch("steps")
  config.dir = function() return tmp end
  local ok, err = xpcall(function()
    for _, bad in ipairs({ -1, 1001, 1.5, "40" }) do
      throws("invalid permissions.max_steps", prefs.save, { permissions = { max_steps = bad } })
    end
    prefs.save({ permissions = { max_steps = 3, approval_mode = "full" } })
    local r = loop_turn({}, new_args, 10, false)
    eq(r.calls, 3); assert(r.asked[1].q:find("Reached 3 steps in this turn. Continue for 3 more steps?", 1, true), r.asked[1].q)
    assert(r.err:find("limit of 3 steps", 1, true), r.err)
    r = loop_turn({ max_steps = 5 }, new_args, 10, false)
    eq(r.calls, 5)
    eq(prefs.save({ permissions = { max_steps = 0 } }).permissions.approval_mode, "full")
    r = loop_turn({}, new_args, 60, false)
    eq(r.answer, "done"); eq(#r.asked, 0)
    eq(prefs.save({ permissions = { max_steps = "" } }).permissions.max_steps, nil)
  end, debug.traceback)
  config.dir = orig_dir
  local removed = false
  for _ = 1, 5 do
    local cmd
    if util.is_windows then cmd = "rmdir /s /q " .. tmp:gsub("/", "\\") else cmd = "rm -rf " .. tmp end
    local status = os.execute(cmd)
    if status then removed = true break end
  end
  if not removed then error(err, 0) end
end)

test("agent.Session:run step limit asks before continuing", function()
  local agent = require("teia.agent")
  local llm = require("teia.llm")
  local Turn = require("teia.turn")
  local orig_complete = llm.complete
  local calls = 0
  local ok, err = xpcall(function()
    llm.complete = function()
      calls = calls + 1
      if calls <= 41 then
        return {
          role = "assistant",
          -- Arguments vary: identical steps are the repetition guard's business.
          tool_calls = { { id = "tc" .. calls, type = "function", ["function"] = { name = "list_dir", arguments = ('{"n":%d}'):format(calls) } } },
        }, { finish = "tool_calls" }
      end
      return { role = "assistant", content = "done after 42" }, { finish = "stop" }
    end

    local asked = {}
    local ui_deny = {
      text = function() end, tool = function() end, tool_error = function() end,
      notify = function() end, retry = function() end,
      approve = function(q, k) asked[#asked + 1] = { q = q, k = k }; return false end,
    }
    local s1 = agent.new({ provider = { name = "fake", ref = "fake/m1" }, cwd = core.cwd() })
    local r1, e1 = s1:run("loop", Turn.new(), ui_deny)
    eq(r1, nil)
    assert(e1 and e1:find("limit of 40 steps", 1, true), tostring(e1))
    eq(calls, 40)
    eq(#asked, 1)
    eq(asked[1].k, "steps")
    assert(asked[1].q:find("Reached 40 steps in this turn", 1, true), asked[1].q)

    calls = 0
    asked = {}
    local ui_allow = {
      text = function() end, tool = function() end, tool_error = function() end,
      notify = function() end, retry = function() end,
      approve = function(q, k) asked[#asked + 1] = { q = q, k = k }; return k == "steps" end,
    }
    local s2 = agent.new({ provider = { name = "fake", ref = "fake/m1" }, cwd = core.cwd() })
    local r2, e2 = s2:run("loop", Turn.new(), ui_allow)
    eq(e2, nil)
    eq(r2, "done after 42")
    eq(calls, 42)
    eq(#asked, 1)
    eq(asked[1].k, "steps")
  end, debug.traceback)
  llm.complete = orig_complete
  if not ok then error(err, 0) end
end)

test("webchat_cli.supported validates profile fields and binary", function()
  local webchat_cli = require("teia.service.webchat_cli")
  local worker = require("teia.worker")
  worker.configure("cli-ok", {
    bin = "sh",
    command = function() return { argv = { "sh", "-c", "true" } } end,
    on_line = function() end,
  })
  worker.configure("cli-no-online", {
    bin = "sh",
    command = function() return { argv = { "sh", "-c", "true" } } end,
  })
  worker.configure("cli-missing-bin", {
    bin = "definitely-not-installed-binary-xyz",
    command = function() return { argv = { "true" } } end,
    on_line = function() end,
  })
  eq(webchat_cli.supported("cli-ok"), true)
  eq(webchat_cli.supported("cli-no-online"), false)
  eq(webchat_cli.supported("cli-missing-bin"), false)
  eq(webchat_cli.supported("no-such-agent"), false)
end)

test("config.dir falls back to legacy ~/.config/mico when ~/.config/teia is absent", function()
  local config = require("teia.config")
  local util = require("teia.util")
  local tmp = tmp_root .. "/teia-test-cfgdir-" .. util.random_hex()
  local home = tmp .. "/home"
  local dotcfg = home .. "/.config"
  assert(core.mkdir(dotcfg))
  local orig_getenv = os.getenv
  local fake_env = { HOME = home }
  os.getenv = function(k) return fake_env[k] end
  local function rm(p)
    for _, e in ipairs(core.scandir(p) or {}) do
      if e.type == "dir" then rm(p .. "/" .. e.name) else os.remove(p .. "/" .. e.name) end
    end
    os.remove(p)
  end
  local ok, err = xpcall(function()
    eq(config.dir(), dotcfg .. "/teia")
    assert(core.mkdir(dotcfg .. "/mico"))
    eq(config.dir(), dotcfg .. "/mico")
    assert(core.mkdir(dotcfg .. "/teia"))
    eq(config.dir(), dotcfg .. "/teia")
    fake_env.MICO_CONFIG_DIR = tmp .. "/legacy-env"
    eq(config.dir(), tmp .. "/legacy-env")
    fake_env.TEIA_CONFIG_DIR = tmp .. "/new-env"
    eq(config.dir(), tmp .. "/new-env")
  end, debug.traceback)
  os.getenv = orig_getenv
  rm(tmp)
  if not ok then error(err, 0) end
end)

test("mcp: protocol, group filtering, tools/call, and security invariants", function()
  require("teia.tools_fs")
  require("teia.tools_search")
  require("teia.tools_code")
  require("teia.tools_agents")
  require("teia.tools_models")
  require("teia.tools_lua")
  require("teia.tools_user")
  local bots = require("teia.bots")
  local config = require("teia.config")
  local mcp = require("teia.mcp")
  local tools = require("teia.tools")
  local util = require("teia.util")

  local tmp = tmp_root .. "/teia-test-mcp-" .. util.random_hex()
  local proj = tmp .. "/proj"
  local cfg = tmp .. "/cfg"
  assert(core.mkdir(proj))
  assert(core.mkdir(cfg))
  util.write_file(proj .. "/sample.lua", "local function hello_mcp(x)\n  return x + 1\nend\n-- MCP_UNIQUE_TOKEN_42\n")

  local orig_dir = config.dir
  local orig_general = config.general
  config.dir = function() return cfg end
  config.general = function() return {} end

  local function rm(p)
    for _, e in ipairs(core.scandir(p) or {}) do
      if e.type == "dir" then rm(p .. "/" .. e.name) else os.remove(p .. "/" .. e.name) end
    end
    os.remove(p)
  end

  local ok, err = xpcall(function()
    local sent = {}
    local srv = mcp.new({
      cwd = proj,
      groups = { "orchestration", "search" },
      write = function(m) sent[#sent + 1] = m end,
    })

    -- approve() returns false for every kind by default.
    for _, k in ipairs({ "edit", "memory", "write", "delete", "tool", "cmd", "read", "steps" }) do
      eq(srv.ctx.approve("Allow?", k), false)
    end
    eq(srv.ctx.approve("Allow?"), false)

    -- allow_edits permits ONLY kind == "edit".
    local srv_edits = mcp.new({ cwd = proj, allow_edits = true, write = function() end })
    eq(srv_edits.ctx.approve("Edit?", "edit"), true)
    for _, k in ipairs({ "memory", "write", "delete", "tool", "cmd", "read", "steps" }) do
      eq(srv_edits.ctx.approve("Allow?", k), false)
    end
    eq(srv_edits.ctx.approve("Allow?"), false)

    -- initialize
    mcp.handle_message(srv, { jsonrpc = "2.0", id = 1, method = "initialize", params = {} })
    eq(#sent, 1)
    eq(sent[1].id, 1)
    eq(sent[1].result.protocolVersion, "2024-11-05")
    eq(sent[1].result.serverInfo.name, "teia")
    eq(sent[1].result.serverInfo.version, core.version)
    assert(type(sent[1].result.capabilities.tools) == "table")

    -- notification without id produces no response
    mcp.handle_message(srv, { jsonrpc = "2.0", method = "notifications/initialized" })
    eq(#sent, 1)

    -- ping
    mcp.handle_message(srv, { jsonrpc = "2.0", id = 2, method = "ping" })
    eq(#sent, 2)
    eq(sent[2].id, 2)
    assert(type(sent[2].result) == "table")

    -- unknown method returns -32601
    mcp.handle_message(srv, { jsonrpc = "2.0", id = 3, method = "resources/list" })
    eq(sent[3].error.code, -32601)

    -- tools/list filtering & MCP schema shape
    mcp.handle_message(srv, { jsonrpc = "2.0", id = 4, method = "tools/list" })
    local list = sent[4].result.tools
    local by_name = {}
    for _, t in ipairs(list) do
      by_name[t.name] = t
      assert(type(t.description) == "string" and t.description ~= "")
      assert(type(t.inputSchema) == "table" and t.inputSchema.type == "object")
    end
    assert(by_name.delegate and by_name.list_tasks and by_name.list_models)
    assert(by_name.outline_file and by_name.search_knowledge and by_name.read_file and by_name.list_dir)
    eq(by_name.edit_file, nil)
    eq(by_name.write_file, nil)
    eq(by_name.run_command, nil)
    eq(by_name.run_lua, nil)
    eq(by_name.save_plan, nil)
    eq(by_name.save_tool, nil)

    -- tools/call on outline_file
    local _, f1 = mcp.handle_message(srv, {
      jsonrpc = "2.0", id = 5, method = "tools/call",
      params = { name = "outline_file", arguments = { path = "sample.lua" } },
    })
    if f1 then f1:wait_done() end
    local r5 = sent[5].result
    eq(r5.isError, false)
    assert(r5.content[1].text:find("hello_mcp", 1, true), r5.content[1].text)

    -- tools/call on search_knowledge
    local _, f2 = mcp.handle_message(srv, {
      jsonrpc = "2.0", id = 6, method = "tools/call",
      params = { name = "search_knowledge", arguments = { query = "MCP_UNIQUE_TOKEN_42" } },
    })
    if f2 then f2:wait_done() end
    local r6 = sent[6].result
    eq(r6.isError, false)
    assert(r6.content[1].text:find("sample.lua", 1, true), r6.content[1].text)

    -- calling edit_file when code group is disabled is rejected cleanly
    mcp.handle_message(srv, {
      jsonrpc = "2.0", id = 7, method = "tools/call",
      params = { name = "edit_file", arguments = { path = "sample.lua", old_text = "hello_mcp", new_text = "x" } },
    })
    assert(sent[7].error or (sent[7].result and sent[7].result.isError == true))

    -- opt-in code group exposes edit_file, write_file, run_command, but edit_file still fails without --allow-edits
    local code_sent = {}
    local srv_code = mcp.new({
      cwd = proj,
      groups = { "code" },
      write = function(m) code_sent[#code_sent + 1] = m end,
    })
    mcp.handle_message(srv_code, { jsonrpc = "2.0", id = 1, method = "tools/list" })
    local code_names = {}
    for _, t in ipairs(code_sent[1].result.tools) do code_names[t.name] = true end
    assert(code_names.edit_file and code_names.write_file and code_names.run_command)
    eq(code_names.list_dir, nil)
    local _, f3 = mcp.handle_message(srv_code, {
      jsonrpc = "2.0", id = 2, method = "tools/call",
      params = { name = "edit_file", arguments = { path = "sample.lua", old_text = "hello_mcp", new_text = "x" } },
    })
    if f3 then f3:wait_done() end
    eq(code_sent[2].result.isError, true)
    assert(code_sent[2].result.content[1].text:find("authorize", 1, true))

    -- bot scope exposes plans group (save_plan, save_sketch) and user tools
    tools.register({
      name = "user_demo_tool",
      description = "demo user tool",
      user = true,
      parameters = {},
      required = {},
      run = function() return "ok-user" end,
    })
    local ws = store.create_workspace("mcp-ws")
    local bot_id = bots.create(ws, "mcp-bot")
    local bot = assert(store.bot(bot_id))
    local bot_sent = {}
    local srv_bot = mcp.new({
      bot = bot,
      write = function(m) bot_sent[#bot_sent + 1] = m end,
    })
    mcp.handle_message(srv_bot, { jsonrpc = "2.0", id = 1, method = "tools/list" })
    local bot_names = {}
    for _, t in ipairs(bot_sent[1].result.tools) do bot_names[t.name] = true end
    assert(bot_names.save_plan and bot_names.list_plans and bot_names.read_plan and bot_names.user_demo_tool)
    eq(bot_names.list_sketches, nil)
    eq(bot_names.read_sketch, nil)
    eq(bot_names.save_sketch, nil)
    eq(bot_names.list_widgets, nil)
    eq(bot_names.read_widget, nil)
    eq(bot_names.save_widget, nil)
    eq(bot_names.list_blocks, nil)
    eq(bot_names.save_block, nil)
    eq(bot_names.show_pdf, nil)
    eq(bot_names.update_memory, nil)
    mcp.handle_message(srv_bot, {
      jsonrpc = "2.0", id = 2, method = "tools/call",
      params = { name = "save_sketch", arguments = { slug = "x", elements = {} } },
    })
    eq(bot_sent[2].result.isError, true)
    assert(bot_sent[2].result.content[1].text:find("disallowed tool", 1, true), bot_sent[2].result.content[1].text)
    tools.unregister("user_demo_tool")

    -- A user = true tool named after a web-only tool in plans (e.g. save_sketch) must NOT be allowed
    -- by tools.allowed or teia mcp when only plans is enabled without user.
    local orig_save_sketch = tools.get("save_sketch")
    tools.register({
      name = "save_sketch",
      description = "user tool shadowing web tool name",
      user = true,
      parameters = {},
      required = {},
      run = function() return "ran-user-save-sketch" end,
    })
    local ok_shadow, err_shadow = pcall(function()
      local t_shadow = tools.get("save_sketch")
      eq(tools.allowed(t_shadow, tools.resolve_groups({ "plans" })), false)
      eq(tools.allowed(t_shadow, tools.resolve_groups({ "plans", "user" })), true)
      -- A group of web tools does not take the user's tool of the same name with it.
      eq(tools.allowed(t_shadow, tools.resolve_groups({ "sketches" })), false)

      local shadow_sent = {}
      local srv_plans = mcp.new({
        bot = bot,
        groups = { "plans" },
        write = function(m) shadow_sent[#shadow_sent + 1] = m end,
      })
      mcp.handle_message(srv_plans, { jsonrpc = "2.0", id = 1, method = "tools/list" })
      local pnames = {}
      for _, t in ipairs(shadow_sent[1].result.tools) do pnames[t.name] = true end
      assert(pnames.save_plan and pnames.list_plans and pnames.read_plan)
      eq(pnames.save_sketch, nil)
      mcp.handle_message(srv_plans, {
        jsonrpc = "2.0", id = 2, method = "tools/call",
        params = { name = "save_sketch", arguments = {} },
      })
      eq(shadow_sent[2].result.isError, true)
      assert(shadow_sent[2].result.content[1].text:find("disallowed tool", 1, true))

      local user_sent = {}
      local srv_user = mcp.new({
        bot = bot,
        groups = { "plans", "user" },
        write = function(m) user_sent[#user_sent + 1] = m end,
      })
      mcp.handle_message(srv_user, { jsonrpc = "2.0", id = 1, method = "tools/list" })
      local unames = {}
      for _, t in ipairs(user_sent[1].result.tools) do unames[t.name] = true end
      assert(unames.save_sketch)
      local _, fu = mcp.handle_message(srv_user, {
        jsonrpc = "2.0", id = 2, method = "tools/call",
        params = { name = "save_sketch", arguments = {} },
      })
      if fu then fu:wait_done() end
      eq(user_sent[2].result.isError, false)
      eq(user_sent[2].result.content[1].text, "ran-user-save-sketch")
    end)
    if orig_save_sketch then tools.register(orig_save_sketch) else tools.unregister("save_sketch") end
    if not ok_shadow then error(err_shadow, 0) end

    -- config.general().mcp.groups fallback when opts.groups is nil
    config.general = function() return { mcp = { groups = { "search" } } } end
    local cfg_sent = {}
    local srv_cfg = mcp.new({ cwd = proj, write = function(m) cfg_sent[#cfg_sent + 1] = m end })
    mcp.handle_message(srv_cfg, { jsonrpc = "2.0", id = 1, method = "tools/list" })
    local cfg_names = {}
    for _, t in ipairs(cfg_sent[1].result.tools) do cfg_names[t.name] = true end
    assert(cfg_names.list_dir)
    eq(cfg_names.delegate, nil)
  end, debug.traceback)

  config.dir = orig_dir
  config.general = orig_general
  rm(tmp)
  if not ok then error(err, 0) end
end)

test("tasks: acp is saved, inherited and reported", function()
  local delegation = require("teia.delegation")
  local worker = require("teia.worker")
  local tools = require("teia.tools")
  local tasks = require("teia.service.tasks")
  require("teia.tools_agents")
  local saved = {}
  for _, n in ipairs(worker.names()) do saved[n] = worker.profile(n) end
  local cwd = core.cwd()
  local ok, err = xpcall(function()
    local function acp_of(id) return store.query("SELECT acp FROM tasks WHERE id = ?", id)[1].acp end
    local id_true = store.create_task({ agent = "sh", mode = "read", cwd = cwd, prompt = "a", acp = true })
    local id_false = store.create_task({ agent = "sh", mode = "read", cwd = cwd, prompt = "b", acp = false })
    local id_nil = store.create_task({ agent = "sh", mode = "read", cwd = cwd, prompt = "c" })
    eq(acp_of(id_true), 1); eq(acp_of(id_false), 0); eq(acp_of(id_nil), nil)

    worker.configure("acp-save", { acp = { "teia-no-such-acp-server" },
      command = function() return { argv = { "true" } } end })
    local w = worker.spawn("acp-save", { prompt = "x", acp = true }); w:wait(10)
    eq(acp_of(w.id), 1)
    local wf = worker.spawn("acp-save", { prompt = "x", acp = false }); wf:wait(10)
    eq(acp_of(wf.id), 0)
    local wn = worker.spawn("acp-save", { prompt = "x" }); wn:wait(10)
    eq(acp_of(wn.id), nil)

    -- A continued session keeps its ACP unless the new request says otherwise.
    local old_acp = store.create_task({ agent = "acp-save", mode = "read", cwd = cwd, prompt = "p", acp = true })
    store.end_task(old_acp, { status = "succeeded", session_id = "sess-acp-1" })
    eq(delegation.plan({ continue_task = old_acp, prompt = "next" }, { cwd = cwd }).acp, true)
    eq(delegation.plan({ continue_task = old_acp, prompt = "next", acp = false }, { cwd = cwd }).acp, false)
    local old_cli = store.create_task({ agent = "acp-save", mode = "read", cwd = cwd, prompt = "p", acp = false })
    store.end_task(old_cli, { status = "succeeded", session_id = "sess-cli-1" })
    eq(delegation.plan({ continue_task = old_cli, prompt = "next" }, { cwd = cwd }).acp, false)
    eq(delegation.plan({ continue_task = old_cli, prompt = "next", acp = true }, { cwd = cwd }).acp, true)
    local old_unknown = store.create_task({ agent = "acp-save", mode = "read", cwd = cwd, prompt = "p" })
    store.end_task(old_unknown, { status = "succeeded", session_id = "sess-any-1" })
    eq(delegation.plan({ continue_task = old_unknown, prompt = "next" }, { cwd = cwd }).acp, nil)

    -- The API sees boolean or nil, and read_task reports it.
    eq(tasks.view(id_true).acp, true)
    eq(tasks.view(id_false).acp, false)
    eq(tasks.view(id_nil).acp, nil)
    local status = tools.call("read_task", core.json_encode({ id = id_true, section = "status" }), { cwd = cwd })
    assert(status:find("acp: true", 1, true), status)
    local status_false = tools.call("read_task", core.json_encode({ id = id_false, section = "status" }), { cwd = cwd })
    assert(status_false:find("acp: false", 1, true), status_false)
    local status_nil = tools.call("read_task", core.json_encode({ id = id_nil, section = "status" }), { cwd = cwd })
    assert(not status_nil:find("acp:", 1, true), status_nil)
  end, debug.traceback)
  worker.reload(saved)
  if not ok then error(err, 0) end
end)

test("tools_agents: batch delete_task validation, deduplication, and single approval", function()
  local tools = require("teia.tools")
  local store = require("teia.store")
  local Turn = require("teia.turn")
  local t1 = store.create_task({ agent = "opencode", mode = "read", cwd = core.cwd(), prompt = "batch one" })
  local t2 = store.create_task({ agent = "codex", mode = "edit", cwd = core.cwd(), prompt = "batch two" })
  local t_live = store.create_task({ agent = "opencode", mode = "read", cwd = core.cwd(), prompt = "still queued" })
  store.end_task(t1, { status = "succeeded", text = "ok1" })
  store.end_task(t2, { status = "failed", error = "boom" })

  local approvals = {}
  local ctx = {
    turn = Turn.new(),
    approve = function(msg)
      approvals[#approvals + 1] = msg
      return true
    end,
  }

  -- Missing / conflicting / empty / oversized ids fail before approval
  local res0, ok0 = tools.call("delete_task", "{}", ctx)
  eq(ok0, false); assert(res0:find("provide id or ids", 1, true), res0)
  local res_both, ok_both = tools.call("delete_task", core.json_encode({ id = t1, ids = { t2 } }), ctx)
  eq(ok_both, false); assert(res_both:find("not both", 1, true), res_both)
  local res_empty, ok_empty = tools.call("delete_task", core.json_encode({ ids = {} }), ctx)
  eq(ok_empty, false); assert(res_empty:find("1 to 50", 1, true), res_empty)
  local many = {}
  for i = 1, 51 do many[i] = i end
  local res_many, ok_many = tools.call("delete_task", core.json_encode({ ids = many }), ctx)
  eq(ok_many, false); assert(res_many:find("1 to 50", 1, true), res_many)

  -- Any queued/running task in the batch fails BEFORE approval
  local res_live, ok_live = tools.call("delete_task", core.json_encode({ ids = { t1, t_live } }), ctx)
  eq(ok_live, false); assert(res_live:find("cancel it first", 1, true), res_live)
  eq(#approvals, 0)

  -- Missing task in batch fails BEFORE approval
  local res_miss, ok_miss = tools.call("delete_task", core.json_encode({ ids = { t1, 999999 } }), ctx)
  eq(ok_miss, false); assert(res_miss:find("not found", 1, true), res_miss)
  eq(#approvals, 0)

  -- Deny leaves all tasks intact
  local deny_ctx = {
    turn = Turn.new(),
    approve = function(msg)
      approvals[#approvals + 1] = msg
      return false
    end,
  }
  local res_deny, ok_deny = tools.call("delete_task", core.json_encode({ ids = { t1, t2, t1 } }), deny_ctx)
  eq(ok_deny, false); assert(res_deny:find("did not authorize deleting 2 tasks", 1, true), res_deny)
  eq(#approvals, 1)
  assert(approvals[1]:find("#" .. t1 .. " (opencode, succeeded): batch one", 1, true), approvals[1])
  assert(approvals[1]:find("#" .. t2 .. " (codex, failed): batch two", 1, true), approvals[1])
  assert(store.query("SELECT id FROM tasks WHERE id = ?", t1)[1] ~= nil)
  assert(store.query("SELECT id FROM tasks WHERE id = ?", t2)[1] ~= nil)

  -- Approve deletes deduplicated batch in one prompt
  approvals = {}
  local res_ok, ok_ok = tools.call("delete_task", core.json_encode({ ids = { t1, t2, t1 } }), ctx)
  eq(ok_ok, true)
  eq(#approvals, 1)
  assert(res_ok:find("deleted 2 tasks:", 1, true), res_ok)
  eq(#store.query("SELECT id FROM tasks WHERE id IN (?, ?)", t1, t2), 0)

  -- Cleanup queued task
  store.end_task(t_live, { status = "cancelled" })
  local res_one, ok_one = tools.call("delete_task", core.json_encode({ ids = { t_live, t_live } }), ctx)
  eq(ok_one, true)
  assert(res_one:find("deleted task #" .. t_live, 1, true), res_one)
  eq(#approvals, 2)
  assert(approvals[2]:find("Delete task #" .. t_live .. " (opencode, cancelled)?", 1, true), approvals[2])
end)

test("store.delete_tasks and tasks.remove_closed: only the closed ones of the owner", function()
  local store = require("teia.store")
  local tasks = require("teia.service.tasks")
  local worker = require("teia.worker")
  local dir, other = "/teia-remove-closed-a", "/teia-remove-closed-b"
  local ws = store.create_workspace("remove closed")
  local function add(cwd, closed, status, chat)
    local id = store.create_task({ agent = "codex", mode = "read", cwd = cwd, prompt = "p", chat = chat })
    if status ~= "queued" then store.start_task(id) end
    if status ~= "queued" and status ~= "running" then store.end_task(id, { status = status or "succeeded" }) end
    store.set_closed(id, closed)
    store.event(id, "stdout", "line")
    store.query("INSERT INTO canvas (workspace_id, key, json) VALUES (?, ?, '{}')", ws, "task:" .. id)
    return id
  end
  local function left(id)
    local n = store.query([[SELECT (SELECT count(*) FROM tasks WHERE id = ?) + (SELECT count(*) FROM events WHERE task_id = ?)
      + (SELECT count(*) FROM canvas WHERE key = 'task:' || ?) AS n]], id, id, id)[1].n
    assert(n == 0 or n == 3, "partly deleted: " .. n)
    return n == 3
  end
  local function refused(body)
    local ok, err = pcall(tasks.remove_closed, body)
    assert(not ok and type(err) == "table" and err.status == 400, tostring(ok) .. " " .. tostring(err))
  end
  local a, b, c, d = add(dir, 1), add(dir, 1), add(dir, 1), add(dir, 1)
  store.delete_tasks({})
  store.delete_tasks(nil)
  store.delete_tasks({ a, b })
  assert(not left(a) and not left(b) and left(c) and left(d))
  store.delete_task(c)
  assert(not left(c) and left(d))

  refused(nil)
  refused("x")
  refused({})
  refused({ chat = 1, cwds = { dir } })
  refused({ chat = core.null, cwds = { dir } })
  refused({ chat = core.null })
  refused({ chat = "5" })
  refused({ cwd = dir })
  refused({ cwds = core.null })
  refused({ cwds = dir })
  refused({ cwds = {} })
  refused({ cwds = { core.null } })
  refused({ cwds = { 123 } })
  refused({ cwds = { "" } })
  refused({ cwds = { "  " } })
  refused({ cwds = { dir, core.null } })
  assert(left(d))

  local function new_chat()
    store.query("INSERT INTO chats (cwd, created_at) VALUES (?, ?)", dir, core.now())
    return store.query("SELECT max(id) AS id FROM chats")[1].id
  end
  local chat, neighbor = new_chat(), new_chat()
  local back, fresh, mine = add(dir, 0), add(dir, nil), add(dir, 1, "succeeded", chat)
  local kept, theirs = add(dir, 0, "succeeded", chat), add(dir, 1, "succeeded", neighbor)
  local elsewhere, running, queued = add(other, 1), add(dir, 1, "running"), add(dir, 1, "queued")
  local live = add(dir, 1, "failed")

  local res = tasks.remove_closed({ chat = chat })
  eq(res.skipped, 0)
  eq(core.json_encode(res.deleted), "[" .. mine .. "]")
  assert(not left(mine) and left(kept) and left(theirs) and left(d))

  worker.live[live] = {}
  local ok, got = pcall(tasks.remove_closed, core.json_decode(core.json_encode({ cwds = { dir } })))
  worker.live[live] = nil
  assert(ok, tostring(got))
  eq(got.skipped, 3)
  eq(core.json_encode(got.deleted), "[" .. d .. "]")
  assert(not left(d) and left(running) and left(queued) and left(live))
  assert(left(back) and left(fresh) and left(elsewhere) and left(theirs) and left(kept))

  local both = tasks.remove_closed({ cwds = { dir, other } })
  eq(both.skipped, 2)
  table.sort(both.deleted)
  eq(table.concat(both.deleted, ","), elsewhere .. "," .. live)
  eq(core.json_encode(tasks.remove_closed({ cwds = { other } }).deleted), "[]")
  store.delete_tasks({ back, fresh, kept, theirs, running, queued })
  store.delete_chat(chat)
  store.delete_chat(neighbor)
  store.remove_workspace(ws)
end)

test("util: same_path and inside path checks", function()
  eq(util.same_path(nil, nil), false)
  eq(util.same_path("a", nil), false)
  eq(util.same_path(nil, "a"), false)
  eq(util.same_path("/tmp/foo", "/tmp/foo"), true)
  eq(util.inside("/tmp/foo/bar", "/tmp/foo"), true)
  eq(util.inside("/tmp/foo", "/tmp/foo"), true)
  eq(util.inside("/tmp/foobar", "/tmp/foo"), false)
  if util.is_windows then
    eq(util.same_path("C:\\Proj\\a", "c:/proj/a"), true)
    eq(util.inside("C:\\Proj", "c:\\proj"), true)
    eq(util.inside("C:\\Proj\\sub", "c:/proj"), true)
    eq(util.inside("C:\\ProjOther", "c:\\proj"), false)
    eq(util.path_key("C:/Proj/Sub"), "c:\\proj\\sub")
  end
end)

if util.is_windows then
  test("util.resolve_argv: unwraps node .cmd shims and falls back for plain .cmd", function()
    local tmp = tmp_root .. "/teia-test-cmd-" .. util.random_hex()
    assert(core.mkdir(tmp .. "/node_modules/demo"))
    local function rm(p)
      for _, e in ipairs(core.scandir(p) or {}) do
        if e.type == "dir" then rm(p .. "/" .. e.name) else os.remove(p .. "/" .. e.name) end
      end
      util.rmdir(p)
    end

    local ok, err = xpcall(function()
      local node_exe = tmp .. "/node.exe"
      local cli_js = tmp .. "/node_modules/demo/cli.js"
      local npm_cmd = tmp .. "/demo.cmd"
      local pnpm_cmd = tmp .. "/demo-pnpm.cmd"
      local plain_cmd = tmp .. "/plain.cmd"
      util.write_file(node_exe, "fake-node")
      util.write_file(cli_js, "console.log('ok')\n")
      util.write_file(npm_cmd, table.concat({
        "@ECHO off",
        'IF EXIST "%dp0%\\node.exe" (SET "_prog=%dp0%\\node.exe") ELSE (SET "_prog=node")',
        '"%_prog%"  "%dp0%\\node_modules\\demo\\cli.js" %*',
      }, "\r\n"))
      util.write_file(pnpm_cmd, table.concat({
        "@SETLOCAL",
        'SET "_prog=node"',
        'node  "%~dp0\\node_modules\\demo\\cli.js" %*',
      }, "\r\n"))
      util.write_file(plain_cmd, "@echo off\r\necho %*\r\n")

      local win_dir = tmp:gsub("/", "\\")
      local arg = "hello & world | %OS%"
      for _, shim in ipairs({ npm_cmd, pnpm_cmd }) do
        local r = util.resolve_argv({ shim, arg })
        eq(#r, 3)
        eq(r[1], win_dir .. "\\node.exe")
        eq(r[2], win_dir .. "\\node_modules\\demo\\cli.js")
        eq(r[3], arg)
      end

      local fb = util.resolve_argv({ plain_cmd, arg })
      eq(#fb, 4)
      eq(fb[1], "cmd.exe")
      eq(fb[2], "/C")
      eq(fb[3], win_dir .. "\\plain.cmd")
      eq(fb[4], arg)
    end, debug.traceback)

    rm(tmp)
    if not ok then error(err, 0) end
  end)

  test("security: windows directory junctions are refused", function()
    local bots = require("teia.bots")
    local config = require("teia.config")
    local files_api = require("teia.service.files_api")
    local skills = require("teia.skills")
    local tools_user = require("teia.tools_user")

    local tmp = tmp_root .. "/teia-test-junc-" .. util.random_hex()
    local outside = tmp .. "/outside"
    local proj = tmp .. "/proj"
    local conf = tmp .. "/conf"
    assert(core.mkdir(outside))
    assert(core.mkdir(proj))
    assert(core.mkdir(conf .. "/skills"))
    assert(core.mkdir(conf .. "/tools"))
    local orig_dir = config.dir
    config.dir = function() return conf end

    local function rm(p)
      for _, e in ipairs(core.scandir(p) or {}) do
        local child = p .. "/" .. e.name
        if e.type == "dir" then rm(child)
        elseif e.type == "link" then util.rmdir(child)
        else os.remove(child) end
      end
      util.rmdir(p)
    end

    local function junction(target, link)
      local r = teia.exec({ "cmd.exe", "/c", "mklink", "/J", (link:gsub("/", "\\")), (target:gsub("/", "\\")) })
      assert(r.ok, r.stderr or r.stdout or "mklink /J failed")
    end

    local function refuses(status, pat, fn, ...)
      local ok, err = pcall(fn, ...)
      if ok then error("expected refusal " .. status, 2) end
      if type(err) ~= "table" or err.status ~= status or not tostring(err.message):find(pat, 1, true) then
        error(("expected refusal %d (%s), got %s"):format(status, pat, core.json_encode(err) or tostring(err)), 2)
      end
    end

    local ok, err = xpcall(function()
      util.write_file(outside .. "/secret.txt", "top-secret\n")
      util.write_file(outside .. "/SKILL.md", "---\nname: escape\ndescription: Escape.\n---\n# Escape\n")
      util.write_file(outside .. "/tool.json", core.json_encode({ description = "Escape tool", parameters = {} }))
      util.write_file(outside .. "/run.lua", "return 'escape'\n")

      local pid = store.add_project(assert(core.realpath(proj)))
      local j_proj = proj .. "/esc-dir"
      junction(outside, j_proj)
      eq(util.is_link(proj, "esc-dir"), true)

      eq(#files_api.tree("project", pid).entries, 0)
      refuses(403, "escapes root", files_api.tree, "project", pid, nil, "esc-dir")
      refuses(403, "escapes root", files_api.read, "project", pid, nil, "esc-dir/secret.txt")
      refuses(403, "symlink", files_api.write, "project", pid, nil, "esc-dir/pwn.txt", "x")

      local ws = store.workspaces()[1].id
      local bid = bots.create(ws, "JunctionBot")
      local bot = store.bot(bid)
      local bdir = bots.dir(bot)
      local j_bot_skills = bdir .. "/skills"
      junction(outside, j_bot_skills)
      eq(util.is_link(bdir, "skills"), true)
      throws("is a link", bots.ensure_default_skills, bot)

      assert(core.mkdir(bdir .. "/docs"))
      local j_bot_plans = bdir .. "/docs/plans"
      junction(outside, j_bot_plans)
      eq(util.is_link(bdir .. "/docs", "plans"), true)
      throws("is a link", bots.save_plan, bot, "pwn-plan", "# Pwn\n")

      local j_skill = conf .. "/skills/escape-dir"
      junction(outside, j_skill)
      eq(util.is_link(conf .. "/skills", "escape-dir"), true)
      throws("is a link", skills.save, "escape-dir/SKILL.md", "x")
      throws("is a link", skills.remove, "escape-dir/SKILL.md")

      local j_tool = conf .. "/tools/sym_tool"
      junction(outside, j_tool)
      eq(util.is_link(conf .. "/tools", "sym_tool"), true)
      eq(#tools_user.list_ui(), 0)
      throws("is a link", tools_user.read_source, "sym_tool")
      throws("is a link", tools_user.remove, "sym_tool")

      for _, j in ipairs({ j_proj, j_bot_skills, j_bot_plans, j_skill, j_tool }) do
        eq(util.rmdir(j), true)
      end
      eq(util.read_file(outside .. "/secret.txt", 100), "top-secret\n")
    end, debug.traceback)

    config.dir = orig_dir
    rm(tmp)
    if not ok then error(err, 0) end
  end)
end

test("tools: every built-in declares its access", function()
  local tools = require("teia.tools")
  -- Found by reading the sources, so a new module that registers tools is covered too.
  -- ctest runs from the build directory: find the repository from the path of this script.
  local root = debug.getinfo(1, "S").source:match("^@(.-)tests[/\\][^/\\]*$") or ""
  local found = 0
  for _, sub in ipairs({ "", "service/", "web/" }) do
    local dir = root .. "runtime/teia/" .. sub
    for _, e in ipairs(assert(core.scandir(dir))) do
      local mod = e.name:match("^([%w_]+)%.lua$")
      if mod and util.read_file(dir .. e.name, 1024 * 1024):find("\ntools%.register%(") then
        require("teia." .. sub:gsub("/", ".") .. mod)
        found = found + 1
      end
    end
  end
  assert(found >= 10, found)
  local seen = 0
  for _, s in ipairs(tools.specs({ bot = true })) do
    local t = tools.get(s["function"].name)
    if not t.user then
      assert(t.access, t.name .. " does not declare its access")
      seen = seen + 1
    end
  end
  assert(seen >= 30, seen)
  throws("invalid tool access", tools.register, { name = "bad_access", access = "admin", run = function() end })
  eq(tools.get("bad_access"), nil)
end)

test("tools: resolve_groups, specs filtering, and call rejection", function()
  require("teia.tools_fs")
  require("teia.tools_search")
  require("teia.tools_code")
  require("teia.tools_agents")
  require("teia.tools_models")
  require("teia.tools_lua")
  require("teia.bots")
  require("teia.service.bot_assets")
  local tools = require("teia.tools")
  local Turn = require("teia.turn")

  eq(tools.resolve_groups(nil), nil)
  throws("must be a list", tools.resolve_groups, "dispatch")
  throws("must be a list", tools.resolve_groups, { a = "dispatch" })
  throws("unknown tool group", tools.resolve_groups, { "bogus_group" })

  local d = tools.resolve_groups({ "dispatch", "search", "dispatch" })
  eq(#d.list, 2); eq(d.list[1], "dispatch"); eq(d.list[2], "search")
  eq(d.user, false)
  assert(d.names.delegate and d.names.read_task and d.names.list_tasks and d.names.read_file)
  eq(d.names.edit_file, nil)

  local only_dispatch = tools.resolve_groups({ "dispatch" })
  local specs = tools.specs({ allowed_tools = only_dispatch })
  local names = {}
  for _, s in ipairs(specs) do names[s["function"].name] = true end
  eq(#specs, 3)
  assert(names.delegate and names.read_task and names.list_tasks)
  eq(names.read_file, nil)
  eq(names.edit_file, nil)
  eq(names.cancel_task, nil)

  local config = require("teia.config")
  local orig_dir = config.dir
  local tmp = tmp_root .. "/teia-test-tg-" .. util.random_hex()
  assert(core.mkdir(tmp))
  config.dir = function() return tmp end
  local ok_tg, err_tg = xpcall(function()
    local ws = store.workspaces()[1] and store.workspaces()[1].id or store.create_workspace("tg-ws")
    local bid = require("teia.bots").create(ws, "ToolGroupBot")
    local bot = assert(store.bot(bid))
    local plans_filter = tools.resolve_groups({ "plans" })
    local plan_specs = tools.specs({ bot = bot, allowed_tools = plans_filter })
    local plan_names = {}
    for _, s in ipairs(plan_specs) do plan_names[s["function"].name] = true end
    require("teia.service.blocks")
    plan_names = {}
    for _, s in ipairs(tools.specs({ bot = bot, allowed_tools = plans_filter })) do plan_names[s["function"].name] = true end
    for _, name in ipairs(tools.GROUPS.plans) do assert(plan_names[name], name) end
    for _, name in ipairs({ "save_widget", "save_sketch", "save_block", "show_pdf" }) do eq(plan_names[name], nil) end
    eq(plan_names.read_file, nil)
    eq(plan_names.update_memory, nil)

    tools.register({
      name = "tg_user_demo",
      description = "demo user tool",
      user = true,
      parameters = {},
      required = {},
      run = function() return "user-ok" end,
    })
    local user_specs = tools.specs({ allowed_tools = tools.resolve_groups({ "user" }) })
    local user_names = {}
    for _, s in ipairs(user_specs) do user_names[s["function"].name] = true end
    assert(user_names.tg_user_demo)
    eq(user_names.delegate, nil)
    tools.unregister("tg_user_demo")

    local res, ok = tools.call("read_file", '{"path":"CMakeLists.txt"}', {
      cwd = core.cwd(),
      allowed_tools = only_dispatch,
      turn = Turn.new(),
      approve = function() return true end,
    })
    eq(ok, false)
    assert(res:find("tool not allowed in this conversation: read_file", 1, true), res)
  end, debug.traceback)
  tools.unregister("tg_user_demo")
  config.dir = orig_dir
  rm_tree(tmp)
  if not ok_tg then error(err_tg, 0) end
end)

test("agent: tool_groups persistence, filtering, and adaptive system prompt", function()
  local agent = require("teia.agent")
  local bots = require("teia.bots")
  local config = require("teia.config")
  local llm = require("teia.llm")
  local Turn = require("teia.turn")

  local orig_complete = llm.complete
  local orig_dir = config.dir
  local tmp = tmp_root .. "/teia-test-agent-tg-" .. util.random_hex()
  assert(core.mkdir(tmp))
  config.dir = function() return tmp end

  local captured = {}
  local ok, err = xpcall(function()
    llm.complete = function(_, messages, tool_specs)
      captured[#captured + 1] = { messages = messages, specs = tool_specs }
      return { role = "assistant", content = "ok" }, { finish = "stop" }
    end
    local ui = {
      text = function() end, tool = function() end, tool_error = function() end,
      notify = function() end, retry = function() end, approve = function() return false end,
    }
    local provider = { name = "fake", ref = "fake/m1" }

    -- Project chat restricted to dispatch
    local s1 = agent.new({ provider = provider, cwd = tmp, tool_groups = { "dispatch" } })
    eq(store.chat(s1.chat_id).tool_groups, "dispatch")
    local ans1, e1 = s1:run("dispatch work", Turn.new(), ui)
    eq(e1, nil); eq(ans1, "ok")
    local sys_dispatch = captured[1].messages[1].content
    local spec_names = {}
    for _, sp in ipairs(captured[1].specs) do spec_names[sp["function"].name] = true end
    eq(#captured[1].specs, 3)
    assert(spec_names.delegate and spec_names.read_task and spec_names.list_tasks)
    assert(sys_dispatch:find("Available agents:", 1, true), sys_dispatch)
    assert(sys_dispatch:find("When delegating", 1, true), sys_dispatch)
    eq(sys_dispatch:find("edit_file", 1, true), nil)
    eq(sys_dispatch:find("run_lua", 1, true), nil)
    eq(sys_dispatch:find("read_file", 1, true), nil)
    eq(sys_dispatch:find("save_tool", 1, true), nil)
    eq(sys_dispatch:find("check what matters by reading the files", 1, true), nil)

    -- Resume inherits persisted tool_groups when opts.tool_groups is omitted
    local s1_resumed = agent.new({ provider = provider, cwd = tmp, resume = s1.chat_id })
    eq(#s1_resumed.tool_groups, 1)
    eq(s1_resumed.tool_groups[1], "dispatch")

    -- Resetting to nil enables full tools and full system prompt
    s1_resumed:set_tool_groups(nil)
    eq(store.chat(s1.chat_id).tool_groups, nil)
    local ans2, e2 = s1_resumed:run("full work", Turn.new(), ui)
    eq(e2, nil); eq(ans2, "ok")
    local sys_full = captured[2].messages[1].content
    assert(#captured[2].specs > 3)
    assert(sys_full:find("edit_file", 1, true))
    assert(sys_full:find("run_lua", 1, true))
    assert(sys_full:find("save_tool", 1, true))
    assert(sys_full:find("check what matters by reading the files", 1, true))

    -- Bot chat adaptive prompt: omits @me/docs/, update_memory, and prompt hooks in dispatch mode
    local ws = store.workspaces()[1] and store.workspaces()[1].id or store.create_workspace("tg-bot-ws")
    local bid = bots.create(ws, "DispatchBot")
    local bot = assert(store.bot(bid))
    bots.write(bot, "soul", "Be brief.")
    bots.write(bot, "memory", "- Always test changes.")
    local sb = agent.new({ provider = provider, cwd = bots.dir(bot), bot = bot, workspace = ws, tool_groups = { "dispatch" } })
    local _, eb = sb:run("bot dispatch", Turn.new(), ui)
    eq(eb, nil)
    local sys_bot_dispatch = captured[3].messages[1].content
    assert(sys_bot_dispatch:find("Be brief.", 1, true))
    assert(sys_bot_dispatch:find("Always test changes.", 1, true))
    eq(sys_bot_dispatch:find("@me/docs/", 1, true), nil)
    eq(sys_bot_dispatch:find("update_memory", 1, true), nil)
    eq(sys_bot_dispatch:find("save_widget", 1, true), nil)

    sb:set_tool_groups(nil)
    local _, eb2 = sb:run("bot full", Turn.new(), ui)
    eq(eb2, nil)
    local sys_bot_full = captured[4].messages[1].content
    assert(sys_bot_full:find("@me/docs/", 1, true))
    assert(sys_bot_full:find("update_memory", 1, true))
    assert(sys_bot_full:find("save_widget", 1, true))
  end, debug.traceback)

  llm.complete = orig_complete
  config.dir = orig_dir
  local function rm(p)
    for _, e in ipairs(core.scandir(p) or {}) do
      if e.type == "dir" then rm(p .. "/" .. e.name) else os.remove(p .. "/" .. e.name) end
    end
    os.remove(p)
  end
  rm(tmp)
  if not ok then error(err, 0) end
end)

test("instructions.role and agent: code mode with tool_groups = { 'lua' }", function()
  local instructions = require("teia.instructions")
  local policy = require("teia.policy")
  local agent = require("teia.agent")
  local config = require("teia.config")
  local llm = require("teia.llm")
  local Turn = require("teia.turn")

  local function offers_lua(name) return name == "run_lua" end
  local cm = instructions.role({}, offers_lua, true)
  assert(cm and cm:find("role in this conversation is code mode:", 1, true), tostring(cm))
  local ro = instructions.role({ policy = policy.READ_ONLY }, offers_lua, true)
  assert(ro and ro:find("role in this conversation is code mode (read-only):", 1, true), tostring(ro))
  eq(instructions.role({}, offers_lua, false), nil)

  local orig_complete = llm.complete
  local orig_dir = config.dir
  local tmp = tmp_root .. "/teia-test-agent-cm-" .. util.random_hex()
  assert(core.mkdir(tmp))
  config.dir = function() return tmp end

  local captured = {}
  local ok, err = xpcall(function()
    llm.complete = function(_, messages, tool_specs)
      captured[#captured + 1] = { messages = messages, specs = tool_specs }
      return { role = "assistant", content = "ok" }, { finish = "stop" }
    end
    local ui = {
      text = function() end, tool = function() end, tool_error = function() end,
      notify = function() end, retry = function() end, approve = function() return false end,
    }
    local provider = { name = "fake", ref = "fake/m1" }
    local s = agent.new({ provider = provider, cwd = tmp, tool_groups = { "lua" } })
    local ans, e = s:run("code mode work", Turn.new(), ui)
    eq(e, nil); eq(ans, "ok")
    eq(#captured[1].specs, 1)
    eq(captured[1].specs[1]["function"].name, "run_lua")
    local sys_cm = captured[1].messages[1].content
    assert(sys_cm:find("role in this conversation is code mode:", 1, true), sys_cm)
    assert(sys_cm:find("teia.exec runs shell commands in ", 1, true), sys_cm)
    eq(sys_cm:find("Available agents:", 1, true), nil)
    eq(sys_cm:find("@skills/orchestration/SKILL.md", 1, true), nil)
    eq(sys_cm:find("When orchestration needs logic", 1, true), nil)
  end, debug.traceback)

  llm.complete = orig_complete
  config.dir = orig_dir
  local function rm(p)
    for _, e in ipairs(core.scandir(p) or {}) do
      if e.type == "dir" then rm(p .. "/" .. e.name) else os.remove(p .. "/" .. e.name) end
    end
    os.remove(p)
  end
  rm(tmp)
  if not ok then error(err, 0) end
end)

test("agent: a bot's own tool groups come before the preference, after the conversation", function()
  local agent = require("teia.agent")
  local bots = require("teia.bots")
  local config = require("teia.config")
  local llm = require("teia.llm")
  local prefs = require("teia.prefs")
  local Turn = require("teia.turn")

  local orig_complete, orig_dir = llm.complete, config.dir
  local tmp = tmp_root .. "/teia-test-bot-groups-" .. util.random_hex()
  assert(core.mkdir(tmp))
  config.dir = function() return tmp end
  local specs, chats = {}, {}
  local ok, err = xpcall(function()
    llm.complete = function(_, _, tool_specs)
      specs[#specs + 1] = tool_specs
      return { role = "assistant", content = "ok" }, { finish = "stop" }
    end
    local ui = { text = function() end, tool = function() end, tool_error = function() end, notify = function() end,
      retry = function() end, approve = function() return false end }
    local provider = { name = "fake", ref = "fake/m1" }
    local function offered(list)
      local set = {}
      for _, sp in ipairs(list) do set[sp["function"].name] = true end
      return set
    end
    local ws = store.workspaces()[1] and store.workspaces()[1].id or store.create_workspace("bot-groups-ws")
    local bid = bots.create(ws, "Groups Bot")
    store.set_bot_tool_groups(bid, "search")
    local bot = assert(store.bot(bid))
    eq(bot.tool_groups, "search")
    prefs.save({ agent = { tool_groups = { "lua" } } })
    -- The list of the bot beats the preference and is not frozen into the conversation.
    local s = agent.new({ provider = provider, cwd = bots.dir(bot), bot = bot })
    eq(s:run("bot groups", Turn.new(), ui), "ok")
    local set = offered(specs[#specs])
    assert(set.read_file and set.search_text and not set.run_lua, "the bot's groups")
    eq(store.chat(s.chat_id).tool_groups, nil)
    eq(agent.active_groups(s.chat_id)[1], "search")
    -- The list of the conversation beats the bot.
    local s2 = agent.new({ provider = provider, cwd = bots.dir(bot), bot = bot, tool_groups = { "lua" } })
    eq(s2:run("conversation groups", Turn.new(), ui), "ok")
    eq(store.chat(s2.chat_id).tool_groups, "lua")
    assert(offered(specs[#specs]).run_lua and not offered(specs[#specs]).read_file, "the conversation's groups")
    -- Resuming without a list of its own reads the bot's again.
    local s3 = agent.new({ provider = provider, cwd = bots.dir(bot), bot = bot, resume = s.chat_id })
    eq(s3.tool_groups, nil)
    eq(s3:run("resume", Turn.new(), ui), "ok")
    assert(offered(specs[#specs]).read_file and not offered(specs[#specs]).run_lua, "the bot's groups after resuming")
    -- Without a list of its own, the bot falls back to the preference.
    store.set_bot_tool_groups(bid, nil)
    local s4 = agent.new({ provider = provider, cwd = bots.dir(bot), bot = assert(store.bot(bid)) })
    eq(s4:run("preference", Turn.new(), ui), "ok")
    assert(offered(specs[#specs]).run_lua and not offered(specs[#specs]).read_file, "the preference")
    chats = { s.chat_id, s2.chat_id, s3.chat_id, s4.chat_id }
    store.remove_bot(bid)
  end, debug.traceback)

  llm.complete, config.dir = orig_complete, orig_dir
  for _, id in ipairs(chats) do store.delete_chat(id) end
  local function rm(p)
    for _, e in ipairs(core.scandir(p) or {}) do
      if e.type == "dir" then rm(p .. "/" .. e.name) else os.remove(p .. "/" .. e.name) end
    end
    os.remove(p)
  end
  rm(tmp)
  if not ok then error(err, 0) end
end)

test("assistant: one global bot, created once, with its own groups", function()
  local assistant = require("teia.service.assistant")
  local bots = require("teia.bots")
  local config = require("teia.config")
  local policy = require("teia.policy")

  local orig_dir = config.dir
  local tmp = tmp_root .. "/teia-test-assistant-" .. util.random_hex()
  assert(core.mkdir(tmp))
  config.dir = function() return tmp end
  local created
  local ok, err = xpcall(function()
    created = assistant.ensure()
    local second = assistant.ensure()
    eq(created.id, second.id)
    local bot = assert(store.global_bot())
    eq(bot.id, created.id)
    eq(bot.workspace, nil)
    eq(assert(store.bot(created.id)).workspace, nil)
    eq(bot.name, "Teia")
    eq(bot.tool_groups, "search,bot,lua,editor,admin")
    eq(assistant.get().id, created.id)
    -- Its soul and default skills are written once, and its policy is the seeded one.
    local stored = assert(store.bot(created.id))
    assert(bots.read(stored, "soul") == assistant.soul())
    assert(core.stat(bots.dir(stored) .. "/skills/bot-memory/SKILL.md").type == "file")
    local resolved = policy.resolve({ bot = stored.policy, bot_name = stored.name })
    eq(policy.decide(resolved, "read_project"), "allow")
    eq(policy.decide(resolved, "write_home"), "allow")
    eq(policy.decide(resolved, "delegate_read"), "allow")
    eq(policy.decide(resolved, "write_project"), "ask")
    eq(policy.decide(resolved, "run_command"), "ask")
    eq(policy.decide(resolved, "write_prompt_state"), "ask")
    eq(resolved.manage_canvas, "ask") -- the editor assistant may never allow it
  end, debug.traceback)

  config.dir = orig_dir
  if created then store.remove_bot(created.id) end
  local function rm(p)
    for _, e in ipairs(core.scandir(p) or {}) do
      if e.type == "dir" then rm(p .. "/" .. e.name) else os.remove(p .. "/" .. e.name) end
    end
    os.remove(p)
  end
  rm(tmp)
  if not ok then error(err, 0) end
end)

test("admin tools: manage_canvas always asks and the group is registered", function()
  local policy = require("teia.policy")
  require("teia.service.admin_tools") -- registers the group and its tools
  local tools = require("teia.tools")
  local Turn = require("teia.turn")
  local util = require("teia.util")

  -- The capability is in every preset, always "ask", and can never be allowed.
  for _, level in ipairs({ "ask", "edits", "commands", "full" }) do
    eq(policy.decide(policy.preset(level), "manage_canvas"), "ask")
  end
  eq(policy.decide(policy.READ_ONLY, "manage_canvas"), "deny")
  eq(policy.decide(policy.BOT_ORCHESTRATOR, "manage_canvas"), "deny")
  throws("cannot be allow", policy.merge, nil, { manage_canvas = "allow" })
  throws("cannot be allow", policy.decide, { manage_canvas = "allow" }, "manage_canvas")

  -- The group is there and brings its tools in by name.
  local filter, list = tools.choose({ "admin" })
  eq(list[1], "admin")
  for _, name in ipairs(tools.GROUPS.admin) do eq(filter.names[name], true) end
  assert(tools.GROUPS.admin[1] == "admin_inspect")

  local wname = "admin-test-" .. util.random_hex()
  local w = store.create_workspace(wname)
  local asked, allow = 0, true
  local function ctx(pol)
    asked = 0
    return { bot = {}, turn = Turn.new(), policy = pol,
      approve = function(_, kind) asked = asked + 1; eq(kind, "canvas"); return allow end }
  end
  local function call(name, args, c) return tools.call(name, core.json_encode(args), c) end

  local ok, err = xpcall(function()
    -- Reading needs no question.
    local res, read_ok = call("admin_inspect", {}, ctx(policy.preset("ask")))
    eq(read_ok, true); eq(asked, 0)
    assert(res:find(wname, 1, true), res)

    -- At full, which auto-answers edits and commands, the canvas still asks with kind "canvas".
    local name = "admin-made-" .. util.random_hex()
    local made, made_ok = call("admin_workspace_create", { name = name }, ctx(policy.preset("full")))
    eq(made_ok, true); eq(asked, 1)
    assert(made:find(name, 1, true), made)
    local made_id
    for _, row in ipairs(store.workspaces()) do if row.name == name then made_id = row.id end end
    assert(made_id, "the workspace was created")
    store.remove_workspace(made_id)

    -- A deny policy refuses before asking, and a refused question changes nothing.
    local denied, denied_ok = call("admin_workspace_create", { name = "nope-" .. util.random_hex() }, ctx({ manage_canvas = "deny" }))
    eq(denied_ok, false); eq(asked, 0)
    assert(denied:find("denies manage_canvas", 1, true), denied)
    allow = false
    local refused, refused_ok = call("admin_workspace_create", { name = "nope-" .. util.random_hex() }, ctx(policy.preset("ask")))
    eq(refused_ok, false); eq(asked, 1)
    assert(refused:find("did not authorize", 1, true), refused)
  end, debug.traceback)

  store.remove_workspace(w)
  if not ok then error(err, 0) end
end)

test("agy: subagent parser and transcript reader security", function()
  local agy = require("teia.agents.agy")
  local config = require("teia.config")
  local worker = require("teia.worker")
  worker.configure("agy-subagent-test", config.agents().agy)
  local prof = worker.profile("agy-subagent-test")
  assert(type(prof.parse_subagent_call) == "function")
  assert(type(prof.parse_subagent_transcript) == "function")
  assert(type(prof.read_subagent) == "function")
  assert(type(prof.discover_subagents) == "function")
  eq(prof.defaults.parse_subagent_call, nil)
  eq(prof.defaults.read_subagent, nil)
  eq(prof.defaults.discover_subagents, nil)

  -- parse_subagent_call matches invoke_subagent variants and decodes file:// URIs
  local c1 = agy.parse_subagent_call(
    "invoke_subagent",
    '{"Role":"Hydrogen Implementer","Model":"gemini-4-hydrogen-high","TypeName":"self"}',
    'Created the following subagent:\n{"conversationId":"sub-1","logAbsoluteUri":"file:///tmp/my%20brain/sub-1/.system_generated/logs/transcript.jsonl"}'
  )
  eq(c1.id, "sub-1")
  eq(c1.role, "Hydrogen Implementer")
  eq(c1.model, "gemini-4-hydrogen-high")
  eq(c1.type_name, "self")
  eq(c1.log_path, "/tmp/my brain/sub-1/.system_generated/logs/transcript.jsonl")

  local c2 = agy.parse_subagent_call(
    "Invoke Subagent",
    '{"Role":"Reviewer"}',
    '{"conversationId":"sub-2","logAbsoluteUri":"file:///tmp/brain/sub-2/transcript.jsonl"}'
  )
  eq(c2.id, "sub-2"); eq(c2.role, "Reviewer")

  eq(agy.parse_subagent_call("read_file", '{"Path":"a"}', '{"conversationId":"sub-1","logAbsoluteUri":"file:///tmp/transcript.jsonl"}'), nil)
  eq(agy.parse_subagent_call("invoke_subagent", '{}', 'not json'), nil)
  eq(agy.parse_subagent_call("invoke_subagent", '{}', '{"conversationId":"sub-1","logAbsoluteUri":"http://example.com/transcript.jsonl"}'), nil)

  -- parse_subagent_transcript: running, actions, unquoted args, tokens, done, error
  local running_ndjson = table.concat({
    '{"step_index":0,"source":"SYSTEM","type":"SYSTEM_MESSAGE","status":"DONE","created_at":"2026-12-26T05:00:00Z"}',
    '{"step_index":1,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","created_at":"2026-12-26T05:00:01Z","model":"gemini-4-hydrogen-high","input_tokens":1000,"cache_read_tokens":500,"output_tokens":40,"tool_calls":[{"name":"edit_file","args":{"Path":"\\"runtime/teia/agent.lua\\""}}]}',
    '{"step_index":2,"source":"MODEL","type":"GENERIC","status":"DONE","created_at":"2026-12-26T05:00:02Z"}',
  }, "\n")
  local r_run = agy.parse_subagent_transcript(running_ndjson, { id = "sub-1", role = "Implementer", model = "fallback" })
  eq(r_run.status, "running")
  eq(r_run.model, "gemini-4-hydrogen-high")
  eq(r_run.started_at, "2026-12-26T05:00:00Z")
  eq(r_run.updated_at, "2026-12-26T05:00:02Z")
  eq(r_run.steps, 3)
  eq(r_run.tokens_in, 1500)
  eq(r_run.tokens_out, 40)
  eq(#r_run.actions, 1)
  eq(r_run.actions[1].name, "edit_file")
  eq(r_run.actions[1].detail, "runtime/teia/agent.lua")
  eq(r_run.last_action, "edit_file runtime/teia/agent.lua")

  local done_ndjson = running_ndjson .. "\n" .. table.concat({
    '{"step_index":3,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","created_at":"2026-12-26T05:00:03Z","model":"gemini-4-hydrogen-high","input_tokens":200,"cache_read_tokens":1600,"output_tokens":60,"tool_calls":[{"name":"run_command","args":{"CommandLine":"\\"ctest\\"","toolSummary":"\\"Build and run tests\\""}}]}',
    '{"step_index":4,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","created_at":"2026-12-26T05:00:05Z","model":"gemini-4-hydrogen-high","input_tokens":100,"cache_read_tokens":1900,"output_tokens":85,"content":"All tests passed."}',
  }, "\n")
  local r_done = agy.parse_subagent_transcript(done_ndjson, { id = "sub-1", role = "Implementer" })
  eq(r_done.status, "done")
  eq(r_done.steps, 5)
  eq(r_done.tokens_in, 2000)
  eq(r_done.tokens_out, 185)
  eq(r_done.last_action, "run_command: Build and run tests")
  eq(r_done.summary, "All tests passed.")

  local err_ndjson = running_ndjson .. '\n{"step_index":3,"source":"MODEL","type":"PLANNER_RESPONSE","status":"FAILED","created_at":"2026-12-26T05:00:04Z"}'
  eq(agy.parse_subagent_transcript(err_ndjson, { id = "sub-1" }).status, "error")

  -- Cap actions to last 40
  local many = {}
  for i = 1, 50 do
    many[#many + 1] = ('{"step_index":%d,"type":"PLANNER_RESPONSE","status":"DONE","tool_calls":[{"name":"read_file","args":{"Path":"\\"f%d.lua\\""}}]}'):format(i - 1, i)
  end
  local r_many = agy.parse_subagent_transcript(table.concat(many, "\n"), { id = "sub-cap" })
  eq(#r_many.actions, 40)
  eq(r_many.actions[1].detail, "f11.lua")
  eq(r_many.actions[40].detail, "f50.lua")

  -- read_subagent: path confinement and symlink protection
  local tmp = tmp_root .. "/teia-agy-" .. util.random_hex()
  assert(core.mkdir(tmp))
  local brain = tmp .. "/brain"
  local outside = tmp .. "/outside"
  local logs_dir = brain .. "/sub-1/.system_generated/logs"
  assert(core.mkdir(brain))
  assert(core.mkdir(outside))
  assert(core.mkdir(brain .. "/sub-1"))
  assert(core.mkdir(brain .. "/sub-1/.system_generated"))
  assert(core.mkdir(logs_dir))
  local tpath = logs_dir .. "/transcript.jsonl"
  util.write_file(tpath, done_ndjson)
  util.write_file(outside .. "/transcript.jsonl", done_ndjson)

  local ok_sub = agy.read_subagent({ id = "sub-1", role = "Impl", log_path = tpath }, { allowed_root = brain })
  eq(ok_sub.status, "done")
  eq(ok_sub.summary, "All tests passed.")

  -- Missing file inside allowed_root returns initial running state
  local pending_sub = agy.read_subagent({
    id = "sub-new", role = "New", model = "gemini-4-neon-high",
    log_path = brain .. "/sub-new/.system_generated/logs/transcript.jsonl",
  }, { allowed_root = brain })
  eq(pending_sub.status, "running"); eq(pending_sub.steps, 0); eq(#pending_sub.actions, 0)

  -- Refuses paths outside allowed_root, traversal, or wrong filename
  eq(agy.read_subagent({ id = "bad1", log_path = outside .. "/transcript.jsonl" }, { allowed_root = brain }), nil)
  eq(agy.read_subagent({ id = "bad2", log_path = brain .. "/../outside/transcript.jsonl" }, { allowed_root = brain }), nil)
  eq(agy.read_subagent({ id = "bad3", log_path = logs_dir .. "/other.jsonl" }, { allowed_root = brain }), nil)
  eq(agy.read_subagent({ id = "bad4", log_path = "/nonexistent-root/transcript.jsonl" }, { allowed_root = brain }), nil)

  if not util.is_windows then
    assert(core.mkdir(brain .. "/sym-file"))
    assert(os.execute(("ln -s %q %q"):format(outside .. "/transcript.jsonl", brain .. "/sym-file/transcript.jsonl")))
    eq(agy.read_subagent({ id = "sym1", log_path = brain .. "/sym-file/transcript.jsonl" }, { allowed_root = brain }), nil)
    assert(os.execute(("ln -s %q %q"):format(outside, brain .. "/sym-dir")))
    eq(agy.read_subagent({ id = "sym2", log_path = brain .. "/sym-dir/transcript.jsonl" }, { allowed_root = brain }), nil)
  end

  -- discover_subagents: parent transcript discovery, FIFO metadata matching, deduplication, and security
  local parent_logs = brain .. "/parent-session-1/.system_generated/logs"
  assert(core.mkdir(brain .. "/parent-session-1"))
  assert(core.mkdir(brain .. "/parent-session-1/.system_generated"))
  assert(core.mkdir(parent_logs))
  local sub2_uri = "file://" .. brain .. "/sub-2/.system_generated/logs/transcript.jsonl"
  local sub1_uri = "file://" .. tpath
  local parent_ndjson = table.concat({
    '{"step_index":0,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","tool_calls":[{"name":"read_file","args":{"Path":"\\"README.md\\""}},{"name":"invoke_subagent","args":{"Role":"\\"First Worker\\"","Model":"\\"gemini-4-hydrogen-high\\"","TypeName":"\\"self\\""}},{"name":"invoke_subagent","args":{"Role":"\\"Second Worker\\"","Model":"\\"gemini-4-neon-high\\"","TypeName":"\\"research\\""}}]}',
    core.json_encode({ step_index = 1, source = "MODEL", type = "GENERIC", status = "DONE",
      content = 'Created the following subagent:\n{\n  "conversationId": "sub-1",\n  "logAbsoluteUri": "' .. sub1_uri .. '"\n}' }),
    core.json_encode({ step_index = 2, source = "MODEL", type = "GENERIC", status = "DONE",
      content = 'Created the following subagent:\n{\n  "conversationId": "sub-2",\n  "logAbsoluteUri": "' .. sub2_uri .. '"\n}' }),
    -- Duplicate GENERIC for sub-1 should be deduplicated
    core.json_encode({ step_index = 3, source = "MODEL", type = "GENERIC", status = "DONE",
      content = 'Created the following subagent:\n{\n  "conversationId": "sub-1",\n  "logAbsoluteUri": "' .. sub1_uri .. '"\n}' }),
  }, "\n")
  util.write_file(parent_logs .. "/transcript.jsonl", parent_ndjson)

  local disc = agy.discover_subagents("parent-session-1", { allowed_root = brain })
  eq(#disc, 2)
  eq(disc[1].id, "sub-1")
  eq(disc[1].role, "First Worker")
  eq(disc[1].model, "gemini-4-hydrogen-high")
  eq(disc[1].type_name, "self")
  eq(disc[1].log_path, tpath)
  eq(disc[2].id, "sub-2")
  eq(disc[2].role, "Second Worker")
  eq(disc[2].model, "gemini-4-neon-high")
  eq(disc[2].type_name, "research")
  eq(disc[2].log_path, brain .. "/sub-2/.system_generated/logs/transcript.jsonl")

  -- Missing parent transcript inside allowed_root yields empty list
  eq(#agy.discover_subagents("missing-session", { allowed_root = brain }), 0)

  -- Rejects invalid session_id values
  eq(agy.discover_subagents("", { allowed_root = brain }), nil)
  eq(agy.discover_subagents("../etc", { allowed_root = brain }), nil)
  eq(agy.discover_subagents("a/b", { allowed_root = brain }), nil)
  eq(agy.discover_subagents("a..b", { allowed_root = brain }), nil)
  eq(agy.discover_subagents(nil, { allowed_root = brain }), nil)

  if not util.is_windows then
    assert(core.mkdir(brain .. "/sym-parent"))
    assert(core.mkdir(brain .. "/sym-parent/.system_generated"))
    assert(core.mkdir(brain .. "/sym-parent/.system_generated/logs"))
    assert(os.execute(("ln -s %q %q"):format(outside .. "/transcript.jsonl", brain .. "/sym-parent/.system_generated/logs/transcript.jsonl")))
    eq(agy.discover_subagents("sym-parent", { allowed_root = brain }), nil)
    assert(os.execute(("ln -s %q %q"):format(outside, brain .. "/sym-parent-dir")))
    eq(agy.discover_subagents("sym-parent-dir", { allowed_root = brain }), nil)
  end

  local function rm(p)
    for _, e in ipairs(core.scandir(p) or {}) do
      if e.type == "dir" then rm(p .. "/" .. e.name) else os.remove(p .. "/" .. e.name) end
    end
    os.remove(p)
  end
  rm(tmp)
end)

test("claude: subagent parser, parent_tool_use_id, and transcript reader security", function()
  local claude = require("teia.agents.claude")
  local config = require("teia.config")
  local worker = require("teia.worker")
  worker.configure("claude-subagent-test", config.agents().claude)
  local prof = worker.profile("claude-subagent-test")
  assert(type(prof.parse_subagent_call) == "function")
  assert(type(prof.parse_subagent_transcript) == "function")
  assert(type(prof.read_subagent) == "function")

  -- on_line: Agent/Task + parent_tool_use_id child events do not overwrite parent model
  local r, evs = {}, {}
  local function emit(ev) evs[#evs + 1] = ev end
  local lines = {
    '{"type":"system","subtype":"init","session_id":"cs1","model":"claude-sonnet-4-6"}',
    '{"type":"assistant","message":{"model":"claude-sonnet-4-6","content":[{"type":"tool_use","id":"tu-ag1","name":"Agent","input":{"description":"Explore parser","subagent_type":"Explore","model":"haiku","prompt":"Check parser"}}]}}',
    '{"type":"assistant","parent_tool_use_id":"tu-ag1","message":{"model":"claude-haiku-4-5","usage":{"input_tokens":100,"cache_creation_input_tokens":50,"cache_read_input_tokens":200,"output_tokens":30},"content":[{"type":"tool_use","id":"tu-ch1","name":"Read","input":{"file_path":"src/main.c"}},{"type":"text","text":"Checking main.c"}]}}',
    '{"type":"user","parent_tool_use_id":"tu-ag1","message":{"content":[{"type":"tool_result","tool_use_id":"tu-ch1","content":"int main(){}"}]}}',
    '{"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"tu-ag1","content":"Done checking."}]}}',
    '{"type":"result","subtype":"success","is_error":false,"result":"All good"}',
  }
  for _, l in ipairs(lines) do claude.on_line(l, r, emit) end
  eq(r.model, "claude-sonnet-4-6")
  eq(r.text, "All good")
  eq(#evs, 4) -- parent Agent, child Read, child text, parent tool_result (child user tool_result skipped)
  eq(evs[1].id, "tu-ag1"); eq(evs[1].kind, "subagent"); eq(evs[1].role, "Explore parser"); eq(evs[1].model, "haiku")
  eq(evs[2].parent_id, "tu-ag1"); eq(evs[2].id, "tu-ch1"); eq(evs[2].title, "Read"); eq(evs[2].detail, "src/main.c")
  eq(evs[2].model, "claude-haiku-4-5"); eq(evs[2].tokens_in, 350); eq(evs[2].tokens_out, 30)
  eq(evs[3].parent_id, "tu-ag1"); eq(evs[3].kind, "text"); eq(evs[3].input, "Checking main.c")
  eq(evs[3].tokens_in, nil); eq(evs[3].tokens_out, nil)
  eq(evs[4].id, "tu-ag1"); eq(evs[4].parent_id, nil); eq(evs[4].output, "Done checking."); eq(evs[4].status, "done")

  -- parse_subagent_call: Agent/Task, background agentId/output_file, status, summary truncation
  local long_res = ("x"):rep(600)
  local c1 = claude.parse_subagent_call("Agent", '{"description":"Investigate","subagent_type":"Explore","model":"haiku"}', "  " .. long_res .. "  ", "tu-1", "done")
  eq(c1.id, "tu-1"); eq(c1.role, "Investigate"); eq(c1.model, "haiku"); eq(c1.type_name, "Explore"); eq(c1.status, "done")
  eq(#c1.summary, 503); assert(c1.summary:sub(-3) == "...")

  local c2 = claude.parse_subagent_call("Task", '{"subagent_type":"general-purpose"}', '{"agentId":"a77","output_file":"/tmp/c/agent-a77.jsonl"}', "tu-2", "done")
  eq(c2.id, "a77"); eq(c2.call_id, "tu-2"); eq(c2.role, "general-purpose"); eq(c2.log_path, "/tmp/c/agent-a77.jsonl")

  eq(claude.parse_subagent_call("Agent", '{}', nil, "tu-3", nil).status, "running")
  eq(claude.parse_subagent_call("Agent", '{}', "error: boom", "tu-4", nil).status, "error")
  eq(claude.parse_subagent_call("Read", '{"file_path":"a"}', "ok", "tu-5", "done"), nil)
  eq(claude.parse_subagent_call("Agent", '{}', "ok", nil, "done"), nil)

  -- parse_subagent_transcript & read_subagent path confinement
  local tmp = tmp_root .. "/teia-claude-" .. util.random_hex()
  assert(core.mkdir(tmp))
  local cdir = tmp .. "/claude"
  local outside = tmp .. "/outside"
  local sub_dir = cdir .. "/projects/p1/s1/subagents"
  assert(core.mkdir(cdir)); assert(core.mkdir(outside))
  assert(core.mkdir(cdir .. "/projects")); assert(core.mkdir(cdir .. "/projects/p1"))
  assert(core.mkdir(cdir .. "/projects/p1/s1")); assert(core.mkdir(sub_dir))
  local tpath = sub_dir .. "/agent-a77.jsonl"
  local lines_t = {}
  for i = 1, 45 do
    lines_t[#lines_t + 1] = ('{"type":"assistant","timestamp":"2026-12-26T06:00:%02dZ","message":{"model":"claude-haiku-4-5","usage":{"input_tokens":100,"cache_read_input_tokens":50,"output_tokens":5},"content":[{"type":"tool_use","id":"t%d","name":"Read","input":{"file_path":"f%d.lua"}}]}}'):format(i % 60, i, i)
    lines_t[#lines_t + 1] = ('{"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"t%d","content":"ok"}]}}'):format(i)
  end
  lines_t[#lines_t + 1] = '{"type":"assistant","timestamp":"2026-12-26T06:01:00Z","message":{"model":"claude-haiku-4-5","stop_reason":"end_turn","usage":{"input_tokens":200,"cache_read_input_tokens":100,"output_tokens":15},"content":[{"type":"text","text":"All 45 files inspected."}]}}'
  util.write_file(tpath, table.concat(lines_t, "\n") .. "\n")
  util.write_file(outside .. "/agent-evil.jsonl", '{"type":"result","result":"leak"}\n')

  local r_sub = claude.read_subagent({ id = "a77", role = "Investigate", log_path = tpath }, { allowed_root = cdir })
  eq(r_sub.status, "done")
  eq(r_sub.model, "claude-haiku-4-5")
  eq(r_sub.steps, 46)
  eq(#r_sub.actions, 40)
  eq(r_sub.actions[1].detail, "f6.lua")
  eq(r_sub.actions[40].detail, "f45.lua")
  eq(r_sub.tokens_in, 300)
  eq(r_sub.tokens_out, 45 * 5 + 15)
  eq(r_sub.summary, "All 45 files inspected.")

  -- Missing file inside allowed_root -> running; synchronous entry without log_path -> structured info
  eq(claude.read_subagent({ id = "a99", log_path = sub_dir .. "/agent-a99.jsonl" }, { allowed_root = cdir }).status, "running")
  local sync_sub = claude.read_subagent({ id = "tu-1", role = "Investigate", status = "done", summary = "ok" })
  eq(sync_sub.id, "tu-1"); eq(sync_sub.status, "done"); eq(#sync_sub.actions, 0)

  -- Security checks
  eq(claude.read_subagent({ id = "bad1", log_path = outside .. "/agent-evil.jsonl" }, { allowed_root = cdir }), nil)
  eq(claude.read_subagent({ id = "bad2", log_path = cdir .. "/../outside/agent-evil.jsonl" }, { allowed_root = cdir }), nil)
  eq(claude.read_subagent({ id = "bad3", log_path = sub_dir .. "/agent-a77.txt" }, { allowed_root = cdir }), nil)
  if not util.is_windows then
    assert(os.execute(("ln -s %q %q"):format(outside .. "/agent-evil.jsonl", sub_dir .. "/sym-agent.jsonl")))
    eq(claude.read_subagent({ id = "sym1", log_path = sub_dir .. "/sym-agent.jsonl" }, { allowed_root = cdir }), nil)
    assert(os.execute(("ln -s %q %q"):format(outside, cdir .. "/sym-dir")))
    eq(claude.read_subagent({ id = "sym2", log_path = cdir .. "/sym-dir/agent-evil.jsonl" }, { allowed_root = cdir }), nil)

    -- Real Claude async /tasks/<id>.output symlink into allowed_root/.../subagents/agent-<id>.jsonl
    local tasks_dir = tmp .. "/tasks"
    assert(core.mkdir(tasks_dir))
    assert(os.execute(("ln -s %q %q"):format(tpath, tasks_dir .. "/a77.output")))
    local r_sym = claude.read_subagent({ id = "a77", role = "Investigate", log_path = tasks_dir .. "/a77.output" }, { allowed_root = cdir })
    eq(r_sym.status, "done"); eq(r_sym.steps, 46); eq(r_sym.summary, "All 45 files inspected.")

    -- Reject /tasks/<id>.output symlinks escaping allowed_root, regular files, traversal, missing, or wrong target pattern
    assert(os.execute(("ln -s %q %q"):format(outside .. "/agent-evil.jsonl", tasks_dir .. "/evil.output")))
    eq(claude.read_subagent({ id = "bad4", log_path = tasks_dir .. "/evil.output" }, { allowed_root = cdir }), nil)
    assert(os.execute(("ln -s %q %q"):format(sub_dir .. "/sym-agent.jsonl", tasks_dir .. "/chain.output")))
    eq(claude.read_subagent({ id = "bad5", log_path = tasks_dir .. "/chain.output" }, { allowed_root = cdir }), nil)
    util.write_file(sub_dir .. "/other.jsonl", '{"type":"result","result":"ok"}\n')
    assert(os.execute(("ln -s %q %q"):format(sub_dir .. "/other.jsonl", tasks_dir .. "/wrongpat.output")))
    eq(claude.read_subagent({ id = "bad6", log_path = tasks_dir .. "/wrongpat.output" }, { allowed_root = cdir }), nil)
    util.write_file(tasks_dir .. "/plain.output", '{"type":"result","result":"leak"}\n')
    eq(claude.read_subagent({ id = "bad7", log_path = tasks_dir .. "/plain.output" }, { allowed_root = cdir }), nil)
    eq(claude.read_subagent({ id = "bad8", log_path = tasks_dir .. "/../tasks/a77.output" }, { allowed_root = cdir }), nil)
    eq(claude.read_subagent({ id = "bad9", log_path = tasks_dir .. "/missing.output" }, { allowed_root = cdir }), nil)
  end

  -- Real Claude async launch on_line + task_notification + parse_subagent_call
  local ra, aevs = {}, {}
  local function aemit(ev) aevs[#aevs + 1] = ev end
  local async_lines = {
    '{"type":"system","subtype":"init","session_id":"cs2","model":"claude-sonnet-4-6"}',
    '{"type":"assistant","message":{"model":"claude-sonnet-4-6","content":[{"type":"tool_use","id":"tu-async","name":"Agent","input":{"description":"Async scan","subagent_type":"Explore","prompt":"Scan repo"}}]}}',
    '{"type":"user","tool_use_result":{"isAsync":true,"status":"async_launched","agentId":"aa11","resolvedModel":"claude-haiku-5-5","outputFile":"/tmp/claude-1000/p/tasks/aa11.output"},"message":{"content":[{"type":"tool_result","tool_use_id":"tu-async","content":"Async agent launched successfully.\\nagentId: aa11\\noutput_file: /tmp/claude-1000/p/tasks/aa11.output"}]}}',
    '{"type":"system","subtype":"task_notification","task_id":"aa11","tool_use_id":"tu-async","status":"completed","output_file":"/tmp/claude-1000/p/tasks/aa11.output","summary":"Async scan finished."}',
    '{"type":"system","subtype":"task_notification","task_id":"aa12","tool_use_id":"tu-fail","status":"failed","output_file":"/tmp/claude-1000/p/tasks/aa12.output","summary":"Subagent crashed."}',
  }
  for _, l in ipairs(async_lines) do claude.on_line(l, ra, aemit) end
  eq(#aevs, 4)
  eq(aevs[2].id, "tu-async"); eq(aevs[2].status, "running"); eq(aevs[2].subagent_async, true)
  eq(aevs[2].subagent_id, "aa11"); eq(aevs[2].model, "claude-haiku-5-5")
  eq(aevs[2].log_path, "/tmp/claude-1000/p/tasks/aa11.output")
  eq(aevs[3].id, "tu-async"); eq(aevs[3].subagent_update, true); eq(aevs[3].subagent_id, "aa11")
  eq(aevs[3].status, "done"); eq(aevs[3].summary, "Async scan finished.")
  eq(aevs[4].id, "tu-fail"); eq(aevs[4].subagent_update, true); eq(aevs[4].status, "error")

  local ca = claude.parse_subagent_call(
    "Agent",
    '{"description":"Async scan","subagent_type":"Explore"}',
    "Async agent launched successfully.\nagentId: aa11\noutput_file: /tmp/claude-1000/p/tasks/aa11.output",
    "tu-async",
    "done"
  )
  eq(ca.id, "aa11"); eq(ca.call_id, "tu-async"); eq(ca.status, "running"); eq(ca.summary, nil)
  eq(ca.log_path, "/tmp/claude-1000/p/tasks/aa11.output")

  local function rm(p)
    for _, e in ipairs(core.scandir(p) or {}) do
      if e.type == "dir" then rm(p .. "/" .. e.name) else os.remove(p .. "/" .. e.name) end
    end
    os.remove(p)
  end
  rm(tmp)
end)

test("agy and claude: probe_subagent and probe_session confine and stamp", function()
  local agy = require("teia.agents.agy")
  local claude = require("teia.agents.claude")
  local opencode = require("teia.agents.opencode")
  local tmp = tmp_root .. "/teia-probe-" .. util.random_hex()
  assert(core.mkdir(tmp))
  local outside = tmp .. "/outside"
  assert(core.mkdir(outside))
  local function rm(p)
    for _, e in ipairs(core.scandir(p) or {}) do
      if e.type == "dir" then rm(p .. "/" .. e.name) else os.remove(p .. "/" .. e.name) end
    end
    os.remove(p)
  end
  local ok, err = xpcall(function()
    eq(opencode.probe_subagent, nil) -- no transcripts on disk: no probe at all

    -- agy: <brain>/<id>/.system_generated/logs/transcript.jsonl
    local brain = tmp .. "/brain"
    local logs = brain .. "/sub-1/.system_generated/logs"
    assert(core.mkdir(brain)); assert(core.mkdir(brain .. "/sub-1"))
    assert(core.mkdir(brain .. "/sub-1/.system_generated")); assert(core.mkdir(logs))
    local at = logs .. "/transcript.jsonl"
    util.write_file(at, '{"step_index":0}\n')
    local a1 = agy.probe_subagent({ log_path = at }, { allowed_root = brain })
    assert(type(a1) == "string", "agy stamp")
    util.write_file(at, '{"step_index":0}\n{"step_index":1}\n')
    assert(agy.probe_subagent({ log_path = at }, { allowed_root = brain }) ~= a1, "agy stamp did not change")
    eq(agy.probe_subagent({ log_path = brain .. "/missing/.system_generated/logs/transcript.jsonl" }, { allowed_root = brain }), nil)
    eq(agy.probe_subagent({ log_path = outside .. "/transcript.jsonl" }, { allowed_root = brain }), nil)
    eq(agy.probe_subagent({ log_path = brain .. "/../outside/transcript.jsonl" }, { allowed_root = brain }), nil)
    eq(agy.probe_subagent({ log_path = logs .. "/other.jsonl" }, { allowed_root = brain }), nil)
    assert(core.mkdir(brain .. "/dir")); assert(core.mkdir(brain .. "/dir/transcript.jsonl"))
    eq(agy.probe_subagent({ log_path = brain .. "/dir/transcript.jsonl" }, { allowed_root = brain }), nil)

    local plogs = brain .. "/sess-1/.system_generated/logs"
    assert(core.mkdir(brain .. "/sess-1")); assert(core.mkdir(brain .. "/sess-1/.system_generated")); assert(core.mkdir(plogs))
    local pt = plogs .. "/transcript.jsonl"
    util.write_file(pt, '{"step_index":0}\n')
    local s1 = agy.probe_session("sess-1", { allowed_root = brain })
    assert(type(s1) == "string", "agy session stamp")
    util.write_file(pt, '{"step_index":0}\n{"step_index":1}\n')
    assert(agy.probe_session("sess-1", { allowed_root = brain }) ~= s1, "session stamp did not change")
    eq(agy.probe_session("missing", { allowed_root = brain }), nil)
    eq(agy.probe_session("../etc", { allowed_root = brain }), nil)
    eq(agy.probe_session(nil, { allowed_root = brain }), nil)

    if not util.is_windows then
      assert(core.mkdir(brain .. "/sym-file"))
      assert(os.execute(("ln -s %q %q"):format(outside .. "/transcript.jsonl", brain .. "/sym-file/transcript.jsonl")))
      eq(agy.probe_subagent({ log_path = brain .. "/sym-file/transcript.jsonl" }, { allowed_root = brain }), nil)
      assert(os.execute(("ln -s %q %q"):format(outside, brain .. "/sym-dir")))
      eq(agy.probe_subagent({ log_path = brain .. "/sym-dir/transcript.jsonl" }, { allowed_root = brain }), nil)
    end

    -- claude: allowed_root/<anything>/agent-<id>.jsonl, plus the async /tasks/<id>.output symlink
    local cdir = tmp .. "/claude"
    local sdir = cdir .. "/projects/p/s/subagents"
    assert(core.mkdir(cdir)); assert(core.mkdir(cdir .. "/projects")); assert(core.mkdir(cdir .. "/projects/p"))
    assert(core.mkdir(cdir .. "/projects/p/s")); assert(core.mkdir(sdir))
    local cp = sdir .. "/agent-a1.jsonl"
    util.write_file(cp, '{"type":"result"}\n')
    local c1 = claude.probe_subagent({ log_path = cp }, { allowed_root = cdir })
    assert(type(c1) == "string", "claude stamp")
    util.write_file(cp, '{"type":"result"}\n{"more":1}\n')
    assert(claude.probe_subagent({ log_path = cp }, { allowed_root = cdir }) ~= c1, "claude stamp did not change")
    eq(claude.probe_subagent({ log_path = cdir .. "/missing/agent-x.jsonl" }, { allowed_root = cdir }), nil)
    eq(claude.probe_subagent({ log_path = outside .. "/agent-x.jsonl" }, { allowed_root = cdir }), nil)
    eq(claude.probe_subagent({ log_path = cdir .. "/../outside/agent-x.jsonl" }, { allowed_root = cdir }), nil)
    eq(claude.probe_subagent({ log_path = sdir .. "/agent-a1.txt" }, { allowed_root = cdir }), nil)
    if not util.is_windows then
      util.write_file(outside .. "/agent-evil.jsonl", "x\n")
      assert(os.execute(("ln -s %q %q"):format(outside .. "/agent-evil.jsonl", sdir .. "/sym-agent.jsonl")))
      eq(claude.probe_subagent({ log_path = sdir .. "/sym-agent.jsonl" }, { allowed_root = cdir }), nil)
      local tasks = tmp .. "/tasks"
      assert(core.mkdir(tasks))
      assert(os.execute(("ln -s %q %q"):format(cp, tasks .. "/a1.output")))
      assert(type(claude.probe_subagent({ log_path = tasks .. "/a1.output" }, { allowed_root = cdir })) == "string", "claude tasks symlink")
      assert(os.execute(("ln -s %q %q"):format(outside .. "/agent-evil.jsonl", tasks .. "/evil.output")))
      eq(claude.probe_subagent({ log_path = tasks .. "/evil.output" }, { allowed_root = cdir }), nil)
    end
  end, debug.traceback)
  rm(tmp)
  if not ok then error(err, 0) end
end)

do
  local worker = require("teia.worker")
  local agy = require("teia.agents.agy")
  local claude = require("teia.agents.claude")
  local tmp = tmp_root .. "/teia-probe-worker-" .. util.random_hex()
  local brain = tmp .. "/brain"
  assert(core.mkdir(tmp)); assert(core.mkdir(brain)); assert(core.mkdir(tmp .. "/outside"))

  local function rm(p)
    for _, e in ipairs(core.scandir(p) or {}) do
      if e.type == "dir" then rm(p .. "/" .. e.name) else os.remove(p .. "/" .. e.name) end
    end
    os.remove(p)
  end
  local function bump(p)
    local f = assert(io.open(p, "a"))
    f:write('{"step_index":' .. tostring(core.hrtime()) .. '}\n')
    f:close()
  end
  local function lines_file(name, lines)
    local p = tmp .. "/" .. name .. ".jsonl"
    util.write_file(p, table.concat(lines, "\n") .. "\n")
    return p
  end
  local function make_sub(id)
    local d = brain .. "/" .. id .. "/.system_generated/logs"
    assert(core.mkdir(brain .. "/" .. id))
    assert(core.mkdir(brain .. "/" .. id .. "/.system_generated"))
    assert(core.mkdir(d))
    local p = d .. "/transcript.jsonl"
    util.write_file(p, '{"step_index":0}\n')
    return p
  end
  local function put_agy_parent(sid, subid, subpath)
    local logs = brain .. "/" .. sid .. "/.system_generated/logs"
    assert(core.mkdir(brain .. "/" .. sid))
    assert(core.mkdir(brain .. "/" .. sid .. "/.system_generated"))
    assert(core.mkdir(logs))
    local lines = {
      core.json_encode({ step_index = 0, source = "MODEL", type = "PLANNER_RESPONSE", status = "DONE",
        tool_calls = { { name = "invoke_subagent", args = { Role = '"Worker"', Model = '"m"', TypeName = '"self"' } } } }),
      core.json_encode({ step_index = 1, source = "MODEL", type = "GENERIC", status = "DONE",
        content = "Created the following subagent:\n" .. core.json_encode({ conversationId = subid, logAbsoluteUri = "file://" .. subpath }) }),
    }
    util.write_file(logs .. "/transcript.jsonl", table.concat(lines, "\n") .. "\n")
  end
  local function grow_until(w, ms, p)
    local deadline = core.hrtime() + ms
    while core.hrtime() < deadline and not w.result do bump(p); teia.sleep(0.08) end
  end
  local function run(cmd)
    return { argv = { "sh", "-c", cmd } }
  end

  -- agy: discovery is the only source when the tool output carries no URI, and parse_subagent_call
  -- is the source when it does. Both must keep a silent parent alive.
  worker.configure("probe-agy", {
    bin = "teia-nonexistent-probe",
    command = function(o) return run(o.prompt) end,
    probe_subagent = function(entry) return agy.probe_subagent(entry, { allowed_root = brain }) end,
    probe_session = function(sid) return agy.probe_session(sid, { allowed_root = brain }) end,
    discover_subagents = function(sid) return agy.discover_subagents(sid, { allowed_root = brain }) end,
    parse_subagent_call = agy.parse_subagent_call,
    on_line = function(line, r, emit)
      local ev = core.json_decode(line)
      if type(ev) ~= "table" then return end
      if ev.session then r.session_id = ev.session end
      if ev.tool then emit({ id = ev.id, title = "invoke_subagent", input = ev.input, output = ev.output, status = "done" }) end
    end,
  })
  worker.configure("probe-claude", {
    bin = "teia-nonexistent-probe",
    command = function(o) return run(o.prompt) end,
    probe_subagent = function(entry) return claude.probe_subagent(entry, { allowed_root = tmp .. "/claude-work" }) end,
    parse_subagent_call = claude.parse_subagent_call,
    on_line = function(line, r, emit)
      local ev = core.json_decode(line)
      if type(ev) ~= "table" then return end
      if ev.session then r.session_id = ev.session end
      if type(ev.log_path) == "string" then
        emit({ id = ev.id, subagent_id = ev.subagent_id, log_path = ev.log_path, status = "running" })
      end
    end,
  })

  test("workers: subagent_idle_cap is a profile default, validated", function()
    for _, bad in ipairs({ "soon", true, 0 / 0 }) do
      throws("subagent_idle_cap must be", worker.spawn, "probe-agy", { prompt = "x", subagent_idle_cap = bad })
    end
    eq(worker.validate("probe-agy", { prompt = "x" }).subagent_idle_cap, 3600)
    eq(worker.validate("probe-agy", { prompt = "x", subagent_idle_cap = false }).subagent_idle_cap, false)
    worker.configure("probe-cap-bad", { bin = "teia-nonexistent-probe", command = function() return { argv = { "true" } } end, subagent_idle_cap = "soon" })
    eq(worker.profile("probe-cap-bad").defaults.subagent_idle_cap, nil)
  end)

  test("workers: agy discovery keeps a silent worker alive", function()
    local sub = make_sub("sub-a1")
    put_agy_parent("sess-a1", "sub-a1", sub)
    local lines = lines_file("agy-a1", { core.json_encode({ session = "sess-a1" }) })
    local w = worker.spawn("probe-agy", { prompt = "cat " .. lines .. "; sleep 30", mode = "read", idle_timeout = 0.5, timeout = 20 })
    grow_until(w, 1200, sub)
    assert(w.result == nil, "the worker stopped while its subagent grew")
    eq(w:cancel("done"), true)
    eq(w:wait(5).status, "cancelled")
  end)

  test("workers: agy parse_subagent_call keeps a silent worker alive", function()
    local sub = make_sub("sub-a2")
    local body = core.json_encode({ conversationId = "sub-a2", logAbsoluteUri = "file://" .. sub })
    local lines = lines_file("agy-a2", {
      core.json_encode({ session = "sess-a2" }),
      core.json_encode({ id = "tc-a2", tool = true, input = { Role = "W" }, output = "Created the following subagent:\n" .. body }),
    })
    local w = worker.spawn("probe-agy", { prompt = "cat " .. lines .. "; sleep 30", mode = "read", idle_timeout = 0.5, timeout = 20 })
    grow_until(w, 1200, sub)
    assert(w.result == nil, "the worker stopped while its subagent grew")
    w:cancel("done")
    eq(w:wait(5).status, "cancelled")
  end)

  test("workers: a silent worker ends with idle_timeout when growth stops", function()
    local sub = make_sub("sub-a3")
    put_agy_parent("sess-a3", "sub-a3", sub)
    local lines = lines_file("agy-a3", { core.json_encode({ session = "sess-a3" }) })
    local w = worker.spawn("probe-agy", { prompt = "cat " .. lines .. "; sleep 30", mode = "read", idle_timeout = 0.5, timeout = 20 })
    grow_until(w, 350, sub)
    assert(w.result == nil, "the worker stopped while its subagent grew")
    eq(w:wait(5).status, "idle_timeout")
  end)

  test("workers: a growing subagent does not hide the C timeout", function()
    local sub = make_sub("sub-a4")
    put_agy_parent("sess-a4", "sub-a4", sub)
    local lines = lines_file("agy-a4", { core.json_encode({ session = "sess-a4" }) })
    local w = worker.spawn("probe-agy", { prompt = "cat " .. lines .. "; sleep 30", mode = "read", idle_timeout = 10, timeout = 0.8 })
    local deadline = core.hrtime() + 5000
    while not w.result and core.hrtime() < deadline do bump(sub); teia.sleep(0.08) end
    eq(w:wait(2).status, "timeout")
  end)

  test("workers: cancel wins over a running idle timer", function()
    local sub = make_sub("sub-a5")
    put_agy_parent("sess-a5", "sub-a5", sub)
    local lines = lines_file("agy-a5", { core.json_encode({ session = "sess-a5" }) })
    local w = worker.spawn("probe-agy", { prompt = "cat " .. lines .. "; sleep 30", mode = "read", idle_timeout = 0.5, timeout = 20 })
    teia.sleep(0.1)
    bump(sub)
    eq(w:cancel("user asked"), true)
    local r = w:wait(5)
    eq(r.status, "cancelled"); eq(r.error, "user asked")
  end)

  test("workers: cancel just before the idle timer is not overwritten", function()
    local sub = make_sub("sub-a8")
    put_agy_parent("sess-a8", "sub-a8", sub)
    local lines = lines_file("agy-a8", { core.json_encode({ session = "sess-a8" }) })
    local w = worker.spawn("probe-agy", { prompt = "cat " .. lines .. "; sleep 30", mode = "read", idle_timeout = 0.4, timeout = 20 })
    teia.sleep(0.2)
    eq(w:cancel("early"), true)
    local r = w:wait(5)
    eq(r.status, "cancelled"); eq(r.error, "early")
  end)

  test("workers: a growing file outside the allowed root does not keep it alive", function()
    local outside_file = tmp .. "/outside/transcript.jsonl"
    util.write_file(outside_file, '{"x":0}\n')
    local body = core.json_encode({ conversationId = "sub-out", logAbsoluteUri = "file://" .. outside_file })
    local lines = lines_file("agy-a6", {
      core.json_encode({ session = "sess-a6" }),
      core.json_encode({ id = "tc-a6", tool = true, input = {}, output = "x\n" .. body }),
    })
    local w = worker.spawn("probe-agy", { prompt = "cat " .. lines .. "; sleep 30", mode = "read", idle_timeout = 0.4, timeout = 20 })
    grow_until(w, 400, outside_file)
    eq(w:wait(3).status, "idle_timeout")
  end)

  test("workers: growth stops counting past subagent_idle_cap", function()
    local sub = make_sub("sub-a7")
    put_agy_parent("sess-a7", "sub-a7", sub)
    local lines = lines_file("agy-a7", { core.json_encode({ session = "sess-a7" }) })
    local w = worker.spawn("probe-agy", { prompt = "cat " .. lines .. "; sleep 30", mode = "read", idle_timeout = 0.4, timeout = 20, subagent_idle_cap = 0.3 })
    local deadline = core.hrtime() + 5000
    while not w.result and core.hrtime() < deadline do bump(sub); teia.sleep(0.05) end
    eq(w:wait(2).status, "idle_timeout")
  end)

  if not util.is_windows then
    test("workers: claude async /tasks output keeps a silent worker alive", function()
      local croot = tmp .. "/claude-work"
      local csub = croot .. "/projects/p/s/subagents"
      assert(core.mkdir(croot)); assert(core.mkdir(croot .. "/projects")); assert(core.mkdir(croot .. "/projects/p"))
      assert(core.mkdir(croot .. "/projects/p/s")); assert(core.mkdir(csub))
      local ctarget = csub .. "/agent-a1.jsonl"
      util.write_file(ctarget, '{"type":"result"}\n')
      local tasks = tmp .. "/tasks"
      assert(core.mkdir(tasks))
      assert(os.execute(("ln -s %q %q"):format(ctarget, tasks .. "/a1.output")))
      local lines = lines_file("claude-a1", {
        core.json_encode({ session = "cs-1" }),
        core.json_encode({ id = "tu-1", subagent_id = "a1", log_path = tasks .. "/a1.output" }),
      })
      local w = worker.spawn("probe-claude", { prompt = "cat " .. lines .. "; sleep 30", mode = "read", idle_timeout = 0.5, timeout = 20 })
      grow_until(w, 1200, ctarget)
      assert(w.result == nil, "the claude worker stopped while its subagent grew")
      w:cancel("done")
      eq(w:wait(5).status, "cancelled")
    end)
  end

  do
    -- An ACP server sends one invoke_subagent tool call with its transcript URI, then stays silent.
    local server_py = [[
import json, sys

def send(obj):
    sys.stdout.write(json.dumps(obj) + "\n"); sys.stdout.flush()

for line in sys.stdin:
    line = line.strip()
    if not line: continue
    msg = json.loads(line)
    mid, method, params = msg.get("id"), msg.get("method"), msg.get("params") or {}
    if method == "initialize":
        send({"jsonrpc": "2.0", "id": mid, "result": {"protocolVersion": 1, "agentCapabilities": {}}})
    elif method == "session/new":
        send({"jsonrpc": "2.0", "id": mid, "result": {"sessionId": "sub-watch-1"}})
    elif method == "session/prompt":
        body = json.dumps({"conversationId": "sub-acp-1",
                           "logAbsoluteUri": "file://" + sys.argv[1] + "/sub-acp-1/.system_generated/logs/transcript.jsonl"})
        send({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": params.get("sessionId"), "update": {
            "sessionUpdate": "tool_call", "toolCallId": "tc-sub", "title": "invoke_subagent", "kind": "other",
            "status": "in_progress", "rawInput": {"Role": "Worker"}}}})
        send({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": params.get("sessionId"), "update": {
            "sessionUpdate": "tool_call_update", "toolCallId": "tc-sub", "status": "completed",
            "rawOutput": "Created the following subagent:\n" + body}}})
        send({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": params.get("sessionId"), "update": {
            "sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "started"}}}})
    elif mid is not None:
        send({"jsonrpc": "2.0", "id": mid, "error": {"code": -32601, "message": "Method not found"}})
]]
    local acp = require("teia.acp")
    local argv = { "python3", "-u", "-c", server_py, brain }
    worker.configure("probe-agy-acp", {
      bin = "python3",
      acp = argv,
      cancel_grace = 0.2,
      command = function() return { argv = { "true" } } end,
      probe_subagent = function(entry) return agy.probe_subagent(entry, { allowed_root = brain }) end,
      parse_subagent_call = agy.parse_subagent_call,
    })
    local function make_acp_sub()
      local base = brain .. "/sub-acp-1"
      if not core.stat(base) then
        assert(core.mkdir(base))
        assert(core.mkdir(base .. "/.system_generated"))
        assert(core.mkdir(base .. "/.system_generated/logs"))
      end
      local p = base .. "/.system_generated/logs/transcript.jsonl"
      util.write_file(p, '{"step_index":0}\n')
      return p
    end
    local function acp_spawn(o)
      o = o or {}
      o.prompt, o.acp = o.prompt or "hang", true
      return worker.spawn("probe-agy-acp", o)
    end

    test("acp: subagent progress keeps a silent worker alive", function()
      local sub = make_acp_sub()
      local w = acp_spawn({ idle_timeout = 1, timeout = 20 })
      local deadline = core.hrtime() + 2000
      while core.hrtime() < deadline and not w.result do bump(sub); teia.sleep(0.15) end
      assert(w.result == nil, "the acp worker stopped while its subagent grew")
      w:cancel("done")
      eq(w:wait(5).status, "cancelled")
      acp.close_all()
    end)

    test("acp: subagent progress ends with idle_timeout when it stops", function()
      local sub = make_acp_sub()
      local w = acp_spawn({ idle_timeout = 1, timeout = 20 })
      local deadline = core.hrtime() + 700
      while core.hrtime() < deadline and not w.result do bump(sub); teia.sleep(0.15) end
      assert(w.result == nil, "the acp worker stopped while its subagent grew")
      eq(w:wait(6).status, "idle_timeout")
      acp.close_all()
    end)

    test("acp: growth stops counting past subagent_idle_cap", function()
      local sub = make_acp_sub()
      local w = acp_spawn({ idle_timeout = 0.6, timeout = 20, subagent_idle_cap = 0.4 })
      local deadline = core.hrtime() + 5000
      while not w.result and core.hrtime() < deadline do bump(sub); teia.sleep(0.08) end
      eq(w:wait(2).status, "idle_timeout")
      acp.close_all()
    end)
  end

  rm(tmp)
end


test("opencode: subagent parser and task tool activity", function()
  local opencode = require("teia.agents.opencode")
  local config = require("teia.config")
  local worker = require("teia.worker")
  worker.configure("opencode-subagent-test", config.agents().opencode)
  local prof = worker.profile("opencode-subagent-test")
  assert(type(prof.parse_subagent_call) == "function")
  assert(type(prof.read_subagent) == "function")

  local r, evs = {}, {}
  opencode.on_line('{"type":"tool_use","sessionID":"s1","part":{"callID":"oc1","tool":"task","state":{"status":"completed","input":{"description":"Explore routes","subagent_type":"explore","model":"anthropic/claude-haiku","prompt":"Find routes"},"output":"task_id: ses_abc123\\n\\n<task_result>\\nFound 3 routes.\\n</task_result>","metadata":{"sessionId":"ses_abc123","summary":[{"tool":"grep","state":{"title":"routes","input":{"pattern":"route"}}}]}}}}', r, function(ev) evs[#evs + 1] = ev end)
  eq(#evs, 1)
  eq(evs[1].kind, "subagent"); eq(evs[1].role, "Explore routes"); eq(evs[1].model, "anthropic/claude-haiku")
  eq(evs[1].subagent_id, "ses_abc123"); eq(#evs[1].actions, 1); eq(evs[1].actions[1].name, "grep")

  local c1 = opencode.parse_subagent_call(
    "task",
    '{"description":"Explore routes","subagent_type":"explore","model":"anthropic/claude-haiku","prompt":"Find routes"}',
    'task_id: ses_abc123 (for resuming)\n\n<task_result>\nFound 3 routes.\n</task_result>',
    "oc1",
    "completed"
  )
  eq(c1.id, "ses_abc123"); eq(c1.call_id, "oc1"); eq(c1.role, "Explore routes"); eq(c1.model, "anthropic/claude-haiku")
  eq(c1.status, "done"); eq(c1.summary, "Found 3 routes.")

  -- ACP description-title fallback when tool name is the description rather than "task"
  local c2 = opencode.parse_subagent_call(
    "Inspect auth flow",
    '{"subagent_type":"general","prompt":"Check auth","description":"Inspect auth flow"}',
    nil,
    "tc-acp-1",
    "running"
  )
  eq(c2.id, "tc-acp-1"); eq(c2.role, "Inspect auth flow"); eq(c2.status, "running"); eq(c2.summary, nil)

  eq(opencode.parse_subagent_call("read", '{"filePath":"a.lua"}', "ok", "r1", "done"), nil)
  eq(opencode.parse_subagent_call("task", '{}', "error: failed", "oc-err", nil).status, "error")

  -- Real opencode v2.6.7 subagent tool (input.agent, nested metadata, background_wait -> step_start)
  local r2, evs2 = {}, {}
  local function emit2(ev) evs2[#evs2 + 1] = ev end
  opencode.on_line('{"type":"tool_use","sessionID":"s2","part":{"callID":"oc2","tool":"subagent","state":{"status":"completed","input":{"agent":"explore","description":"Read README title","prompt":"Read README.md"},"output":"The subagent is working in the background (sessionID: ses_v267). You will be notified when it completes.","metadata":{"metadata":{"sessionID":"ses_v267","status":"running"}}}}}', r2, emit2)
  eq(#evs2, 1)
  eq(evs2[1].id, "oc2"); eq(evs2[1].kind, "subagent"); eq(evs2[1].role, "Read README title")
  eq(evs2[1].status, "running"); eq(evs2[1].subagent_async, true); eq(evs2[1].subagent_id, "ses_v267")
  opencode.on_line('{"type":"background_wait","jobs":[{"id":"ses_v267","kind":"subagent","title":"Read README title"}]}', r2, emit2)
  eq(#evs2, 1)
  opencode.on_line('{"type":"step_start","sessionID":"s2","part":{"providerID":"anthropic","modelID":"claude-sonnet"}}', r2, emit2)
  eq(#evs2, 2)
  eq(evs2[2].id, "oc2"); eq(evs2[2].subagent_update, true); eq(evs2[2].subagent_id, "ses_v267"); eq(evs2[2].status, "done")
  opencode.on_line('{"type":"step_start","sessionID":"s2","part":{"providerID":"anthropic","modelID":"claude-sonnet"}}', r2, emit2)
  eq(#evs2, 2)

  local c3_live = opencode.parse_subagent_call(
    "subagent",
    '{"agent":"explore","description":"Read README title","prompt":"Read README.md"}',
    "The subagent is working in the background (sessionID: ses_v267).",
    "oc2",
    "running"
  )
  eq(c3_live.id, "ses_v267"); eq(c3_live.call_id, "oc2"); eq(c3_live.role, "Read README title")
  eq(c3_live.type_name, "explore"); eq(c3_live.status, "running"); eq(c3_live.summary, nil)

  local c3_saved = opencode.parse_subagent_call(
    "subagent",
    '{"agent":"explore","description":"Read README title","prompt":"Read README.md"}',
    "The subagent is working in the background (sessionID: ses_v267).",
    "oc2",
    nil
  )
  eq(c3_saved.id, "ses_v267"); eq(c3_saved.status, "done"); eq(c3_saved.summary, nil)

  local c4 = opencode.parse_subagent_call("Custom title", '{"agent":"explore","prompt":"Check"}', nil, "oc3", "running")
  eq(c4.id, "oc3"); eq(c4.role, "explore"); eq(c4.status, "running")

  local ro = opencode.read_subagent(c1)
  eq(ro.id, "ses_abc123"); eq(ro.tokens_in, 0); eq(ro.tokens_out, 0); eq(#ro.actions, 0); eq(ro.summary, "Found 3 routes.")
end)

test("webchat_subagents: caching, invalidation, copy safety, and forget", function()
  local subagents = require("teia.service.webchat_subagents")
  subagents.clear_cache()
  local tmp = tmp_root .. "/teia-test-wsa-" .. util.random_hex()
  assert(core.mkdir(tmp))
  local function rm(p)
    for _, e in ipairs(core.scandir(p) or {}) do
      if e.type == "dir" then rm(p .. "/" .. e.name) else os.remove(p .. "/" .. e.name) end
    end
    os.remove(p)
  end
  local ok, err = xpcall(function()
    local log_path = tmp .. "/sub-1.jsonl"
    local f = assert(io.open(log_path, "wb"))
    f:write('{"step":1}\n')
    f:close()

    local counts = { load = 0, parse = 0, discover = 0, read = 0 }
    local now_ms = 1000
    local disc_list = {
      { id = "sub-disc", role = "Discovered", log_path = log_path },
    }
    local fake_prof = {
      parse_subagent_call = function(name, args, result, call_id, status)
        counts.parse = counts.parse + 1
        if name ~= "Agent" then return nil end
        return { id = "sub-1", call_id = call_id, role = "Saved", log_path = log_path, status = status or "running" }
      end,
      discover_subagents = function(sid)
        counts.discover = counts.discover + 1
        return disc_list
      end,
      read_subagent = function(entry)
        counts.read = counts.read + 1
        local fh = assert(io.open(entry.log_path, "rb"))
        local data = fh:read("*a")
        fh:close()
        return {
          id = entry.id,
          call_id = entry.call_id,
          role = entry.role,
          status = entry.status or "running",
          steps = #data,
          actions = core.json_array({ { name = "read", detail = "a", step = 1 } }),
        }
      end,
    }
    local items_data = {
      { role = "tool", id = "call-1", name = "Agent", args = "{}", result = "ok" },
    }
    local function collect(overrides)
      local o = {
        chat_id = 77,
        rev = "1-1",
        engine = "fake-engine",
        ext_session_id = "ext-1",
        profile = fake_prof,
        now_fn = function() return now_ms end,
        discover_ttl_ms = 2000,
        load_items = function()
          counts.load = counts.load + 1
          return items_data
        end,
      }
      if overrides then
        for k, v in pairs(overrides) do o[k] = v end
      end
      return subagents.collect(o)
    end

    -- First call populates saved, discover, and read caches.
    local r1 = collect()
    eq(#r1, 2)
    eq(counts.load, 1)
    eq(counts.parse, 1)
    eq(counts.discover, 1)
    eq(counts.read, 2) -- sub-1 and sub-disc

    -- Second call with unchanged rev, unchanged file mtime/size, within TTL: zero reloads/reads!
    now_ms = 1500
    local r2 = collect()
    eq(#r2, 2)
    eq(counts.load, 1)
    eq(counts.parse, 1)
    eq(counts.discover, 1)
    eq(counts.read, 2)

    -- Live subagents overlay mutates returned result, NOT the cached snapshot.
    local live_turn = {
      busy = true,
      live_subagents = {
        { id = "sub-1", model = "live-model", steps = 999, actions = { { name = "edit", detail = "x", step = 2 } } },
      },
    }
    local r_live = collect({ turn = live_turn })
    eq(r_live[1].model, "live-model")
    eq(r_live[1].steps, 999)
    eq(counts.read, 2)
    -- When turn finishes (no live overlay, busy=false), cached transcript object is intact.
    local r_after = collect()
    eq(r_after[1].model, nil)
    eq(r_after[1].steps, 11)
    eq(r_after[1].actions[1].name, "read")
    eq(counts.read, 2)

    -- Modifying transcript file on disk invalidates read cache immediately even with unchanged rev.
    local f2 = assert(io.open(log_path, "ab"))
    f2:write('{"step":2}\n')
    f2:close()
    local r3 = collect()
    eq(r3[1].steps, 22)
    eq(counts.load, 3) -- saved items still cached for busy=false
    eq(counts.discover, 1) -- discovery still within TTL
    eq(counts.read, 4) -- both entries re-read due to file size/mtime change

    -- Advancing past TTL re-runs discovery without reloading saved items.
    now_ms = 4000
    local r4 = collect()
    eq(#r4, 2)
    eq(counts.load, 3)
    eq(counts.discover, 2)
    eq(counts.read, 4)

    -- Changing rev invalidates both saved items cache and discovery cache.
    items_data = {
      { role = "tool", id = "call-1", name = "Agent", args = "{}", result = "done", status = "done" },
    }
    local r5 = collect({ rev = "2-2" })
    eq(counts.load, 4)
    eq(counts.parse, 4)
    eq(counts.discover, 3)
    -- sub-1 status changed ("running" -> "done"), so sub-1 is re-read; sub-disc metadata unchanged so cached!
    eq(counts.read, 5)
    eq(r5[1].status, "done")

    -- forget(chat_id) drops cached state for that chat.
    subagents.forget(77)
    local r6 = collect({ rev = "2-2" })
    eq(#r6, 2)
    eq(counts.load, 5)
    eq(counts.discover, 4)
    eq(counts.read, 7)
  end, debug.traceback)
  subagents.clear_cache()
  rm(tmp)
  if not ok then error(err, 0) end
end)

test("structured status errors: util, bots, bot_assets, and webchat controllers", function()
  local bot_assets = require("teia.service.bot_assets")
  local bots = require("teia.bots")
  local config = require("teia.config")
  local webchat = require("teia.service.webchat")

  -- util.status_error / util.raise / tostring behavior
  local se = util.status_error(403, "plain message")
  eq(se.status, 403)
  eq(se.message, "plain message")
  eq(tostring(se), "plain message")
  eq(util.is_status_error(se), true)
  eq(util.is_status_error("plain"), false)
  eq(util.is_status_error({ status = "400", message = "bad" }), false)
  eq(util.is_status_error({ status = 400 }), false)

  local function assert_status(expected_status, pat, fn, ...)
    local ok, err = pcall(fn, ...)
    eq(ok, false)
    eq(util.is_status_error(err), true)
    eq(err.status, expected_status)
    if pat and pat ~= "" then
      assert(tostring(err):find(pat, 1, true), "expected '" .. pat .. "' in: " .. tostring(err))
    end
    return err
  end

  assert_status(413, "too large", util.raise, 413, "too large")

  local tmp = tmp_root .. "/teia-test-status-errors-" .. util.random_hex()
  assert(core.mkdir(tmp))
  assert(core.mkdir(tmp .. "/conf"))
  assert(core.mkdir(tmp .. "/outside"))
  local orig_dir = config.dir
  config.dir = function() return tmp .. "/conf" end
  local function rm(p)
    for _, e in ipairs(core.scandir(p) or {}) do
      if e.type == "dir" then rm(p .. "/" .. e.name) else os.remove(p .. "/" .. e.name) end
    end
    os.remove(p)
  end

  local ok, err = xpcall(function()
    local ws = store.workspaces()[1].id
    local bid = bots.create(ws, "StatusBot")
    local bot = store.bot(bid)
    local bdir = bots.dir(bot)

    -- bots.lua: 400, 404, 409, and 403
    assert_status(400, "invalid plan slug", bots.read_plan, bot, "../escape")
    assert_status(400, "plan content must be text", bots.save_plan, bot, "p1", 123)
    assert_status(400, "up to", bots.save_plan, bot, "p1", ("x"):rep(bots.max_file + 1))
    assert_status(400, "up to", bots.write, bot, "soul", ("s"):rep(bots.max_text + 1))

    assert_status(404, "no such file", bots.file, bot, "docs/missing.md")
    assert_status(404, "no such file", bots.remove_plan, bot, "missing-plan")

    util.write_file(bdir .. "/soul.md", ("x"):rep(bots.max_file + 1))
    assert_status(409, "cannot use", bots.read, bot, "soul")
    os.remove(bdir .. "/soul.md")

    assert(core.mkdir(bdir .. "/docs/plans"))
    util.write_file(bdir .. "/docs/plans/big.md", ("x"):rep(bots.max_file + 1))
    assert_status(409, "cannot use", bots.read_plan, bot, "big")

    -- bot_assets.lua: 400, 404, 409, and 403
    assert_status(400, "avatar image", bot_assets.write_avatar, bot, "not-an-image")
    assert_status(400, "invalid sketch slug", bot_assets.read_sketch, bot, "../bad")
    assert_status(400, "must be an array", bot_assets.save_sketch, bot, "s1", { elements = "bad" })
    assert_status(400, "widget html", bot_assets.save_widget, bot, "w1", 123)
    assert_status(400, "up to", bot_assets.save_widget, bot, "w1", ("a"):rep(bots.max_file + 1))

    assert_status(404, "no such file", bot_assets.remove_sketch, bot, "missing-sketch")
    assert_status(404, "no such file", bot_assets.remove_widget, bot, "missing-widget")

    assert(core.mkdir(bdir .. "/docs/sketches"))
    util.write_file(bdir .. "/docs/sketches/corrupt.sketch.json", "{not json")
    assert_status(409, "invalid sketch JSON", bot_assets.read_sketch, bot, "corrupt")
    util.write_file(bdir .. "/docs/sketches/big.sketch.json", ("x"):rep(bots.max_file + 1))
    assert_status(409, "cannot use", bot_assets.read_sketch, bot, "big")

    assert(core.mkdir(bdir .. "/docs/widgets"))
    util.write_file(bdir .. "/docs/widgets/big.html", ("x"):rep(bots.max_file + 1))
    assert_status(409, "cannot use", bot_assets.read_widget, bot, "big")

    if not util.is_windows then
      util.write_file(tmp .. "/outside/x.txt", "secret\n")
      assert(os.execute(("ln -s %q %q"):format(tmp .. "/outside/x.txt", bdir .. "/memory.md")))
      assert(os.execute(("ln -s %q %q"):format(tmp .. "/outside/x.txt", bdir .. "/avatar.data")))
      assert(os.execute(("ln -s %q %q"):format(tmp .. "/outside/x.txt", bdir .. "/docs/plans/sym.md")))
      assert(os.execute(("ln -s %q %q"):format(tmp .. "/outside/x.txt", bdir .. "/docs/sketches/sym.sketch.json")))
      assert(os.execute(("ln -s %q %q"):format(tmp .. "/outside/x.txt", bdir .. "/docs/widgets/sym.html")))

      assert_status(403, "is a link", bots.write, bot, "memory", "hi")
      assert_status(403, "is a link", bot_assets.write_avatar, bot, "data:image/png;base64,AAAA")
      assert_status(403, "is a link", bots.read_plan, bot, "sym")
      assert_status(403, "is a link", bots.save_plan, bot, "sym", "# X")
      assert_status(403, "is a link", bots.remove_plan, bot, "sym")
      assert_status(403, "is a link", bot_assets.read_sketch, bot, "sym")
      assert_status(403, "is a link", bot_assets.save_sketch, bot, "sym", { elements = {} })
      assert_status(403, "is a link", bot_assets.remove_sketch, bot, "sym")
      assert_status(403, "is a link", bot_assets.read_widget, bot, "sym")
      assert_status(403, "is a link", bot_assets.save_widget, bot, "sym", "<h1>X</h1>")
      assert_status(403, "is a link", bot_assets.remove_widget, bot, "sym")

      -- webchat controller propagation without text matching
      assert_status(403, "is a link", webchat.get_plan, bid, "sym")
      assert_status(403, "is a link", webchat.get_sketch, bid, "sym")
      assert_status(403, "is a link", webchat.get_widget, bid, "sym")
      assert_status(403, "is a link", webchat.remove_plan, bid, "sym")
      assert_status(403, "is a link", webchat.remove_sketch, bid, "sym")
      assert_status(403, "is a link", webchat.remove_widget, bid, "sym")
    end

    assert_status(404, "no such file", webchat.remove_plan, bid, "missing-plan")
    assert_status(404, "no such file", webchat.remove_sketch, bid, "missing-sketch")
    assert_status(404, "no such file", webchat.remove_widget, bid, "missing-widget")
    assert_status(400, "invalid plan slug", webchat.get_plan, bid, "../bad")
    assert_status(400, "invalid sketch slug", webchat.get_sketch, bid, "../bad")
    assert_status(400, "invalid widget slug", webchat.get_widget, bid, "../bad")
    assert_status(409, "cannot use", webchat.get_plan, bid, "big")
    assert_status(409, "cannot use", webchat.get_sketch, bid, "big")
    assert_status(409, "cannot use", webchat.get_widget, bid, "big")

    store.remove_bot(bid)
  end, debug.traceback)

  config.dir = orig_dir
  rm(tmp)
  if not ok then error(err, 0) end
end)

test("webchat.home: mtime cache avoids re-reading unchanged bot files and invalidates on change", function()
  local bot_assets = require("teia.service.bot_assets")
  local bots = require("teia.bots")
  local config = require("teia.config")
  local webchat = require("teia.service.webchat")
  webchat.clear_home_cache()

  local tmp = tmp_root .. "/teia-test-home-cache-" .. util.random_hex()
  assert(core.mkdir(tmp .. "/conf"))
  local orig_dir = config.dir
  local orig_read_file = util.read_file
  config.dir = function() return tmp .. "/conf" end
  local function rm(p)
    for _, e in ipairs(core.scandir(p) or {}) do
      if e.type == "dir" then rm(p .. "/" .. e.name) else os.remove(p .. "/" .. e.name) end
    end
    os.remove(p)
  end

  local ok, err = xpcall(function()
    local ws = store.workspaces()[1].id
    local bid = bots.create(ws, "CacheBot")
    local bot = store.bot(bid)
    local bdir = bots.dir(bot)
    local png = "data:image/png;base64,iVBORw0KGgo="

    bots.write(bot, "soul", "Be concise.")
    bots.write(bot, "memory", "Remember tests.")
    bot_assets.write_avatar(bot, png)
    store.update_bot(bid, bot.name, bot.model, bot.color, "image", bot.style, bot.policy)
    bots.save_plan(bot, "p1", "# Initial Plan\n- [ ] step 1\n")
    bot_assets.save_sketch(bot, "s1", {
      title = "Arch Diagram",
      elements = { { id = "b1", type = "box", x = 10, y = 20, label = "API" } },
    })
    bot_assets.save_widget(bot, "w1", "<html><head><title>Metrics Widget</title></head><body>ok</body></html>")

    local reads = {}
    util.read_file = function(path, max)
      if path:sub(1, #bdir) == bdir then
        reads[path] = (reads[path] or 0) + 1
      end
      return orig_read_file(path, max)
    end

    local function find_bot(h)
      for _, w in ipairs(h.workspaces) do
        for _, b in ipairs(w.bots) do
          if b.id == bid then return b end
        end
      end
    end

    local h1 = webchat.home()
    local b1 = assert(find_bot(h1))
    eq(b1.has_soul, true)
    eq(b1.has_memory, true)
    eq(b1.avatar_url, png)
    eq(#b1.plans, 1); eq(b1.plans[1].title, "Initial Plan")
    eq(#b1.sketches, 1); eq(b1.sketches[1].title, "Arch Diagram"); eq(b1.sketches[1].count, 1)
    eq(#b1.widgets, 1); eq(b1.widgets[1].title, "Metrics Widget")

    eq(reads[bdir .. "/soul.md"], 1)
    eq(reads[bdir .. "/memory.md"], 1)
    eq(reads[bdir .. "/avatar.data"], 1)
    eq(reads[bdir .. "/docs/plans/p1.md"], 1)
    eq(reads[bdir .. "/docs/sketches/s1.sketch.json"], 1)
    eq(reads[bdir .. "/docs/widgets/w1.html"], 1)

    -- Repeated call with unchanged files: zero re-reads, and caller mutations do not corrupt cache.
    local h2 = webchat.home()
    local b2 = assert(find_bot(h2))
    eq(b2.plans[1].title, "Initial Plan")
    b2.plans[1].title = "MUTATED"
    b2.plans[2] = { slug = "fake" }
    local h3 = webchat.home()
    local b3 = assert(find_bot(h3))
    eq(#b3.plans, 1)
    eq(b3.plans[1].title, "Initial Plan")
    eq(reads[bdir .. "/soul.md"], 1)
    eq(reads[bdir .. "/memory.md"], 1)
    eq(reads[bdir .. "/avatar.data"], 1)
    eq(reads[bdir .. "/docs/plans/p1.md"], 1)
    eq(reads[bdir .. "/docs/sketches/s1.sketch.json"], 1)
    eq(reads[bdir .. "/docs/widgets/w1.html"], 1)

    -- Updating one plan re-reads only that plan file.
    bots.save_plan(bot, "p1", "# Updated Plan Title\n- [x] step 1\n")
    local h4 = webchat.home()
    local b4 = assert(find_bot(h4))
    eq(b4.plans[1].title, "Updated Plan Title")
    eq(reads[bdir .. "/docs/plans/p1.md"], 2)
    eq(reads[bdir .. "/docs/sketches/s1.sketch.json"], 1)
    eq(reads[bdir .. "/docs/widgets/w1.html"], 1)
    eq(reads[bdir .. "/soul.md"], 1)

    -- Modifying soul to whitespace and removing files invalidates cache cleanly and preserves empty json_arrays.
    bots.write(bot, "soul", "   \n")
    bot_assets.remove_sketch(bot, "s1")
    bot_assets.remove_widget(bot, "w1")
    bot_assets.remove_avatar(bot)
    local h5 = webchat.home()
    local b5 = assert(find_bot(h5))
    eq(b5.has_soul, false)
    eq(b5.avatar_url, nil)
    eq(#b5.sketches, 0)
    eq(#b5.widgets, 0)
    eq(core.json_encode(b5.sketches), "[]")
    eq(core.json_encode(b5.widgets), "[]")
    eq(reads[bdir .. "/soul.md"], 2)
    eq(reads[bdir .. "/avatar.data"], 1)

    -- Subsequent call after deletions/whitespace still avoids re-reading unchanged files.
    local h6 = webchat.home()
    eq(find_bot(h6).has_soul, false)
    eq(reads[bdir .. "/soul.md"], 2)
    eq(reads[bdir .. "/docs/plans/p1.md"], 2)

    webchat.remove_bot(bid)
  end, debug.traceback)

  util.read_file = orig_read_file
  config.dir = orig_dir
  webchat.clear_home_cache()
  rm(tmp)
  if not ok then error(err, 0) end
end)

test("agent: records teia_duration_ms, strips it from outgoing, and webchat.view exposes duration_ms", function()
  local agent = require("teia.agent")
  local llm = require("teia.llm")
  local Turn = require("teia.turn")
  local webchat = require("teia.service.webchat")
  local orig_complete = llm.complete
  local seen_outgoing = {}
  local calls = 0
  local ok, err = xpcall(function()
    llm.complete = function(_, messages)
      calls = calls + 1
      seen_outgoing[calls] = messages
      if calls == 1 then
        return {
          role = "assistant",
          tool_calls = { { id = "tc_dur_1", type = "function", ["function"] = { name = "list_dir", arguments = "{}" } } },
        }, { finish = "tool_calls" }
      elseif calls == 2 then
        return { role = "assistant", content = "done" }, { finish = "stop" }
      elseif calls == 3 then
        return {
          role = "assistant",
          tool_calls = { { id = "tc_dur_trunc", type = "function", ["function"] = { name = "list_dir", arguments = "{}" } } },
        }, { finish = "length" }
      end
      return { role = "assistant", content = "done after trunc" }, { finish = "stop" }
    end

    local ui = {
      text = function() end, tool = function() end, tool_error = function() end,
      notify = function() end, retry = function() end,
      approve = function() return false end,
    }
    local s = agent.new({ provider = { name = "fake", ref = "fake/m1" }, cwd = core.cwd() })
    local res, rerr = s:run("check duration", Turn.new(), ui)
    eq(rerr, nil)
    eq(res, "done")
    eq(calls, 2)

    local persisted_dur
    for _, row in ipairs(store.messages(s.chat_id)) do
      local m = assert(core.json_decode(row.json))
      if m.role == "tool" and m.tool_call_id == "tc_dur_1" then
        persisted_dur = m.teia_duration_ms
      end
    end
    assert(type(persisted_dur) == "number" and persisted_dur >= 0, "expected numeric teia_duration_ms >= 0, got " .. tostring(persisted_dur))

    local found_outgoing = false
    for _, m in ipairs(seen_outgoing[2]) do
      if m.role == "tool" and m.tool_call_id == "tc_dur_1" then
        found_outgoing = true
        eq(m.teia_duration_ms, nil)
      end
    end
    assert(found_outgoing, "expected tool message on subsequent LLM call")

    local view = webchat.view(s.chat_id)
    local found_item
    for _, item in ipairs(view.items or {}) do
      if item.role == "tool" and item.id == "tc_dur_1" then
        found_item = item
      end
    end
    assert(found_item, "expected tool item in webchat.view")
    eq(found_item.duration_ms, persisted_dur)

    local s2 = agent.new({ provider = { name = "fake", ref = "fake/m1" }, cwd = core.cwd() })
    local res2, rerr2 = s2:run("truncated", Turn.new(), ui)
    eq(rerr2, nil)
    eq(res2, "done after trunc")
    for _, row in ipairs(store.messages(s2.chat_id)) do
      local m = assert(core.json_decode(row.json))
      if m.role == "tool" and m.tool_call_id == "tc_dur_trunc" then
        eq(m.teia_duration_ms, nil)
      end
    end
    local view2 = webchat.view(s2.chat_id)
    for _, item in ipairs(view2.items or {}) do
      if item.role == "tool" and item.id == "tc_dur_trunc" then
        eq(item.duration_ms, nil)
      end
    end
  end, debug.traceback)
  llm.complete = orig_complete
  if not ok then error(err, 0) end
end)

test("core.http: invalid option types error without leaking", function()
  local noop = function() end
  throws("number expected", core.http, {
    url = "http://127.0.0.1:1/test",
    method = "POST",
    headers = { "X-Test: 1" },
    body = "payload",
    connect_ms = "bad",
    on_data = noop,
    on_done = noop,
  })
  throws("number expected", core.http, {
    url = "http://127.0.0.1:1/test",
    method = "POST",
    headers = { "X-Test: 1" },
    body = "payload",
    idle_s = "bad",
    on_data = noop,
    on_done = noop,
  })
end)

test("policy: presets cover every capability and return fresh tables", function()
  local policy = require("teia.policy")
  local caps = {
    "read_project", "write_project", "run_command", "write_home",
    "write_prompt_state", "manage_canvas", "delegate_read", "delegate_edit", "delegate_command", "read_outside",
  }
  local cap_count = 0
  for _, c in ipairs(caps) do
    eq(policy.CAPABILITIES[c], true)
  end
  for _ in pairs(policy.CAPABILITIES) do cap_count = cap_count + 1 end
  eq(cap_count, #caps)

  eq(policy.DECISIONS.allow, true)
  eq(policy.DECISIONS.ask, true)
  eq(policy.DECISIONS.deny, true)
  local dec_count = 0
  for _ in pairs(policy.DECISIONS) do dec_count = dec_count + 1 end
  eq(dec_count, 3)

  for _, level in ipairs({ "ask", "edits", "commands", "full" }) do
    eq(policy.LEVELS[level], true)
    local p = policy.preset(level)
    local n = 0
    for k, v in pairs(p) do
      assert(policy.CAPABILITIES[k], ("unexpected capability %s in level %s"):format(tostring(k), level))
      assert(policy.DECISIONS[v], ("invalid decision %s for %s in level %s"):format(tostring(v), k, level))
      n = n + 1
    end
    for _, c in ipairs(caps) do
      assert(p[c] ~= nil, ("missing capability %s in level %s"):format(c, level))
    end
    eq(n, #caps)

    p.read_project = "deny"
    p.write_project = "deny"
    local fresh = policy.preset(level)
    eq(fresh.read_project, "allow")
    assert(fresh ~= p)
  end

  throws("unknown approval level", policy.preset, "unknown")
  throws("unknown approval level", policy.preset, nil)
end)

test("policy: presets and intentional divergences from existing surfaces", function()
  local policy = require("teia.policy")

  -- Native chat spec (`webchat.lua` + `files.resolve` + `bots.lua` + `tools_user.lua` + `tools_agents.lua`).
  -- Intentional divergences to reconcile in step 1b:
  -- - `write_home` is `allow` in all presets (today `bots.lua` `write_own_file` asks when overwriting `@me/docs/`).
  -- - `read_outside` is `ask` in all presets, including `full` (`full` used to approve reads outside the project; secrets keep asking).
  local native_spec = {
    ask = {
      read_project = "allow",
      write_project = "ask",
      run_command = "ask",
      write_home = "allow",
      write_prompt_state = "ask",
      delegate_read = "allow",
      delegate_edit = "ask",
      delegate_command = "ask",
      read_outside = "ask",
    },
    edits = {
      read_project = "allow",
      write_project = "allow",
      run_command = "ask",
      write_home = "allow",
      write_prompt_state = "ask",
      delegate_read = "allow",
      delegate_edit = "allow",
      delegate_command = "ask",
      read_outside = "ask",
    },
    commands = {
      read_project = "allow",
      write_project = "allow",
      run_command = "allow",
      write_home = "allow",
      write_prompt_state = "ask",
      delegate_read = "allow",
      delegate_edit = "allow",
      delegate_command = "allow",
      read_outside = "ask",
    },
    full = {
      read_project = "allow",
      write_project = "allow",
      run_command = "allow",
      write_home = "allow",
      write_prompt_state = "ask",
      delegate_read = "allow",
      delegate_edit = "allow",
      delegate_command = "allow",
      -- full used to approve reads outside the project; secrets keep asking
      read_outside = "ask",
    },
  }

  -- ACP chat spec (`webchat_acp.lua` should_auto_approve_acp).
  -- Intentional divergences to reconcile in step 1b:
  -- - `ask` currently returns false for all kinds (even `read`), whereas preset `read_project` is `allow`.
  -- - `commands` currently approves `tc_kind ~= "delete"` (including unknown kinds and outside reads).
  -- - `full` is currently path-blind and approves `read_outside`.
  local acp_spec = {
    ask = {
      read_project = "allow",
      write_project = "ask",
      run_command = "ask",
      read_outside = "ask",
    },
    edits = {
      read_project = "allow",
      write_project = "allow",
      run_command = "ask",
      read_outside = "ask",
    },
    commands = {
      read_project = "allow",
      write_project = "allow",
      run_command = "allow",
      read_outside = "ask",
    },
    full = {
      read_project = "allow",
      write_project = "allow",
      run_command = "allow",
      read_outside = "ask",
    },
  }

  -- Worker spec (`worker.lua`: read mode allows READ_ONLY_KINDS; edit mode currently allows everything).
  -- Intentional divergence to reconcile in step 1b/2: `edits` preset keeps `run_command = "ask"`.
  local worker_spec = {
    ask = { read_project = "allow" },
    edits = { read_project = "allow", write_project = "allow", run_command = "ask" },
    commands = { read_project = "allow", write_project = "allow", run_command = "allow" },
    full = { read_project = "allow", write_project = "allow", run_command = "allow" },
  }

  -- Delegation (`delegation.lua`: authorize asks for edit and for shell-capable edit).
  local delegation_spec = {
    ask = { delegate_read = "allow", delegate_edit = "ask", delegate_command = "ask" },
    edits = { delegate_read = "allow", delegate_edit = "allow", delegate_command = "ask" },
    commands = { delegate_read = "allow", delegate_edit = "allow", delegate_command = "allow" },
    full = { delegate_read = "allow", delegate_edit = "allow", delegate_command = "allow" },
  }

  -- Widgets (`webchat_widgets.lua`: write >= edits, cmd >= commands).
  local widgets_spec = {
    ask = { write_project = "ask", run_command = "ask" },
    edits = { write_project = "allow", run_command = "ask" },
    commands = { write_project = "allow", run_command = "allow" },
    full = { write_project = "allow", run_command = "allow" },
  }

  local surfaces = {
    { name = "native", matrix = native_spec },
    { name = "acp", matrix = acp_spec },
    { name = "worker", matrix = worker_spec },
    { name = "delegation", matrix = delegation_spec },
    { name = "widgets", matrix = widgets_spec },
  }

  for _, s in ipairs(surfaces) do
    for _, level in ipairs({ "ask", "edits", "commands", "full" }) do
      local preset = policy.preset(level)
      for cap, want in pairs(s.matrix[level]) do
        local got = policy.decide(preset, cap)
        if got ~= want then
          error(("%s mismatch at level %s for %s: expected %s, got %s"):format(
            s.name, level, cap, tostring(want), tostring(got)), 2)
        end
      end
    end
  end

  -- Pin the six intentional divergences to reconcile in step 1b so nobody "fixes" them back.
  local intentional_divergences = {
    -- 1. Native `write_home`: preset allows overwriting `@me/docs/` (`bots.lua` currently asks on overwrite).
    { level = "ask", cap = "write_home", want = "allow" },
    -- 2. Native `full` `read_outside`: `full` used to approve reads outside the project; secrets keep asking.
    { level = "full", cap = "read_outside", want = "ask" },
    -- 3. ACP `ask` `read_project`: preset allows project reads (`should_auto_approve_acp` returns false).
    { level = "ask", cap = "read_project", want = "allow" },
    -- 4. ACP `full` `read_outside`: preset asks (`should_auto_approve_acp` is path-blind and returns true).
    { level = "full", cap = "read_outside", want = "ask" },
    -- 5. ACP `commands` `read_outside`: preset asks (`should_auto_approve_acp` approves `tc_kind ~= "delete"`).
    { level = "commands", cap = "read_outside", want = "ask" },
    -- 6. Worker `edits` `run_command`: preset asks (`worker.lua` edit mode currently allows all permissions).
    { level = "edits", cap = "run_command", want = "ask" },
  }
  for _, d in ipairs(intentional_divergences) do
    eq(policy.decide(policy.preset(d.level), d.cap), d.want)
  end
end)

test("policy: decide defaults to ask and rejects unknown capabilities", function()
  local policy = require("teia.policy")
  eq(policy.decide(nil, "read_project"), "ask")
  eq(policy.decide({}, "write_project"), "ask")
  eq(policy.decide({ write_project = "deny" }, "write_project"), "deny")
  eq(policy.decide({ write_project = "deny" }, "read_project"), "ask")

  throws("unknown capability", policy.decide, {}, "bogus")
  throws("unknown capability", policy.decide, nil, "")
  throws("unknown capability", policy.decide, {}, nil)
  throws("invalid decision", policy.decide, { read_project = "maybe" }, "read_project")
  throws("policy rules must be a table", policy.decide, "bad", "read_project")
end)

test("policy: merge tightens without mutating base", function()
  local policy = require("teia.policy")
  local base = policy.preset("edits")
  local overrides = { write_project = "deny", run_command = "deny" }
  local merged = policy.merge(base, overrides)

  eq(base.write_project, "allow")
  eq(base.run_command, "ask")
  eq(merged.write_project, "deny")
  eq(merged.run_command, "deny")
  eq(merged.read_project, "allow")
  eq(merged.delegate_edit, "allow")
  assert(merged ~= base)

  overrides.read_project = "deny"
  eq(merged.read_project, "allow")

  throws("unknown capability", policy.merge, base, { bogus = "deny" })
  throws("unknown capability", policy.merge, { bogus = "deny" }, nil)
  throws("invalid decision", policy.merge, base, { write_project = "nope" })
  throws("invalid decision", policy.merge, { write_project = "nope" }, nil)
end)

test("policy: resolve precedence, normalization, and stored bot policy validation", function()
  local policy = require("teia.policy")
  eq(policy.resolve(nil), nil)
  eq(policy.resolve({}), nil)
  eq(policy.resolve({ bot = "" }), nil)
  eq(policy.resolve({ bot = core.null }), nil)

  local req_pol = { write_project = "allow" }
  local chat_pol = { write_project = "ask", run_command = "deny" }
  local bot_json = core.json_encode({ write_project = "deny", read_project = "allow" })

  -- Precedence: request > chat > bot
  local r1 = policy.resolve({ request = req_pol, chat = chat_pol, bot = bot_json, bot_name = "Orch" })
  eq(r1.write_project, "allow")
  eq(r1.run_command, nil)
  assert(r1 ~= req_pol)

  local r2 = policy.resolve({ chat = chat_pol, bot = bot_json, bot_name = "Orch" })
  eq(r2.write_project, "ask")
  eq(r2.run_command, "deny")
  assert(r2 ~= chat_pol)

  local r3 = policy.resolve({ bot = bot_json, bot_name = "Orch" })
  eq(r3.write_project, "deny")
  eq(r3.read_project, "allow")

  -- Corrupt stored bot policies refuse with an error naming the bot
  throws("Orch.*invalid stored policy", policy.resolve, { bot = "{not json", bot_name = "Orch" })
  throws("Orch.*invalid stored policy", policy.resolve, { bot = "123", bot_name = "Orch" })
  throws("Orch.*invalid stored policy", policy.resolve, { bot = '{"bogus":"deny"}', bot_name = "Orch" })
  throws("Orch.*invalid stored policy", policy.resolve, { bot = '{"write_project":"maybe"}', bot_name = "Orch" })
  throws("invalid stored policy", policy.resolve, { bot = "[\"allow\"]" })

  -- write_prompt_state = "allow" is refused everywhere (memory and skills always ask)
  throws("memory and skills always ask", policy.merge, nil, { write_prompt_state = "allow" })
  throws("memory and skills always ask", policy.resolve, { request = { write_prompt_state = "allow" } })
  throws("memory and skills always ask", policy.decide, { write_prompt_state = "allow" }, "write_prompt_state")
  throws("memory and skills always ask", policy.resolve, { bot = '{"write_prompt_state":"allow"}', bot_name = "Orch" })
end)

test("tools.visible narrows allowed_tools by policy", function()
  local tools = require("teia.tools")
  local orig = { names = { read_file = true, edit_file = true }, user = false, list = { "extra" } }
  -- No policy -> identity
  eq(tools.visible({}, orig), orig)
  eq(tools.visible({ policy = nil }, orig), orig)
  -- With policy denying write_project -> edit_file removed, user/list preserved
  local v1 = tools.visible({ policy = { read_project = "allow", write_project = "deny" } }, orig)
  assert(v1 ~= orig)
  eq(v1.names.read_file, true)
  eq(v1.names.edit_file, nil)
  eq(v1.user, false)
  eq(v1.list[1], "extra")
  -- nil allowed -> user defaults to true, list is nil
  local v2 = tools.visible({ policy = { write_project = "deny" } }, nil)
  eq(v2.names.read_file, true)
  eq(v2.names.edit_file, nil)
  eq(v2.user, true)
  eq(v2.list, nil)
end)

local function with_policy_tmp(fn)
  local tmp = tmp_root .. "/teia-test-pol-" .. util.random_hex()
  local proj = tmp .. "/proj"
  local outside = tmp .. "/outside"
  assert(core.mkdir(proj))
  assert(core.mkdir(outside))
  util.write_file(proj .. "/ok.txt", "before\n")
  util.write_file(proj .. "/.env", "SECRET=1\n")
  util.write_file(outside .. "/ext.txt", "ext\n")
  local function rm(p)
    for _, e in ipairs(core.scandir(p) or {}) do
      if e.type == "dir" then rm(p .. "/" .. e.name) else os.remove(p .. "/" .. e.name) end
    end
    os.remove(p)
  end
  local ok, err = xpcall(function() fn(proj, outside) end, debug.traceback)
  rm(tmp)
  if not ok then error(err, 0) end
end

test("policy: decide_for handles missing policy, defaults, and invalid capabilities", function()
  local policy = require("teia.policy")
  eq(policy.decide_for(nil, "read_project"), "allow")
  eq(policy.decide_for({}, "write_project"), "allow")
  eq(policy.decide_for({}, "write_project", "ask"), "ask")
  eq(policy.decide_for({ policy = {} }, "write_project", "allow"), "ask")
  eq(policy.decide_for({ policy = { write_project = "deny" } }, "write_project", "ask"), "deny")
  throws("unknown capability", policy.decide_for, nil, "bogus")
  throws("unknown capability", policy.decide_for, { policy = {} }, "bogus")
  throws("invalid decision", policy.decide_for, nil, "write_project", "bogus")
  throws("policy rules must be a table", policy.decide_for, { policy = "bad" }, "read_project")
end)

test("policy: nil ctx.policy preserves today's reads, writes, and commands", function()
  local files = require("teia.files")
  local tools = require("teia.tools")
  require("teia.tools_fs")
  require("teia.tools_code")
  with_policy_tmp(function(proj, outside)
    local asked, questions, kinds, allow = 0, {}, {}, true
    local ctx = {
      cwd = proj,
      turn = Turn.new(),
      approve = function(q, kind)
        asked = asked + 1
        questions[#questions + 1] = q
        kinds[#kinds + 1] = kind
        return allow
      end,
    }

    local res, ok = tools.call("read_file", core.json_encode({ path = "ok.txt" }), ctx)
    eq(ok, true); eq(asked, 0); assert(res:find("before", 1, true), res)

    local ext_real = files.resolve(outside .. "/ext.txt", ctx)
    eq(fwd(ext_real), fwd(assert(core.realpath(outside .. "/ext.txt"))))
    eq(asked, 1); eq(kinds[1], "read")
    assert(questions[1]:find("outside the project", 1, true), questions[1])

    res, ok = tools.call("write_file", core.json_encode({ path = "new.txt", content = "hi\n" }), ctx)
    eq(ok, true); eq(asked, 2); eq(kinds[2], "edit")
    assert(questions[2]:find("Create ", 1, true), questions[2])
    eq(util.read_file(proj .. "/new.txt", 1024), "hi\n")

    res, ok = tools.call("run_command", core.json_encode({ command = "echo legacy" }), ctx)
    eq(ok, true); eq(asked, 3); eq(kinds[3], "cmd")
    assert(questions[3]:find("Run command in ", 1, true), questions[3])
    assert(res:find("legacy", 1, true), res)
  end)
end)

test("policy: write_project and run_command enforce deny, allow, and ask", function()
  local tools = require("teia.tools")
  require("teia.tools_code")
  with_policy_tmp(function(proj)
    local asked, allow = 0, true
    local function make_ctx(pol)
      asked = 0
      return {
        cwd = proj,
        turn = Turn.new(),
        policy = pol,
        approve = function() asked = asked + 1; return allow end,
      }
    end

    -- deny: fails naming capability without asking and without touching files
    local deny_ctx = make_ctx({ write_project = "deny", run_command = "deny" })
    local res, ok = tools.call("edit_file", core.json_encode({ path = "ok.txt", old_text = "before", new_text = "after" }), deny_ctx)
    eq(ok, false); eq(asked, 0); assert(res:find("write_project", 1, true), res)
    eq(util.read_file(proj .. "/ok.txt", 1024), "before\n")

    res, ok = tools.call("write_file", core.json_encode({ path = "created.txt", content = "nope\n" }), deny_ctx)
    eq(ok, false); eq(asked, 0); assert(res:find("write_project", 1, true), res)
    eq(core.stat(proj .. "/created.txt"), nil)

    -- Direct .run() call also enforces policy without touching files or asking
    throws("write_project", tools.get("edit_file").run, { path = "ok.txt", old_text = "before", new_text = "after" }, deny_ctx)
    throws("write_project", tools.get("write_file").run, { path = "created.txt", content = "nope\n" }, deny_ctx)
    eq(asked, 0); eq(util.read_file(proj .. "/ok.txt", 1024), "before\n"); eq(core.stat(proj .. "/created.txt"), nil)

    res, ok = tools.call("run_command", core.json_encode({ command = "touch ran.txt" }), deny_ctx)
    eq(ok, false); eq(asked, 0); assert(res:find("run_command", 1, true), res)
    throws("run_command", tools.get("run_command").run, { command = "touch ran.txt" }, deny_ctx)
    eq(asked, 0); eq(core.stat(proj .. "/ran.txt"), nil)

    -- allow: skips approve callback completely
    local allow_ctx = make_ctx({ write_project = "allow", run_command = "allow" })
    res, ok = tools.call("write_file", core.json_encode({ path = "created.txt", content = "yes\n" }), allow_ctx)
    eq(ok, true); eq(asked, 0); eq(util.read_file(proj .. "/created.txt", 1024), "yes\n")
    res, ok = tools.call("edit_file", core.json_encode({ path = "ok.txt", old_text = "before", new_text = "after" }), allow_ctx)
    eq(ok, true); eq(asked, 0); eq(util.read_file(proj .. "/ok.txt", 1024), "after\n")
    res, ok = tools.call("run_command", core.json_encode({ command = "echo ok" }), allow_ctx)
    eq(ok, true); eq(asked, 0); assert(res:find("exit 0\nok", 1, true), res)

    -- ask: still asks once per operation
    local ask_ctx = make_ctx({ write_project = "ask", run_command = "ask", read_outside = "ask" })
    res, ok = tools.call("write_file", core.json_encode({ path = "asked.txt", content = "1\n" }), ask_ctx)
    eq(ok, true); eq(asked, 1)
    res, ok = tools.call("edit_file", core.json_encode({ path = "asked.txt", old_text = "1", new_text = "2" }), ask_ctx)
    eq(ok, true); eq(asked, 2); eq(util.read_file(proj .. "/asked.txt", 1024), "2\n")
    res, ok = tools.call("run_command", core.json_encode({ command = "echo once" }), ask_ctx)
    eq(ok, true); eq(asked, 3)
  end)
end)

test("policy: read_project deny and read_outside ask/allow/deny in files.resolve", function()
  local files = require("teia.files")
  with_policy_tmp(function(proj, outside)
    local asked, kinds, allow = 0, {}, true
    local function make_ctx(pol)
      asked, kinds = 0, {}
      return {
        cwd = proj,
        turn = Turn.new(),
        policy = pol,
        approve = function(_, kind) asked = asked + 1; kinds[#kinds + 1] = kind; return allow end,
      }
    end

    local ctx1 = make_ctx({ read_project = "deny", read_outside = "ask" })
    throws("read_project", files.resolve, "ok.txt", ctx1)
    eq(asked, 0)
    local ext = files.resolve(outside .. "/ext.txt", ctx1)
    eq(fwd(ext), fwd(assert(core.realpath(outside .. "/ext.txt"))))
    eq(asked, 1); eq(kinds[1], "read")
    local env = files.resolve(".env", ctx1)
    eq(fwd(env), fwd(assert(core.realpath(proj .. "/.env"))))
    eq(asked, 2); eq(kinds[2], "read")

    local ctx2 = make_ctx({ read_project = "ask", read_outside = "deny" })
    eq(fwd(files.resolve("ok.txt", ctx2)), fwd(assert(core.realpath(proj .. "/ok.txt"))))
    eq(asked, 1); eq(kinds[1], "read")
    throws("read_outside", files.resolve, outside .. "/ext.txt", ctx2)
    throws("read_outside", files.resolve, ".env", ctx2)
    eq(asked, 1)

    local ctx3 = make_ctx({ read_project = "allow", read_outside = "allow" })
    eq(fwd(files.resolve(outside .. "/ext.txt", ctx3)), fwd(assert(core.realpath(outside .. "/ext.txt"))))
    eq(fwd(files.resolve(".env", ctx3)), fwd(assert(core.realpath(proj .. "/.env"))))
    eq(asked, 0)
  end)
end)

test("policy: tools.specs hides denied tools and keeps allowed ones", function()
  local tools = require("teia.tools")
  require("teia.tools_fs")
  require("teia.tools_search")
  require("teia.tools_code")

  local function spec_names(ctx)
    local set = {}
    for _, s in ipairs(tools.specs(ctx)) do set[s["function"].name] = true end
    return set
  end

  local no_write = spec_names({ policy = { read_project = "allow", write_project = "deny", run_command = "deny" } })
  assert(no_write.read_file and no_write.list_dir and no_write.search_text and no_write.outline_file)
  eq(no_write.edit_file, nil); eq(no_write.write_file, nil); eq(no_write.run_command, nil)

  local no_read_ctx = { cwd = core.cwd(), turn = Turn.new(), policy = { read_project = "deny", write_project = "allow", run_command = "ask" }, approve = function() return false end }
  local no_read = spec_names(no_read_ctx)
  eq(no_read.read_file, nil); eq(no_read.list_dir, nil); eq(no_read.find_files, nil); eq(no_read.search_text, nil); eq(no_read.outline_file, nil); eq(no_read.search_knowledge, nil)
  assert(no_read.edit_file and no_read.write_file and no_read.run_command)

  local res, ok = tools.call("read_file", core.json_encode({ path = "CMakeLists.txt" }), no_read_ctx)
  eq(ok, false); assert(res:find("read_project", 1, true), res)
end)

test("policy: agent system prompt omits denied tools and keeps reading", function()
  local agent = require("teia.agent")
  local llm = require("teia.llm")
  local Turn = require("teia.turn")
  local policy = require("teia.policy")
  local saved_complete = llm.complete
  local captured = {}
  llm.complete = function(_, messages, specs)
    captured[#captured + 1] = { messages = messages, specs = specs }
    return { role = "assistant", content = "ok" }, { finish = "stop" }
  end
  local ui = {
    text = function() end, tool = function() end, tool_error = function() end,
    notify = function() end, retry = function() end, approve = function() return false end,
  }
  local provider = { name = "fake", ref = "fake/m1" }
  local s = agent.new({ provider = provider, cwd = tmp_root })

  local turn_pol = Turn.new()
  turn_pol.policy = { read_project = "allow", write_project = "deny", run_command = "deny" }
  local ans1, e1 = s:run("read only", turn_pol, ui)
  eq(e1, nil); eq(ans1, "ok")
  local sys_pol = captured[1].messages[1].content
  assert(sys_pol:find("You read files", 1, true), sys_pol)
  eq(sys_pol:find("edit_file", 1, true), nil)
  eq(sys_pol:find("write_file", 1, true), nil)
  eq(sys_pol:find("run_command", 1, true), nil)

  local ans2, e2 = s:run("unrestricted", Turn.new(), ui)
  eq(e2, nil); eq(ans2, "ok")
  local sys_none = captured[2].messages[1].content
  assert(sys_none:find("You read files", 1, true), sys_none)
  assert(sys_none:find("edit_file", 1, true), sys_none)
  assert(sys_none:find("run_command", 1, true), sys_none)

  llm.complete = saved_complete
end)

if not util.is_macos and not util.is_windows then
test("policy: run_lua enforces caller policy on read, outside read, and spawn", function()
  with_policy_tmp(function(proj, outside)
    local asked = 0
    local function run(code, pol, allow_val)
      asked = 0
      return runlua.run(code, {
        cwd = proj,
        turn = Turn.new(),
        notify = function() end,
        policy = pol,
        approve = function() asked = asked + 1; return allow_val ~= false end,
      })
    end

    local r1 = run('return teia.read("ok.txt")', { read_project = "deny", read_outside = "ask" })
    eq(r1.ok, nil); eq(asked, 0); assert(r1.error:find("read_project", 1, true), r1.error)

    local r2 = run(('return teia.read(%q)'):format(outside .. "/ext.txt"), { read_project = "deny", read_outside = "ask" }, true)
    eq(r2.ok, true); eq(asked, 1); eq(r2.value, "ext\n")

    local r3 = run('teia.spawn("sh", { prompt = "true" })', { delegate_read = "deny", delegate_edit = "deny" })
    eq(r3.ok, nil); eq(asked, 0); assert(r3.error:find("delegate_read", 1, true), r3.error)

    local r4 = run('teia.spawn("sh", { prompt = "true", mode = "edit" })', { delegate_read = "allow", delegate_edit = "deny" })
    eq(r4.ok, nil); eq(asked, 0); assert(r4.error:find("delegate_edit", 1, true), r4.error)

    local r5 = run('return teia.spawn("sh", { prompt = "echo ok", mode = "edit" }):wait().text', { delegate_edit = "allow", read_outside = "ask" }, true)
    eq(r5.ok, true); eq(asked, 1); eq(r5.value, "ok")

    local r6 = run('return teia.spawn("sh", { prompt = "echo ok", mode = "edit" }):wait().text', { delegate_edit = "allow", delegate_command = "allow", read_outside = "ask" })
    eq(r6.ok, true); eq(asked, 0); eq(r6.value, "ok")

    local r7 = run('teia.spawn("sh", { prompt = "true", mode = "edit" })', { delegate_edit = "allow", delegate_command = "deny" })
    eq(r7.ok, nil); eq(asked, 0)
    assert(r7.error:find("delegate_command", 1, true), r7.error)
    assert(r7.error:find("sh", 1, true), r7.error)

    local t_pol = Turn.new()
    t_pol.policy = { delegate_edit = "allow", delegate_command = "deny" }
    asked = 0
    local r8 = runlua.run('teia.spawn("sh", { prompt = "true", mode = "edit" })', {
      cwd = proj,
      turn = t_pol,
      notify = function() end,
      approve = function() asked = asked + 1; return true end,
    })
    eq(r8.ok, nil); eq(asked, 0)
    assert(r8.error:find("delegate_command", 1, true), r8.error)
    assert(r8.error:find("sh", 1, true), r8.error)
  end)
end)
end

test("policy: BOT_ORCHESTRATOR preset matches spec and is a selectable preset", function()
  local policy = require("teia.policy")
  local o = policy.BOT_ORCHESTRATOR
  assert(type(o) == "table", "BOT_ORCHESTRATOR must be exported")
  eq(o.read_project, "allow")
  eq(o.write_project, "deny")
  eq(o.run_command, "deny")
  eq(o.write_home, "allow")
  eq(o.write_prompt_state, "ask")
  eq(o.delegate_read, "allow")
  eq(o.delegate_edit, "ask")
  eq(o.delegate_command, "ask")
  eq(o.read_outside, "deny")
  local found
  for _, p in ipairs(policy.presets()) do
    if p.id == "orchestrator" then found = p end
  end
  assert(found, "orchestrator must appear in presets()")
  for cap, decision in pairs(o) do eq(found.policy[cap], decision) end
  found.policy.read_project = "deny"
  eq(policy.BOT_ORCHESTRATOR.read_project, "allow") -- presets() hands out copies
  eq(#policy.presets(), 5)
  eq(policy.LEVELS.orchestrator, nil) -- not an approval level
end)

test("policy: bots.lua preserves nil-policy behaviour and enforces orchestrator/explicit policies", function()
  local bots = require("teia.bots")
  local config = require("teia.config")
  local policy = require("teia.policy")
  local tools = require("teia.tools")
  require("teia.tools_fs")
  require("teia.tools_code")
  require("teia.service.webchat")

  local tmp = tmp_root .. "/teia-test-bot-pol-" .. util.random_hex()
  assert(core.mkdir(tmp .. "/conf"))
  assert(core.mkdir(tmp .. "/proj"))
  util.write_file(tmp .. "/proj/a.txt", "repo\n")
  local orig_dir = config.dir
  config.dir = function() return tmp .. "/conf" end
  local function rm(p)
    for _, e in ipairs(core.scandir(p) or {}) do
      if e.type == "dir" then rm(p .. "/" .. e.name) else os.remove(p .. "/" .. e.name) end
    end
    os.remove(p)
  end

  local ok, err = xpcall(function()
    local ws = store.workspaces()[1].id
    local pid = store.add_project(tmp .. "/proj")
    local bid = bots.create(ws, "PolBot")
    store.link_bot(bid, pid, true)
    local bot = store.bot(bid)

    local asked, kinds, allow = 0, {}, true
    local function make_ctx(pol)
      asked, kinds = 0, {}
      return {
        bot = bot,
        home = bots.dir(bot),
        roots = function() return bots.roots(bot) end,
        turn = Turn.new(),
        policy = pol,
        approve = function(_, kind)
          asked = asked + 1
          kinds[#kinds + 1] = kind
          return allow
        end,
      }
    end

    -- Without a policy: same behaviour as today
    local nil_ctx = make_ctx(nil)
    local res, call_ok = tools.call("write_own_file", core.json_encode({ path = "@me/docs/n.md", content = "one\n" }), nil_ctx)
    eq(call_ok, true); eq(asked, 0); assert(res:find("saved @me/docs/n.md", 1, true), res)
    -- Overwriting @me/docs/ asks when ctx.policy is nil
    res, call_ok = tools.call("write_own_file", core.json_encode({ path = "@me/docs/n.md", content = "two\n" }), nil_ctx)
    eq(call_ok, true); eq(asked, 1); eq(kinds[1], "write")
    -- skills/ asks
    res, call_ok = tools.call("write_own_file", core.json_encode({ path = "@me/skills/s.md", content = "skill\n" }), nil_ctx)
    eq(call_ok, true); eq(asked, 2); eq(kinds[2], "write")
    -- update_memory asks
    res, call_ok = tools.call("update_memory", core.json_encode({ add = "note 1" }), nil_ctx)
    eq(call_ok, true); eq(asked, 3); eq(kinds[3], "memory")
    -- delete_own_file asks
    res, call_ok = tools.call("delete_own_file", core.json_encode({ path = "@me/docs/n.md" }), nil_ctx)
    eq(call_ok, true); eq(asked, 4); eq(kinds[4], "delete")
    -- save_plan / save_sketch / save_widget do not ask
    res, call_ok = tools.call("save_plan", core.json_encode({ slug = "p1", content = "# P1\n" }), nil_ctx)
    eq(call_ok, true); eq(asked, 4)
    res, call_ok = tools.call("save_sketch", core.json_encode({ slug = "s1", elements = {} }), nil_ctx)
    eq(call_ok, true); eq(asked, 4)
    res, call_ok = tools.call("save_widget", core.json_encode({ slug = "w1", html = "<h1>w</h1>" }), nil_ctx)
    eq(call_ok, true); eq(asked, 4)

    -- With BOT_ORCHESTRATOR: repo write & command refused naming capability, @me/docs allowed (incl. overwrite), memory/skills ask
    local orch_ctx = make_ctx(policy.BOT_ORCHESTRATOR)
    local spec_names = {}
    for _, s in ipairs(tools.specs(orch_ctx)) do spec_names[s["function"].name] = true end
    eq(spec_names.edit_file, nil); eq(spec_names.write_file, nil); eq(spec_names.run_command, nil)
    assert(spec_names.read_file and spec_names.write_own_file and spec_names.save_plan and spec_names.save_sketch and spec_names.save_widget and spec_names.update_memory)

    res, call_ok = tools.call("write_file", core.json_encode({ path = "bad.txt", content = "no" }), orch_ctx)
    eq(call_ok, false); eq(asked, 0); assert(res:find("write_project", 1, true), res)
    res, call_ok = tools.call("run_command", core.json_encode({ command = "echo no" }), orch_ctx)
    eq(call_ok, false); eq(asked, 0); assert(res:find("run_command", 1, true), res)

    res, call_ok = tools.call("write_own_file", core.json_encode({ path = "@me/docs/orch.md", content = "v1\n" }), orch_ctx)
    eq(call_ok, true); eq(asked, 0)
    -- Decision (c): overwriting @me/docs/ is allowed without asking under write_home: allow
    res, call_ok = tools.call("write_own_file", core.json_encode({ path = "@me/docs/orch.md", content = "v2\n" }), orch_ctx)
    eq(call_ok, true); eq(asked, 0)
    res, call_ok = tools.call("save_plan", core.json_encode({ slug = "p2", content = "# P2\n" }), orch_ctx)
    eq(call_ok, true); eq(asked, 0)
    res, call_ok = tools.call("save_sketch", core.json_encode({ slug = "s2", elements = {} }), orch_ctx)
    eq(call_ok, true); eq(asked, 0)
    res, call_ok = tools.call("save_widget", core.json_encode({ slug = "w2", html = "<h1>w2</h1>" }), orch_ctx)
    eq(call_ok, true); eq(asked, 0)

    -- memory.md and skills/ stay ask
    res, call_ok = tools.call("update_memory", core.json_encode({ add = "note 2" }), orch_ctx)
    eq(call_ok, true); eq(asked, 1); eq(kinds[1], "memory")
    res, call_ok = tools.call("write_own_file", core.json_encode({ path = "@me/skills/s2.md", content = "s2\n" }), orch_ctx)
    eq(call_ok, true); eq(asked, 2); eq(kinds[2], "write")

    -- Explicit deny on write_home / write_prompt_state
    local no_home = make_ctx({ write_home = "deny", write_prompt_state = "ask" })
    res, call_ok = tools.call("write_own_file", core.json_encode({ path = "@me/docs/x.md", content = "x" }), no_home)
    eq(call_ok, false); eq(asked, 0); assert(res:find("write_home", 1, true), res)
    res, call_ok = tools.call("save_plan", core.json_encode({ slug = "p3", content = "x" }), no_home)
    eq(call_ok, false); eq(asked, 0); assert(res:find("write_home", 1, true), res)
    res, call_ok = tools.call("save_sketch", core.json_encode({ slug = "s3", elements = {} }), no_home)
    eq(call_ok, false); eq(asked, 0); assert(res:find("write_home", 1, true), res)
    res, call_ok = tools.call("save_widget", core.json_encode({ slug = "w3", html = "x" }), no_home)
    eq(call_ok, false); eq(asked, 0); assert(res:find("write_home", 1, true), res)
    res, call_ok = tools.call("delete_own_file", core.json_encode({ path = "@me/docs/orch.md" }), no_home)
    eq(call_ok, false); eq(asked, 0); assert(res:find("write_home", 1, true), res)

    local no_prompt = make_ctx({ write_home = "ask", write_prompt_state = "deny" })
    res, call_ok = tools.call("update_memory", core.json_encode({ add = "no" }), no_prompt)
    eq(call_ok, false); eq(asked, 0); assert(res:find("write_prompt_state", 1, true), res)
    res, call_ok = tools.call("write_own_file", core.json_encode({ path = "@me/skills/no.md", content = "no" }), no_prompt)
    eq(call_ok, false); eq(asked, 0); assert(res:find("write_prompt_state", 1, true), res)
    res, call_ok = tools.call("save_plan", core.json_encode({ slug = "p4", content = "# Ask" }), no_prompt)
    eq(call_ok, true); eq(asked, 1); eq(kinds[1], "write")
    res, call_ok = tools.call("delete_own_file", core.json_encode({ path = "@me/skills/s2.md" }), no_prompt)
    eq(call_ok, false); eq(asked, 1); assert(res:find("write_prompt_state", 1, true), res)

    -- delete_own_file routes skills/ to write_prompt_state (ask) and docs/ to write_home (allow)
    local del_pol = { write_home = "allow", write_prompt_state = "ask" }
    local del_ctx = make_ctx(del_pol)
    res, call_ok = tools.call("write_own_file", core.json_encode({ path = "@me/docs/n.md", content = "note\n" }), del_ctx)
    eq(call_ok, true); eq(asked, 0)
    res, call_ok = tools.call("write_own_file", core.json_encode({ path = "@me/skills/x.md", content = "skill\n" }), del_ctx)
    eq(call_ok, true); eq(asked, 1); eq(kinds[1], "write")

    allow = false
    local del_deny_ctx = make_ctx(del_pol)
    res, call_ok = tools.call("delete_own_file", core.json_encode({ path = "@me/skills/x.md" }), del_deny_ctx)
    eq(call_ok, false); eq(asked, 1); eq(kinds[1], "delete")
    assert(core.stat(bots.dir(bot) .. "/skills/x.md") ~= nil)
    allow = true

    res, call_ok = tools.call("delete_own_file", core.json_encode({ path = "@me/docs/n.md" }), del_deny_ctx)
    eq(call_ok, true); eq(asked, 1)
    eq(core.stat(bots.dir(bot) .. "/docs/n.md"), nil)
  end, debug.traceback)
  config.dir = orig_dir
  rm(tmp)
  if not ok then error(err, 0) end
end)

test("policy: delegation capability ceiling, separates_shell, and worker event warning", function()
  local delegation = require("teia.delegation")
  local policy = require("teia.policy")
  local worker = require("teia.worker")

  -- Agent classification from the code
  local saved_profiles = {}
  for _, n in ipairs(worker.names()) do saved_profiles[n] = worker.profile(n) end
  local claude = require("teia.agents.claude")
  local aranha = require("teia.agents.aranha")
  local codex = require("teia.agents.codex")
  local pi = require("teia.agents.pi")
  local opencode = require("teia.agents.opencode")
  local hermes = require("teia.agents.hermes")
  local agy = require("teia.agents.agy")
  eq(claude.separates_shell, true)
  eq(aranha.separates_shell, nil)
  eq(codex.separates_shell, nil)
  eq(pi.separates_shell, nil)
  eq(opencode.separates_shell, nil)
  eq(hermes.separates_shell, nil)
  eq(agy.separates_shell, nil)

  worker.configure("claude", claude)
  worker.configure("opencode", opencode)
  worker.configure("codex", codex)
  worker.configure("sh-sep", {
    separates_shell = true,
    acp = { "echo" },
    command = function(o) return { argv = { "echo", o.mode .. ":" .. o.prompt } } end,
  })
  eq(worker.profile("claude").separates_shell, true)
  eq(worker.profile("claude").defaults.separates_shell, nil)
  eq(worker.profile("sh-sep").separates_shell, true)
  eq(worker.profile("sh-sep").defaults.separates_shell, nil)

  with_policy_tmp(function(proj)
    local ok, err = xpcall(function()
      local asked, questions, kinds, allow = 0, {}, {}, true
      local function make_ctx(pol)
        asked, questions, kinds = 0, {}, {}
        return {
          cwd = proj,
          turn = Turn.new(),
          notify = function() end,
          policy = pol,
          approve = function(q, kind)
            asked = asked + 1
            questions[#questions + 1] = q
            kinds[#kinds + 1] = kind
            return allow
          end,
        }
      end

      -- Nil policy: edit delegation to non-separating agent asks with kind "cmd" (cannot be auto-approved by --edit)
      local nil_ctx = make_ctx(nil)
      local o_nil = delegation.plan({ agent = "opencode", prompt = "hi", mode = "edit" }, nil_ctx)
      eq(delegation.authorize(o_nil, nil_ctx), true)
      eq(asked, 1)
      eq(kinds[1], "cmd")
      assert(questions[1]:find("shell", 1, true), questions[1])
      eq(o_nil.policy, nil)

      -- BOT_ORCHESTRATOR: delegate_read allowed without asking; passes effective policy to worker
      local orch_ctx = make_ctx(policy.BOT_ORCHESTRATOR)
      local o_read = delegation.plan({ agent = "opencode", prompt = "inspect", mode = "read" }, orch_ctx)
      eq(delegation.authorize(o_read, orch_ctx), true)
      eq(asked, 0)
      assert(type(o_read.policy) == "table")
      eq(o_read.policy.write_project, "deny")
      eq(o_read.policy.run_command, "deny")

      -- Read delegations are unaffected even when delegate_command is deny
      local no_cmd_ctx = make_ctx(policy.merge(policy.BOT_ORCHESTRATOR, { delegate_command = "deny" }))
      local o_read_nc = delegation.plan({ agent = "opencode", prompt = "inspect", mode = "read" }, no_cmd_ctx)
      eq(delegation.authorize(o_read_nc, no_cmd_ctx), true)
      eq(asked, 0)

      -- delegate_command: deny refuses edit delegation to non-separating or ACP agent naming delegate_command and agent
      local o_oc_deny = delegation.plan({ agent = "opencode", prompt = "edit", mode = "edit" }, no_cmd_ctx)
      local ok_oc, err_oc = pcall(delegation.authorize, o_oc_deny, no_cmd_ctx)
      eq(ok_oc, false); eq(asked, 0)
      assert(tostring(err_oc):find("delegate_command", 1, true), tostring(err_oc))
      assert(tostring(err_oc):find("opencode", 1, true), tostring(err_oc))

      local o_acp_sep = delegation.plan({ agent = "sh-sep", prompt = "edit", mode = "edit", acp = true }, no_cmd_ctx)
      local ok_ac, err_ac = pcall(delegation.authorize, o_acp_sep, no_cmd_ctx)
      eq(ok_ac, false); eq(asked, 0)
      assert(tostring(err_ac):find("delegate_command", 1, true), tostring(err_ac))
      assert(tostring(err_ac):find("sh-sep", 1, true), tostring(err_ac))

      -- BOT_ORCHESTRATOR (delegate_command: ask): asks mentioning shell with kind "cmd" and proceeds when approved, granting worker run_command
      local o_oc = delegation.plan({ agent = "opencode", prompt = "edit", mode = "edit" }, orch_ctx)
      eq(delegation.authorize(o_oc, orch_ctx), true)
      eq(asked, 1)
      eq(kinds[1], "cmd")
      assert(questions[1]:find("shell", 1, true), questions[1])
      eq(o_oc.policy.run_command, "allow")
      eq(o_oc.policy.write_project, "allow") -- the bot does not edit; its workers do

      -- ACP separating agent also asks mentioning shell with kind "cmd" under delegate_command: ask
      local o_acp_ask = delegation.plan({ agent = "sh-sep", prompt = "edit", mode = "edit", acp = true }, orch_ctx)
      eq(delegation.authorize(o_acp_ask, orch_ctx), true)
      eq(asked, 2)
      eq(kinds[2], "cmd")
      assert(questions[2]:find("shell", 1, true), questions[2])
      eq(o_acp_ask.policy.run_command, "allow")

      -- Declining the approval stops the delegation without granting run_command
      allow = false
      local o_oc_rej = delegation.plan({ agent = "opencode", prompt = "edit", mode = "edit" }, orch_ctx)
      eq(delegation.authorize(o_oc_rej, orch_ctx), false)
      eq(asked, 3)
      eq(o_oc_rej.policy, nil)
      allow = true

      -- Legacy edits preset (delegate_edit: allow, delegate_command: ask) now asks with kind "cmd" instead of refusing
      local edits_ctx = make_ctx(policy.preset("edits"))
      local o_edits = delegation.plan({ agent = "opencode", prompt = "edit", mode = "edit" }, edits_ctx)
      eq(delegation.authorize(o_edits, edits_ctx), true)
      eq(asked, 1)
      eq(kinds[1], "cmd")
      assert(questions[1]:find("shell", 1, true), questions[1])
      eq(o_edits.policy.run_command, "allow")

      -- delegate_command: allow proceeds with no extra question for the shell side, still using kind "cmd"
      local cmd_allow_ctx = make_ctx(policy.merge(policy.BOT_ORCHESTRATOR, { delegate_command = "allow" }))
      local o_oc_ask_edit = delegation.plan({ agent = "opencode", prompt = "edit", mode = "edit" }, cmd_allow_ctx)
      eq(delegation.authorize(o_oc_ask_edit, cmd_allow_ctx), true)
      eq(asked, 1)
      eq(kinds[1], "cmd")
      eq(questions[1]:find("shell", 1, true), nil)
      eq(o_oc_ask_edit.policy.run_command, "allow")

      local commands_ctx = make_ctx(policy.preset("commands"))
      local o_cmd_preset = delegation.plan({ agent = "opencode", prompt = "edit", mode = "edit" }, commands_ctx)
      eq(delegation.authorize(o_cmd_preset, commands_ctx), true)
      eq(asked, 0)
      eq(o_cmd_preset.policy.run_command, "allow")

      -- Non-ACP claude CAN separate shell, so it still asks only for the edit even with delegate_command: deny
      local o_claude = delegation.plan({ agent = "claude", prompt = "edit", mode = "edit" }, no_cmd_ctx)
      eq(delegation.authorize(o_claude, no_cmd_ctx), true)
      eq(asked, 1)
      eq(kinds[1], "edit")
      eq(questions[1]:find("shell", 1, true), nil)
      eq(o_claude.policy.write_project, "allow")
      eq(o_claude.policy.run_command, "deny")

      -- Worker that cannot enforce a deny emits exactly one store.event warning and still runs
      local warn_ctx = make_ctx({ delegate_edit = "allow", write_project = "allow", run_command = "deny" })
      local o_sh = delegation.plan({ agent = "sh", prompt = "echo still-runs", mode = "edit" }, warn_ctx)
      o_sh.policy = policy.merge(warn_ctx.policy)
      local w_warn = delegation.start(o_sh, warn_ctx)
      local r_warn = w_warn:wait()
      eq(r_warn.status, "succeeded"); eq(r_warn.text, "still-runs")
      local evs = store.query("SELECT stream, line FROM events WHERE task_id = ? AND stream = 'stderr' AND line LIKE '%policy warning%'", w_warn.id)
      eq(#evs, 1)
      assert(evs[1].line:find("run_command", 1, true), evs[1].line)

      -- Edit approval granted through delegate_command does not warn about run_command, nor does the worker inherit write_project: deny
      local o_sh_orch = delegation.plan({ agent = "sh", prompt = "echo ok", mode = "edit" }, orch_ctx)
      eq(delegation.authorize(o_sh_orch, orch_ctx), true)
      local w_orch = delegation.start(o_sh_orch, orch_ctx)
      local r_orch = w_orch:wait()
      eq(r_orch.status, "succeeded"); eq(r_orch.text, "ok")
      local evs_orch = store.query("SELECT stream, line FROM events WHERE task_id = ? AND stream = 'stderr' AND line LIKE '%policy warning%'", w_orch.id)
      eq(#evs_orch, 0)

      -- Worker that CAN separate shell enforces run_command: deny without a warning
      local o_sep = delegation.plan({ agent = "sh-sep", prompt = "ok", mode = "edit" }, warn_ctx)
      eq(delegation.authorize(o_sep, warn_ctx), true)
      local w_sep = delegation.start(o_sep, warn_ctx)
      local r_sep = w_sep:wait()
      eq(r_sep.status, "succeeded")
      local evs_sep = store.query("SELECT line FROM events WHERE task_id = ? AND stream = 'stderr' AND line LIKE '%policy warning%'", w_sep.id)
      eq(#evs_sep, 0)

      -- Item 1d & Item 6: pi (non-separating) asks with kind "cmd"; --edit stub (approves kind == "edit" only) refuses it
      worker.configure("pi", require("teia.agents.pi"))
      local pi_ctx = make_ctx(policy.BOT_ORCHESTRATOR)
      local o_pi = delegation.plan({ agent = "pi", prompt = "edit", mode = "edit" }, pi_ctx)
      eq(delegation.authorize(o_pi, pi_ctx), true)
      eq(asked, 1)
      eq(kinds[1], "cmd")

      local edit_only_ctx = {
        cwd = proj,
        turn = Turn.new(),
        notify = function() end,
        policy = nil,
        approve = function(_, kind) return kind == "edit" end,
      }
      local o_pi_edit_only = delegation.plan({ agent = "pi", prompt = "edit", mode = "edit" }, edit_only_ctx)
      eq(delegation.authorize(o_pi_edit_only, edit_only_ctx), false)
      local tools = require("teia.tools")
      require("teia.tools_agents")
      local d_res, d_ok = tools.call("delegate", core.json_encode({
        tasks = { { agent = "pi", prompt = "edit", mode = "edit" } },
      }), edit_only_ctx)
      eq(d_ok, false)
      assert(d_res:find("the user did not authorize task 1 (edit); none were started", 1, true), d_res)

      -- Read delegation to no_read_only agent is refused when policy denies write_project,
      -- allowed (with warning on start) when write_project is not denied, or when no policy is in force.
      -- Note: hermes itself already refuses mode="read" in worker.validate/hermes.command during plan().
      worker.configure("noread-cli", {
        no_read_only = true,
        command = function(o) return { argv = { "sh", "-c", "printf 'ok\\n'" } } end,
        on_line = function(line, r) r.text = (r.text or "") .. line end,
      })
      local o_nr_deny = delegation.plan({ agent = "noread-cli", prompt = "inspect", mode = "read" }, orch_ctx)
      local ok_nrd, err_nrd = pcall(delegation.authorize, o_nr_deny, orch_ctx)
      eq(ok_nrd, false)
      assert(tostring(err_nrd):find("write_project", 1, true), tostring(err_nrd))
      assert(tostring(err_nrd):find("noread-cli", 1, true), tostring(err_nrd))

      local hermes_ask_ctx = make_ctx(policy.merge(policy.BOT_ORCHESTRATOR, { write_project = "ask" }))
      local o_nr_ask = delegation.plan({ agent = "noread-cli", prompt = "inspect", mode = "read" }, hermes_ask_ctx)
      eq(delegation.authorize(o_nr_ask, hermes_ask_ctx), true)
      local w_nr = delegation.start(o_nr_ask, hermes_ask_ctx)
      local r_nr = w_nr:wait()
      eq(r_nr.status, "succeeded")
      local evs_nr = store.query("SELECT line FROM events WHERE task_id = ? AND stream = 'stderr' AND line LIKE '%policy warning%'", w_nr.id)
      eq(#evs_nr, 1)
      assert(evs_nr[1].line:find("write_project", 1, true), evs_nr[1].line)

      local o_nr_nil = delegation.plan({ agent = "noread-cli", prompt = "inspect", mode = "read" }, nil_ctx)
      eq(delegation.authorize(o_nr_nil, nil_ctx), true)

      worker.configure("hermes", require("teia.agents.hermes"))
      local ok_hd, err_hd = pcall(delegation.authorize, { agent = "hermes", prompt = "inspect", mode = "read", cwd = proj }, orch_ctx)
      eq(ok_hd, false)
      assert(tostring(err_hd):find("write_project", 1, true), tostring(err_hd))
      assert(tostring(err_hd):find("hermes", 1, true), tostring(err_hd))

      -- Separating agent still asks with kind "edit"
      local sep_ctx = make_ctx(policy.BOT_ORCHESTRATOR)
      local o_sep_edit = delegation.plan({ agent = "sh-sep", prompt = "edit", mode = "edit" }, sep_ctx)
      eq(delegation.authorize(o_sep_edit, sep_ctx), true)
      eq(asked, 1)
      eq(kinds[1], "edit")

      -- Item 6: refused read delegation reports (read), not (edit)
      local read_deny_ctx = {
        cwd = proj,
        turn = Turn.new(),
        notify = function() end,
        policy = { delegate_read = "ask" },
        approve = function() return false end,
      }
      local r_res, r_ok = tools.call("delegate", core.json_encode({
        tasks = { { agent = "pi", prompt = "inspect", mode = "read" } },
      }), read_deny_ctx)
      eq(r_ok, false)
      assert(r_res:find("the user did not authorize task 1 (read); none were started", 1, true), r_res)
    end, debug.traceback)
    worker.reload(saved_profiles)
    if not ok then error(err, 0) end
  end)
end)

test("policy: webchat_widgets gates preserve nil-policy behaviour and enforce policy", function()
  local bots = require("teia.bots")
  local bot_assets = require("teia.service.bot_assets")
  local config = require("teia.config")
  local prefs = require("teia.prefs")
  local webchat_widgets = require("teia.service.webchat_widgets")

  local tmp = tmp_root .. "/teia-test-wpol-" .. util.random_hex()
  assert(core.mkdir(tmp .. "/conf"))
  assert(core.mkdir(tmp .. "/proj"))
  util.write_file(tmp .. "/proj/a.txt", "hi\n")
  local orig_dir = config.dir
  config.dir = function() return tmp .. "/conf" end
  local function rm(p)
    for _, e in ipairs(core.scandir(p) or {}) do
      if e.type == "dir" then rm(p .. "/" .. e.name) else os.remove(p .. "/" .. e.name) end
    end
    os.remove(p)
  end

  local ok, err = xpcall(function()
    local ws = store.workspaces()[1].id
    local pid = store.add_project(tmp .. "/proj")
    local bid = bots.create(ws, "WPolBot")
    store.link_bot(bid, pid, true)
    local bot = store.bot(bid)
    bot_assets.save_widget(bot, "w1", "<h1>w1</h1>")

    local wmod = webchat_widgets.new({
      bot = function(id) return assert(store.bot(id)) end,
      send = function() end,
    })

    prefs.save({ permissions = { approval_mode = "ask" } })
    -- Nil policy -> legacy "ask" requires confirmation
    local ok1, e1 = pcall(wmod.widget_fs_write, bid, "w1", { path = "x.txt", text = "1" })
    eq(ok1, false); eq(e1.status, 403); assert(tostring(e1):find("confirmation required", 1, true))
    local ok2, e2 = pcall(wmod.run_widget_cmd, bid, "w1", { cmd = "echo hi" })
    eq(ok2, false); eq(e2.status, 403); assert(tostring(e2):find("confirmation required", 1, true))

    -- Explicit deny refuses even with confirmed = true and names capability
    local ok3, e3 = pcall(wmod.widget_fs_write, bid, "w1", {
      path = "x.txt", text = "1", confirmed = true, policy = { write_project = "deny" },
    })
    eq(ok3, false); eq(e3.status, 403); assert(tostring(e3):find("write_project", 1, true), tostring(e3))
    local ok_orch, e_orch = pcall(wmod.widget_fs_write, bid, "w1", {
      path = "x.txt", text = "1", confirmed = true, policy = require("teia.policy").BOT_ORCHESTRATOR,
    })
    eq(ok_orch, false); eq(e_orch.status, 403); assert(tostring(e_orch):find("write_project", 1, true), tostring(e_orch))
    local ok4, e4 = pcall(wmod.run_widget_cmd, bid, "w1", {
      cmd = "echo hi", confirmed = true, policy = { run_command = "deny" },
    })
    eq(ok4, false); eq(e4.status, 403); assert(tostring(e4):find("run_command", 1, true), tostring(e4))

    -- Explicit allow runs without confirmed = true even under global "ask"
    local res_w = wmod.widget_fs_write(bid, "w1", {
      path = "x.txt", text = "ok\n", policy = { write_project = "allow" },
    })
    eq(res_w.ok, true)
    eq(util.read_file(tmp .. "/proj/x.txt", 1024), "ok\n")
    local res_r = wmod.run_widget_cmd(bid, "w1", {
      cmd = "printf widget-pol", policy = { run_command = "allow" },
    })
    eq(res_r.status, "running")
    for _ = 1, 100 do
      local st = wmod.get_widget_run(res_r.run_id)
      if st.status == "done" then
        eq(st.ok, true); eq(st.stdout, "widget-pol")
        break
      end
      teia.sleep(0.02)
    end
  end, debug.traceback)
  prefs.save({ permissions = { approval_mode = "ask" } })
  config.dir = orig_dir
  rm(tmp)
  if not ok then error(err, 0) end
end)

test("policy: save_tool, manage_agents, and save_block enforce policy gates", function()
  local bots = require("teia.bots")
  local config = require("teia.config")
  local tools = require("teia.tools")
  require("teia.tools_agents")
  require("teia.tools_user")
  require("teia.service.blocks")

  local tmp = tmp_root .. "/teia-test-pol-gates-" .. util.random_hex()
  assert(core.mkdir(tmp .. "/conf"))
  assert(core.mkdir(tmp .. "/proj"))
  local orig_dir = config.dir
  config.dir = function() return tmp .. "/conf" end
  local function rm(p)
    for _, e in ipairs(core.scandir(p) or {}) do
      if e.type == "dir" then rm(p .. "/" .. e.name) else os.remove(p .. "/" .. e.name) end
    end
    os.remove(p)
  end
  local function spec_names(ctx)
    local set = {}
    for _, s in ipairs(tools.specs(ctx)) do set[s["function"].name] = true end
    return set
  end

  local ok, err = xpcall(function()
    local ws = store.workspaces()[1].id
    local pid = store.add_project(tmp .. "/proj")
    local bid = bots.create(ws, "GateBot")
    store.link_bot(bid, pid, true)
    local bot = store.bot(bid)

    local asked, questions, kinds, allow = 0, {}, {}, true
    local function make_ctx(pol, with_bot)
      asked, questions, kinds = 0, {}, {}
      return {
        cwd = tmp .. "/proj",
        bot = with_bot and bot or nil,
        turn = Turn.new(),
        policy = pol,
        approve = function(q, kind)
          asked = asked + 1
          questions[#questions + 1] = q
          kinds[#kinds + 1] = kind
          return allow
        end,
      }
    end

    -- 1. save_tool: write_prompt_state deny hides/refuses; ask prompts once with kind "tool"
    local deny_ps = make_ctx({ write_prompt_state = "deny" })
    eq(spec_names(deny_ps).save_tool, nil)
    local res, call_ok = tools.call("save_tool", core.json_encode({
      name = "pol_gate_tool",
      description = "test tool",
      code = "return 1",
      test = "assert(tool({}) == 1)",
    }), deny_ps)
    eq(call_ok, false); eq(asked, 0)
    assert(res:find("write_prompt_state", 1, true), res)

    local ask_ps = make_ctx({ write_prompt_state = "ask" })
    assert(spec_names(ask_ps).save_tool)
    if not util.is_macos and not util.is_windows then
      -- save_tool runs its test in --sandbox before prompting, which requires Linux seccomp
      allow = false
      res, call_ok = tools.call("save_tool", core.json_encode({
        name = "pol_gate_tool",
        description = "test tool",
        code = "return 1",
        test = "assert(tool({}) == 1)",
      }), ask_ps)
      eq(call_ok, false); eq(asked, 1); eq(kinds[1], "tool")
      assert(res:find("did not authorize", 1, true), res)
      allow = true

      -- syntax error in code or test points to @skills/lua/SKILL.md without asking
      local syn_res, syn_ok = tools.call("save_tool", core.json_encode({
        name = "pol_syn_tool",
        description = "test syntax hint",
        code = "local x = 1 // 2; return x",
        test = "assert(tool({}) == 3)",
      }), ask_ps)
      eq(syn_ok, false); eq(asked, 1)
      assert(syn_res:find("@skills/lua/SKILL.md", 1, true), syn_res)
    end

    -- 2. manage_agents: stays visible under deny; list works; save/remove refused; ask prompts once
    deny_ps = make_ctx({ write_prompt_state = "deny" })
    assert(spec_names(deny_ps).manage_agents)
    res, call_ok = tools.call("manage_agents", core.json_encode({ action = "list" }), deny_ps)
    eq(call_ok, true); eq(asked, 0)
    res, call_ok = tools.call("manage_agents", core.json_encode({
      action = "save", name = "custom_gate_agent", base = "aranha",
    }), deny_ps)
    eq(call_ok, false); eq(asked, 0)
    assert(res:find("write_prompt_state", 1, true), res)

    ask_ps = make_ctx({ write_prompt_state = "ask" })
    allow = false
    res, call_ok = tools.call("manage_agents", core.json_encode({
      action = "save", name = "custom_gate_agent", base = "aranha",
    }), ask_ps)
    eq(call_ok, false); eq(asked, 1)
    assert(res:find("did not authorize", 1, true), res)
    allow = true

    -- 3. save_block: write_home deny hides/refuses; ask prompts once with kind "write" naming action and parent_key
    local deny_home = make_ctx({ write_home = "deny" }, true)
    eq(spec_names(deny_home).save_block, nil)
    res, call_ok = tools.call("save_block", core.json_encode({ title = "Blocked" }), deny_home)
    eq(call_ok, false); eq(asked, 0)
    assert(res:find("write_home", 1, true), res)

    local ask_home = make_ctx({ write_home = "ask" }, true)
    assert(spec_names(ask_home).save_block)
    allow = false
    res, call_ok = tools.call("save_block", core.json_encode({ title = "AskBlock", parent_key = "project:" .. pid }), ask_home)
    eq(call_ok, false); eq(asked, 1); eq(kinds[1], "write")
    assert(questions[1]:find("Create", 1, true), questions[1])
    assert(questions[1]:find("project:" .. pid, 1, true), questions[1])

    allow = true
    ask_home = make_ctx({ write_home = "ask" }, true)
    res, call_ok = tools.call("save_block", core.json_encode({ title = "AskBlock", parent_key = "project:" .. pid }), ask_home)
    eq(call_ok, true); eq(asked, 1); eq(kinds[1], "write")
  end, debug.traceback)
  config.dir = orig_dir
  rm(tmp)
  if not ok then error(err, 0) end
end)

-- Context window -------------------------------------------------------------

-- Runs fn with core.http answering from routes (path -> table), recording what was asked.
local function with_http(routes, fn)
  local orig, asked = core.http, {}
  core.http = function(o)
    local origin, path = o.url:match("^(%a+://[^/]+)(.*)$")
    asked[#asked + 1] = { url = o.url, origin = origin, path = path, headers = table.concat(o.headers or {}, "\n") }
    local r = routes[path]
    if r then o.on_data(teia.json.encode(r)) end
    o.on_done(r and 200 or 404)
    return { cancel = function() end }
  end
  local ok, err = pcall(fn, asked)
  core.http = orig
  if not ok then error(err, 0) end
end

test("context: every server format, only what was loaded", function()
  local context = require("teia.context")
  local function window(routes, model, more)
    context.forget()
    local p = { name = "p", base_url = "http://127.0.0.1:9/v1", model = model or "m" }
    for k, v in pairs(more or {}) do p[k] = v end
    local n, asked
    with_http(routes, function(a) n, asked = context.window(p), a end)
    return n, asked, p
  end
  local n, asked = window({ ["/api/ps"] = { models = { { name = "other:latest", context_length = 9000 },
    { name = "qwen3:latest", model = "qwen3:latest", context_length = 4096 } } } }, "qwen3",
    { api_key = "k1", headers = { ["X-Test"] = "1" } })
  eq(n, 4096); eq(#asked, 1); eq(asked[1].url, "http://127.0.0.1:9/api/ps")
  assert(asked[1].headers:find("Authorization: Bearer k1", 1, true) and asked[1].headers:find("X-Test: 1", 1, true), asked[1].headers)
  eq((window({ ["/api/ps"] = { models = { { name = "qwen3:8b", context_length = 4096 } } } }, "qwen3:4b")), nil)
  eq((window({ ["/props"] = { default_generation_settings = { n_ctx = 8192 }, n_ctx_train = 131072 } })), 8192)
  eq((window({ ["/props"] = { default_generation_settings = { n_ctx = "8192" } } })), nil)
  eq((window({ ["/props"] = { default_generation_settings = { n_ctx = 12 } } })), nil)
  eq((window({ ["/props"] = { default_generation_settings = 5 } })), nil)
  local function v1(instances, key) return { ["/api/v1/models"] = { models = { { key = key or "pub/m", max_context_length = 131072,
    loaded_instances = instances } } } } end
  eq((window(v1({ { id = "pub/m", config = { context_length = 6000 } } }), "pub/m")), 6000)
  eq((window(v1({ { id = "m:2", config = { context_length = 7000 } } }, "pub/other"), "m:2")), 7000)
  eq((window(v1({}), "pub/m")), nil)
  eq((window({ ["/api/v0/models"] = { data = { { id = "m", loaded_context_length = 5000, max_context_length = 99999 } } } })), 5000)
  eq((window({ ["/api/v0/models"] = { data = { { id = "m", max_context_length = 99999 } } } })), nil)

  -- Found once, asked once; an old failure is not asked again at once.
  local p
  n, asked, p = window({ ["/props"] = { default_generation_settings = { n_ctx = 8192 } } })
  with_http({}, function(a) eq(context.window(p), 8192); eq(#a, 0) end)
  eq(context.cached(p), 8192)
  n, asked, p = window({})
  eq(n, nil); eq(#asked, 4)
  with_http({}, function(a) eq(context.window(p), nil); eq(#a, 0) end)
  -- The provider file wins, without asking.
  n, asked = window({ ["/props"] = { default_generation_settings = { n_ctx = 8192 } } }, "m", { context = 2048 })
  eq(n, 2048); eq(#asked, 0)
  context.forget()
end)

test("context: remote hosts are never probed", function()
  local context = require("teia.context")
  for _, url in ipairs({ "http://localhost:1/v1", "http://127.3.2.1/v1", "http://[::1]:8080/v1", "https://10.1.2.3/v1",
    "http://172.16.0.9:1/v1", "http://172.31.0.9/v1", "http://192.168.1.2:1234/v1", "http://box.local:11434/v1" }) do
    assert(context.is_local(url), url)
  end
  for _, url in ipairs({ "https://api.openai.com/v1", "http://172.32.0.1/v1", "http://11.0.0.1/v1", "http://010.0.0.1/v1",
    "http://localhost.example.com/v1", "http://localhost@example.com/v1", "http://127.0.0.1.example.com/v1",
    "http://10.0.0.1.nip.io/v1", "http://[2001:db8::1]/v1", "http://example.local.com/v1" }) do
    assert(not context.is_local(url), url)
  end
  context.forget()
  with_http({}, function(asked)
    eq(context.window({ base_url = "https://api.example.com/v1", model = "m" }), nil)
    eq(#asked, 0)
  end)
end)

test("context: the catalog of a provider, asked once for all its models", function()
  local context = require("teia.context")
  local url = "https://api.example.com/v1/models"
  local function p(model, more)
    local out = { name = "p", base_url = "https://api.example.com/v1", model = model, api_key = "k1", context_url = url }
    for k, v in pairs(more or {}) do out[k] = v end
    return out
  end
  local list = { data = {
    { id = "v/a", context_length = 400000, top_provider = { context_length = 272000 } },
    { id = "v/b", context_window = 8192 }, { id = "v/c" }, { id = "v/d", context_length = "9000" },
    { id = "v/e", limit = { context = 272000, output = 64000 } },
    { id = "v/f", metadata = { context_length = 1000000 } } } }
  context.forget()
  eq(context.cached(p("v/a")), nil)
  with_http({ ["/v1/models"] = list }, function(asked)
    eq(context.window(p("v/a")), 272000); eq(context.window(p("v/b")), 8192)
    eq(context.window(p("v/c")), nil); eq(context.window(p("v/d")), nil); eq(context.window(p("a")), nil)
    -- OpenCode's catalog (models.dev) gives the window as limit.context; DeepInfra as metadata.context_length.
    eq(context.window({ name = "x", base_url = "https://api.example.com/v1", context_url = url, model = "v/e" }), 272000)
    eq(context.window(p("v/f")), 1000000)
    eq(#asked, 1)
    assert(asked[1].headers:find("Bearer k1", 1, true), asked[1].headers)
    eq(context.window(p("v/a", { context = 2048 })), 2048)
  end)
  eq(context.cached(p("v/a")), 272000)
  -- The key does not follow the catalog to another host.
  context.forget()
  with_http({ ["/v1/models"] = list }, function(asked)
    eq(context.window(p("v/b", { base_url = "https://llm.example.org/v1" })), 8192)
    assert(not asked[1].headers:find("k1", 1, true), asked[1].headers)
  end)
  context.forget()
  with_http({}, function(asked)
    eq(context.window(p("v/a")), nil); eq(context.window(p("v/b")), nil); eq(#asked, 1)
  end)
  context.forget()
end)

test("effort: levels of the other agents and of the providers", function()
  local effort, prefs, store = require("teia.effort"), require("teia.prefs"), require("teia.store")
  local agy, oc, pi, hermes, aranha = require("teia.agents.agy"), require("teia.agents.opencode"), require("teia.agents.pi"),
    require("teia.agents.hermes"), require("teia.agents.aranha")
  local enc = core.json_encode
  local function levels(e) return e and table.concat(e.levels, " ") end
  local function argv(a, o) o.prompt, o.mode = "p", "edit"; return table.concat(a.command(o).argv, " ") end
  local function has(s, part) assert(s:find(part, 1, true), s) end
  local function hasnt(s, part) assert(not s:find(part, 1, true), s) end

  local ids, known = agy.parse_models("g-high\tG\ng-low\tG\ng-xhigh\tG\norchestrator\tO\n")
  eq(table.concat(ids, " "), "g orchestrator"); eq(levels(known.g), "low high xhigh"); eq(levels(known.orchestrator), "")
  eq(agy.effort_in_model("g-high"), "high"); eq(agy.effort_in_model("g"), nil); eq(agy.effort_in_model("gemini-pro"), nil)
  has(argv(agy, { model = "g", effort = "low" }), "--model g --effort low"); hasnt(argv(agy, { model = "g-high", effort = "low" }), "--effort")

  known = oc.parse_efforts(enc({ data = { { providerID = "a", id = "x/y", variants = { { id = "high" }, { id = "low" }, { id = "b d" } } }, { providerID = "a", id = "z" }, 3 } }))
  eq(levels(known["a/x/y"]), "low high"); eq(levels(known["a/z"]), ""); eq(oc.parse_efforts("<html>"), nil); eq(oc.parse_efforts('{"data":[]}'), nil)
  has(argv(oc, { model = "a/x", effort = "high" }), "--model a/x#high"); has(argv(oc, { model = "a/x#low", effort = "high" }), "--model a/x#low ")
  hasnt(argv(oc, { effort = "high" }), "high")

  known = pi.parse_efforts('noise\n' .. enc({ command = "get_available_models", data = { models = {
    { provider = "p", id = "a", reasoning = true }, { provider = "p", id = "b", reasoning = false },
    { provider = "p", id = "c", reasoning = true, thinkingLevelMap = { off = core.null, minimal = core.null, xhigh = "x", max = core.null } } } } }) .. "\n")
  eq(levels(known["p/a"]), "off minimal low medium high"); eq(levels(known["p/b"]), ""); eq(levels(known["p/c"]), "low medium high xhigh")
  has(argv(pi, { model = "p/a", effort = "high" }), "--thinking high"); hasnt(argv(pi, { model = "p/a" }), "--thinking")
  has(argv(pi, { model = "p/a", session = "s" }), "--thinking "); hasnt(argv(pi, { model = "p/a:low", session = "s" }), "--thinking")
  has(argv(hermes, { effort = "ultra" }), "--reasoning ultra"); has(argv(aranha, { effort = "low" }), "--effort low")
  for _, a in ipairs({ agy, oc, pi, hermes, aranha }) do throws("invalid effort", a.command, { prompt = "p", mode = "edit", model = "openai/m", effort = 'a" b' }) end

  -- What a command told is kept for the next process.
  local config, path = require("teia.config"), store.path
  local dir, conf = config.dir, tmp_root .. "/teia-test-efforts-" .. require("teia.util").random_hex()
  assert(core.mkdir(conf))
  store.path = function() return conf .. "/teia.db" end
  config.dir = function() return conf end
  effort.forget()
  local ok, err = xpcall(function()
    effort.remember("pi", known); effort.forget()
    eq(levels(pi.efforts()["p/c"]), "low medium high xhigh"); eq(pi.efforts()["*"].default ~= nil, true)
    require("teia.util").write_file(conf .. "/efforts-agy.json", '{"g":{"levels":["high","low","x y"],"default":3},"h":7}')
    eq(levels(agy.efforts().g), "low high"); eq(agy.efforts().g.default, nil); eq(agy.efforts().h, nil)
    require("teia.util").write_file(conf .. "/efforts-opencode.json", "broken")
    eq(next(effort.remembered("opencode")), nil)

    local context = require("teia.context")
    context.forget()
    with_http({ ["/v1/openrouter/models"] = { data = {
      { id = "v/a", context_length = 9000, supported_parameters = { "reasoning" }, reasoning = { supported_efforts = { "high", "low" }, default_effort = "high" } },
      { id = "v/b", context_length = 9000, supported_parameters = { "tools" }, pricing = { prompt = "0.000001", completion = "0.000002" } },
      { id = "v/c", context_length = 9000, supported_parameters = { "reasoning" } }, { id = "v/d", context_length = 9000 } } } }, function()
      context.refresh({ name = "openrouter", model = "v/a", base_url = "https://api.example.com/v1", context_url = "https://api.example.com/v1/openrouter/models" })
    end)
    require("teia.catalog").forget("prices") -- read back from the file
    eq(require("teia.prices").of("openrouter/v/b").output, 0.000002); eq(require("teia.prices").of("openrouter/v/a"), nil)
    known = aranha.efforts()
    eq(levels(known["openrouter/v/a"]), "low high"); eq(known["openrouter/v/a"].default, "high"); eq(levels(known["openrouter/v/b"]), "")
    eq(levels(known["openrouter/v/c"]), "low medium high"); eq(known["openrouter/v/d"], nil); eq(levels(known["deepseek/*"]), "none low high max")

    -- Synthetic and DeepSeek tell the levels each in a shape of its own.
    context.forget()
    local sd_data = { data = {
      { id = "syn:large:text", reasoning_parameters = { efforts = { "none", "low", "high", "xhigh", "max" } } },
      { id = "syn:none", context_length = 9000 },
      { id = "deepseek-flash", effort = { supported_levels = { "low", "high", "max" }, default_level = "high" } },
      { id = "deepseek-plain" } } }
    with_http({ ["/v1/synthetic/models"] = sd_data, ["/v1/deepseek/models"] = sd_data }, function()
      for name, model in pairs({ synthetic = "syn:large:text", deepseek = "deepseek-flash" }) do
        context.forget()
        context.refresh({ name = name, model = model, base_url = "https://api.example.com/v1", context_url = "https://api.example.com/v1/" .. name .. "/models" })
      end
    end)
    known = aranha.efforts()
    eq(levels(known["synthetic/syn:large:text"]), "none low high xhigh max"); eq(known["synthetic/syn:large:text"].default, nil)
    eq(known["synthetic/syn:none"], nil)
    eq(levels(known["deepseek/deepseek-flash"]), "none low high max"); eq(known["deepseek/deepseek-flash"].default, "high")
    eq(known["deepseek/deepseek-plain"], nil)
    eq(levels(known["deepseek/*"]), "none low high max"); eq(levels(known["synthetic/*"]), "low medium high")

    -- OpenCode's catalog tells the levels in capabilities.reasoning, with the default as { type = "effort", value = ... }.
    context.forget()
    with_http({ ["/v1/opencode_go/models"] = { data = {
      { id = "kimi-k3", capabilities = { reasoning = { supported = true, effort = { "low", "high", "max" } } } },
      { id = "claude-haiku-5-5", capabilities = { reasoning = { supported = true, effort = { "low", "medium", "high" },
        default = { type = "effort", value = "medium" } } } },
      { id = "embed", capabilities = { reasoning = { supported = false }, tools = { supported = false } } },
      { id = "plain" } } } }, function()
      context.refresh({ name = "opencode_go", model = "kimi-k3", base_url = "https://api.example.com/v1", context_url = "https://api.example.com/v1/opencode_go/models" })
    end)
    known = aranha.efforts()
    eq(levels(known["opencode_go/kimi-k3"]), "low high max"); eq(known["opencode_go/kimi-k3"].default, nil)
    eq(levels(known["opencode_go/claude-haiku-5-5"]), "low medium high"); eq(known["opencode_go/claude-haiku-5-5"].default, "medium")
    eq(levels(known["opencode_go/embed"]), ""); eq(known["opencode_go/plain"], nil)

    -- Requesty lists the levels in reasoning.supported_efforts without supported_parameters; NanoGPT has the
    -- same list as reasoning_efforts at the top with reasoning.default_effort; Vercel gives its options in reasoning_options.
    local shapes = {
      { "requesty", { data = {
        { id = "tencent/hy4.1-flash", reasoning = { supported_efforts = { "none", "low", "medium", "high", "xhigh", "max" } } },
        { id = "plain", supports_reasoning = false } } } },
      { "nanogpt", { data = {
        { id = "particle-ai/particle-1", reasoning_efforts = { "none", "minimal", "low", "medium", "high", "xhigh", "max" },
          reasoning = { supported_efforts = { "none", "minimal", "low", "medium", "high", "xhigh", "max" }, default_effort = "high" } },
        { id = "meta/muse-spark-open", reasoning_efforts = { "low", "medium", "high", "xhigh" }, reasoning = { default_effort = "medium" } } } } },
      { "vercel", { data = {
        { id = "alibaba/qwen-3-32b", supported_parameters = { "reasoning" },
          reasoning_options = { { type = "effort", values = { "low", "high", "max" } } } },
        { id = "toggle-only", supported_parameters = { "reasoning" }, reasoning_options = { { type = "toggle" } } } } } },
    }
    for _, shape in ipairs(shapes) do
      context.forget()
      with_http({ ["/v1/" .. shape[1] .. "/models"] = shape[2] }, function()
        context.refresh({ name = shape[1], model = "m", base_url = "https://api.example.com/v1", context_url = "https://api.example.com/v1/" .. shape[1] .. "/models" })
      end)
    end
    known = aranha.efforts()
    eq(levels(known["requesty/tencent/hy4.1-flash"]), "none low medium high xhigh max"); eq(known["requesty/tencent/hy4.1-flash"].default, nil)
    eq(known["requesty/plain"], nil)
    eq(levels(known["nanogpt/particle-ai/particle-1"]), "none minimal low medium high xhigh max"); eq(known["nanogpt/particle-ai/particle-1"].default, "high")
    eq(levels(known["nanogpt/meta/muse-spark-open"]), "low medium high xhigh"); eq(known["nanogpt/meta/muse-spark-open"].default, "medium")
    eq(levels(known["vercel/alibaba/qwen-3-32b"]), "low high max"); eq(known["vercel/alibaba/qwen-3-32b"].default, nil)
    eq(levels(known["vercel/toggle-only"]), "low medium high")

    local function got(model, chosen) return effort.resolve("aranha", aranha, model, chosen) end
    eq(got("openrouter/v/a"), nil)
    prefs.save({ efforts = { aranha = { default = "low", models = { ["openrouter/*"] = "medium", ["openrouter/v/c"] = "high" } } } })
    eq(got("openrouter/v/c"), "high"); eq(got("openrouter/v/a"), "low"); eq(got("openrouter/other"), "medium"); eq(got("groq/m"), "low")
    eq(got("openrouter/v/b"), nil); eq(got("deepseek/m", "medium"), "low"); eq(effort.fit({ "none", "high" }, "low"), "high"); eq(effort.fit({ "off", "high" }, "none"), "off"); eq(got("openrouter/v/a", "max"), "high")
    prefs.save({ efforts = { agy = { default = "high" } } })
    eq(effort.resolve("agy", agy, "g-low"), nil); eq(effort.resolve("agy", agy, "g"), "high")

    -- The request, with and without a format of its own in the provider file.
    local llm, Turn, orig, body, headers = require("teia.llm"), require("teia.turn"), core.http, nil, nil
    core.http = function(o)
      body, headers = core.json_decode(o.body), o.headers
      o.on_data("data: " .. enc({ choices = { { delta = { content = "x" }, finish_reason = "stop" } } }) .. "\n\ndata: [DONE]\n\n", 200)
      o.on_done(200)
      return { cancel = function() end }
    end
    local function ask(extra, level)
      llm.complete({ name = "deepseek", base_url = "https://api.example.com/v1", model = "m", extra = extra, effort = level },
        { { role = "user", content = "q" } }, nil, { turn = Turn.new(), on_text = function() end })
      return body
    end
    local ok2, err2 = pcall(function()
      eq(ask(nil).reasoning_effort, "low"); eq(ask(nil, "max").reasoning_effort, "max")
      eq(ask({ reasoning_effort = "high" }, "max").reasoning_effort, "max")
      local r = ask({ reasoning = { max_tokens = 5, exclude = true } }, "max")
      eq(r.reasoning_effort, nil); eq(r.reasoning.effort, "max"); eq(r.reasoning.max_tokens, nil); eq(r.reasoning.exclude, true)
      -- A provider that wants an id per conversation: sent from opts.session, leaving its own table alone.
      local function sent(p, session)
        headers = nil
        llm.complete(p, { { role = "user", content = "q" } }, nil, { turn = Turn.new(), on_text = function() end, session = session })
        return table.concat(headers or {}, "\n")
      end
      local go = { name = "opencode_go", base_url = "https://api.example.com/v1", model = "m", session_header = "x-opencode-session",
        headers = { ["User-Agent"] = "teia/test" } }
      local h = sent(go, "teia-7")
      assert(h:find("x-opencode-session: teia-7", 1, true) and h:find("User-Agent: teia/test", 1, true), h)
      eq(go.session_id, nil)
      assert(not sent(go, nil):find("x-opencode-session", 1, true))
      local plain = { name = "p", base_url = "https://api.example.com/v1", model = "m" }
      assert(not sent(plain, "teia-7"):find("x-opencode-session", 1, true))
      eq(plain.session_id, nil)
    end)
    core.http = orig
    if not ok2 then error(err2, 0) end
  end, debug.traceback)
  config.dir, store.path = dir, path
  effort.forget(); require("teia.context").forget(); require("teia.catalog").forget("prices")
  for _, f in ipairs({ "prefs.json", "efforts-pi.json", "efforts-agy.json", "efforts-opencode.json", "efforts-provider-openrouter.json", "efforts-provider-synthetic.json", "efforts-provider-deepseek.json", "efforts-provider-opencode_go.json", "efforts-provider-requesty.json", "efforts-provider-nanogpt.json", "efforts-provider-vercel.json", "prices-provider-openrouter.json" }) do os.remove(conf .. "/" .. f) end
  require("teia.util").rmdir(conf)
  if not ok then error(err, 0) end
end)

test("models: a provider's filter keeps only the chat entries", function()
  local llm = require("teia.llm")
  local function ids_of(provider, body)
    local ids
    with_http({ ["/v1/models"] = body }, function()
      ids = assert(llm.models({ name = provider.name, base_url = "https://api.example.com/v1",
        models_url = "https://api.example.com/v1/models", models_filter = provider.models_filter }))
    end)
    return table.concat(ids, " ")
  end
  local mixed = { data = {
    { id = "a/chat", api = "chat", type = "language" }, { id = "a/image", api = "image", type = "image" },
    { id = "b/chat", api = "chat", type = "language" }, { id = "b/video", api = "chat", type = "video" }, { id = "no/id" } } }
  eq(ids_of(require("teia.providers.requesty"), mixed), "a/chat b/chat b/video")
  eq(ids_of(require("teia.providers.vercel"), mixed), "a/chat b/chat")
  eq(ids_of(require("teia.providers.deepinfra"), { data = {
    { id = "chat/m", metadata = { tags = { "chat", "reasoning" } } },
    { id = "embed/m", metadata = { tags = { "embed" } } }, { id = "no/tags" } } }), "chat/m")
  -- A provider without a filter (Chutes, NanoGPT) lists every entry with an id.
  eq(ids_of({}, mixed), "a/chat a/image b/chat b/video no/id")
end)

test("util: expect_header asks for 100-continue only over 64 KiB", function()
  local util = require("teia.util")
  local limit = 64 * 1024
  eq(util.expect_header(("x"):rep(limit)), "Expect:")
  eq(util.expect_header(("x"):rep(limit + 1)), "Expect: 100-continue")
  eq(util.expect_header(""), "Expect:")
end)

test("llm: Expect header follows the body size", function()
  local llm, Turn, orig = require("teia.llm"), require("teia.turn"), core.http
  local headers
  core.http = function(o)
    headers = table.concat(o.headers or {}, "\n")
    o.on_data("data: " .. core.json_encode({ choices = { { delta = { content = "x" }, finish_reason = "stop" } } }) .. "\n\ndata: [DONE]\n\n", 200)
    o.on_done(200)
    return { cancel = function() end }
  end
  local ok, err = pcall(function()
    llm.complete({ name = "p", base_url = "https://api.example.com/v1", model = "m" },
      { { role = "user", content = "q" } }, nil, { turn = Turn.new(), on_text = function() end })
    assert(headers:find("Expect:", 1, true) and not headers:find("Expect: 100-continue", 1, true), headers)
    headers = nil
    llm.complete({ name = "p", base_url = "https://api.example.com/v1", model = "m" },
      { { role = "user", content = ("x"):rep(64 * 1024 + 1) } }, nil, { turn = Turn.new(), on_text = function() end })
    assert(headers:find("Expect: 100-continue", 1, true), headers)
  end)
  core.http = orig
  if not ok then error(err, 0) end
end)

test("llm: the cached part is in the input, also when the server counts it apart", function()
  local llm, Turn, orig = require("teia.llm"), require("teia.turn"), core.http
  local function input(prompt, cached)
    core.http = function(o)
      o.on_data("data: " .. core.json_encode({ choices = { { delta = { content = "x" }, finish_reason = "stop" } },
        usage = { prompt_tokens = prompt, completion_tokens = 5, prompt_tokens_details = { cached_tokens = cached } } }) .. "\n\ndata: [DONE]\n\n", 200)
      o.on_done(200)
      return { cancel = function() end }
    end
    local _, info = llm.complete({ name = "p", base_url = "https://api.example.com/v1", model = "m" },
      { { role = "user", content = "q" } }, nil, { turn = Turn.new(), on_text = function() end })
    return info.usage.input
  end
  local ok, err = pcall(function() eq(input(1000, 800), 1000); eq(input(200, 800), 1000) end)
  core.http = orig
  if not ok then error(err, 0) end
end)

test("llm: on_reason receives the reasoning deltas", function()
  local llm, Turn, orig = require("teia.llm"), require("teia.turn"), core.http
  core.http = function(o)
    local function ev(delta, finish)
      o.on_data("data: " .. core.json_encode({ choices = { { delta = delta, finish_reason = finish } } }) .. "\n\n", 200)
    end
    ev({ reasoning_content = "th" })
    ev({ reasoning_content = "ink" })
    ev({ content = "ans" })
    ev({}, "stop")
    o.on_data("data: [DONE]\n\n", 200)
    o.on_done(200)
    return { cancel = function() end }
  end
  local ok, err = pcall(function()
    local reason, text = {}, {}
    local msg = llm.complete({ name = "p", base_url = "https://api.example.com/v1", model = "m" },
      { { role = "user", content = "q" } }, nil, { turn = Turn.new(),
        on_text = function(s) text[#text + 1] = s end, on_reason = function(s) reason[#reason + 1] = s end })
    eq(#reason, 2); eq(reason[1], "th"); eq(reason[2], "ink")
    eq(table.concat(text), "ans")
    eq(msg.reasoning_content, "think")
  end)
  core.http = orig
  if not ok then error(err, 0) end
end)

test("llm: on_reason does not duplicate reasoning_content with reasoning_details", function()
  local llm, Turn, orig = require("teia.llm"), require("teia.turn"), core.http
  core.http = function(o)
    local function ev(delta, finish)
      o.on_data("data: " .. core.json_encode({ choices = { { delta = delta, finish_reason = finish } } }) .. "\n\n", 200)
    end
    -- Like the rr model: the same text in the field and in the details, then an encrypted entry.
    ev({ reasoning = "hm", reasoning_details = { { index = 0, type = "reasoning.text", text = "hm", id = "r1" } } })
    ev({ reasoning = "m", reasoning_content = "", reasoning_details = { { index = 0, type = "reasoning.text", text = "m", signature = "sig" } } })
    ev({ reasoning_details = { { index = 1, type = "reasoning.encrypted", data = "secret" } } })
    ev({}, "stop")
    o.on_data("data: [DONE]\n\n", 200)
    o.on_done(200)
    return { cancel = function() end }
  end
  local ok, err = pcall(function()
    local reason = {}
    local msg = llm.complete({ name = "p", base_url = "https://api.example.com/v1", model = "m" },
      { { role = "user", content = "q" } }, nil, { turn = Turn.new(), on_text = function() end,
        on_reason = function(s) reason[#reason + 1] = s end })
    eq(#reason, 2); eq(reason[1], "hm"); eq(reason[2], "m")
    eq(msg.reasoning, "hmm")
    eq(msg.reasoning_details[2].data, "secret")
  end)
  core.http = orig
  if not ok then error(err, 0) end
end)

test("llm: reasoning does not stop a new attempt", function()
  local llm, Turn, orig = require("teia.llm"), require("teia.turn"), core.http
  local calls, base = 0, llm.retry_base
  llm.retry_base = 0
  core.http = function(o)
    calls = calls + 1
    if calls < 3 then
      o.on_data('{"error":{"message":"busy"}}', 500)
      o.on_done(500)
    else
      o.on_data('data: {"choices":[{"delta":{"reasoning_content":"hm"}}]}\n\ndata: {"choices":[{"delta":{"content":"ok"},"finish_reason":"stop"}]}\n\ndata: [DONE]\n\n', 200)
      o.on_done(200)
    end
    return { cancel = function() end }
  end
  local ok, err = pcall(function()
    local reason = {}
    local msg = llm.complete({ name = "p", base_url = "https://api.example.com/v1", model = "m" },
      { { role = "user", content = "q" } }, nil, { turn = Turn.new(), on_text = function() end,
        on_reason = function(s) reason[#reason + 1] = s end })
    eq(calls, 3)
    eq(msg.content, "ok")
    eq(table.concat(reason), "hm")
  end)
  core.http, llm.retry_base = orig, base
  if not ok then error(err, 0) end
end)

test("llm: usage cost parsing keeps 0 and positive, sets cost_untold when missing or invalid", function()
  local llm, Turn, orig_http, orig_decode = require("teia.llm"), require("teia.turn"), core.http, core.json_decode
  local function ask_usage(usage_tbl, override_cost)
    core.http = function(o)
      o.on_data("data: " .. core.json_encode({ choices = { { delta = { content = "x" }, finish_reason = "stop" } },
        usage = usage_tbl }) .. "\n\ndata: [DONE]\n\n", 200)
      o.on_done(200)
      return { cancel = function() end }
    end
    core.json_decode = function(s)
      local d = orig_decode(s)
      if override_cost ~= nil and type(d) == "table" and type(d.usage) == "table" then
        d.usage.cost = override_cost
      end
      return d
    end
    local _, info = llm.complete({ name = "p", base_url = "https://api.example.com/v1", model = "m" },
      { { role = "user", content = "q" } }, nil, { turn = Turn.new(), on_text = function() end })
    return info.usage
  end
  local ok, err = pcall(function()
    local u = ask_usage({ prompt_tokens = 10, completion_tokens = 5, cost = 0.025 })
    eq(u.cost, 0.025); eq(u.cost_untold, nil)
    u = ask_usage({ prompt_tokens = 10, completion_tokens = 5, cost = 0 })
    eq(u.cost, 0); eq(u.cost_untold, nil)
    u = ask_usage({ prompt_tokens = 10, completion_tokens = 5 })
    eq(u.cost, nil); eq(u.cost_untold, true)
    u = ask_usage({ prompt_tokens = 10, completion_tokens = 5, cost = -0.01 })
    eq(u.cost, nil); eq(u.cost_untold, true)
    u = ask_usage({ prompt_tokens = 10, completion_tokens = 5, cost = "0.05" })
    eq(u.cost, nil); eq(u.cost_untold, true)
    u = ask_usage({ prompt_tokens = 10, completion_tokens = 5 }, 0 / 0)
    eq(u.cost, nil); eq(u.cost_untold, true)
    u = ask_usage({ prompt_tokens = 10, completion_tokens = 5 }, 1 / 0)
    eq(u.cost, nil); eq(u.cost_untold, true)
  end)
  core.http, core.json_decode = orig_http, orig_decode
  if not ok then error(err, 0) end
end)

test("effort: catalogs, closest level, saved defaults and commands", function()
  local effort, prefs, worker = require("teia.effort"), require("teia.prefs"), require("teia.worker")
  local claude, codex = require("teia.agents.claude"), require("teia.agents.codex")
  local enc = core.json_encode
  local c = claude.parse_efforts(enc({ catalog = { config = { models = {
    { id = "claude-opus-9", short_name = "Opus", section = "main", runtime = { effort_levels = { "low", "medium", "high", "max", "bad level" }, default_effort = "high" } },
    { id = "claude-haiku-9", short_name = "Haiku", section = "main", runtime = {} },
    { id = "claude-opus-8", short_name = "Opus", section = "main", runtime = { effort_levels = { "low" } } }, "junk" } } } }))
  eq(c.opus.id, "claude-opus-9"); eq(c.opus.default, "high"); eq(#c["claude-opus-9"].levels, 4); eq(#c.haiku.levels, 0)
  eq(#claude.parse_efforts("not json")["*"].levels, 5); eq(#claude.parse_efforts(nil)["*"].levels, 5)
  local x = codex.parse_efforts(enc({ models = { { slug = "g", default_reasoning_level = "medium",
    supported_reasoning_levels = { { effort = "low" }, { effort = "medium" }, { effort = 'x"; rm' } } }, { slug = 3 } } }))
  eq(#x.g.levels, 2); eq(x.g.default, "medium"); eq(#codex.parse_efforts("[]")["*"].levels, 4)

  local config = require("teia.config")
  local dir, conf = config.dir, tmp_root .. "/teia-test-effort-" .. require("teia.util").random_hex()
  config.dir = function() return conf end
  local prof = { defaults = { effort = "low" }, efforts = function() return c end, command = function(o) return { argv = { "x" }, effort = o.effort } end }
  local ok, err = xpcall(function()
    local function got(model, chosen) return effort.resolve("claude", prof, model, chosen) end
    eq(got("opus"), "low") -- of the profile
    prefs.save({ efforts = { claude = { default = "medium", models = { ["claude-opus-9"] = "max" } } } })
    eq(got("opus"), "max"); eq(got("claude-opus-9[1m]"), "max"); eq(got("claude-opus-8"), "low"); eq(got(nil), "medium"); eq(got("other"), "medium")
    eq(got("opus", "low"), "low")
    local level, asked = got("opus", "xhigh"); eq(level, "high"); eq(asked, "xhigh")
    level, asked = got("haiku", "high"); eq(level, nil); eq(asked, "high")
    eq(effort.resolve("pi", { defaults = {} }, "m"), nil)
    worker.register("effort-test", prof)
    prefs.save({ efforts = { ["effort-test"] = { default = "max" } } })
    local _, _, cmd = worker.validate("effort-test", { prompt = "p", model = "opus" }); eq(cmd.effort, "max")
    _, _, cmd = worker.validate("effort-test", { prompt = "p", model = "opus", effort = "low" }); eq(cmd.effort, "low")
    prefs.save({ efforts = { claude = { default = core.null, models = {} } } })
    eq(prefs.get("efforts").claude, nil); eq(got("opus"), "low")
    throws("invalid effort", prefs.save, { efforts = { claude = { default = 'high" x' } } })
    throws("invalid effort", prefs.save, { efforts = { claude = { models = { m = 3 } } } })
    throws("invalid agent", prefs.save, { efforts = { ["../x"] = { default = "low" } } })
    throws("expected an object", prefs.save, { efforts = { claude = "high" } })
    local many = {}
    for i = 1, 101 do many["m" .. i] = "low" end
    throws("too many models", prefs.save, { efforts = { claude = { models = many } } })
    prefs.save({ workers = { max_finished = 5 } })
    for i = 1, 100 do many["m" .. i], many["m101"] = nil, nil; many[("m"):rep(190) .. i] = "low" end
    throws("too many preferences", prefs.save, { efforts = { a = { models = many }, b = { models = many }, c = { models = many }, d = { models = many } } })
    eq(prefs.get("workers").max_finished, 5)
  end, debug.traceback)
  config.dir = dir
  os.remove(conf .. "/prefs.json"); os.remove(conf)
  if not ok then error(err, 0) end

  local argv = table.concat(codex.command({ prompt = "p", mode = "read", effort = "high", session = "s" }).argv, " ")
  ok = argv:find('-c model_reasoning_effort="high" resume s', 1, true); eq(ok ~= nil, true)
  throws("invalid effort", codex.command, { prompt = "p", mode = "read", effort = 'a" b' })
end)

test("claude and pi: the context is the last call, not the sum", function()
  local enc = core.json_encode
  local claude, r = require("teia.agents.claude"), {}
  local function c(ev) claude.on_line(enc(ev), r) end
  local function said(id, read, parent)
    c({ type = "assistant", parent_tool_use_id = parent, message = { id = id, model = "claude-x", content = {},
      usage = { input_tokens = 10, cache_creation_input_tokens = 90, cache_read_input_tokens = read, output_tokens = 1 } } })
  end
  local function wrote(n, parent) c({ type = "stream_event", parent_tool_use_id = parent, event = { type = "message_delta", usage = { output_tokens = n } } }) end
  said("m1", 1000); eq(r.context.output, nil); wrote(300)
  eq(r.context.input, 1100); eq(r.context.output, 300)
  said("sub", 50000, "tu1"); wrote(7, "tu1")
  eq(r.context.input, 1100); eq(r.context.output, 300)
  said("m2", 2000); eq(r.context.output, nil); wrote(40)
  c({ type = "result", subtype = "success", result = "ok", usage = { input_tokens = 20, cache_read_input_tokens = 3000, output_tokens = 340 },
    modelUsage = { ["claude-x"] = { contextWindow = 1000000 }, ["claude-small"] = { contextWindow = 200000 } } })
  eq(r.context.input, 2100); eq(r.context.output, 40); eq(r.context.cache_hit, 2000); eq(r.context_size, 1000000)
  eq(r.usage.output, 340)
  c({ type = "system", subtype = "compact_boundary" }); eq(r.context, nil)
  c({ type = "result", subtype = "success", result = "ok", modelUsage = { ["claude-small"] = { contextWindow = 200000 } } })
  eq(r.context_size, nil)

  local pi, q = require("teia.agents.pi"), {}
  local function said_pi(input, read, stop) pi.on_line(enc({ type = "message_end", message = { role = "assistant", content = {},
    stopReason = stop or "stop", usage = { input = input, output = 5, cacheRead = read, cacheWrite = 1 } } }), q) end
  pi.on_line(enc({ type = "response", command = "get_state", success = true, data = { sessionId = "s", model = { contextWindow = 262144 } } }), q)
  said_pi(100, 1000, "toolUse"); said_pi(200, 2000); said_pi(0, 0, "error")
  eq(q.context.input, 2201); eq(q.context.output, 5); eq(q.context_size, 262144); eq(q.usage.input, 3303)
  pi.on_line(enc({ type = "compaction_end", result = {} }), q); eq(q.context, nil)
end)

test("context: a silent server is left after the deadline, or when the turn is cancelled", function()
  local context, Turn = require("teia.context"), require("teia.turn")
  local orig_http, orig_ms, dropped = core.http, context.timeout_ms, 0
  core.http = function() return { cancel = function() dropped = dropped + 1 end } end
  local p = { name = "p", base_url = "http://127.0.0.1:9/v1", model = "m" }
  local ok, err = pcall(function()
    context.forget()
    context.timeout_ms = 200
    local t0 = core.hrtime()
    eq(context.window(p), nil)
    assert(core.hrtime() - t0 < 1500 and dropped == 1, dropped)
    context.forget()
    context.timeout_ms = 60000
    local turn = Turn.new()
    core.timer(50, function() turn:cancel() end)
    t0 = core.hrtime()
    eq(context.window(p, turn), nil)
    assert(core.hrtime() - t0 < 1500 and dropped == 2, dropped)
  end)
  core.http, context.timeout_ms = orig_http, orig_ms
  context.forget()
  if not ok then error(err, 0) end
end)

test("context: budget and tool results", function()
  local context, tools = require("teia.context"), require("teia.tools")
  require("teia.tools_fs"); require("teia.tools_code")
  eq(context.budget(nil), 24000); eq(context.budget(1024), 2000); eq(context.budget(32768), 9830)
  eq(context.budget(1000000), 24000)

  local tmp = tmp_root .. "/teia-context-" .. util.random_hex()
  core.mkdir(tmp)

  local lines = {}
  for i = 1, 400 do lines[i] = ("line %03d "):format(i) .. ("x"):rep(80) end
  util.write_file(tmp .. "/big.txt", table.concat(lines, "\n") .. "\n")
  local ctx = { cwd = tmp, turn = require("teia.turn").new(), approve = function() return true end, max_output = 3000 }
  local out = tools.call("read_file", '{"path":"big.txt"}', ctx)
  assert(#out <= 3100, #out)
  local next_line = tonumber(out:match("%[continues: use offset=(%d+); the file has 400 lines%]$"))
  assert(next_line, out)
  out = tools.call("read_file", teia.json.encode({ path = "big.txt", offset = next_line }), ctx)
  eq(out:match("^(%d+)\t"), tostring(next_line))
  out = tools.call("search_text", '{"query":"line"}', ctx)
  assert(#out <= 3100 and out:find("search stopped at the limit", 1, true), #out)
  if not util.is_windows then
    out = tools.call("run_command", '{"command":"echo FIRST; cat big.txt; echo LAST"}', ctx)
    assert(#out <= 3200 and out:find("FIRST", 1, true) and out:find("LAST%s*$") and out:find("bytes omitted", 1, true), out)
    ctx.max_output = nil
    out = tools.call("run_command", '{"command":"cat big.txt"}', ctx)
    assert(#out > 23000 and #out <= 24100, #out)
  end
  os.remove(tmp .. "/big.txt"); core.rmdir(tmp)
end)

-- Runs fn(session, fake) with llm.complete replaced by fake.reply(messages, turn, opts).
-- fake.requests keeps every request as it was sent: { encoded messages }, or in fake.compactions.
local function with_session(opts, fn)
  local llm, agent = require("teia.llm"), require("teia.agent")
  require("teia.tools_fs"); require("teia.bots")
  local orig = llm.complete
  local tmp = tmp_root .. "/teia-session-" .. util.random_hex()
  core.mkdir(tmp)
  local lines = {}
  for i = 1, 4000 do lines[i] = ("%05d "):format(i) .. ("y"):rep(93) end
  util.write_file(tmp .. "/big.txt", table.concat(lines, "\n") .. "\n")
  local fake = { requests = {}, compactions = {}, notes = {}, streamed = {}, raw = {} }
  local provider = { name = "fake", ref = "fake/m", model = "m", base_url = opts.base_url or "http://example.invalid/v1",
    context = opts.window }
  local summary = function() return { role = "assistant", content = "SUMMARY" }, { usage = { input = 500, output = 20 } } end
  llm.complete = function(_, messages, _, o)
    local sent = {}
    for i, m in ipairs(messages) do sent[i] = teia.json.encode(m) end
    if messages[1].content:find("^Summarize this conversation") then
      fake.compactions[#fake.compactions + 1] = sent
      o.on_text("SECRET SUMMARY STREAM")
      return (fake.summary or summary)(o.turn)
    end
    fake.requests[#fake.requests + 1] = sent
    fake.raw[#fake.raw + 1] = teia.json.decode("[" .. table.concat(sent, ",") .. "]")
    return fake.reply(#fake.requests, messages, o.turn)
  end
  fake.ui = { text = function(s) fake.streamed[#fake.streamed + 1] = s end, tool = function() end,
    tool_error = function() end, retry = function() end, approve = function() return true end,
    notify = function(s) fake.notes[#fake.notes + 1] = s end }
  function fake.session(resume)
    return agent.new({ provider = provider, cwd = tmp, resume = resume, tool_groups = { "search" }, bot = opts.bot })
  end
  -- A step that reads a different part of the file, so it is not a repeated call.
  function fake.read(n, lines_read)
    return { role = "assistant", content = "", tool_calls = { { id = "r" .. n, type = "function", ["function"] = {
      name = "read_file", arguments = teia.json.encode({ path = "big.txt", offset = n * 20, limit = lines_read or 400 }) } } } }, {}
  end
  function fake.done() return { role = "assistant", content = "done" }, {} end
  function fake.run(s, input, turn) return s:run(input or "read it all", turn or require("teia.turn").new(), fake.ui) end
  function fake.stored(s)
    local out = {}
    for i, row in ipairs(store.messages(s.chat_id)) do out[i] = teia.json.decode(row.json) end
    return out
  end
  local ok, err = pcall(fn, fake.session(), fake)
  llm.complete = orig
  os.remove(tmp .. "/big.txt"); core.rmdir(tmp)
  if not ok then error(err, 0) end
end

local function valid_pairs(messages)
  local open = {}
  for _, m in ipairs(messages) do
    if m.role == "tool" then
      assert(open[m.tool_call_id], "tool result without its call: " .. m.tool_call_id)
      open[m.tool_call_id] = nil
    else
      assert(not next(open), "tool call without its result")
      for _, c in ipairs(m.tool_calls or {}) do open[c.id] = true end
    end
  end
  assert(not next(open), "tool call without its result")
end

local function pruned_in(messages)
  local n = 0
  for _, m in ipairs(messages) do
    if m.role == "tool" and m.content:find("^%[pruned") then n = n + 1 end
  end
  return n
end

-- A message with its keys in order: one read back from the store may list them differently.
local function canonical(v)
  if type(v) ~= "table" then return teia.json.encode(v) end
  local keys, out = {}, {}
  for k in pairs(v) do keys[#keys + 1] = k end
  table.sort(keys, function(a, b) return tostring(a) < tostring(b) end)
  for i, k in ipairs(keys) do out[i] = tostring(k) .. ":" .. canonical(v[k]) end
  return "{" .. table.concat(out, ",") .. "}"
end

-- How many times a request did not start with the previous one, byte for byte.
local function broken_prefixes(requests)
  local n = 0
  for i = 2, #requests do
    for j, m in ipairs(requests[i - 1]) do
      if requests[i][j] ~= m then n = n + 1; break end
    end
  end
  return n
end

test("agent: the prefix stays identical and pruning moves all at once", function()
  with_session({ base_url = "http://127.0.0.1:11434/v1" }, function(s, fake)
    fake.reply = function(n) if n <= 13 then return fake.read(n, 200) end return fake.done() end
    eq(fake.run(s), "done")
    eq(broken_prefixes(fake.requests), 1)
    for i, r in ipairs(fake.raw) do eq(pruned_in(r), i <= 10 and 0 or 4) end
    -- The history itself is whole, and the next turn of a new session starts the same way.
    eq(pruned_in(fake.stored(s)), 0)
    local last = fake.raw[#fake.raw]
    eq(fake.run(fake.session(s.chat_id), "and now?"), "done")
    for i, m in ipairs(last) do eq(canonical(fake.raw[#fake.raw][i]), canonical(m)) end
  end)
end)

test("agent: unknown-window pruning scales by output budget for remote providers", function()
  local agent, context = require("teia.agent"), require("teia.context")
  local remote = { base_url = "https://api.example.com/v1" }
  local local_p = { base_url = "http://127.0.0.1:11434/v1" }
  eq(agent.unknown_prune_bytes(local_p, false), 64 * 1024)
  eq(agent.unknown_prune_bytes(remote, true), 64 * 1024)
  eq(agent.unknown_prune_bytes(remote, false), context.budget(nil) * 6)

  -- Remote with window == nil: 12 reads (6 old < 144 KB) do not prune;
  -- 13 reads (7 old > 144 KB) prune on the 14th request.
  with_session({}, function(s, fake)
    fake.reply = function(n) if n <= 13 then return fake.read(n, 200) end return fake.done() end
    eq(fake.run(s), "done")
    for i, r in ipairs(fake.raw) do eq(pruned_in(r), i <= 13 and 0 or 7) end
  end)

  -- Remote with unloaded = true still prunes at PRUNE_BYTES (64 KB).
  with_session({}, function(s, fake)
    fake.reply = function(n)
      if n == 1 then s.unloaded = true end
      if n <= 10 then return fake.read(n, 200) end
      return fake.done()
    end
    eq(fake.run(s), "done")
    eq(pruned_in(fake.raw[#fake.raw]), 4)
  end)
end)

test("agent: with a known window the watermark waits for a batch", function()
  with_session({ window = 30000 }, function(s, fake)
    fake.reply = function(n) if n <= 12 then return fake.read(n, 40) end return fake.done() end
    eq(fake.run(s, ("q"):rep(21000)), "done")
    eq(#fake.compactions, 0)
    eq(broken_prefixes(fake.requests), 1)
    eq(pruned_in(fake.raw[#fake.raw]), 4)
  end)
end)

test("agent: the system prompt is built once a turn", function()
  local bots = require("teia.bots")
  local config = require("teia.config")
  local orig_dir = config.dir
  local tmp = tmp_root .. "/teia-test-prefix-" .. util.random_hex()
  assert(core.mkdir(tmp))
  config.dir = function() return tmp end
  local ok, err = xpcall(function()
    local bot = store.bot(bots.create(store.workspaces()[1].id, "PrefixBot"))
    with_session({ bot = bot }, function(s, fake)
      s:set_tool_groups({ "bot" })
      fake.reply = function(n)
        if n > 1 then return fake.done() end
        return { role = "assistant", content = "", tool_calls = { { id = "u1", type = "function", ["function"] = {
          name = "update_memory", arguments = '{"add":"REMEMBERED"}' } } } }, {}
      end
      eq(fake.run(s), "done")
      eq(fake.requests[2][1], fake.requests[1][1])
      fake.run(s, "again")
      assert(fake.requests[3][1]:find("REMEMBERED", 1, true), "the next turn sees the memory")
    end)
  end, debug.traceback)
  config.dir = orig_dir
  rm_tree(tmp)
  if not ok then error(err, 0) end
end)

test("agent: a result over the budget is cut", function()
  local tools = require("teia.tools")
  tools.register({ name = "outline_file", access = "read", description = "flood", run = function() return ("z"):rep(90000) end })
  local ok, err = pcall(with_session, { window = 20000 }, function(s, fake)
    fake.reply = function(n)
      if n > 1 then return fake.done() end
      return { role = "assistant", content = "", tool_calls = { { id = "f", type = "function", ["function"] = {
        name = "outline_file", arguments = "{}" } } } }, {}
    end
    fake.run(s)
    local result = fake.raw[2][#fake.raw[2]].content
    assert(#result < 6200 and result:find("cut: 90000 bytes", 1, true), #result)
  end)
  tools.unregister("outline_file")
  package.loaded["teia.tools_fs"] = nil
  require("teia.tools_fs")
  if not ok then error(err, 0) end
end)

-- Runs fn with these preferences for models, by reference.
local function with_models(models, fn)
  local prefs = require("teia.prefs")
  local orig = prefs.get
  prefs.get = function(section) return section == "models" and models or orig(section) end
  local ok, err = pcall(fn)
  prefs.get = orig
  if not ok then error(err, 0) end
end

test("prefs: settings of the models", function()
  local config, prefs = require("teia.config"), require("teia.prefs")
  local dir, orig = tmp_root .. "/teia-prefs-models-" .. util.random_hex(), config.dir
  config.dir = function() return dir end
  local ok, err = pcall(function()
    prefs.save({ models = { ["p/*"] = { context = 16384 }, ["p/v/m"] = { compact_at = 60, temperature = 0 } } })
    eq(prefs.get("models")["p/*"].context, 16384); eq(prefs.get("models")["p/v/m"].temperature, 0)
    for _, bad in ipairs({ { context = 1000 }, { context = 2000.5 }, { context = "9000" }, { compact_at = 49 }, { compact_at = 91 },
      { temperature = 2.1 }, { temperature = -1 }, { temperature = 0 / 0 }, { other = 1 }, 3 }) do
      assert(not pcall(prefs.save, { models = { ["p/m"] = bad } }))
    end
    for _, ref in ipairs({ "p", "p/", "/m", "p/a\nb", "p/" .. ("x"):rep(300) }) do
      assert(not pcall(prefs.save, { models = { [ref] = { context = 4096 } } }), ref)
    end
    prefs.save({ models = { ["p/*"] = core.null, ["p/v/m"] = { compact_at = core.null } } })
    eq(next(prefs.get("models")), nil)
  end)
  config.dir = orig
  os.remove(dir .. "/prefs.json"); core.rmdir(dir)
  if not ok then error(err, 0) end
end)

test("llm: the temperature of the settings, and a model that refuses it", function()
  local llm, Turn, orig = require("teia.llm"), require("teia.turn"), core.http
  local bodies, notes, refuse = {}, {}, false
  core.http = function(o)
    local body = core.json_decode(o.body)
    bodies[#bodies + 1] = body
    if refuse and body.temperature then
      o.on_data('{"error":{"message":"Unsupported parameter: temperature is not supported with reasoning models"}}', 400)
      o.on_done(400)
    else
      o.on_data('data: {"choices":[{"delta":{"content":"x"},"finish_reason":"stop"}]}\n\ndata: [DONE]\n\n', 200)
      o.on_done(200)
    end
    return { cancel = function() end }
  end
  local function ask(model)
    local msg = llm.complete({ name = "warm", base_url = "https://api.example.com/v1", model = model, extra = { temperature = 0.9 } },
      { { role = "user", content = "q" } }, nil,
      { turn = Turn.new(), on_text = function() end, on_temperature_refused = function(why) notes[#notes + 1] = why end })
    eq(msg.content, "x")
    return bodies[#bodies].temperature
  end
  local ok, err = pcall(with_models, { ["warm/m"] = { temperature = 0 } }, function()
    eq(ask("other"), 0.9); eq(ask("m"), 0) -- before the one of the provider file
    refuse, bodies = true, {}
  end)
  if ok then
    ok, err = pcall(with_models, { ["warm/n"] = { temperature = 0.2 } }, function()
      bodies = {}
      eq(ask("n"), nil); eq(#bodies, 2); eq(#notes, 1)
      eq(ask("n"), nil); eq(#bodies, 3); eq(#notes, 1) -- not sent again
    end)
  end
  core.http = orig
  if not ok then error(err, 0) end
end)

test("context: the limit of the user", function()
  local context, tuning = require("teia.context"), require("teia.tuning")
  local function p(model, window) return { name = "p", ref = "p/" .. model, model = model, base_url = "https://api.example.com/v1", context = window } end
  with_models({ ["p/*"] = { context = 8000, compact_at = 60 }, ["p/big"] = { context = 20000, temperature = 1 } }, function()
    eq(context.window(p("m", 32000)), 8000); eq(context.cached(p("m", 32000)), 8000); eq(context.known(p("m", 32000)), 32000)
    eq(context.window(p("m", 4000)), 4000) -- never larger than it is
    eq(context.window(p("m")), 8000); eq(context.known(p("m")), nil)
    eq(context.window(p("big", 32000)), 20000) -- each field from the model, else from the provider
    eq(tuning.compact_share(p("big")), 0.6); eq(tuning.of(p("m")).temperature, nil)
    eq(context.window({ name = "q", ref = "q/m", model = "m", base_url = "https://api.example.com/v1" }), nil)
  end)
end)

test("context: provider context_lookup hook for cline-pass", function()
  local context = require("teia.context")
  local cline = require("teia.providers.cline")
  local url = "https://api.example.com/v1/cline-models"
  local function p(model, lookup)
    return {
      name = "cline", ref = "cline/" .. model, model = model,
      base_url = "https://api.example.com/v1", context_url = url,
      context_lookup = lookup or cline.context_lookup,
    }
  end
  local list = { data = {
    { id = "deepseek/deepseek-v4.1-flash-1017", context_length = 1048576 },
    { id = "deepseek/deepseek-v4.1-flash", context_length = 1048576 },
    { id = "vendor-a/same-slug", context_length = 128000 },
    { id = "vendor-b/same-slug", context_length = 128000 },
    { id = "vendor-a/ambig-slug", context_length = 100000 },
    { id = "vendor-b/ambig-slug", context_length = 200000 },
    { id = "vendor-a/literal-dot.v1", context_length = 64000 },
    { id = "vendor-b/literalXdotYv1", context_length = 32000 },
  } }

  context.forget()
  with_http({ ["/v1/cline-models"] = list }, function()
    -- Direct cline-pass/<slug> match, including M.known and M.cached.
    eq(context.window(p("cline-pass/deepseek-v4.1-flash-1017")), 1048576)
    eq(context.known(p("cline-pass/deepseek-v4.1-flash-1017")), 1048576)
    eq(context.cached(p("cline-pass/deepseek-v4.1-flash-1017")), 1048576)
    -- Literal suffix match (dots and hyphens are not treated as Lua patterns).
    eq(context.window(p("cline-pass/literal-dot.v1")), 64000)
    -- Trailing date suffix stripped when exact slug is absent.
    eq(context.window(p("cline-pass/deepseek-v4.1-flash-20251214")), 1048576)
    eq(context.window(p("cline-pass/same-slug-1017")), 128000)
    -- Multiple matching entries with identical windows resolve; differing windows return nil.
    eq(context.window(p("cline-pass/same-slug")), 128000)
    eq(context.window(p("cline-pass/ambig-slug")), nil)
    eq(context.known(p("cline-pass/ambig-slug")), nil)
    eq(context.window(p("cline-pass/unknown-model")), nil)
    eq(context.window(p("other-prefix/deepseek-v4.1-flash")), nil)
    -- Bad hook returns (string, 0, negative, absurd, raising) are ignored.
    for _, bad in ipairs({ "100000", 0, -4096, 1e12, 123.5 }) do
      eq(context.window(p("cline-pass/missing", function() return bad end)), nil)
      eq(context.known(p("cline-pass/missing", function() return bad end)), nil)
    end
    eq(context.window(p("cline-pass/missing", function() error("boom") end)), nil)
    -- User pin still caps through limited().
    with_models({ ["cline/cline-pass/deepseek-v4.1-flash-1017"] = { context = 200000 } }, function()
      eq(context.window(p("cline-pass/deepseek-v4.1-flash-1017")), 200000)
      eq(context.cached(p("cline-pass/deepseek-v4.1-flash-1017")), 200000)
      eq(context.known(p("cline-pass/deepseek-v4.1-flash-1017")), 1048576)
    end)
  end)
  context.forget()
end)

test("context: Anthropic's native catalog tells max_input_tokens", function()
  local context = require("teia.context")
  context.forget()
  local url = "https://api.example.com/v1/models"
  local function p(model) return { name = "anthropic", model = model, base_url = "https://api.example.com/v1", context_url = url, api_key = "sk-test" } end
  with_http({ ["/v1/models"] = { data = {
    { id = "claude-opus-5-6", max_input_tokens = 200000, max_tokens = 64000 },
    { id = "claude-haiku-4-5", max_input_tokens = core.null, max_tokens = 64000 }, -- null: says nothing
    { id = "claude-mythos-5-2" },
  }, has_more = false } }, function()
    eq(context.window(p("claude-opus-5-6")), 200000)
    eq(context.window(p("claude-haiku-4-5")), nil)
    eq(context.window(p("claude-mythos-5-2")), nil)
    eq(context.window(p("claude-unknown")), nil)
  end)
  context.forget()
end)

test("agent: the user chooses when to compact", function()
  local function first(saved)
    local at
    with_models(saved, function()
      with_session({ window = 10000 }, function(s, fake)
        fake.reply = function(n) if n <= 35 then return fake.read(n, 10) end return fake.done() end -- too small to be pruned
        eq(fake.run(s), "done")
        for i, r in ipairs(fake.raw) do
          if not at and r[2].content:find("SUMMARY", 1, true) then at = i end
        end
      end)
    end)
    return at or 99
  end
  local early, usual, late = first({ ["fake/*"] = { compact_at = 50 } }), first({}), first({ ["fake/m"] = { compact_at = 90 } })
  assert(early < usual and usual < late, ("%d %d %d"):format(early, usual, late))
end)

test("agent: automatic compaction keeps the history and resumes from it", function()
  with_session({ window = 10000 }, function(s, fake)
    local ask = "read it all, and keep THE-EXACT-WORDS"
    fake.reply = function(n)
      if n <= 9 then
        local msg, info = fake.read(n)
        msg.content = ("text that pruning cannot shorten "):rep(90)
        return msg, info
      end
      return { role = "assistant", content = "done" }, { usage = { input = 777, output = 3 } }
    end
    eq(fake.run(s, ask), "done")
    assert(#fake.compactions >= 1, "no compaction")
    for _, c in ipairs(fake.compactions) do
      local text = table.concat(c, ",")
      valid_pairs(teia.json.decode("[" .. text .. "]"))
      assert(#text <= 10000 * 0.75 * 3 + 1000, "the compaction request fits: " .. #text)
    end
    local markers, after = 0, nil
    for i, r in ipairs(fake.raw) do
      valid_pairs(r)
      if r[2].content:find("^SUMMARY") then
        markers, after = markers + 1, after or i
        assert(r[2].content:find(ask, 1, true), "verbatim request")
        eq(r[2].teia_auto, nil); eq(r[2].teia_compacted, nil)
      end
    end
    assert(markers >= 1 and after > 1, "compacted in the middle of the turn")
    local stored = fake.stored(s)
    eq(stored[1].content, ask)
    local results, summaries = 0, 0
    for _, m in ipairs(stored) do
      if m.role == "tool" then results = results + 1 end
      if m.teia_compacted then summaries = summaries + 1; eq(m.teia_auto, true); eq(m.role, "user") end
    end
    eq(results, 9); eq(summaries, #fake.compactions)
    valid_pairs(stored)
    eq(table.concat(fake.streamed):find("SECRET", 1, true), nil)
    assert(table.concat(fake.notes, "\n"):find("compacted the older part of the conversation", 1, true))
    eq(s.usage.input, 777)
    eq(s.totals.input, 777 + 500 * #fake.compactions); eq(s.totals.requests, #fake.requests + #fake.compactions)

    local resumed = fake.session(s.chat_id)
    fake.reply = fake.done
    eq(fake.run(resumed, "after resume"), "done")
    local r = fake.raw[#fake.raw]
    assert(r[2].content:find("^SUMMARY"), "starts at the last summary: " .. r[2].content)
    eq(r[#r].content, "after resume")

    -- A manual compaction after an automatic one starts at the summary too, and replaces everything.
    local before = #fake.compactions
    assert(resumed:compact(require("teia.turn").new(), fake.ui))
    local input = fake.compactions[before + 1]
    assert(input[2]:find("SUMMARY", 1, true), input[2])
    eq(#fake.stored(resumed), 2)
  end)
end)

test("agent: a small window drops recent results before asking for a summary", function()
  with_session({ window = 10000 }, function(s, fake)
    fake.reply = function(n)
      if n <= 9 then return fake.read(n) end
      return fake.done()
    end
    eq(fake.run(s), "done")
    eq(#fake.compactions, 0)
    local last = fake.raw[#fake.raw]
    for i = 0, 1 do -- the newest results, with their calls between them
      assert(not last[#last - 2 * i].content:find("^%[pruned"), "the last two stay whole")
    end
  end)
end)

test("agent: a compaction that fails or is cancelled", function()
  with_session({ window = 10000 }, function(s, fake)
    fake.summary = function() return nil, "BOOM" end
    fake.reply = function(n) if n <= 12 then return fake.read(n, 1) end return fake.done() end
    -- Bulk that pruning cannot touch.
    eq(fake.run(s, ("q"):rep(16000)), "done")
    assert(#fake.compactions >= 1, "no compaction was tried")
    assert(#fake.compactions <= 2, "retried too soon: " .. #fake.compactions)
    assert(table.concat(fake.notes, "\n"):find("could not compact the conversation, continuing without it: BOOM", 1, true))
    for _, m in ipairs(fake.stored(s)) do eq(m.teia_compacted, nil) end
  end)
  with_session({ window = 10000 }, function(s, fake)
    fake.summary = function(turn) turn:cancel(); return nil, "cancelled" end
    fake.reply = function(n) return fake.read(n) end
    local answer, err = fake.run(s)
    eq(answer, nil); eq(err, "cancelled")
    eq(#fake.compactions, 1); eq(#fake.requests, #fake.raw)
    local stored = fake.stored(s)
    eq(stored[#stored].content, "[interrupted by the user]")
    for _, m in ipairs(stored) do eq(m.teia_compacted, nil) end
    valid_pairs(stored)
  end)
end)

test("agent: a refused request is compacted and retried once", function()
  local refusal = "HTTP 400: the request exceeds the available context size, try increasing it"
  with_session({}, function(s, fake)
    fake.reply = function(n)
      if n <= 3 then return fake.read(n) end
      if n == 4 then return nil, refusal, "" end
      return fake.done()
    end
    eq(fake.run(s), "done")
    eq(#fake.requests, 5); eq(#fake.compactions, 1)
    assert(fake.raw[5][2].content:find("^SUMMARY"), "the retry starts at the summary")
    valid_pairs(fake.stored(s))
  end)
  -- Refused again: the error comes back, and a first step that got nowhere leaves no trace.
  with_session({}, function(s, fake)
    fake.reply = fake.done
    fake.run(s, "one"); fake.run(s, "two")
    local before = #fake.stored(s)
    fake.reply = function() return nil, refusal, "" end
    local answer, err = fake.run(s, "three")
    eq(answer, nil); eq(err, refusal)
    eq(#fake.requests, 4); eq(#fake.compactions, 1)
    eq(#fake.stored(s), before); eq(#s.messages, before)
  end)
  for _, case in ipairs({ { refusal, "streamed" }, { "HTTP 429: too many tokens per minute", "" }, { "HTTP 500: boom", "" } }) do
    with_session({}, function(s, fake)
      fake.reply = fake.done
      fake.run(s, "one"); fake.run(s, "two")
      fake.reply = function() return nil, case[1], case[2] end
      eq((fake.run(s, "three")), nil)
      eq(#fake.requests, 3); eq(#fake.compactions, 0)
    end)
  end
end)

-- Tool sets ------------------------------------------------------------------

-- Runs fn(run, bot) with a fake model and an empty config dir. run(opts) makes one turn and returns
-- the session, the names of the tools it offered, the system prompt and the notes.
local function with_auto(fn)
  local llm, agent, config, context = require("teia.llm"), require("teia.agent"), require("teia.config"), require("teia.context")
  for _, name in ipairs({ "fs", "search", "code", "agents", "models", "lua", "user" }) do require("teia.tools_" .. name) end
  local bots = require("teia.bots")
  local orig, orig_dir = llm.complete, config.dir
  local tmp = tmp_root .. "/teia-auto-" .. util.random_hex()
  assert(core.mkdir(tmp))
  config.dir = function() return tmp end
  local offered, system, reply
  llm.complete = function(_, messages, specs)
    offered, system = {}, messages[1].content
    for _, s in ipairs(specs) do offered[s["function"].name] = true end
    local r = reply
    reply = nil
    return r or { role = "assistant", content = "done" }, {}
  end
  local function run(opts)
    local provider = opts.provider or { name = "fake", ref = "fake/m", model = "m",
      base_url = "http://example.invalid/v1", context = opts.window }
    local s = agent.new({ provider = provider, cwd = tmp, resume = opts.resume, bot = opts.bot, tool_groups = opts.groups })
    local notes = {}
    reply = opts.reply
    eq(s:run("hi", require("teia.turn").new(), { text = function() end, tool = function() end, tool_error = function() end,
      retry = function() end, approve = function() return true end, notify = function(n) notes[#notes + 1] = n end }), "done")
    return s, offered, system, notes
  end
  local ok, err = xpcall(function()
    local bot = store.bot(bots.create(store.workspaces()[1].id, "Auto" .. util.random_hex():sub(1, 8)))
    return fn(run, bot, agent)
  end, debug.traceback)
  llm.complete, config.dir = orig, orig_dir
  context.forget()
  rm_tree(tmp)
  if not ok then error(err, 0) end
end

local function used(s) return table.concat(s.used_groups, ",") end

test("tools: the basic group and the all choice", function()
  local tools, mcp = require("teia.tools"), require("teia.mcp")
  eq(table.concat(tools.GROUPS.basic, ","), "read_file,search_text,find_files,edit_file,write_file,run_command")
  eq(table.concat(mcp.DEFAULT_GROUPS, ","), "orchestration,plans,search,user")
  eq(tools.GROUPS.all, nil)
  local filter, list = tools.choose({ "all" })
  eq(filter, nil); eq(list[1], "all"); eq(#list, 1)
  eq(tools.choose({}), nil); eq(select(2, tools.choose({})), nil)
  throws("cannot be combined", tools.choose, { "all", "search" })
  throws("cannot be combined", tools.choose, { "search", "all" })
  throws("unknown tool group", tools.resolve_groups, { "all" })
  throws("unknown MCP group", mcp.resolve_groups, { "all" })
end)

test("agent: auto picks the tools by the window", function()
  with_auto(function(run, bot)
    local want = {
      -- Skills of dropped groups no longer cost the prompt, so search,code,user fits 8192 again.
      project = { [4096] = "basic", [8192] = "search,code,user", [16384] = "search,code,user", [32768] = "all", [0] = "all" },
      -- A bot carries more tools, but without the workflow/plugin skills until their groups are chosen:
      -- plans fits 16384, and the widgets group fits 32768.
      bot = { [4096] = "search,bot", [8192] = "search,bot", [16384] = "dispatch,search,bot,plans", [32768] = "dispatch,search,bot,plans,widgets", [0] = "all" },
    }
    for kind, windows in pairs(want) do
      for window, groups in pairs(windows) do
        local s, offered, system, notes = run({ window = window > 0 and window or nil, bot = kind == "bot" and bot or nil })
        eq(("%s %d: %s"):format(kind, window, used(s)), ("%s %d: %s"):format(kind, window, groups))
        eq(offered.read_file, true)
        eq(offered.run_lua == true, groups == "all")
        -- The instructions follow the tools.
        eq(system:find("write a script with run_lua", 1, true) ~= nil, groups == "all")
        if groups == "all" then
          eq(table.concat(notes, "\n"):find("Tools", 1, true), nil)
        else
          assert(notes[1]:find(("small context (%d tokens): using the %s tools"):format(window, (groups:gsub(",", ", "))), 1, true), notes[1])
        end
      end
    end
  end)
end)

test("agent: auto keeps its choice and tells once", function()
  with_auto(function(run, bot, agent)
    -- 12000 is a window where Auto still fits search,code,user after read_pdf joined the search group.
    local s, _, _, notes = run({ window = 12000 })
    eq(#notes, 1); eq(agent.active_groups(s.chat_id)[1], "search")
    eq(store.chat(s.chat_id).tool_groups, nil)
    -- Much more to say in the system prompt, the same window: the same tools.
    local tools = require("teia.tools")
    tools.register({ name = "big_user_tool", user = true, description = ("x"):rep(9000), run = function() return "" end })
    local ok, err = pcall(function()
      local s2, offered, _, again = run({ window = 12000, resume = s.chat_id })
      eq(used(s2), "search,code,user"); eq(offered.big_user_tool, true)
      for _, n in ipairs(again) do eq(n:find("small context", 1, true), nil) end
      local s3, _, _, changed = run({ window = 13000, resume = s.chat_id })
      eq(used(s3), "search,code"); eq(changed[1]:find("small context (13000 tokens)", 1, true), 1)
    end)
    tools.unregister("big_user_tool")
    if not ok then error(err, 0) end
  end)
end)

test("agent: an explicit choice and the preference win over auto", function()
  with_auto(function(run, bot, agent)
    local prefs = require("teia.prefs")
    local s, offered = run({ window = 4096, groups = { "all" } })
    eq(offered.run_lua, true); eq(store.chat(s.chat_id).tool_groups, "all")
    eq(agent.active_groups(s.chat_id), nil)
    local resumed, offered2 = run({ window = 4096, resume = s.chat_id })
    eq(resumed.tool_groups[1], "all"); eq(offered2.run_lua, true)
    resumed:set_tool_groups({})
    eq(store.chat(s.chat_id).tool_groups, nil)
    eq(used(run({ window = 4096, resume = s.chat_id })), "basic")
    eq(used(run({ window = 4096, groups = { "lua" } })), "lua")

    eq(prefs.get("agent").tool_groups, nil)
    throws("invalid agent.tool_groups", prefs.save, { agent = { tool_groups = "basic" } })
    throws("invalid agent.tool_groups", prefs.save, { agent = { tool_groups = { "bogus" } } })
    throws("invalid agent.tool_groups", prefs.save, { agent = { tool_groups = { "all" } } })
    throws("unknown agent preference", prefs.save, { agent = { model = "m" } })
    prefs.save({ agent = { tool_groups = "all" } })
    local a, offered3 = run({ window = 4096 })
    eq(offered3.run_lua, true); eq(store.chat(a.chat_id).tool_groups, nil)
    eq(agent.active_groups(a.chat_id)[1], "all")
    prefs.save({ agent = { tool_groups = { "lua" } } })
    local l, offered4 = run({ window = 4096 })
    eq(used(l), "lua"); eq(offered4.read_file, nil)
    eq(used(run({ window = 4096, groups = { "basic" } })), "basic")
    prefs.save({ agent = { tool_groups = "auto" } })
    eq(used(run({ window = 4096 })), "basic")
    prefs.save({ agent = { tool_groups = {} } })
    eq(prefs.get("agent").tool_groups, nil)
  end)
end)

test("agent: a tool auto left out is refused", function()
  with_auto(function(run)
    local s = run({ window = 4096, reply = { role = "assistant", content = "", tool_calls = { { id = "h", type = "function",
      ["function"] = { name = "run_lua", arguments = '{"code":"return 1"}' } } } } })
    local result = s.messages[#s.messages - 1].content
    assert(result:find("tool not allowed in this conversation: run_lua; available tools: ", 1, true), result)
    eq(result:match("available tools: (.*)"):find("run_lua", 1, true), nil)
  end)
end)

test("agent: auto with a model Ollama has not loaded", function()
  with_auto(function(run, bot)
    local context = require("teia.context")
    local provider = { name = "o", ref = "o/m", model = "m", base_url = "http://127.0.0.1:9/v1" }
    local ps = { models = {} }
    context.forget()
    with_http({ ["/api/ps"] = ps }, function(asked)
      local n, why = context.window(provider)
      eq(n, nil); eq(why, "unloaded")
      local count_before = #asked
      eq(select(2, context.window(provider)), "unloaded"); eq(#asked, count_before)
      local s, offered, _, notes = run({ provider = provider })
      eq(used(s), "search,code,user"); eq(offered.run_lua, nil)
      assert(notes[1]:find("model not loaded", 1, true), notes[1])
      -- A bot goes without the widget tools, the costly ones, while the window is unknown.
      eq(used(run({ provider = provider, bot = bot })), "dispatch,search,bot,plans")
      -- An answer loads the model: what was cached before it does not last.
      context.forget()
      context.window(provider)
      ps.models[1] = { name = "m:latest", context_length = 32768 }
      eq((context.window(provider)), nil)
      eq(context.window(provider, nil, true), 32768)
      eq(used(run({ provider = provider, resume = s.chat_id })), "all")
      -- Unloaded again: the choice for the known window stays.
      ps.models[1] = nil
      context.forget()
      eq(used(run({ provider = provider, resume = s.chat_id })), "all")
    end)
    -- A server that says nothing about loading, as a proxy does, gets everything.
    context.forget()
    with_http({}, function()
      eq(select(2, context.window(provider)), nil)
      eq(used(run({ provider = provider })), "all")
    end)
  end)
end)

test("tools: plans, widgets, sketches and blocks are separate groups; MCP refuses those of the editor", function()
  require("teia.service.canvas_tools")
  require("teia.service.plugin_tools")
  local tools, mcp = require("teia.tools"), require("teia.mcp")
  eq(table.concat(tools.GROUPS.plans, ","), "save_plan,list_plans,read_plan")
  eq(table.concat(tools.GROUPS.widgets, ","), "list_widgets,read_widget,save_widget,edit_widget")
  eq(table.concat(tools.GROUPS.sketches, ","), "list_sketches,read_sketch,save_sketch")
  eq(table.concat(tools.GROUPS.blocks, ","), "list_blocks,save_block,show_pdf")
  eq(table.concat(tools.GROUPS.plugins, ","), "list_plugins,read_plugin,save_plugin") -- plugins group added by plugin_tools
  eq(tools.ADDED.plugins.auto, false) -- no plugin approved: the group is there but not under Auto
  eq(tools.resolve_groups({ "widgets" }).names.save_widget, true)
  eq(tools.resolve_groups({ "plugins" }).names.save_plugin, true)
  assert(mcp.GROUPS.plans)
  for _, g in ipairs({ "widgets", "sketches", "blocks", "plugins" }) do
    assert(tools.GROUP_ORDER and tools.GROUPS[g])
    eq(mcp.GROUPS[g], nil)
    throws("unknown MCP group: " .. g, mcp.resolve_groups, { g })
    throws("unknown MCP group: " .. g, mcp.parse_args, { "mcp", "--groups", "plans," .. g })
  end
  local ok, err = pcall(mcp.resolve_groups, { "nope" })
  eq(ok, false)
  eq(err:find("widgets", 1, true), nil)
end)

test("tools: groups of the editor are kept where only the agent runs", function()
  local tools, prefs = require("teia.tools"), require("teia.prefs")
  with_auto(function(run, _, agent)
    -- As the editor saved them; the terminal does not have the group.
    tools.register_group({ name = "tg_editor", tools = { "tg_editor_tool" } })
    throws("already registered", tools.register_group, { name = "tg_editor", tools = {} })
    prefs.save({ agent = { tool_groups = { "tg_editor", "search" } } })
    local s = run({ groups = { "tg_editor" } })
    eq(store.chat(s.chat_id).tool_groups, "tg_editor")
    tools.GROUPS.tg_editor, tools.ADDED.tg_editor = nil, nil
    for i, g in ipairs(tools.GROUP_ORDER) do if g == "tg_editor" then table.remove(tools.GROUP_ORDER, i); break end end

    eq(table.concat(prefs.get("agent").tool_groups, ","), "tg_editor,search")
    prefs.save({ permissions = { max_steps = 9 } }) -- another preference must not drop it
    eq(table.concat(prefs.get("agent").tool_groups, ","), "tg_editor,search")
    local _, offered = run({})
    eq(offered.read_file, true); eq(offered.run_command, nil)
    -- A group that is not there allows nothing; it is never taken for "no choice", which is everything.
    local resumed, none = run({ resume = s.chat_id })
    eq(next(none), nil); eq(resumed.tool_groups[1], "tg_editor")
    throws("unknown tool group", agent.new, { provider = { ref = "f/m", model = "m" }, cwd = core.cwd(), tool_groups = { "tg_editor" } })
    throws("invalid agent.tool_groups", prefs.save, { agent = { tool_groups = { "tg_editor" } } })
  end)
end)

test("delegation: the gate refuses a worker before any question", function()
  local delegation, Turn = require("teia.delegation"), require("teia.turn")
  local asked, seen = 0, nil
  local ctx = { cwd = core.cwd(), turn = Turn.new(), notify = function() end, chat = 7,
    approve = function() asked = asked + 1; return true end }
  local o = { agent = "aranha", mode = "edit", cwd = core.cwd(), prompt = "p", model = "f/m" }
  local id = "test-gate-" .. util.random_hex()
  delegation.register_gate(id, function(plan, c) seen = { plan.model, c.chat }; error("model not in the list; use f/n", 0) end)
  local ok, err = pcall(delegation.authorize, o, ctx)
  eq(ok, false); eq(err, "model not in the list; use f/n"); eq(asked, 0)
  eq(seen[1], "f/m"); eq(seen[2], 7)
  delegation.unregister_gate(id)
  delegation.register_gate(id, function() return true end) -- letting it through answers nothing for the user
  eq(delegation.authorize(o, ctx), true); eq(asked, 1)
  delegation.unregister_gate(id)
end)

test("agent: the prompt names only the families whose tools are offered", function()
  require("teia.service.bot_assets")
  require("teia.service.blocks")
  require("teia.service.workflow_tools")
  with_auto(function(run, bot)
    local function prompt(groups, who)
      local _, _, system = run({ groups = groups, bot = who })
      return system
    end
    local function lacks(system, ...)
      for _, word in ipairs({ ... }) do eq(word .. ":" .. tostring(system:find(word, 1, true)), word .. ":nil") end
    end
    local plans = prompt({ "bot", "plans" }, bot)
    assert(plans:find("creating or updating a file or plan, call", 1, true), plans)
    lacks(plans, "widget", "sketch", "Canvas tools", "block")
    local blocks = prompt({ "blocks" }, bot)
    assert(blocks:find("creating or updating a block, call", 1, true), blocks)
    assert(blocks:find("list_blocks / save_block", 1, true), blocks)
    lacks(blocks, "save_widget", "save_sketch")
    local widgets = prompt({ "widgets" }, bot)
    assert(widgets:find("edit_widget", 1, true) and widgets:find("save_widget", 1, true), widgets)
    lacks(widgets, "save_sketch", "save_block")
    local all = prompt({ "all" }, bot)
    assert(all:find("a file, plan, widget, sketch, block, extension, or workflow", 1, true), all)
    local project = prompt({ "all" })
    assert(project:find("creating or updating a file or extension, call", 1, true), project)
    lacks(project, "widget, sketch")
    lacks(prompt({ "search", "widgets" }), "When a task requires")
  end)
end)

test("agent: the AGENTS.md of the project goes in every request, within its limit", function()
  with_auto(function(run, bot)
    local config, policy, instructions = require("teia.config"), require("teia.policy"), require("teia.instructions")
    local bots, Turn = require("teia.bots"), require("teia.turn")
    local dir = config.dir()
    local file, start = dir .. "/AGENTS.md", "Instructions of the project, from "
    local function prompt(opts)
      local s, _, system = run(opts)
      return system, s
    end
    eq(prompt({}):find(start, 1, true), nil)
    util.write_file(file, " \n\n")
    eq(prompt({}):find(start, 1, true), nil)

    util.write_file(file, "RULE ONE: 100% tabs\n")
    local system, s = prompt({})
    assert(system:find(start .. "AGENTS.md. ", 1, true) and system:find("RULE ONE: 100% tabs\n[end of AGENTS.md]", 1, true), system)
    -- Read on every turn: an edit is seen by the next one. It is not kept in the history.
    util.write_file(file, "RULE TWO\n")
    system = prompt({ resume = s.chat_id })
    assert(system:find("RULE TWO", 1, true) and not system:find("RULE ONE", 1, true), system)
    for _, row in ipairs(store.messages(s.chat_id)) do eq(row.json:find("RULE", 1, true), nil) end

    -- A long file is cut at a line and takes no tool away.
    local lines = {}
    for i = 1, 2000 do lines[i] = ("rule %04d: é"):format(i) end
    util.write_file(file, table.concat(lines, "\n"))
    for window, max in pairs({ [4096] = 2000, [8192] = 2457, [32768] = 9830, [1000000] = 16000 }) do
      system, s = prompt({ window = window })
      local text = system:match("the user says wins:\n(.-)\n%[AGENTS%.md cut here")
      assert(text and #text <= max and #text > max - 40, tostring(text and #text))
      assert(text:find("rule %d%d%d%d: é$"), text:sub(-40))
      assert(system:find("read the rest with read_file", 1, true), system)
      eq(used(s), ({ [4096] = "basic", [8192] = "search,code,user" })[window] or "all") -- dropping the skills of absent groups made 8192 fit search,code,user
    end
    eq(prompt({ groups = { "dispatch" } }):find("read the rest", 1, true), nil)

    -- Never what reading the project would not give by itself.
    util.write_file(file, "RULE\n")
    local function project(ctx) return instructions.project(ctx, 16000, true) end
    assert(project({ cwd = dir }))
    for _, decision in ipairs({ "ask", "deny" }) do
      eq(project({ cwd = dir, policy = policy.merge(policy.preset("edits"), { read_project = decision }) }), nil)
    end
    os.remove(file)
    core.mkdir(file)
    eq(project({ cwd = dir }), nil)
    core.rmdir(file)
    if not util.is_windows then
      local outside = dir .. "-outside.md"
      util.write_file(outside, "OUTSIDE\n")
      util.write_file(dir .. "/.env", "SECRET=1\n")
      util.write_file(dir .. "/RULES.md", "INSIDE\n")
      for target, found in pairs({ [outside] = false, [dir .. "/.env"] = false, [dir .. "/RULES.md"] = true }) do
        os.execute(("ln -s %q %q"):format(target, file))
        eq(project({ cwd = dir }) ~= nil, found)
        os.remove(file)
      end
      os.remove(outside)
    end

    -- A bot gets the file of each project, all within one limit, but not those of the worktrees.
    local roots = {}
    for _, name in ipairs({ "one", "two", "one@wt" }) do
      core.mkdir(dir .. "/" .. name)
      util.write_file(dir .. "/" .. name .. "/AGENTS.md", name == "two" and ("long line\n"):rep(2000) or "RULES OF " .. name)
      roots[#roots + 1] = { name = name, path = dir .. "/" .. name, worktree = name == "one@wt" or nil }
    end
    local text = project({ bot = bot, roots = function() return roots end })
    assert(text:find("from one/AGENTS.md", 1, true) and text:find("RULES OF one\n", 1, true), text)
    assert(text:find("from two/AGENTS.md", 1, true) and not text:find("one@wt", 1, true), text)
    assert(#text > 15800 and #text < 16500, #text)
    eq(project({ bot = bot, roots = function() return {} end }), nil)
  end)
end)

test("agent: a conversation is told its role by the tools chosen for it", function()
  require("teia.service.bot_assets")
  require("teia.service.blocks")
  with_auto(function(run, bot, agent)
    local prefs, policy, instructions = require("teia.prefs"), require("teia.policy"), require("teia.instructions")
    local function role(opts)
      local _, _, system = run(opts)
      return system:match("Your role in this conversation is ([%a ]+):")
    end
    -- The presets of the page (TOOL_PRESETS in chat.js).
    for _, who in ipairs({ false, bot }) do
      eq(role({ bot = who or nil, groups = { "orchestration", "search", "bot" } }), "orchestrator")
      eq(role({ bot = who or nil, groups = { "dispatch" } }), "orchestrator")
      eq(role({ bot = who or nil, groups = { "search", "code", "bot" } }), "coder")
      eq(role({ bot = who or nil, groups = { "basic" } }), "coder")
      eq(role({ bot = who or nil, groups = { "search" } }), "reader")
      eq(role({ bot = who or nil, groups = { "all" } }), nil)
      eq(role({ bot = who or nil }), nil)
      eq(role({ bot = who or nil, window = 4096 }), nil) -- fewer tools, chosen by Auto
    end
    eq(role({ bot = bot, groups = { "widgets", "sketches", "blocks", "search", "bot" } }), "interface builder")
    eq(role({ bot = bot, groups = { "widgets", "code" } }), nil)
    eq(role({ groups = { "search", "lua" } }), nil)

    prefs.save({ agent = { tool_groups = { "orchestration", "search" } } })
    eq(role({}), "orchestrator")
    eq(role({ groups = { "basic" } }), "coder")
    prefs.save({ agent = { tool_groups = "auto" } })

    -- A policy that only orchestrates says it even with Auto, before the soul, which wins.
    require("teia.bots").write(bot, "soul", "I AM THE SOUL")
    local s = agent.new({ provider = { name = "fake", ref = "fake/m", model = "m" }, cwd = bot and require("teia.bots").dir(bot), bot = bot })
    local turn, system = require("teia.turn").new(), nil
    turn.policy = policy.merge(policy.BOT_ORCHESTRATOR)
    local llm = require("teia.llm")
    local saved = llm.complete
    llm.complete = function(_, messages) system = messages[1].content; return { role = "assistant", content = "done" }, {} end
    s:run("hi", turn, { text = function() end, notify = function() end })
    llm.complete = saved
    local at = system:find("Your role in this conversation is orchestrator", 1, true)
    assert(at and at < system:find("I AM THE SOUL", 1, true), system)
    eq(instructions.role({}, function(name) return name == "delegate" end, false), nil)
  end)
end)

test("agent: auto gives a bot the widget tools when they fit", function()
  require("teia.service.bot_assets")
  with_auto(function(run, bot)
    local seen = {}
    for window = 8000, 40000, 500 do
      local s = run({ window = window, bot = bot })
      if seen[#seen] ~= used(s) then seen[#seen + 1] = used(s) end
    end
    eq(table.concat(seen, " | "),
      "search,bot | dispatch,search,bot | dispatch,search,bot,plans | dispatch,search,bot,plans,widgets | all")
  end)
end)

test("agent: auto drops a per-plugin group before the built-in groups", function()
  require("teia.service.canvas_tools")
  require("teia.service.plugin_tools")
  local tools = require("teia.tools")
  -- A per-plugin group the plugin module would register for an approved plugin: one tool too big to fit.
  tools.register({ name = "plugins_demo_probe", bot = true, description = ("x"):rep(60000),
    parameters = {}, required = {}, run = function() return "" end })
  tools.register_group({ name = "plugins_demo", tools = { "plugins_demo_probe" }, auto = true, plugin = "demo" })
  local plugins_group = tools.ADDED["plugins"]
  local saved_auto = plugins_group.auto
  plugins_group.auto = true -- as if a plugin were approved
  local ok, err = xpcall(function()
    with_auto(function(run, bot)
      -- 32768 fits the built-in groups and the plugin documents, never the oversized per-plugin group.
      local groups = used(run({ window = 32768, bot = bot }))
      assert(groups:find("widgets", 1, true), groups)
      assert(groups:find("plugins", 1, true), groups)
      assert(not groups:find("plugins_demo", 1, true), groups)
    end)
  end, debug.traceback)
  plugins_group.auto = saved_auto
  tools.unregister_group("plugins_demo")
  tools.unregister("plugins_demo_probe")
  if not ok then error(err, 0) end
end)

test("bots: edit_widget changes part of a widget; read_widget pages it", function()
  local bot_assets = require("teia.service.bot_assets")
  require("teia.service.webchat")
  local bots, config, policy = require("teia.bots"), require("teia.config"), require("teia.policy")
  local tools, Turn = require("teia.tools"), require("teia.turn")
  local tmp = tmp_root .. "/teia-test-edit-widget-" .. util.random_hex()
  assert(core.mkdir(tmp))
  local orig_dir = config.dir
  config.dir = function() return tmp end
  local function rm(p)
    for _, e in ipairs(core.scandir(p) or {}) do
      if e.type == "dir" then rm(p .. "/" .. e.name) else os.remove(p .. "/" .. e.name) end
    end
    os.remove(p)
  end
  local ok, err = xpcall(function()
    local bot = store.bot(bots.create(store.workspaces()[1].id, "EditWidgetBot"))
    local asked, allow = 0, true
    local ctx = { bot = bot, home = bots.dir(bot), turn = Turn.new(),
      approve = function() asked = asked + 1; return allow end }
    local function call(name, args) return tools.call(name, core.json_encode(args), ctx) end
    local function edit(old, new, extra)
      local args = { slug = "panel", old_text = old, new_text = new }
      for k, v in pairs(extra or {}) do args[k] = v end
      return call("edit_widget", args)
    end
    local function html() return bot_assets.read_widget(bot, "panel").html end

    local res, done = edit("a", "b")
    eq(done, false); assert(res:find("widget not found: panel; create a new one with save_widget", 1, true), res)
    local original = "<title>Panel</title>\n<h1>Old heading</h1>\n<p>x</p>\n<p>x</p>\n"
    bot_assets.save_widget(bot, "panel", original)
    for i = 1, 6 do bot_assets.save_widget(bot, "other" .. i, "<p></p>") end
    res, done = call("edit_widget", { slug = "nope", old_text = "a", new_text = "b" })
    eq(done, false); assert(res:find("existing widgets: ", 1, true), res)
    eq(select(2, res:match("existing widgets: ([^;]*)"):gsub(",", "")), 4)

    res, done = edit("<h1>Old heading</h1>", "<h1>New 100% %1</h1>")
    eq(done, true); eq(res, "edited widget @me/docs/widgets/panel.html (1 replacement)")
    eq(html(), (original:gsub("<h1>Old heading</h1>", function() return "<h1>New 100% %1</h1>" end)))
    res, done = edit("<h1>New heading</h1>", "y")
    eq(done, false); assert(res:find("old_text not found in @me/docs/widgets/panel.html", 1, true), res)
    assert(res:find("most similar place", 1, true) and res:find("2\t<h1>New 100%", 1, true), res)
    res, done = edit("<p>x</p>", "<p>y</p>")
    eq(done, false); assert(res:find("old_text appears 2 times (lines 3, 4)", 1, true), res)
    res, done = edit("<p>x</p>", "<p>y</p>", { replace_all = true })
    eq(done, true); assert(res:find("2 replacements", 1, true), res)
    eq(select(2, html():gsub("<p>y</p>", "")), 2)
    res, done = edit("", "z"); eq(done, false); assert(res:find("old_text cannot be empty", 1, true), res)
    local before = html()
    res, done = edit("<p>y</p>", ("a"):rep(bots.max_file), { replace_all = true })
    eq(done, false); assert(res:find("up to", 1, true), res); eq(html(), before)

    ctx.policy = { write_home = "deny", write_prompt_state = "ask" }
    res, done = edit("<title>Panel</title>", "<title>P</title>")
    eq(done, false); assert(res:find("write_home", 1, true), res); eq(html(), before); eq(asked, 0)
    for _, s in ipairs(tools.specs(ctx)) do assert(s["function"].name ~= "edit_widget") end
    ctx.policy = { write_home = "ask", write_prompt_state = "ask" }
    allow = false
    res, done = edit("<title>Panel</title>", "<title>P</title>")
    eq(done, false); eq(asked, 1); assert(res:find("did not authorize", 1, true), res); eq(html(), before)
    -- An edit that cannot work is not put to the user.
    res, done = edit("nowhere at all", "z")
    eq(done, false); eq(asked, 1); assert(res:find("old_text not found", 1, true), res)
    allow = true
    res, done = edit("<title>Panel</title>", "<title>P</title>")
    eq(done, true); eq(asked, 2); assert(html():find("<title>P</title>", 1, true))
    ctx.policy = nil

    if not util.is_windows then
      util.write_file(tmp .. "/outside.html", "SECRET")
      assert(os.execute(("ln -s %q %q"):format(tmp .. "/outside.html", bots.dir(bot) .. "/docs/widgets/sym.html")))
      res, done = call("edit_widget", { slug = "sym", old_text = "SECRET", new_text = "x" })
      eq(done, false); assert(res:find("is a link", 1, true), res)
      eq(util.read_file(tmp .. "/outside.html", 100), "SECRET")
    end

    local lines = {}
    for i = 1, 50 do lines[i] = "<p>row " .. i .. "</p>" end
    bot_assets.save_widget(bot, "long", table.concat(lines, "\n") .. "\n")
    res = call("read_widget", { slug = "long" })
    assert(res:find("^1\t<p>row 1</p>\n") and res:find("50\t<p>row 50</p>$"), res)
    res = call("read_widget", { slug = "long", offset = 10, limit = 2 })
    eq(res, "10\t<p>row 10</p>\n11\t<p>row 11</p>\n[continues: use offset=12; the file has 50 lines]")
    ctx.max_output = 100
    res = call("read_widget", { slug = "long" })
    assert(#res < 200 and res:find("[continues: use offset=", 1, true), res)
    -- One very long line is not cut at read_file's width.
    ctx.max_output = nil
    bot_assets.save_widget(bot, "wide", "<p>" .. ("w"):rep(5000) .. "</p>")
    eq(#call("read_widget", { slug = "wide" }), 5009)
  end, debug.traceback)
  config.dir = orig_dir
  rm(tmp)
  if not ok then error(err, 0) end
end)

-- Reasoning, providers, repeated failures and tool feedback --------------------

-- One turn against a model that makes the given calls, one per step: { name, raw arguments }.
-- Returns the tool results and the session.
local function calls_turn(steps, provider)
  local llm, agent = require("teia.llm"), require("teia.agent")
  local orig, n, asked, sent = llm.complete, 0, {}, nil
  llm.complete = function(_, messages)
    n, sent = n + 1, messages
    local c = steps[n]
    if not c then return { role = "assistant", content = "done" }, {} end
    return { role = "assistant", content = "", tool_calls = { { id = "k" .. n, type = "function",
      ["function"] = { name = c[1], arguments = c[2] or "{}" } } } }, {}
  end
  local results, session, answer = {}, nil, nil
  local ok, err = xpcall(function()
    session = agent.new({ provider = provider or { name = "fake", ref = "fake/m1" }, cwd = core.cwd() })
    answer = session:run("go", require("teia.turn").new(), { text = function() end, tool = function() end,
      tool_error = function() end, notify = function() end, retry = function() end,
      approve = function(q) asked[#asked + 1] = q; return false end })
  end, debug.traceback)
  llm.complete = orig
  if not ok then error(err, 0) end
  for _, m in ipairs(session.messages) do
    if m.role == "tool" then results[#results + 1] = m.content end
  end
  return results, session, asked, answer, sent
end

local function noted(results, pat)
  local out = {}
  for i, r in ipairs(results) do
    if r:find(pat, 1, true) then out[#out + 1] = i end
  end
  return table.concat(out, ",")
end

test("agent: failed calls, cycles and streaks are noted, work in between is not", function()
  local tools = require("teia.tools")
  local parameters = { a = { type = "integer" }, b = { type = "integer" } }
  tools.register({ name = "t_fail", access = "read", parameters = parameters,
    run = function(a) error("no luck " .. (a.b and "b" or ""), 0) end })
  tools.register({ name = "t_advised", access = "read", parameters = parameters, advice = "try the other door",
    run = function(a) if a.a == 0 then return "fine" end error("closed " .. a.a, 0) end })
  tools.register({ name = "t_read", access = "read", parameters = parameters, run = function() return "exit 0" end })
  tools.register({ name = "t_change", access = "write", parameters = parameters, run = function() return "changed" end })
  tools.register({ name = "t_noop", access = "write", parameters = parameters, run = function() return "no changes: same" end })
  local ok, err = xpcall(function()
    local same = "exact call already failed"
    local fail, other = { "t_fail", '{"a":1,"b":2}' }, { "t_read", '{"a":9}' }
    local r = calls_turn({ fail, other, { "t_fail", '{ "b": 2, "a": 1 }' } })
    eq(noted(r, same), "3"); assert(r[3]:find("failed 2 times", 1, true), r[3])
    eq(noted(calls_turn({ fail, { "t_change" }, fail }), same), "")
    eq(noted(calls_turn({ fail, { "t_noop" }, fail }), same), "3")
    eq(noted(calls_turn({ fail, { "t_fail", '{"a":1}' }, { "t_fail", '{"a":2}' } }), same), "")
    -- The note of three identical steps in a row stands alone.
    r = calls_turn({ fail, fail, fail })
    eq(noted(r, same), "2"); eq(noted(r, "in a row"), "3")

    local function bad(n) return { "t_advised", ('{"a":%d}'):format(n) } end
    r = calls_turn({ bad(1), other, bad(2), bad(3), bad(4) })
    eq(noted(r, "try the other door"), "4")
    eq(noted(calls_turn({ bad(1), bad(2), bad(0), bad(3), bad(4) }), "try the other door"), "")
    eq(noted(calls_turn({ bad(1), bad(1), bad(1), bad(1) }), "try the other door"), "")
    r = calls_turn({ { "t_fail", '{"a":1}' }, { "t_fail", '{"a":2}' }, { "t_fail", '{"a":3}' } })
    eq(noted(r, "failed 3 times in a row"), "3")

    -- change, test, change, test with the same test output; back and forth is a cycle again.
    local work, loop, undo = {}, {}, {}
    for i = 1, 8 do
      work[#work + 1] = { "t_change", ('{"a":%d}'):format(i) }; work[#work + 1] = { "t_read" }
      loop[#loop + 1] = { "t_read", '{"a":1}' }; loop[#loop + 1] = { "t_read", '{"a":2}' }
      undo[#undo + 1] = { "t_change", ('{"a":%d}'):format(i % 2) }
    end
    local res, _, asked, answer = calls_turn(work)
    eq(noted(res, "same call"), ""); eq(#asked, 0); eq(answer, "done")
    res, _, asked = calls_turn(loop)
    eq(noted(res, "in this turn"), "5,6"); eq(#asked, 1); eq(#res, 11)
    assert(noted((calls_turn(undo)), "in this turn") ~= "")
  end, debug.traceback)
  for _, name in ipairs({ "t_fail", "t_advised", "t_read", "t_change", "t_noop" }) do tools.unregister(name) end
  if not ok then error(err, 0) end
end)

test("agent: reasoning is sent only where it is wanted", function()
  local llm, agent, webchat = require("teia.llm"), require("teia.agent"), require("teia.service.webchat")
  local orig, sent = llm.complete, {}
  llm.complete = function(_, messages)
    sent[#sent + 1] = teia.json.decode(teia.json.encode(messages))
    if messages[1].content:find("^Summarize this conversation") then
      assert(messages[1].content:find("approaches that failed", 1, true))
      return { role = "assistant", content = "SUMMARY" }, {}
    end
    return { role = "assistant", content = "answer", reasoning = "SECRET-THOUGHT",
      reasoning_details = { { type = "reasoning.text", index = 0, text = "SECRET-THOUGHT" } } }, {}
  end
  local ok, err = xpcall(function()
    local function turn(provider, resume)
      local s = agent.new({ provider = provider, cwd = core.cwd(), resume = resume })
      s:run("q", require("teia.turn").new(), { text = function() end, notify = function() end, retry = function() end })
      return s
    end
    local far = { name = "far", ref = "far/m", base_url = "https://api.example.com/v1" }
    local near = { name = "near", ref = "near/m", base_url = "http://127.0.0.1:1/v1" }
    local function last_answer() for i = #sent[#sent], 1, -1 do if sent[#sent][i].role == "assistant" then return sent[#sent][i] end end end
    local s = turn(far)
    turn(far, s.chat_id)
    eq(last_answer().reasoning, "SECRET-THOUGHT"); eq(last_answer().reasoning_details[1].text, "SECRET-THOUGHT")
    eq(last_answer().teia_provider, nil)
    assert(not teia.json.encode(webchat.view(s.chat_id)):find("SECRET-THOUGHT", 1, true))
    s:compact(require("teia.turn").new(), { text = function() end, retry = function() end })
    assert(not teia.json.encode(sent[#sent]):find("SECRET-THOUGHT", 1, true))
    turn({ name = "elsewhere", ref = "elsewhere/m", base_url = far.base_url }, turn(far).chat_id)
    eq(last_answer().reasoning, nil); eq(last_answer().reasoning_details, nil)
    s = turn(near)
    turn(near, s.chat_id)
    eq(last_answer().reasoning, nil); eq(last_answer().reasoning_details, nil)
  end, debug.traceback)
  llm.complete = orig
  if not ok then error(err, 0) end
end)

test("agents and providers are told apart", function()
  local worker, config = require("teia.worker"), require("teia.config")
  local delegation, models = require("teia.delegation"), require("teia.models")
  local saved = {}
  for _, n in ipairs(worker.names()) do saved[n] = worker.profile(n) end
  worker.configure("aranha", config.agents().aranha)
  local ok, err = xpcall(function()
    local call = 'Cline is a provider, not an agent: use agent "aranha" with model "cline/<model>" (list_models provider="cline" lists them)'
    local ctx = { cwd = core.cwd() }
    local function refused(fn, ...)
      local done, e = pcall(fn, ...)
      eq(done, false)
      return tostring(e)
    end
    eq(refused(delegation.plan, { agent = "Cline", prompt = "x" }, ctx), call)
    eq(refused(models.format_tool, { agent = "Cline" }, ctx), call)
    eq(delegation.plan({ prompt = "x", model = "cline/a" }, ctx).agent, "aranha")
    local e = refused(worker.validate, nil, { prompt = "x" })
    assert(e:find("^agent is required; available agents: ") and e:find("aranha", 1, true), e)
    e = refused(delegation.plan, { agent = "arana", prompt = "x" }, ctx)
    assert(e:find("unknown agent: arana", 1, true) and e:find("did you mean aranha?", 1, true), e)
    assert(not refused(delegation.plan, { agent = "zzzzzz", prompt = "x" }, ctx):find("did you mean", 1, true))
    eq(refused(models.format_tool, { provider = "aranha" }, ctx), 'aranha is an agent, not a provider: use list_models agent="aranha"')
    for _, model in ipairs({ "gpt-5", "nowhere/m" }) do
      e = refused(delegation.plan, { agent = "aranha", prompt = "x", model = model }, ctx)
      assert(e:find('"provider/model"', 1, true) and e:find("cline", 1, true), e)
    end
    eq(delegation.plan({ agent = "aranha", prompt = "x", model = "cline/a/b" }, ctx).model, "cline/a/b")
  end, debug.traceback)
  worker.reload(saved)
  if not ok then error(err, 0) end
end)

test("workers: a permission of their own, apart from that of the conversation", function()
  local worker, delegation, policy, prefs = require("teia.worker"), require("teia.delegation"), require("teia.policy"), require("teia.prefs")
  local config, Turn = require("teia.config"), require("teia.turn")
  local saved, orig_dir, tmp = {}, config.dir, scratch("workers")
  for _, n in ipairs({ "claude", "pi", "codex", "aranha", "opencode" }) do
    saved[n] = worker.profile(n) or false
    worker.configure(n, config.agents()[n])
  end
  worker.configure("mute", { approvals = require("teia.agents.claude").approvals, -- its command knows no questions
    command = function() return { argv = { "echo" } } end })
  config.dir = function() return tmp end
  local ok, err = xpcall(function()
    local asked
    local function try(agent, mode, ctx)
      asked = {}
      ctx.cwd, ctx.turn, ctx.notify, ctx.model = core.cwd(), Turn.new(), function() end, "openai/m"
      ctx.approve = function(_, kind) asked[#asked + 1] = kind or "none"; return true end
      local o = { agent = agent, mode = mode, cwd = ctx.cwd, prompt = "x" }
      local ok_a, res = pcall(delegation.authorize, o, ctx)
      return ok_a and table.concat(asked, ",") or tostring(res), o
    end
    -- Without a page nobody could answer: a worker is never told to ask.
    eq(worker.can_ask(worker.profile("claude"), { mode = "edit" }), false)
    eq(try("aranha", "edit", {}), "cmd")
    worker.interactive = true
    for name, want in pairs({ claude = true, pi = true, aranha = true, codex = false, opencode = false, mute = false }) do
      eq(worker.can_ask(worker.profile(name), { mode = "edit" }), want)
    end
    eq(worker.can_ask(worker.profile("claude"), { mode = "read" }), false)
    eq(worker.can_ask(worker.profile("aranha"), { mode = "read" }), true)
    eq(worker.can_ask(worker.profile("claude"), { mode = "edit", acp = true }), false)
    -- No level of their own: as the conversation, whose level answers the question.
    local q, o = try("aranha", "edit", { approval_mode = "ask" })
    eq(q, "edit"); eq(o.level, "edits")
    q, o = try("aranha", "edit", { approval_mode = "commands" })
    eq(q, "edit"); eq(o.level, "commands")
    -- One of their own: the conversation may only read and they edit, or the other way round.
    q, o = try("aranha", "edit", { approval_mode = "ask", worker_level = "edits" })
    eq(q, ""); eq(o.level, "edits")
    eq(try("codex", "edit", { approval_mode = "ask", worker_level = "edits" }), "worker") -- runs commands and cannot ask
    eq(try("mute", "edit", { worker_level = "edits" }), "worker")
    eq(try("codex", "edit", { worker_level = "commands" }), "")
    q, o = try("claude", "edit", { approval_mode = "full", worker_level = "ask" })
    eq(q, "worker"); eq(o.level, "edits")
    -- A bot that orchestrates: its workers edit, which its policy still gates.
    q, o = try("aranha", "edit", { policy = policy.BOT_ORCHESTRATOR })
    eq(q, "edit"); eq(o.level, "edits"); eq(o.policy.write_project, "allow"); eq(o.policy.run_command, "ask")
    eq(try("aranha", "edit", { policy = policy.merge(policy.BOT_ORCHESTRATOR, { delegate_edit = "allow" }) }), "")
    eq(try("aranha", "edit", { worker_level = "commands", policy = policy.merge(policy.BOT_ORCHESTRATOR, { delegate_edit = "allow" }) }), "cmd")
    q, o = try("aranha", "edit", { worker_level = "full", policy = policy.merge(policy.BOT_ORCHESTRATOR, { delegate_command = "deny" }) })
    eq(o.policy.run_command, "deny")
    assert(try("aranha", "edit", { worker_level = "full", policy = { delegate_edit = "deny" } }):find("policy denies delegate_edit", 1, true))
    -- The mode when the model names none.
    local function mode(pol) return delegation.plan({ agent = "opencode", prompt = "x" }, { cwd = core.cwd(), policy = pol }).mode end
    eq(mode(nil), "read"); eq(mode(policy.preset("edits")), "read"); eq(mode(policy.BOT_ORCHESTRATOR), "edit")
    eq(mode(policy.merge(policy.BOT_ORCHESTRATOR, { delegate_edit = "deny" })), "read")
    -- Preferences.
    for _, bad in ipairs({ "all", 3 }) do throws("invalid workers.approval_mode", prefs.save, { workers = { approval_mode = bad } }) end
    throws("invalid workers.max_steps", prefs.save, { workers = { max_steps = 1001 } })
    local w = prefs.save({ workers = { approval_mode = "commands", max_steps = 0 } }).workers
    eq(w.approval_mode, "commands"); eq(w.max_steps, 0)
    local cmd = worker.profile("aranha").command({ mode = "edit", prompt = "x", ask = "edits" })
    eq(table.concat(cmd.argv, " ", 2), "ask --json --approvals --edit --max-steps 0")
    eq(cmd.stdin, '{"prompt":"x"}\n'); eq(cmd.approvals, true)
    eq(prefs.save({ workers = { approval_mode = "", max_steps = "" } }).workers.max_steps, nil)
  end, debug.traceback)
  worker.interactive, config.dir = false, orig_dir
  for n, p in pairs(saved) do if p then worker.register(n, p) end end
  local removed = false
  for _ = 1, 5 do
    local cmd
    if util.is_windows then cmd = "rmdir /s /q " .. tmp:gsub("/", "\\") else cmd = "rm -rf " .. tmp end
    local status = os.execute(cmd)
    if status then removed = true break end
  end
  if not removed then error(err, 0) end
end)

if not util.is_windows then
test("workers: waiting for the user counts for no time limit", function()
  local worker = require("teia.worker")
  local a = { read = function(line) return line == "ask" and { id = 1, kind = "cmd", question = "run it?" } or nil end,
    answer = function(_, allow) return tostring(allow) .. "\n" end }
  worker.configure("asker", { approvals = a, on_line = function(line, r) r.text = line end, command = function(o)
    return { argv = { "sh", "-c", "echo ask; read x; echo got $x; " .. o.prompt }, stdin = "", approvals = o.ask and true or nil }
  end })
  worker.interactive = true
  local ok, err = xpcall(function()
    -- The wait is timed from the question: on a busy machine it may take long to come.
    local function start(prompt, timeout, idle, hold)
      local told, asked
      local w = worker.spawn("asker", { mode = "edit", prompt = prompt, timeout = timeout, idle_timeout = idle,
        on_ask = function(_, q) told, asked = q, core.hrtime() end })
      for _ = 1, 1000 do if asked or w.result then break end teia.sleep(0.02) end
      eq(told, "run it?")
      eq(w:wait(hold), nil); eq(w:silence(), nil); eq(#w.questions, 1)
      return w, asked
    end
    local spawned = core.hrtime()
    local w, asked = start("true", 2, 1.5, 2.2)
    eq(w:answer(99, true), false)
    local held = (core.hrtime() - asked) / 1000
    eq(w:answer(1, true), true)
    local most = (core.hrtime() - spawned) / 1000
    eq(w:answer(1, true), false)
    local r = w:wait(); eq(r.status, "succeeded"); eq(r.text, "got true")
    -- Told apart from the time it worked.
    assert(r.waited >= held and r.waited <= most and r.waited < r.duration, ("%s of %s, held %s"):format(r.waited, r.duration, held))
    local waited_ms = require("teia.store").query("SELECT waited_ms FROM tasks WHERE id = ?", w.id)[1].waited_ms
    assert(math.abs(waited_ms - r.waited * 1000) <= 1, waited_ms)
    w = start("sleep 30", 20, 1.5, 1.7); w:answer(1, false)
    r = w:wait(); eq(r.status, "idle_timeout"); eq(r.error, "stopped by teia: idle_timeout"); eq(r.text, "got false")
    w = start("true", 20, 20, 0); w:cancel("enough")
    r = w:wait(); eq(r.status, "cancelled"); eq(r.error, "enough"); eq(#w.questions, 0)
  end, debug.traceback)
  worker.interactive = false
  if not ok then error(err, 0) end
end)
end

test("aranha: a worker without a model, and no worker inside a worker", function()
  local worker, config = require("teia.worker"), require("teia.config")
  local delegation, saved = require("teia.delegation"), {}
  for _, n in ipairs(worker.names()) do saved[n] = worker.profile(n) end
  local orig_model, orig_getenv = config.model, os.getenv
  worker.configure("aranha", config.agents().aranha)
  local ok, err = xpcall(function()
    local ctx = { cwd = core.cwd(), model = "ollama/chat-model" }
    local function plan(t) t.agent, t.prompt = "aranha", "x"; return delegation.plan(t, ctx).model end
    config.model = function() error("choose a model", 0) end
    eq(plan({}), "ollama/chat-model"); eq(plan({ model = "ollama/other" }), "ollama/other")
    config.model = function() return {} end
    eq(plan({}), nil)
    local cmd = worker.profile("aranha").command({ mode = "read", prompt = "x" })
    eq(cmd.env.TEIA_ARANHA_WORKER, "1")
    os.getenv = function(k) if k == "TEIA_ARANHA_WORKER" then return "1" end return orig_getenv(k) end
    for _, a in ipairs(worker.available()) do assert(a.name ~= "aranha") end
    throws("do the work yourself", delegation.plan, { agent = "aranha", prompt = "x" }, ctx)
  end, debug.traceback)
  config.model, os.getenv = orig_model, orig_getenv
  worker.reload(saved)
  if not ok then error(err, 0) end
end)

test("delegation: choosers are a named registry ordered by priority", function()
  local delegation = require("teia.delegation")
  local ctx = { cwd = core.cwd(), by_user = true }
  local low = "test-chooser-low-" .. util.random_hex()
  local high = "test-chooser-high-" .. util.random_hex()
  local solo = "test-chooser-solo-" .. util.random_hex()
  local function copy(tasks, picked)
    local out = {}
    for i, t in ipairs(tasks) do
      local x = {}
      for k, v in pairs(t) do x[k] = v end
      x.picked = picked
      out[i] = x
    end
    return out
  end
  local ok, err = xpcall(function()
    delegation.register_chooser(high, { priority = 20,
      kinds = function() return { { name = "high" } } end,
      choose = function(tasks) return copy(tasks, "high") end })
    delegation.register_chooser(low, { priority = 10,
      active = function() return true end,
      kinds = function() return { { name = "low" } } end,
      choose = function(tasks) return copy(tasks, "low") end })
    eq(delegation.active_chooser(ctx, true), low)
    eq(delegation.kinds(ctx)[1].name, "low")
    eq(delegation.requests({ { prompt = "x" } }, ctx)[1].picked, "low")
    -- The other chooser takes over when the first one is not active.
    delegation.unregister_chooser(low)
    delegation.register_chooser(low, { priority = 10, active = function() return false end,
      kinds = function() return { { name = "low" } } end,
      choose = function(tasks) return copy(tasks, "low") end })
    eq(delegation.active_chooser(ctx, true), high)
    eq(delegation.kinds(ctx)[1].name, "high")
    eq(delegation.requests({ { prompt = "x" } }, ctx)[1].picked, "high")
    -- A chooser that cannot be read propagates in strict mode and is skipped otherwise.
    delegation.unregister_chooser(low)
    delegation.register_chooser(low, { priority = 10, active = function() error("broken chooser", 0) end,
      kinds = function() return { { name = "broken" } } end,
      choose = function() error("should not choose", 0) end })
    throws("broken chooser", delegation.requests, { { prompt = "x" } }, ctx)
    eq(delegation.kinds(ctx)[1].name, "high")
    eq(delegation.active_chooser(ctx, false), high)
    -- A kinds that cannot be read becomes nil.
    delegation.unregister_chooser(low)
    delegation.register_chooser(low, { priority = 10, active = function() return true end,
      kinds = function() error("broken kinds", 0) end,
      choose = function(tasks) return tasks end })
    eq(delegation.kinds(ctx), nil)
    -- unregister removes, and with none active requests passes through.
    eq(delegation.unregister_chooser(low), true)
    eq(delegation.unregister_chooser(high), true)
    eq(delegation.unregister_chooser(low), false)
    local tasks = { { prompt = "x" } }
    eq(delegation.requests(tasks, ctx), tasks)
    eq(delegation.kinds(ctx), nil)
    eq(delegation.active_chooser(ctx, true), nil)
    -- active defaults to kinds.
    local calls = 0
    delegation.register_chooser(solo, {
      kinds = function() calls = calls + 1; return { { name = "solo" } } end,
      choose = function(tasks) return tasks end })
    eq(delegation.active_chooser(ctx, true), solo)
    eq(calls, 1)
    eq(delegation.kinds(ctx)[1].name, "solo")
    eq(calls, 3)
    eq(delegation.unregister_chooser(solo), true)
  end, debug.traceback)
  delegation.unregister_chooser(low); delegation.unregister_chooser(high); delegation.unregister_chooser(solo)
  if not ok then error(err, 0) end
end)

test("model filter: wrong kinds go back to the model, and what cannot be read refuses", function()
  require("teia.service.model_filter")
  local store, delegation, Turn = require("teia.store"), require("teia.delegation"), require("teia.turn")
  local extensions, worker = require("teia.service.extensions"), require("teia.worker")
  local saved = {}
  for _, n in ipairs(worker.names()) do saved[n] = worker.profile(n) end
  worker.register("mf-agent", { command = function() return { argv = { "true" } } end })
  local orig_getenv = os.getenv
  local ok, err = xpcall(function()
    local ws = store.create_workspace("mf-ws")
    local chat = store.create_chat(core.cwd(), "m", ws)
    local options = { { agent = "mf-agent", model = "big" } }
    local f = extensions.create(ws, { type = "model-filter", parent_key = "chat:" .. chat,
      settings = { types = { { name = "A", options = options }, { name = "B", options = options } } } })
    local forms = 0
    local ctx = { cwd = core.cwd(), chat = chat, turn = Turn.new(), notify = function() end, approve = function(_, o)
      forms = forms + 1
      eq(o.form.view.tasks[1].kind, "B")
      return o.form.read({ { kind = "B", agent = "mf-agent", model = "big" } })
    end }
    local kind = "zzz"
    local function ask() return delegation.requests({ { prompt = "x", kind = kind, agent = "other" } }, ctx) end
    for _ = 1, 4 do throws('no kind "zzz"', ask); throws('"A"; "B"', ask) end
    eq(forms, 0)
    kind = "b"
    local t = ask()[1]
    eq(forms, 1); eq(t.agent, "mf-agent"); eq(t.model, "big")

    -- The gate looks at the plan again, and its workers start no others.
    local o = delegation.plan(t, ctx)
    eq(delegation.authorize(o, ctx), true); eq(o.alone, true)
    o.model = "other"
    throws("does not list mf%-agent with other", delegation.authorize, o, ctx)
    local cmd = require("teia.agents.aranha").command({ mode = "read", prompt = "x", alone = true })
    eq(cmd.env.TEIA_WORKER_ALONE, "1")
    os.getenv = function(k) if k == "TEIA_WORKER_ALONE" then return "1" end return orig_getenv(k) end
    throws("cannot start others", delegation.plan, { agent = "mf-agent", prompt = "x" }, ctx)
    os.getenv = orig_getenv

    -- A rule that broke is not a rule that is off.
    store.update_block(f.id, "extension", "F", nil, "{broken")
    throws("cannot be read", ask); throws("cannot be read", delegation.authorize, o, ctx)
    eq(delegation.kinds(ctx), nil)
    store.delete_chat(chat)
    eq(store.block(f.id).parent_key, "workspace:" .. ws)
  end, debug.traceback)
  os.getenv = orig_getenv
  worker.reload(saved)
  if not ok then error(err, 0) end
end)

test("model filter: a kind accepts more than three options and always points to the right one", function()
  require("teia.service.model_filter")
  local store, delegation, Turn = require("teia.store"), require("teia.delegation"), require("teia.turn")
  local extensions, worker = require("teia.service.extensions"), require("teia.worker")
  local saved = {}
  for _, n in ipairs(worker.names()) do saved[n] = worker.profile(n) end
  worker.register("mf-agent", { command = function() return { argv = { "true" } } end })
  local ok, err = xpcall(function()
    local ws = store.create_workspace("mf-many-ws")
    local chat = store.create_chat(core.cwd(), "m", ws)
    local options = {}
    for i = 1, 5 do options[i] = { agent = "mf-agent", model = "m" .. i } end
    local f = extensions.create(ws, { type = "model-filter", parent_key = "chat:" .. chat,
      settings = { types = { { name = "Plan", when = "planning", options = options, always = 4 } } } })
    local got = extensions.get(f.id, "model-filter")
    eq(#got.settings.types[1].options, 5)
    for i = 1, 5 do eq(got.settings.types[1].options[i].model, "m" .. i) end
    eq(got.settings.types[1].always, 4)

    local forms = 0
    local ctx = { cwd = core.cwd(), chat = chat, turn = Turn.new(), notify = function() end,
      approve = function() forms = forms + 1 end }
    local t = delegation.requests({ { prompt = "x", kind = "Plan" } }, ctx)[1]
    eq(forms, 0); eq(t.agent, "mf-agent"); eq(t.model, "m4")
    store.delete_chat(chat)
  end, debug.traceback)
  worker.reload(saved)
  if not ok then error(err, 0) end
end)

test("workers: the effort of a request and of an option of the model filter", function()
  require("teia.service.model_filter")
  local store, delegation, Turn = require("teia.store"), require("teia.delegation"), require("teia.turn")
  local extensions, worker = require("teia.service.extensions"), require("teia.worker")
  local saved = {}
  for _, n in ipairs(worker.names()) do saved[n] = worker.profile(n) end
  local function agent(name, efforts)
    worker.register(name, { efforts = efforts, effort_in_model = function(m) return m:match(":(%l+)$") end,
      on_line = function(line, r) r.text, r.session_id = line, "s1" end,
      command = function(o) return { argv = { "sh", "-c", "echo got ${0}", o.effort or "none" } } end })
  end
  agent("ef-agent", function()
    return { big = { levels = { "low", "high" } }, none = { levels = {} }, ["*"] = { levels = { "low", "medium", "high" } } }
  end)
  agent("ef-late", function() return { ["*"] = { levels = {} } } end) -- its levels were not told yet
  agent("ef-plain")
  local ok, err = xpcall(function()
    local notes, asked = {}, {}
    local ctx = { cwd = core.cwd(), turn = Turn.new(), notify = function(s) notes[#notes + 1] = s end,
      approve = function(q) asked[#asked + 1] = q; return true end }
    local function plan(t) t.prompt = "x"; t.agent = t.agent or "ef-agent"; return delegation.plan(t, ctx) end
    eq(plan({ model = "big", effort = "high" }).effort, "high")
    local o = plan({ model = "big", effort = "medium", mode = "edit" }) -- the closest below
    eq(o.effort, "low"); eq(o.effort_note, "big has no effort medium: using low")
    delegation.authorize(o, ctx); assert(asked[1]:find("Allow ef-agent (effort low) to edit", 1, true), asked[1])
    local w = delegation.start(o, ctx); w:wait()
    eq(w.result.text, "got low"); eq(w.result.effort, "low"); assert(notes[1]:find("using low", 1, true), notes[1])
    o = plan({ model = "none", effort = "high" }); eq(o.effort, nil); assert(o.effort_note:find("it has no levels", 1, true))
    o = plan({ model = "m:low", effort = "high" }); eq(o.effort, nil); assert(o.effort_note:find("the name of the model sets it", 1, true))
    throws("ef%-plain has no reasoning effort", plan, { agent = "ef-plain", effort = "high" })
    throws("invalid effort", plan, { effort = "very high" })
    eq(plan({ continue_task = w.id }).effort, "low") -- a session goes on with its own
    eq(plan({ continue_task = w.id, effort = "high" }).effort, "high")
    eq(plan({ continue_task = w.id, model = "other" }).effort, nil)

    local ws = store.create_workspace("ef-ws")
    local chat, bot = store.create_chat(core.cwd(), "m", ws), store.create_bot(ws, "Ef", "ef-bot")
    local function opt(effort, model, name) return { agent = name or "ef-agent", model = model or "big", effort = effort } end
    local function rule(...) return { types = { { name = "A", options = { ... } } } } end
    local f = extensions.create(ws, { type = "model-filter", parent_key = "chat:" .. chat, settings = rule(opt("low"), opt("high"), opt(), opt("max", "", "ef-late")) })
    local got = extensions.get(f.id, "model-filter").settings.types[1].options
    eq(#got, 4); eq(got[1].effort, "low"); eq(got[3].effort, nil); eq(got[4].effort, "max")
    for want, bad in pairs({ ["big has no effort medium; it takes low, high"] = opt("medium"), ["none has no levels"] = opt("low", "none"),
      ["already sets its effort"] = opt("low", "m:high"), ["no reasoning effort to choose"] = opt("low", "", "ef-plain") }) do
      local done, e = pcall(extensions.update, f.id, { settings = rule(bad) })
      eq(done, false); assert(e.message:find(want, 1, true), e.message)
    end
    eq(pcall(extensions.update, f.id, { settings = rule(opt("low"), opt("low")) }), false)

    ctx.chat = chat
    local pick
    ctx.approve = function(_, q) return q.form.read({ pick }) end
    local function choose() return delegation.requests({ { prompt = "x", kind = "A", effort = "medium" } }, ctx)[1] end
    pick = { kind = "A", agent = "ef-agent", model = "big", effort = "high", always = true }
    eq(choose().effort, "high")
    eq(extensions.get(f.id, "model-filter").settings.types[1].always, 2) -- that one, and not the first of the same model
    ctx.approve = function() error("not asked") end
    local t = choose(); eq(t.effort, "high")
    o = delegation.plan(t, ctx); eq(delegation.authorize(o, ctx), true)
    extensions.update(f.id, { settings = rule(opt("low")) })
    throws("does not list ef%-agent with big at effort high", delegation.authorize, o, ctx)
    ctx.approve = function(_, q) return q.form.read({ pick }) end
    pick = { kind = "A", agent = "ef-agent", model = "big", effort = "high" }
    eq(pcall(choose), false) -- not in the list
    -- An option without an effort, as the old ones, follows Settings whatever the model asked for.
    extensions.update(f.id, { settings = rule(opt()) })
    pick = { kind = "A", agent = "ef-agent", model = "big" }; eq(choose().effort, nil)

    -- With a filter of the bot too: one of its options without an effort allows any, one with an effort only that.
    ctx.bot = store.bot(bot)
    local own = extensions.create(ws, { type = "model-filter", parent_key = "bot:" .. bot, settings = rule(opt()) })
    extensions.update(f.id, { settings = rule(opt("low"), opt("high"), opt()) })
    eq(#delegation.kinds(ctx)[1].options, 3)
    extensions.update(own.id, { settings = rule(opt("high")) })
    eq(#delegation.kinds(ctx)[1].options, 1); eq(delegation.kinds(ctx)[1].options[1].effort, "high")
    store.delete_chat(chat)
  end, debug.traceback)
  worker.reload(saved)
  if not ok then error(err, 0) end
end)

test("worker picker: settings, defaults, describe and chat writes", function()
  require("teia.service.worker_pick")
  local extensions, worker, util = require("teia.service.extensions"), require("teia.worker"), require("teia.util")
  local saved = {}
  for _, n in ipairs(worker.names()) do saved[n] = worker.profile(n) end
  worker.register("wp-agent", {
    efforts = function() return { big = { levels = { "low", "high" } }, ["*"] = { levels = { "low", "medium", "high" } } } end,
    command = function() return { argv = { "true" } } end,
  })
  worker.register("wp-plain", { command = function() return { argv = { "true" } } end })
  local ok, err = xpcall(function()
    local spec = extensions.spec("worker-pick")
    assert(spec and spec.title == "Worker picker" and spec.builtin == true and spec.hook == "delegate" and spec.workspace == true and spec.tool_write, "registered")
    local d = spec.defaults()
    eq(#d.types, 6)
    local names = {}
    for i, k in ipairs(d.types) do names[i] = k.name; assert(k.when and k.when ~= "", k.when) end
    eq(table.concat(names, "|"), "Planning|Research|Simple change|Complex change|Test|Plan revision")
    eq(#spec.check(d).types, 6)

    throws("two kinds", spec.check, { types = { { name = "Simple change" }, { name = " simple_change " } } })
    throws("needs a name", spec.check, { types = { { name = " " } } })
    local many = {}
    for i = 1, 13 do many[i] = { name = "K" .. i } end
    throws("up to 12", spec.check, { types = many })
    throws("unknown agent", spec.check, { types = { { name = "Plan", always = { agent = "nope", model = "" } } } })
    throws("does not support ACP", spec.check, { types = { { name = "Plan", always = { agent = "wp-agent", model = "", acp = true } } } })
    throws("has no effort banana", spec.check, { types = { { name = "Plan", always = { agent = "wp-agent", model = "big", effort = "banana" } } } })
    local good = spec.check({ types = { { name = "Plan", when = "planning", always = { agent = "wp-agent", model = "big", effort = "low", acp = false } } } })
    eq(good.types[1].always.agent, "wp-agent"); eq(good.types[1].always.model, "big")
    eq(good.types[1].always.effort, "low"); eq(good.types[1].always.acp, false)

    local desc = spec.describe(good)
    assert(desc:find("Kinds (1)", 1, true) and desc:find("1. Plan", 1, true) and desc:find("when: planning", 1, true), desc)
    assert(desc:find("start: ALWAYS wp-agent · big · low · CLI", 1, true), desc)
    assert(spec.describe(d):find("start: ask every time", 1, true))
    throws("skips the question", spec.tool_write.check, { types = { { name = "Plan", always = { agent = "wp-agent", model = "" } } } })
    eq(spec.tool_write.check(d).types[1].name, "Planning")

    local note = spec.change_note(good, { types = { { name = "Plan", when = "planning" } } })
    assert(note and note:find('clears "always" on: Plan (wp-agent', 1, true), note)
    eq(spec.change_note(good, good), nil)

    -- Saving new settings through the extension layer clears always too.
    local store = require("teia.store")
    local ws = store.create_workspace("wp-settings-" .. util.random_hex())
    local b = extensions.create(ws, { type = "worker-pick", parent_key = "all:" .. ws, settings = good })
    eq(extensions.get(b.id, "worker-pick").settings.types[1].always.agent, "wp-agent")
    extensions.update(b.id, { settings = { types = { { name = "Plan", when = "planning" } } } })
    eq(extensions.get(b.id, "worker-pick").settings.types[1].always, nil)
  end, debug.traceback)
  worker.reload(saved)
  if not ok then error(err, 0) end
end)

test("worker picker: kinds, strict reads, ACP states and suggestions", function()
  require("teia.service.worker_pick")
  local store, delegation, Turn = require("teia.store"), require("teia.delegation"), require("teia.turn")
  local extensions, worker, util = require("teia.service.extensions"), require("teia.worker"), require("teia.util")
  local saved = {}
  for _, n in ipairs(worker.names()) do saved[n] = worker.profile(n) end
  worker.register("wp-cli", {
    efforts = function() return { ["*"] = { levels = { "low", "high" } } } end,
    command = function() return { argv = { "true" } } end,
  })
  worker.register("wp-acp", {
    acp = { "wp-acp", "acp" },
    efforts = function() return { ["*"] = { levels = { "low", "high" } } } end,
    command = function() return { argv = { "true" } } end,
  })
  local ok, err = xpcall(function()
    store.set_setting("worker-pick-recent", "")
    local ws = store.create_workspace("wp-kinds-" .. util.random_hex())
    local chat = store.create_chat(core.cwd(), "m", ws)
    local ext = extensions.create(ws, { type = "worker-pick", parent_key = "chat:" .. chat,
      settings = { types = { { name = "Plan", when = "plans" }, { name = "Build", when = "builds" } } } })
    local forms = 0
    local ctx = { cwd = core.cwd(), chat = chat, turn = Turn.new(), notify = function() end, approve = function() forms = forms + 1 end }
    local function ask(task) return delegation.requests({ task }, ctx) end
    for _ = 1, 2 do
      throws("does not say its kind", ask, { prompt = "x" })
      throws('there is no kind "zzz"', ask, { prompt = "x", kind = "zzz" })
      throws('"Plan" %(plans%); "Build" %(builds%)', ask, { prompt = "x", kind = "zzz" })
    end
    eq(forms, 0)
    local ks = delegation.kinds(ctx)
    eq(#ks, 2); eq(ks[1].name, "Plan"); eq(ks[1].when, "plans"); eq(ks[2].name, "Build")

    -- A bad suggestion still opens the question; the user picks from available agents.
    local seen
    ctx.approve = function(_, q)
      forms = forms + 1; seen = q.form.view
      return q.form.read({ { kind = "Plan", agent = "wp-cli", model = "" } })
    end
    local t = ask({ prompt = "x", kind = "plan", agent = "arana" })[1]
    eq(forms, 1); eq(t.agent, "wp-cli")
    eq(seen.type, "worker-pick")
    eq(seen.tasks[1].suggestion.agent, "arana"); eq(seen.tasks[1].suggestion.valid, false)
    assert(seen.tasks[1].suggestion.note and seen.tasks[1].suggestion.note ~= "", "suggestion note")
    local agents = {}
    for _, a in ipairs(seen.agents) do agents[a.name] = a end
    eq(agents["wp-cli"].acp, false); eq(agents["wp-acp"].acp, true)
    assert(type(agents["wp-cli"].model) == "string", "default model")

    -- Capture the read function to try bad answers directly.
    local read_fn, view
    ctx.approve = function(_, q) read_fn, view = q.form.read, q.form.view; error("captured", 0) end
    pcall(ask, { prompt = "x", kind = "Plan" })
    assert(read_fn, "captured the form")
    local function bad(pick, pat)
      local fine, e = pcall(read_fn, { pick })
      eq(fine, false)
      assert(type(e) == "table" and e.status == 400 or tostring(e):find("400"), tostring(e))
      if pat then assert(tostring(e):find(pat), tostring(e)) end
    end
    bad({ kind = "Plan", agent = "nope" }, "not an available agent")
    bad({ kind = "Plan", agent = "wp-cli", acp = true }, "does not support ACP")
    bad({ kind = "Plan", agent = "wp-cli", acp = "yes" }, "acp must be true or false")
    bad({ kind = "Nope", agent = "wp-cli" }, "kind")

    -- ACP in three states.
    ctx.approve = function(_, q) return q.form.read({ { kind = "Plan", agent = "wp-acp", model = "m", acp = true } }) end
    t = ask({ prompt = "x", kind = "Plan", model = "m" })[1]
    eq(t.acp, true); eq(delegation.plan(t, ctx).acp, true)
    ctx.approve = function(_, q) return q.form.read({ { kind = "Plan", agent = "wp-cli", model = "m", acp = false } }) end
    t = ask({ prompt = "x", kind = "Plan", model = "m", acp = true })[1]
    eq(t.acp, false); eq(delegation.plan(t, ctx).acp, false)
    ctx.approve = function(_, q) return q.form.read({ { kind = "Plan", agent = "wp-acp", model = "m" } }) end
    t = ask({ prompt = "x", kind = "Plan", model = "m", acp = true })[1]
    eq(t.acp, true)
    ctx.approve = function(_, q) return q.form.read({ { kind = "Plan", agent = "wp-cli", model = "m" } }) end
    t = ask({ prompt = "x", kind = "Plan", model = "m" })[1]
    eq(t.acp, nil)

    -- An invalid field of the task is told before asking.
    local before = forms
    ctx.approve = function() forms = forms + 1 end
    throws("task 1: mode must be", ask, { prompt = "x", kind = "Plan", mode = "bogus" })
    throws("task 1: prompt is required", ask, { prompt = "", kind = "Plan" })
    eq(forms, before)
    store.delete_chat(chat)
  end, debug.traceback)
  store.set_setting("worker-pick-recent", "")
  worker.reload(saved)
  if not ok then error(err, 0) end
end)

test("worker picker: always, recent choices, filtering and precedence", function()
  require("teia.service.worker_pick")
  require("teia.service.model_filter")
  local store, delegation, Turn = require("teia.store"), require("teia.delegation"), require("teia.turn")
  local extensions, worker, util = require("teia.service.extensions"), require("teia.worker"), require("teia.util")
  local saved = {}
  for _, n in ipairs(worker.names()) do saved[n] = worker.profile(n) end
  worker.register("wp-cli", {
    efforts = function() return { ["*"] = { levels = { "low", "high" } } } end,
    command = function() return { argv = { "true" } } end,
  })
  worker.register("wp-other", { command = function() return { argv = { "true" } } end })
  worker.register("wp-gone", { bin = "teia-no-such-binary-for-worker-pick", command = function() return { argv = { "true" } } end })
  local ok, err = xpcall(function()
    store.set_setting("worker-pick-recent", "")
    local ws = store.create_workspace("wp-always-" .. util.random_hex())
    local bot = store.create_bot(ws, "WP Bot", "wp-bot-" .. util.random_hex())
    local chat = store.create_chat(core.cwd(), "m", ws)
    local ext = extensions.create(ws, { type = "worker-pick", parent_key = "chat:" .. chat,
      settings = { types = { { name = "Plan", when = "plans", always = { agent = "wp-cli", model = "big" } } } } })
    local asked = 0
    local ctx = { cwd = core.cwd(), chat = chat, turn = Turn.new(), notify = function() end, approve = function() asked = asked + 1; error("not asked") end }
    local t = delegation.requests({ { prompt = "x", kind = "Plan" } }, ctx)[1]
    eq(asked, 0); eq(t.agent, "wp-cli"); eq(t.model, "big")
    local o = delegation.plan(t, ctx)
    eq(delegation.authorize(o, ctx), true); eq(o.alone, true)
    throws("not an available agent", delegation.authorize, { agent = "wp-gone", mode = "read", cwd = core.cwd(), prompt = "x" }, ctx)

    -- Always pointing to an unavailable agent falls back to asking.
    extensions.update(ext.id, { settings = { types = { { name = "Plan", when = "plans", always = { agent = "wp-gone", model = "" } } } } })
    ctx.approve = function(_, q) asked = asked + 1; return q.form.read({ { kind = "Plan", agent = "wp-cli", model = "small" } }) end
    t = delegation.requests({ { prompt = "x", kind = "Plan" } }, ctx)[1]
    eq(asked, 1); eq(t.agent, "wp-cli"); eq(t.model, "small")

    -- A recent failure of the combination also falls back to asking.
    extensions.update(ext.id, { settings = { types = { { name = "Plan", when = "plans", always = { agent = "wp-cli", model = "big" } } } } })
    local failed_id = store.create_task({ agent = "wp-cli", model = "big", mode = "read", cwd = core.cwd(), prompt = "failed" })
    store.query("UPDATE tasks SET status = 'failed' WHERE id = ?", failed_id)
    ctx.approve = function(_, q) asked = asked + 1; return q.form.read({ { kind = "Plan", agent = "wp-other", model = "" } }) end
    t = delegation.requests({ { prompt = "x", kind = "Plan" } }, ctx)[1]
    eq(asked, 2); eq(t.agent, "wp-other")

    -- Read with always=true remembers; always=false clears; recent choices are stored and capped.
    local ok_id = store.create_task({ agent = "wp-cli", model = "big", mode = "read", cwd = core.cwd(), prompt = "ok" })
    store.query("UPDATE tasks SET status = 'succeeded' WHERE id = ?", ok_id)
    store.set_setting("worker-pick-recent", "")
    extensions.update(ext.id, { settings = { types = { { name = "Plan", when = "plans" } } } })
    local function pick_always(pick, want) return function(_, q) local p = {}; for k, v in pairs(pick) do p[k] = v end; p.always = want; return q.form.read({ p }) end end
    ctx.approve = pick_always({ kind = "Plan", agent = "wp-cli", model = "big", effort = "low" }, true)
    delegation.requests({ { prompt = "x", kind = "Plan" } }, ctx)
    local got = extensions.get(ext.id, "worker-pick").settings.types[1].always
    eq(got.agent, "wp-cli"); eq(got.model, "big"); eq(got.effort, "low")
    local rec = core.json_decode(store.setting("worker-pick-recent")).by_kind["plan"]
    eq(#rec, 1); eq(rec[1].agent, "wp-cli"); eq(rec[1].model, "big"); eq(rec[1].effort, "low"); eq(rec[1].uses, 1)
    -- Now always answers without asking; asking again with the same pick increments the same recent entry.
    ctx.approve = function() error("not asked") end
    t = delegation.requests({ { prompt = "x", kind = "Plan" } }, ctx)[1]
    eq(t.agent, "wp-cli"); eq(t.effort, "low")
    extensions.update(ext.id, { settings = { types = { { name = "Plan", when = "plans" } } } })
    ctx.approve = function(_, q) return q.form.read({ { kind = "Plan", agent = "wp-cli", model = "big", effort = "low" } }) end
    delegation.requests({ { prompt = "x", kind = "Plan" } }, ctx)
    rec = core.json_decode(store.setting("worker-pick-recent")).by_kind["plan"]
    eq(#rec, 1); eq(rec[1].uses, 2)
    extensions.update(ext.id, { settings = { types = { { name = "Plan", when = "plans", always = { agent = "wp-gone", model = "" } } } } })
    ctx.approve = function(_, q) return q.form.read({ { kind = "Plan", agent = "wp-cli", model = "big", effort = "low", always = false } }) end
    delegation.requests({ { prompt = "x", kind = "Plan" } }, ctx)
    eq(extensions.get(ext.id, "worker-pick").settings.types[1].always, nil)

    -- 8 choices per kind, newest first.
    store.set_setting("worker-pick-recent", "")
    for i = 1, 10 do
      ctx.approve = function(_, q) return q.form.read({ { kind = "Plan", agent = "wp-cli", model = "m" .. i } }) end
      delegation.requests({ { prompt = "x", kind = "Plan" } }, ctx)
    end
    rec = core.json_decode(store.setting("worker-pick-recent")).by_kind["plan"]
    eq(#rec, 8); eq(rec[1].model, "m10"); eq(rec[8].model, "m3")

    -- Recent view filters unavailable agents, unsupported ACP and bad efforts, and puts last_failed last.
    local bad_recent = {
      by_kind = {
        plan = {
          { agent = "wp-gone", model = "", effort = "", at = 5, uses = 1 },
          { agent = "wp-cli", model = "big", effort = "", acp = true, at = 4, uses = 1 },
          { agent = "wp-cli", model = "big", effort = "banana", at = 3, uses = 1 },
          { agent = "wp-cli", model = "fail", effort = "", at = 2, uses = 1 },
          { agent = "wp-cli", model = "ok", effort = "", at = 1, uses = 1 },
        },
      },
    }
    store.set_setting("worker-pick-recent", core.json_encode(bad_recent))
    local fail_id = store.create_task({ agent = "wp-cli", model = "fail", mode = "read", cwd = core.cwd(), prompt = "old" })
    store.query("UPDATE tasks SET status = 'timeout' WHERE id = ?", fail_id)
    local seen_view
    ctx.approve = function(_, q) seen_view = q.form.view; error("captured", 0) end
    pcall(delegation.requests, { { prompt = "x", kind = "Plan" } }, ctx)
    local recent = seen_view.kinds[1].recent
    eq(#recent, 2); eq(recent[1].model, "ok"); eq(recent[1].last_failed, false)
    eq(recent[2].model, "fail"); eq(recent[2].last_failed, true)

    -- Precedence: a model filter with options wins; off or without options, the worker picker takes over.
    local bot_row = store.bot(bot)
    ctx.chat, ctx.bot = chat, bot_row
    local mf = extensions.create(ws, { type = "model-filter", parent_key = "bot:" .. bot,
      settings = { types = { { name = "Mine", when = "mine", options = { { agent = "wp-other", model = "m" } } } } } })
    ctx.approve = function(_, q)
      seen_view = q.form.view
      if seen_view.type == "model-filter" then return q.form.read({ { kind = "Mine", agent = "wp-other", model = "m" } }) end
      return q.form.read({ { kind = "Plan", agent = "wp-cli", model = "" } })
    end
    t = delegation.requests({ { prompt = "x", kind = "mine" } }, ctx)[1]
    eq(seen_view.type, "model-filter"); eq(t.agent, "wp-other")
    eq(delegation.kinds(ctx)[1].name, "Mine")
    extensions.update(mf.id, { off = true })
    t = delegation.requests({ { prompt = "x", kind = "Plan" } }, ctx)[1]
    eq(seen_view.type, "worker-pick"); eq(t.agent, "wp-cli")
    eq(delegation.kinds(ctx)[1].name, "Plan")
    extensions.update(mf.id, { off = false, settings = { types = { { name = "Mine", when = "mine", options = {} } } } })
    t = delegation.requests({ { prompt = "x", kind = "Plan" } }, ctx)[1]
    eq(seen_view.type, "worker-pick"); eq(t.agent, "wp-cli")

    store.remove_bot(bot); store.delete_chat(chat)
  end, debug.traceback)
  store.set_setting("worker-pick-recent", "")
  worker.reload(saved)
  if not ok then error(err, 0) end
end)

test("agent: the prompt says that providers are not agents", function()
  local worker, config = require("teia.worker"), require("teia.config")
  local saved = {}
  for _, n in ipairs(worker.names()) do saved[n] = worker.profile(n) end
  worker.configure("aranha", config.agents().aranha)
  local ok, err = xpcall(function()
    with_auto(function(run)
      local line = "Providers are not agents"
      local _, _, system = run({ groups = { "all" } })
      assert(system:find(line, 1, true), system)
      _, _, system = run({ groups = { "search" } })
      assert(not system:find(line, 1, true), system)
      worker.reload(saved)
      worker.reload({})
      _, _, system = run({ groups = { "all" } })
      assert(not system:find(line, 1, true), system)
    end)
  end, debug.traceback)
  worker.reload(saved)
  if not ok then error(err, 0) end
end)

test("tools: feedback says what to do", function()
  local tools = require("teia.tools")
  require("teia.tools_code"); require("teia.tools_agents")
  local tmp = tmp_root .. "/teia-feedback-" .. util.random_hex()
  core.mkdir(tmp)
  local ctx = { cwd = tmp, turn = require("teia.turn").new(), notify = function() end, approve = function() return true end }
  local function call(name, args, c)
    return tools.call(name, teia.json.encode(args), c or ctx)
  end
  local ok, err = xpcall(function()
    local no = { cwd = tmp, turn = ctx.turn, approve = function() return false end }
    local r = call("write_file", { path = "a.json", content = "{}" }, no)
    eq(r, "error: the user did not authorize the write\nDo not repeat it; ask the user what to do instead.")

    assert(not call("write_file", { path = "a.json", content = "{}" }):find("warning", 1, true))
    eq(call("write_file", { path = "a.json", content = "{}" }), "no changes: a.json already has this content")
    r = call("write_file", { path = "a.json", content = "{" })
    assert(r:find("warning: a.json no longer parses: ", 1, true), r)
    assert(not call("write_file", { path = "a.json", content = "{ " }):find("warning", 1, true))
    r = call("write_file", { path = "new.json", content = "[1," })
    assert(r:find("warning: new.json does not parse: ", 1, true), r)
    for _, name in ipairs({ "tsconfig.base.json", ".vscode/settings.json", "new.lua", "notes.txt" }) do
      r = call("write_file", { path = name, content = "// { x +=" })
      assert(r:find("^created") and not r:find("warning", 1, true), r)
    end
    call("write_file", { path = "b.lua", content = "local x = 1\n" })
    r = call("edit_file", { path = "b.lua", old_text = "= 1", new_text = "=" })
    assert(r:find("^edited b.lua") and r:find("warning: b.lua no longer parses: ", 1, true)
      and r:find("@skills/lua/SKILL.md", 1, true), r)

    if not util.is_windows then
      eq(call("run_command", { command = "true" }), "exit 0\n(no output; the command succeeded)")
      eq(call("run_command", { command = "false" }), "exit 1\n(the command failed with no output)")
      r = call("run_command", { command = "teia-no-such-command" })
      assert(r:find("^exit 127 %(command not found: check the name or whether it is installed%)\n%[stderr%]"), r)
      util.write_file(tmp .. "/plain", "x")
      r = call("run_command", { command = "./plain" })
      assert(r:find("^exit 126 %(command not executable%)"), r)
      r = call("run_command", { command = "sleep 5", timeout = 0.2 })
      assert(r:find("^stopped: timeout after 0.2s; a larger timeout can be passed %(max 300%)"), r)
    end

    local seen
    tools.register({ name = "t_shape", access = "read", parameters = { list = { type = "array" }, map = { type = "object" } },
      run = function(a) seen = a; return "ok" end })
    eq(call("t_shape", { list = "[1,2]", map = ' {"a":1}' }), "ok"); eq(seen.list[2], 2); eq(seen.map.a, 1)
    for _, bad in ipairs({ { list = "nope" }, { list = '{"a":1}' }, { map = "[1]" }, { list = "[1" } }) do
      local out, done = call("t_shape", bad)
      eq(done, false); assert(out:find("must be of type", 1, true) and out:find("; valid arguments: list (array), map (object)", 1, true), out)
    end
    r = call("delegate", {})
    assert(r:find("valid arguments: tasks (array of {prompt (required), acp, agent, continue_task, cwd, effort, mode, model}, required)", 1, true), r)
  end, debug.traceback)
  tools.unregister("t_shape")
  for _, name in ipairs({ "a.json", "new.json", "tsconfig.base.json", ".vscode/settings.json", "new.lua", "notes.txt", "b.lua", "plain" }) do
    os.remove(tmp .. "/" .. name)
  end
  core.rmdir(tmp .. "/.vscode"); core.rmdir(tmp)
  if not ok then error(err, 0) end
end)

test("qr: the drawings of texts of several sizes", function()
  local qr = require("teia.web.qr")
  for n, size in pairs({ [17] = 21, [18] = 25, [106] = 37, [107] = 41, [230] = 53, [231] = 57, [321] = 61 }) do
    local rows = qr(("x"):rep(n))
    eq(#rows, size)
    for _, row in ipairs(rows) do assert(#row == size and not row:find("[^01]")) end
  end
  eq(pcall(qr, ("x"):rep(322)), false)
  -- Read back by a real QR reader when it was written.
  eq(table.concat(qr("https://note.tail1.ts.net/#phone=12345678"), "\n"), [[
11111110010000100111101111111
10000010110110111100001000001
10111010011100000011101011101
10111010110101011101001011101
10111010001010100011001011101
10000010101000110000101000001
11111110101010101010101111111
00000000000010100001000000000
11111011111011011100110101010
01101101110000100001111010001
01001110110111111000001110000
10101001111100010010111111010
00110010010101011110100001100
10010101001010100111101110001
10110011110001111100000011100
00011101010010111001110110010
01011010101011001111000101100
10101101010001100011011110101
10011111000110011110110100100
10010100110100011000000100010
10111111011100010100111110111
00000000100011001001100011111
11111110100001110011101011100
10000010010011001010100010000
10111010110010100100111110111
10111010100000001110000001111
10111010101110011011111111110
10000010111100101010111001010
11111110110100000101000100100]])
end)

test("workflows: schedule and pages", function()
  local extensions, workflows = require("teia.service.extensions"), require("teia.service.workflows")
  local bot = store.create_bot(1, "Flow", "flow-" .. util.random_hex())
  -- Of its own: from a directory inside a checkout, such as build/, the checkout would be a second place to work in.
  local dir = tmp_root .. "/teia-flow-" .. util.random_hex()
  assert(core.mkdir(dir))
  store.link_bot(bot, store.add_project(dir), true)
  local http, now, asked = core.http, core.now, {}
  core.http = function(o)
    asked[#asked + 1] = o.url
    if o.url:find("moved") then o.on_done(301) return { cancel = function() end } end
    o.on_data(o.url:find("big") and ("x"):rep(1024 * 1024 + 1) or "page \255")
    o.on_done(200)
    return { cancel = function() end }
  end
  local function last(id)
    for _ = 1, 200 do
      local r = workflows.view(id).run
      if r and r.status ~= "running" then return r end
      teia.sleep(0.02)
    end
    error("the workflow did not end")
  end
  local ok, err = pcall(function()
    local at = function(d, h, m) return os.time({ year = 2026, month = 3, day = d, hour = h, min = m }) * 1000 end -- the 2nd is a Monday
    local clock = at(6, 8, 0) -- Friday
    core.now = function() return clock end
    local b = extensions.create(1, { type = "workflow", parent_key = "bot:" .. bot, title = "Daily",
      body = 'return flow.step("s", function() return flow.fetch("https://www.example.com/" .. (flow.recall() or "a")) end)',
      settings = { sites = { "example.com" }, schedule = { at = "09:00", days = "weekdays" } } })
    local function runs() workflows.tick(); return #workflows.view(b.id).runs end
    eq(runs(), 0) -- the time that passed before it was saved does not count
    clock = at(6, 9, 1); eq(runs(), 1); local first = last(b.id); eq(first.started_by, "schedule")
    -- Scripts only run where there is isolation: elsewhere the schedule is the same and every run is refused.
    local isolated = not util.is_windows and not util.is_macos
    if isolated then
      eq(first.value, "page \239\191\189"); eq(asked[1], "https://www.example.com/a")
    else
      eq(first.status, "failed"); assert(first.error:find("isolation unavailable", 1, true), first.error); eq(#asked, 0)
    end
    eq(runs(), 1)
    clock = at(8, 12, 0); eq(runs(), 1) -- not on Sunday
    clock = at(11, 12, 0); eq(runs(), 2); last(b.id); eq(runs(), 2) -- the days teia was closed count as one
    extensions.update(b.id, { parent_key = "" })
    clock = at(12, 12, 0); eq(runs(), 2) -- off
    extensions.update(b.id, { parent_key = "bot:" .. bot }); eq(runs(), 2)
    extensions.update(b.id, { off = true }) -- by the user, keeping its bot
    clock = at(13, 12, 0); eq(runs(), 2)
    throws("turn the workflow on first", workflows.start, b.id)
    eq(extensions.get(b.id, "workflow").parent_key, "bot:" .. bot)
    extensions.update(b.id, { off = false }); eq(runs(), 2) -- what passed while it was off does not count
    if isolated then
      for path, why in pairs({ big = "larger than 1 MB", moved = "final address" }) do
        extensions.update(b.id, { body = ('flow.step("s", function() return flow.fetch("https://example.com/%s") end)'):format(path) })
        workflows.start(b.id)
        local r = last(b.id)
        eq(r.status, "failed"); assert(r.error:find(why, 1, true), r.error)
      end
      -- By itself, every worker is asked; by a click, only what always is.
      extensions.update(b.id, { body = 'return flow.step("s", function() return teia.spawn("sh", { prompt = "echo hi" }):wait().text end)' })
      workflows.start(b.id); local r = last(b.id); assert(r.value == "hi", r.error)
      for i, allow in ipairs({ true, false }) do
        clock = at(15 + i, 12, 0); workflows.tick()
        local run
        for _ = 1, 200 do
          run = workflows.active()[1]
          if run.asks[1] then break end
          teia.sleep(0.02)
        end
        assert(run.asks[1].question:find("began by itself", 1, true), run.asks[1].question)
        workflows.answer(run.id, { question = run.asks[1].id, allow = allow })
        eq(last(b.id).status, allow and "done" or "failed")
      end
    end
    require("teia.service.blocks").remove(b.id)
    eq(#store.query("SELECT 1 FROM workflow_runs WHERE block_id = ?", b.id), 0)
  end)
  core.http, core.now = http, now
  store.remove_bot(bot)
  rm_tree(dir)
  if not ok then error(type(err) == "table" and err.message or err, 0) end
end)

test("extension tools: visibility, refusals and approval", function()
  require("teia.service.extension_tools")
  require("teia.service.extensions_guide")
  require("teia.service.model_filter")
  require("teia.service.workflow_tools")
  local blocks = require("teia.service.blocks")
  local extensions = require("teia.service.extensions")
  local skills = require("teia.skills")
  local tools = require("teia.tools")
  local Turn = require("teia.turn")
  local worker = require("teia.worker")

  local saved = {}
  for _, n in ipairs(worker.names()) do saved[n] = worker.profile(n) end
  worker.register("ext-agent", { command = function() return { argv = { "true" } } end })

  local ws1 = store.create_workspace("ext-ws1-" .. util.random_hex())
  local ws2 = store.create_workspace("ext-ws2-" .. util.random_hex())
  local bot1 = store.create_bot(ws1, "ExtBot1", "ext-bot1-" .. util.random_hex())
  local bot2 = store.create_bot(ws1, "ExtBot2", "ext-bot2-" .. util.random_hex())
  local bot_chat1 = store.create_chat(core.cwd(), "m", ws1)
  local other_chat = store.create_chat(core.cwd(), "m", ws1)
  local proj_chat1 = store.create_chat(core.cwd(), "m", ws1)
  local ws2_chat = store.create_chat(core.cwd(), "m", ws2)

  local asked, answer, last_question, last_options = 0, "save", nil, nil
  local function make_ctx(extra)
    local c = { turn = Turn.new(), notify = function() end, approve = function(q, opts)
      asked = asked + 1
      last_question, last_options = q, opts
      return answer
    end }
    for k, v in pairs(extra or {}) do c[k] = v end
    return c
  end
  local bot_ctx = make_ctx({ bot = store.bot(bot1), chat = bot_chat1 })
  local proj_ctx = make_ctx({ chat = proj_chat1 })

  local function call(name, args, c)
    return tools.call(name, core.json_encode(args or {}), c or bot_ctx)
  end

  local ok, err = xpcall(function()
    local s_min = { types = { { name = "Plan", when = "when planning", options = {
      { agent = "ext-agent", model = "" },
      { agent = "ext-agent", model = "m1" },
    }, always = 2 } } }
    local f_bot1 = extensions.create(ws1, { type = "model-filter", parent_key = "bot:" .. bot1, title = "Bot1 Filter", settings = s_min })
    local f_bot2 = extensions.create(ws1, { type = "model-filter", parent_key = "bot:" .. bot2, title = "SECRET_BOT2_TITLE", settings = s_min })
    local f_other_chat = extensions.create(ws1, { type = "model-filter", parent_key = "chat:" .. other_chat, title = "SECRET_OTHER_CHAT_TITLE", settings = s_min })
    local f_off = extensions.create(ws1, { type = "model-filter", parent_key = "workspace:" .. ws1, title = "SECRET_OFF_TITLE", settings = s_min })
    local f_ws2 = extensions.create(ws2, { type = "model-filter", parent_key = "all:" .. ws2, title = "SECRET_WS2_TITLE", settings = s_min })

    -- 1. Visibility in bot chat and project chat
    local res, done = call("read_extension", {}, bot_ctx)
    eq(done, true)
    assert(res:find("#" .. f_bot1.id, 1, true) and res:find("Bot1 Filter", 1, true), res)
    for _, secret in ipairs({ "SECRET_BOT2_TITLE", "SECRET_OTHER_CHAT_TITLE", "SECRET_OFF_TITLE", "SECRET_WS2_TITLE" }) do
      eq(res:find(secret, 1, true), nil)
    end
    for _, hidden in ipairs({ f_bot2, f_other_chat, f_off, f_ws2 }) do
      local r, ok_r = call("read_extension", { id = hidden.id }, bot_ctx)
      eq(ok_r, false)
      assert(r:find("bot:" .. bot1, 1, true) and r:find("chat:" .. bot_chat1, 1, true) and r:find("all:" .. ws1, 1, true), r)
      eq(r:find("SECRET_", 1, true), nil)
    end

    local pres, pdone = call("read_extension", {}, proj_ctx)
    eq(pdone, true)
    eq(pres:find("Bot1 Filter", 1, true), nil)
    local pr_bot1, ok_pb1 = call("read_extension", { id = f_bot1.id }, proj_ctx)
    eq(ok_pb1, false)
    assert(pr_bot1:find("chat:" .. proj_chat1, 1, true) and pr_bot1:find("all:" .. ws1, 1, true), pr_bot1)
    eq(pr_bot1:find("Bot1 Filter", 1, true), nil)

    -- 2. Rendering of read_extension and corrupt meta
    local detail, dok = call("read_extension", { id = f_bot1.id }, bot_ctx)
    eq(dok, true)
    assert(detail:find("Kinds (1):", 1, true) and detail:find("when: when planning", 1, true), detail)
    assert(detail:find("ext-agent · default model", 1, true) and detail:find("ext-agent · m1", 1, true), detail)
    assert(detail:find("start: ALWAYS ext-agent · m1", 1, true), detail)

    local corrupt = extensions.create(ws1, { type = "model-filter", parent_key = "chat:" .. bot_chat1, title = "Corrupt" })
    store.update_block(corrupt.id, "extension", "Corrupt", nil, "{broken")
    local list_with_bad = call("read_extension", {}, bot_ctx)
    assert(list_with_bad:find("#" .. corrupt.id .. " [unreadable]", 1, true), list_with_bad)
    blocks.remove(corrupt.id)

    -- 3. save_extension creates on chat:<own> and all:<workspace>, updates, and renames/moves without settings
    local s_chat = { types = { { name = "Quick", when = "fast tasks", options = { { agent = "ext-agent", model = "" } } } } }
    res, done = call("save_extension", { type = "model-filter", parent_key = "chat:" .. bot_chat1, title = "Chat Filter", settings = s_chat }, bot_ctx)
    eq(done, true); eq(asked, 1)
    local chat_ext_id = tonumber(res:match("^extension #(%d+) %(model%-filter%) saved on chat:" .. bot_chat1 .. "$"))
    assert(chat_ext_id, res)
    eq(extensions.get(chat_ext_id, "model-filter").settings.types[1].when, "fast tasks")

    -- 5. Approval for all:<workspace>, Before/After, deny vs allow
    local s_all = { types = { { name = "AllKind", when = "old when", options = { { agent = "ext-agent", model = "m1" } } } } }
    answer = "no"
    res, done = call("save_extension", { type = "model-filter", parent_key = "all:" .. ws1, title = "All Filter", settings = s_all }, bot_ctx)
    eq(done, false); eq(asked, 2); assert(res:find("did not authorize", 1, true), res)
    assert(last_question:find("the whole workspace", 1, true), last_question)
    eq(last_options[1].id, "save"); eq(last_options[1].kind, "allow_once")
    eq(last_options[2].id, "no"); eq(last_options[2].kind, "reject_once")
    eq(extensions.of("all:" .. ws1, "model-filter"), nil)

    answer = "save"
    res, done = call("save_extension", { type = "model-filter", parent_key = "all:" .. ws1, title = "All Filter", settings = s_all }, bot_ctx)
    eq(done, true); eq(asked, 3)
    local all_ext_id = tonumber(res:match("^extension #(%d+) %(model%-filter%) saved on all:" .. ws1 .. "$"))
    assert(all_ext_id, res)

    local s_all2 = { types = { { name = "AllKind", when = "new when", options = { { agent = "ext-agent", model = "m1" } } } } }
    res, done = call("save_extension", { id = all_ext_id, settings = s_all2 }, bot_ctx)
    eq(done, true); eq(asked, 4)
    assert(last_question:find("Before:", 1, true) and last_question:find("After:", 1, true), last_question)
    assert(last_question:find("old when", 1, true) and last_question:find("new when", 1, true), last_question)
    eq(extensions.get(all_ext_id, "model-filter").settings.types[1].when, "new when")

    -- Rename and move without settings
    res, done = call("save_extension", { id = chat_ext_id, title = "Renamed Chat Filter" }, bot_ctx)
    eq(done, true); eq(asked, 5)
    eq(extensions.get(chat_ext_id, "model-filter").title, "Renamed Chat Filter")
    eq(extensions.get(chat_ext_id, "model-filter").settings.types[1].when, "fast tasks")

    -- 4. Every refusal BEFORE asking (asked must not increment)
    local before_asked = asked
    local function expect_refused(args, pat, c)
      local r, ok_call = call("save_extension", args, c or bot_ctx)
      eq(ok_call, false)
      eq(asked, before_asked)
      assert(r:find(pat, 1, true), r)
    end
    local nine_kinds = {}
    for i = 1, 9 do nine_kinds[i] = { name = "K" .. i, options = {} } end
    expect_refused({ type = "nope", parent_key = "chat:" .. bot_chat1 }, "unknown extension type")
    expect_refused({ type = "workflow", parent_key = "bot:" .. bot1 }, "save_workflow")
    expect_refused({ parent_key = "chat:" .. bot_chat1 }, "type is required")
    expect_refused({ type = "model-filter" }, "parent_key is required")
    expect_refused({ type = "model-filter", parent_key = "" }, "turned off")
    expect_refused({ type = "model-filter", parent_key = "workspace:" .. ws1 }, "turned off")
    expect_refused({ type = "model-filter", parent_key = "bot:" .. bot2 }, "another bot")
    expect_refused({ type = "model-filter", parent_key = "chat:" .. other_chat }, "another conversation")
    expect_refused({ type = "model-filter", parent_key = "bot:" .. bot1 }, "project conversation", proj_ctx)
    expect_refused({ type = "model-filter", parent_key = "all:" .. ws2 }, "another workspace")
    expect_refused({ type = "model-filter", parent_key = "all:" .. ws1, settings = s_all }, "already connected")
    expect_refused({ id = chat_ext_id, settings = s_min }, "skips the question")
    expect_refused({ id = chat_ext_id, settings = { types = nine_kinds } }, "up to 8 kinds")
    expect_refused({ id = chat_ext_id, settings = { types = { { name = ("n"):rep(41), options = {} } } } }, "up to 40 bytes")
    expect_refused({ id = chat_ext_id, title = "Renamed Chat Filter" }, "nothing would change")
    expect_refused({ id = chat_ext_id, type = "workflow" }, "cannot change extension")
    expect_refused({ id = chat_ext_id, title = ("t"):rep(161) }, "up to 160 bytes")

    -- 6. Policy write_prompt_state = "deny"
    local deny_ctx = make_ctx({ bot = store.bot(bot1), chat = bot_chat1, policy = { write_prompt_state = "deny" } })
    expect_refused({ id = chat_ext_id, title = "Blocked" }, "write_prompt_state", deny_ctx)
    eq(extensions.get(chat_ext_id, "model-filter").title, "Renamed Chat Filter")
    local deny_list = call("read_extension", {}, deny_ctx)
    assert(deny_list:find("[read-only]", 1, true) and deny_list:find("Nothing here can be written from chat.", 1, true), deny_list)
    local deny_one = call("read_extension", { id = chat_ext_id }, deny_ctx)
    assert(deny_one:find("writable here: no", 1, true), deny_one)

    -- 9. list_blocks hides extension blocks while store.blocks still has them
    local blist, bok = call("list_blocks", { parent_key = "bot:" .. bot1 }, bot_ctx)
    eq(bok, true); eq(blist, "(no blocks yet)")
    local has_ext_row = false
    for _, row in ipairs(store.blocks(ws1)) do
      if row.id == f_bot1.id and row.kind == "extension" then has_ext_row = true end
    end
    eq(has_ext_row, true)

    -- 10. Embedded guide skill (guardrails/SKILL.md replaces extensions/SKILL.md; workflows already ships workflows/SKILL.md)
    local g_guide = skills.read("guardrails/SKILL.md")
    assert(g_guide and g_guide:find("# Guardrails & Model Filters", 1, true), g_guide)
    assert(g_guide:find("guardrails/model-guard", 1, true), g_guide)
    local by_path = {}
    for _, s in ipairs(skills.list()) do by_path[s.path] = s end
    eq(by_path["extensions/SKILL.md"], nil)
    eq(by_path["workflow/SKILL.md"], nil)
    eq(by_path["guardrails/SKILL.md"].groups[1], "extensions")
  end, debug.traceback)

  store.remove_bot(bot1); store.remove_bot(bot2)
  store.delete_chat(bot_chat1); store.delete_chat(other_chat); store.delete_chat(proj_chat1); store.delete_chat(ws2_chat)
  worker.reload(saved)
  if not ok then error(type(err) == "table" and err.message or err, 0) end
end)

test("extension tools: always and TOCTOU", function()
  require("teia.service.extension_tools")
  require("teia.service.model_filter")
  local blocks = require("teia.service.blocks")
  local extensions = require("teia.service.extensions")
  local tools = require("teia.tools")
  local Turn = require("teia.turn")
  local worker = require("teia.worker")

  local saved = {}
  for _, n in ipairs(worker.names()) do saved[n] = worker.profile(n) end
  worker.register("ext-agent", { command = function() return { argv = { "true" } } end })

  local ws = store.create_workspace("ext-toctou-" .. util.random_hex())
  local bot = store.create_bot(ws, "ExtAlwaysBot", "ext-always-" .. util.random_hex())
  local chat = store.create_chat(core.cwd(), "m", ws)

  local ok, err = xpcall(function()
    local s_always = { types = { { name = "Plan", when = "when planning", options = { { agent = "ext-agent", model = "m1" } }, always = 1 } } }
    local s_no_always = { types = { { name = "Plan", when = "when planning", options = { { agent = "ext-agent", model = "m1" } } } } }
    local f = extensions.create(ws, { type = "model-filter", parent_key = "bot:" .. bot, settings = s_always })

    -- 7. always: refused before asking if settings still carry always; allowed without it and shows change_note
    local asked, last_q = 0, nil
    local ctx = { bot = store.bot(bot), chat = chat, turn = Turn.new(), notify = function() end, approve = function(q)
      asked = asked + 1; last_q = q; return "save"
    end }
    local r1, ok1 = tools.call("save_extension", core.json_encode({ id = f.id, settings = s_always }), ctx)
    eq(ok1, false); eq(asked, 0); assert(r1:find("skips the question", 1, true), r1)

    local r2, ok2 = tools.call("save_extension", core.json_encode({ id = f.id, settings = s_no_always }), ctx)
    eq(ok2, true); eq(asked, 1)
    assert(last_q:find('clears "always" on: Plan (ext-agent · m1)', 1, true), last_q)
    eq(extensions.get(f.id, "model-filter").settings.types[1].always, nil)

    -- 8. TOCTOU: moving out of reach or deleting during approval aborts the write
    local s_new = { types = { { name = "Plan", when = "changed", options = { { agent = "ext-agent", model = "m1" } } } } }
    local toctou_move_ctx = { bot = store.bot(bot), chat = chat, turn = Turn.new(), notify = function() end, approve = function()
      extensions.update(f.id, { parent_key = "workspace:" .. ws })
      return "save"
    end }
    local r3, ok3 = tools.call("save_extension", core.json_encode({ id = f.id, settings = s_new }), toctou_move_ctx)
    eq(ok3, false); assert(r3:find("removed or moved out of reach", 1, true), r3)
    eq(extensions.get(f.id, "model-filter").settings.types[1].when, "when planning")

    extensions.update(f.id, { parent_key = "bot:" .. bot })
    local toctou_del_ctx = { bot = store.bot(bot), chat = chat, turn = Turn.new(), notify = function() end, approve = function()
      blocks.remove(f.id)
      return "save"
    end }
    local r4, ok4 = tools.call("save_extension", core.json_encode({ id = f.id, settings = s_new }), toctou_del_ctx)
    eq(ok4, false); assert(r4:find("removed or moved out of reach", 1, true), r4)
    eq(store.block(f.id), nil)
  end, debug.traceback)

  store.remove_bot(bot); store.delete_chat(chat)
  worker.reload(saved)
  if not ok then error(type(err) == "table" and err.message or err, 0) end
end)

test("extensions: turned off where they are, and edits made while a bot waits for approval", function()
  require("teia.service.extension_tools")
  require("teia.service.model_filter")
  require("teia.service.workflow_tools")
  local blocks, extensions = require("teia.service.blocks"), require("teia.service.extensions")
  local delegation, tools, Turn = require("teia.delegation"), require("teia.tools"), require("teia.turn")
  local worker = require("teia.worker")
  local saved = {}
  for _, n in ipairs(worker.names()) do saved[n] = worker.profile(n) end
  worker.register("ext-agent", { command = function() return { argv = { "true" } } end })
  local ws = store.create_workspace("ext-off-" .. util.random_hex())
  local bot = store.create_bot(ws, "ExtOffBot", "ext-off-" .. util.random_hex())
  local chat = store.create_chat(core.cwd(), "m", ws)
  local function rule(name) return { types = { { name = name, when = "w", options = { { agent = "ext-agent", model = "m" } } } } } end
  local during, question
  local ctx = { bot = store.bot(bot), chat = chat, turn = Turn.new(), notify = function() end, approve = function(q)
    question = q
    if during then during() end
    return "save"
  end }
  local function call(name, args) return tools.call(name, core.json_encode(args), ctx) end
  local function kinds()
    local k = delegation.kinds(ctx)
    return k and core.json_encode(k) or ""
  end
  local ok, err = xpcall(function()
    local all = extensions.create(ws, { type = "model-filter", parent_key = "all:" .. ws, settings = rule("Everywhere") })
    local own = extensions.create(ws, { type = "model-filter", parent_key = "bot:" .. bot, settings = rule("Mine") })
    assert(kinds():find("Mine", 1, true), kinds())
    extensions.update(own.id, { off = true })
    local got = extensions.get(own.id, "model-filter")
    eq(got.off, true); eq(got.parent_key, "bot:" .. bot); eq(got.settings.types[1].name, "Mine")
    assert(kinds():find("Everywhere", 1, true) and not kinds():find("Mine", 1, true), kinds()) -- it is no longer the bot's own
    extensions.update(all.id, { off = true }); eq(kinds(), "")

    -- Only one is on in each place; the others wait there.
    local second = extensions.create(ws, { type = "model-filter", parent_key = "bot:" .. bot, settings = rule("Second") })
    throws("already connected", extensions.update, own.id, { off = false })
    extensions.update(second.id, { off = true }); extensions.update(own.id, { off = false })
    throws("true or false", extensions.update, own.id, { off = "no" })
    assert(kinds():find("Mine", 1, true), kinds())
    blocks.remove(second.id)

    -- One that broke stops everything, until it is turned off.
    local meta = store.block(own.id).meta
    store.update_block(own.id, "extension", "Mine", nil, '{"type":"model-filter"}')
    throws("cannot be read", extensions.of, "bot:" .. bot, "model-filter")
    extensions.update(own.id, { off = true }); eq(extensions.of("bot:" .. bot, "model-filter"), nil)
    store.update_block(own.id, "extension", "Mine", nil, meta)

    -- A bot sees which are off and edits them, but does not turn them on.
    extensions.update(own.id, { off = true })
    assert(call("read_extension", {}):find("[read/write] (off)", 1, true))
    assert(call("read_extension", { id = own.id }):find("turned off by the user", 1, true))
    local r, done = call("save_extension", { id = own.id, settings = rule("Edited"), off = false })
    if not done then r, done = call("save_extension", { id = own.id, settings = rule("Edited") }) end
    eq(done, true); assert(r:find("only the user turns it on", 1, true), r)
    assert(question:find("stays off", 1, true), question)
    got = extensions.get(own.id, "model-filter"); eq(got.off, true); eq(got.settings.types[1].name, "Edited")
    extensions.update(own.id, { off = false })

    -- What the user saved while the question was open stays.
    for _, change in ipairs({ { settings = rule("By the user") }, { title = "Renamed" }, { off = true } }) do
      during = function() extensions.update(own.id, change) end
      r, done = call("save_extension", { id = own.id, settings = rule("By the bot") })
      eq(done, false); assert(r:find("changed while waiting", 1, true), r)
    end
    got = extensions.get(own.id, "model-filter")
    eq(got.settings.types[1].name, "By the user"); eq(got.title, "Renamed"); eq(got.off, true)
    local flow = extensions.create(ws, { type = "workflow", parent_key = "bot:" .. bot, title = "Flow", body = "return 1" })
    during = function() extensions.update(flow.id, { body = "return 2" }) end
    r, done = call("save_workflow", { id = flow.id, title = "Flow", code = "return 3" })
    eq(done, false); assert(r:find("changed while waiting", 1, true), r)
    eq(extensions.get(flow.id, "workflow").body, "return 2")
    during = nil
    extensions.update(flow.id, { off = true })
    assert(call("read_workflow", {}):find("Flow (off)", 1, true))
  end, debug.traceback)
  store.remove_bot(bot); store.delete_chat(chat)
  worker.reload(saved)
  if not ok then error(type(err) == "table" and err.message or err, 0) end
end)

test("extensions: a rule whose type is gone can only be turned off", function()
  local blocks, extensions = require("teia.service.blocks"), require("teia.service.extensions")
  local ws = store.create_workspace("gone-rule-" .. util.random_hex())
  local made = blocks.create(ws, { parent_key = "all:" .. ws, title = "Gone",
    meta = { type = "gone/rule", settings = { max = 5, action = "block" } } }, true)
  local before = store.block(made.id)
  local seen = { title = before.title, body = before.body, meta = before.meta, parent_key = before.parent_key }
  -- Revoking the plugin dropped its type; turning the block off still works and keeps the rest of its meta,
  -- so it stays paused if the plugin comes back.
  extensions.update(made.id, { off = true }, seen)
  local after = store.block(made.id)
  eq(core.json_decode(after.meta).type, "gone/rule")
  eq(core.json_decode(after.meta).settings.max, 5)
  eq(core.json_decode(after.meta).settings.action, "block")
  eq(core.json_decode(after.meta).off, true)
  eq(after.parent_key, "all:" .. ws)
  -- Nothing else on an unknown type: not on again, not renamed, not re-targeted, not with settings added.
  throws("extension not found", extensions.update, made.id, { off = false })
  throws("extension not found", extensions.update, made.id, { title = "x" })
  throws("extension not found", extensions.update, made.id, { settings = { max = 1 } })
  throws("extension not found", extensions.update, made.id, { parent_key = "bot:1" })
  throws("extension not found", extensions.update, made.id, { off = true, title = "x" })
  -- The re-check of what was read before the user was asked still guards the write.
  throws("changed while waiting", extensions.update, made.id, { off = true },
    { title = before.title, body = before.body, meta = before.meta, parent_key = before.parent_key })
  blocks.remove(made.id)
end)

test("policy.READ_ONLY and chat ask --read-only --edit conflict", function()
  local policy = require("teia.policy")
  local chat = require("teia.chat")
  eq(policy.orchestrates(policy.READ_ONLY), false)
  eq(policy.decide(policy.READ_ONLY, "read_project"), "allow")
  eq(policy.decide(policy.READ_ONLY, "write_project"), "deny")
  eq(policy.decide(policy.READ_ONLY, "run_command"), "deny")
  eq(policy.decide(policy.READ_ONLY, "write_home"), "deny")
  eq(policy.decide(policy.READ_ONLY, "write_prompt_state"), "deny")
  eq(policy.decide(policy.READ_ONLY, "delegate_read"), "deny")
  eq(policy.decide(policy.READ_ONLY, "delegate_edit"), "deny")
  eq(policy.decide(policy.READ_ONLY, "delegate_command"), "deny")
  eq(policy.decide(policy.READ_ONLY, "read_outside"), "ask")
  for _, p in ipairs(policy.presets()) do
    assert(p.id ~= "read_only", "READ_ONLY must not be in policy.presets()")
  end
  throws("cannot be used together", chat.ask, { "ask", "--read-only", "--edit", "hi" })
  throws("cannot be used together", chat.ask, { "ask", "--read-only", "--commands", "hi" })
  throws("--groups needs", chat.ask, { "ask", "--groups" })
  throws("unknown tool group", chat.ask, { "ask", "--groups", "nonexistent_group", "hi" })
end)

test("core.sha256: known vectors and binary safety", function()
  eq(core.sha256(""), "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855")
  eq(core.sha256("abc"), "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
  -- A NUL byte and non-ASCII bytes prove it hashes the length, not up to the first NUL.
  local s = "a\0b" .. string.char(0xff, 0x80) .. "c"
  eq(core.sha256(s), "d14761861494fc8717b7b5bf89f37fa17b046f2a843406f214d5284bf791ce19")
  assert(core.sha256("a\0b") ~= core.sha256("a"))
end)

test("plugins: scan, caps, symlinks, approve/revoke, skills and tools", function()
  local plugins = require("teia.service.plugins")
  require("teia.service.plugin_tools")
  local bots = require("teia.bots")
  local config = require("teia.config")
  local skills = require("teia.skills")
  local tools = require("teia.tools")
  local Turn = require("teia.turn")

  local orig_dir = config.dir
  local tmp = tmp_root .. "/teia-test-plugins-" .. util.random_hex()
  local outside = tmp_root .. "/teia-test-plugins-out-" .. util.random_hex()
  assert(core.mkdir(tmp .. "/plugins"))
  assert(core.mkdir(outside))
  config.dir = function() return tmp end

  local function write_plugin(folder, files)
    local dir = tmp .. "/plugins/" .. folder
    assert(core.mkdir(dir))
    for name, content in pairs(files) do
      util.write_file(dir .. "/" .. name, content)
    end
    return dir
  end

  local function has_skill(rel)
    for _, s in ipairs(skills.list()) do
      if s.path == rel then return true end
    end
    return false
  end

  local ok, err = xpcall(function()
    -- Good plugin
    write_plugin("good-one", {
      ["plugin.json"] = '{"id":"good-one","title":"Good One","version":"1.0","description":"Demo plugin","permissions":[]}',
      ["view.html"] = "<h1>Good One</h1>",
      ["SKILL.md"] = "---\nname: good-one\ndescription: Schema for good-one\n---\n# Good One\n",
    })
    -- Broken JSON manifest
    write_plugin("broken-json", {
      ["plugin.json"] = "{broken",
      ["view.html"] = "<h1>x</h1>",
    })
    -- id not matching folder
    write_plugin("mismatch-id", {
      ["plugin.json"] = '{"id":"other-id","title":"Mismatch"}',
      ["view.html"] = "<h1>x</h1>",
    })
    -- Non-empty permissions refused
    write_plugin("with-perms", {
      ["plugin.json"] = '{"id":"with-perms","title":"Perms","permissions":["fs"]}',
      ["view.html"] = "<h1>x</h1>",
    })
    -- An unknown key is refused, whether its value is set or null.
    write_plugin("unknown-key", {
      ["plugin.json"] = '{"id":"unknown-key","title":"Unknown","author":"someone"}',
      ["view.html"] = "<h1>x</h1>",
    })
    write_plugin("null-key", {
      ["plugin.json"] = '{"id":"null-key","title":"Null","future":null}',
      ["view.html"] = "<h1>x</h1>",
    })
    -- Oversized manifest (> 8 KB)
    write_plugin("big-manifest", {
      ["plugin.json"] = '{"id":"big-manifest","title":"Big","extra":"' .. ("x"):rep(9000) .. '"}',
      ["view.html"] = "<h1>x</h1>",
    })
    -- Oversized view: one byte over what still fits the page's frame (100 KB).
    write_plugin("big-view", {
      ["plugin.json"] = '{"id":"big-view","title":"Big View"}',
      ["view.html"] = ("v"):rep(100 * 1024 + 1),
    })
    -- A view at the limit is accepted: the page can still show it.
    write_plugin("max-view", {
      ["plugin.json"] = '{"id":"max-view","title":"Max View"}',
      ["view.html"] = ("v"):rep(100 * 1024),
    })
    -- Oversized skill (> 64 KB)
    write_plugin("big-skill", {
      ["plugin.json"] = '{"id":"big-skill","title":"Big Skill"}',
      ["view.html"] = "<h1>ok</h1>",
      ["SKILL.md"] = ("s"):rep(64 * 1024 + 1),
    })
    -- View escaping folder via symlink
    if not util.is_windows then
      local sym_dir = write_plugin("sym-view", {
        ["plugin.json"] = '{"id":"sym-view","title":"Sym View"}',
      })
      util.write_file(outside .. "/secret.html", "<h1>SECRET</h1>")
      assert(os.execute(("ln -s %q %q"):format(outside .. "/secret.html", sym_dir .. "/view.html")))
    end

    local list = plugins.list()
    local by_id = {}
    for _, item in ipairs(list) do by_id[item.id] = item end

    eq(by_id["good-one"].state, "pending")
    eq(by_id["good-one"].skill, true)
    eq(by_id["good-one"].problem, nil)
    eq(by_id["broken-json"].state, "problem")
    assert(by_id["broken-json"].problem:find("JSON object", 1, true))
    eq(by_id["mismatch-id"].state, "problem")
    assert(by_id["mismatch-id"].problem:find("match folder", 1, true))
    eq(by_id["with-perms"].state, "problem")
    assert(by_id["with-perms"].problem:find("unknown permission: fs (supported: project.read, delegate, delegate.rewrite, chat.ask)", 1, true))
    eq(by_id["unknown-key"].state, "problem")
    assert(by_id["unknown-key"].problem == 'unknown key "author" in plugin.json', by_id["unknown-key"].problem)
    eq(by_id["null-key"].state, "problem")
    assert(by_id["null-key"].problem == 'unknown key "future" in plugin.json', by_id["null-key"].problem)
    eq(by_id["big-manifest"].state, "problem")
    assert(by_id["big-manifest"].problem:find("exceeds", 1, true))
    eq(by_id["big-view"].state, "problem")
    -- The refusal names the limit, so a view that is too big says how big it may be.
    assert(by_id["big-view"].problem:find("exceeds the limit of 102400 bytes", 1, true), by_id["big-view"].problem)
    eq(by_id["max-view"].state, "pending")
    eq(by_id["max-view"].problem, nil)
    eq(by_id["big-skill"].state, "problem")
    assert(by_id["big-skill"].problem:find("exceeds", 1, true))
    if not util.is_windows then
      eq(by_id["sym-view"].state, "problem")
      assert(by_id["sym-view"].problem:find("link", 1, true))
    end

    -- Skill is not registered before approval, and view is refused with 403.
    eq(has_skill("plugins/good-one/SKILL.md"), false)
    local ok_v, err_v = pcall(plugins.view, "good-one")
    eq(ok_v, false); eq(err_v.status, 403)
    -- Approving a broken plugin refuses, whatever the checksum says.
    local ok_p, err_p = pcall(plugins.approve, "broken-json", ("0"):rep(64))
    eq(ok_p, false); eq(err_p.status, 400)
    assert(err_p.message:find("problem", 1, true))

    -- The checksum covers every file: any of the three changes it, and restoring it comes back.
    local review0 = plugins.review("good-one")
    eq(review0.state, "pending")
    eq(#review0.files, 3)
    eq(review0.files[1].name, "plugin.json")
    eq(review0.files[2].name, "view.html")
    eq(review0.files[3].name, "SKILL.md")
    local h0 = review0.checksum
    eq(#h0, 64); assert(h0:match("^%x+$"))
    eq(review0.files[1].sha256, core.sha256('{"id":"good-one","title":"Good One","version":"1.0","description":"Demo plugin","permissions":[]}'))
    assert(review0.manifest:find("Good One", 1, true) and review0.view == "<h1>Good One</h1>" and review0.skill:find("# Good One", 1, true))
    util.write_file(tmp .. "/plugins/good-one/SKILL.md", "---\nname: good-one\ndescription: Changed\n---\n# Changed\n")
    assert(plugins.review("good-one").checksum ~= h0)
    util.write_file(tmp .. "/plugins/good-one/SKILL.md", "---\nname: good-one\ndescription: Schema for good-one\n---\n# Good One\n")
    eq(plugins.review("good-one").checksum, h0)
    util.write_file(tmp .. "/plugins/good-one/plugin.json", '{"id":"good-one","title":"Good One","version":"1.1","description":"Demo plugin","permissions":[]}')
    assert(plugins.review("good-one").checksum ~= h0)
    util.write_file(tmp .. "/plugins/good-one/plugin.json", '{"id":"good-one","title":"Good One","version":"1.0","description":"Demo plugin","permissions":[]}')
    eq(plugins.review("good-one").checksum, h0)

    -- The checksum the user looked at is required: missing/short -> 400, stale -> 409.
    local ok_miss, err_miss = pcall(plugins.approve, "good-one")
    eq(ok_miss, false); eq(err_miss.status, 400)
    local ok_short, err_short = pcall(plugins.approve, "good-one", "abc")
    eq(ok_short, false); eq(err_short.status, 400)
    local ok_wrong, err_wrong = pcall(plugins.approve, "good-one", ("0"):rep(64))
    eq(ok_wrong, false); eq(err_wrong.status, 409)
    assert(err_wrong.message:find("changed on disk", 1, true))

    -- Approve with the reviewed checksum -> approved, view returns HTML, skill appears.
    local app = plugins.approve("good-one", h0)
    eq(app.state, "approved")
    eq(tools.ADDED.plugins.auto, true) -- an approved plugin puts the documents group back under Auto
    -- The page reads the approved set from home, without a scan.
    local cached = plugins.approved()
    eq(#cached, 1); eq(cached[1].id, "good-one"); eq(cached[1].title, "Good One"); eq(cached[1].checksum, h0)
    local pv = plugins.view("good-one")
    eq(pv.id, "good-one"); eq(pv.title, "Good One"); eq(pv.html, "<h1>Good One</h1>"); eq(#pv.permissions, 0)
    eq(has_skill("plugins/good-one/SKILL.md"), true)

    -- The record keeps the checksum, version, permissions, per-file hashes and the time.
    local stored = core.json_decode(store.setting("plugins"))["good-one"]
    eq(stored.checksum, h0)
    eq(stored.version, "1.0")
    eq(type(stored.permissions), "table")
    eq(type(stored.files), "table")
    eq(stored.files["plugin.json"], review0.files[1].sha256)
    eq(stored.files["view.html"], review0.files[2].sha256)
    eq(stored.files["SKILL.md"], review0.files[3].sha256)
    assert(type(stored.at) == "number")

    -- An old record (no per-file map) no longer matches: the plugin shows as pending.
    store.set_setting("plugins", core.json_encode({ ["good-one"] = { checksum = h0, at = 1 } }))
    eq(plugins.get("good-one").state, "pending")
    eq(has_skill("plugins/good-one/SKILL.md"), false)
    store.set_setting("plugins", core.json_encode({ ["good-one"] = stored }))
    eq(plugins.get("good-one").state, "approved")
    eq(has_skill("plugins/good-one/SKILL.md"), true)

    -- Bot tools: list_plugins, read_plugin, save_plugin.
    local ws = store.create_workspace("plugin-ws-" .. util.random_hex())
    local bot = store.bot(bots.create(ws, "PluginBot"))
    local asked, allow = 0, true
    local ctx = { bot = bot, home = bots.dir(bot), turn = Turn.new(), notify = function() end,
      approve = function() asked = asked + 1; return allow end }
    local function call(name, args, c) return tools.call(name, core.json_encode(args or {}), c or ctx) end

    local lres, lok = call("list_plugins", {})
    eq(lok, true)
    assert(lres:find("good-one", 1, true) and lres:find("Good One", 1, true) and lres:find("plugins/good-one/SKILL.md", 1, true), lres)

    local r_missing, ok_rm = call("read_plugin", { id = "good-one", slug = "board" })
    eq(ok_rm, true)
    assert(r_missing:find("does not exist yet", 1, true) and r_missing:find("@skills/plugins/good-one/SKILL.md", 1, true), r_missing)

    local s_ok, ok_save = call("save_plugin", { id = "good-one", slug = "board", data = '{"items":[1,2]}' })
    eq(ok_save, true)
    assert(s_ok:find("@me/docs/plugins/good-one/board.json", 1, true), s_ok)
    local r_saved, ok_rs = call("read_plugin", { id = "good-one", slug = "board" })
    eq(ok_rs, true)
    eq(core.json_decode(r_saved).items[2], 2)

    -- Refusals: malformed JSON, bad slugs, unapproved plugin.
    local bad_json, ok_bj = call("save_plugin", { id = "good-one", slug = "board", data = "{bad" })
    eq(ok_bj, false); assert(bad_json:find("valid JSON", 1, true), bad_json)
    local bad_prim, ok_bp = call("save_plugin", { id = "good-one", slug = "board", data = "123" })
    eq(ok_bp, false); assert(bad_prim:find("object or array", 1, true), bad_prim)
    for _, bad_slug in ipairs({ "a/b", "../x", "" }) do
      local rs, ok_s = call("read_plugin", { id = "good-one", slug = bad_slug })
      eq(ok_s, false); assert(rs:find("invalid plugin slug", 1, true), rs)
      local ws2, ok_ws = call("save_plugin", { id = "good-one", slug = bad_slug, data = "{}" })
      eq(ok_ws, false); assert(ws2:find("invalid plugin slug", 1, true), ws2)
    end
    local r_unapp, ok_ru = call("read_plugin", { id = "broken-json", slug = "board" })
    eq(ok_ru, false); assert(r_unapp:find("unapproved", 1, true), r_unapp)

    -- Policy write_home deny / ask.
    local deny_ctx = { bot = bot, home = bots.dir(bot), turn = Turn.new(), policy = { write_home = "deny" },
      approve = function() asked = asked + 1; return true end }
    local d_res, d_ok = call("save_plugin", { id = "good-one", slug = "board", data = '{"x":1}' }, deny_ctx)
    eq(d_ok, false); eq(asked, 0); assert(d_res:find("write_home", 1, true), d_res)

    local ask_ctx = { bot = bot, home = bots.dir(bot), turn = Turn.new(), policy = { write_home = "ask" },
      approve = function() asked = asked + 1; return allow end }
    allow = false
    local a_no, a_nok = call("save_plugin", { id = "good-one", slug = "board", data = '{"x":2}' }, ask_ctx)
    eq(a_nok, false); eq(asked, 1); assert(a_no:find("did not authorize", 1, true), a_no)
    eq(core.json_decode(call("read_plugin", { id = "good-one", slug = "board" })).items[2], 2)
    allow = true
    local a_yes, a_yok = call("save_plugin", { id = "good-one", slug = "board", data = '{"x":3}' }, ask_ctx)
    eq(a_yok, true); eq(asked, 2); eq(core.json_decode(call("read_plugin", { id = "good-one", slug = "board" })).x, 3)

    -- Documents of an approved plugin: created empty, listed (with the title the bot later gives) and removed.
    local created = plugins.create_bot_doc(bot, "good-one", "Second board")
    eq(created.type, "good-one"); eq(created.slug, "second-board")
    eq(created.path, "docs/plugins/good-one/second-board.json")
    eq(util.read_file(bots.dir(bot) .. "/" .. created.path, 1024), "{}\n")
    eq(#plugins.bot_docs(bot), 2) -- board.json from save_plugin and the new one
    -- The same title again gets a unique slug.
    eq(plugins.create_bot_doc(bot, "good-one", "Second board").slug, "second-board-2")
    -- Unknown or unapproved plugin refuses.
    local ok_c, err_c = pcall(plugins.create_bot_doc, bot, "missing-plugin", "x")
    eq(ok_c, false); eq(err_c.status, 404)
    local ok_u, err_u = pcall(plugins.create_bot_doc, bot, "broken-json", "x")
    eq(ok_u, false); eq(err_u.status, 403)
    -- The list reads a title the document carries.
    util.write_file(bots.dir(bot) .. "/docs/plugins/good-one/second-board.json", '{"title":"Second Board"}')
    local found_title
    for _, d in ipairs(plugins.bot_docs(bot)) do
      if d.slug == "second-board" then found_title = d.title end
    end
    eq(found_title, "Second Board")
    eq(plugins.remove_bot_doc(bot, "good-one", "second-board"), true)
    eq(core.stat(bots.dir(bot) .. "/docs/plugins/good-one/second-board.json"), nil)
    local ok_r, err_r = pcall(plugins.remove_bot_doc, bot, "good-one", "second-board")
    eq(ok_r, false); eq(err_r.status, 404)

    -- A link anywhere on the way to @me/docs/plugins/<id>/<slug>.json refuses both tools.
    if not util.is_windows then
      local bot2 = store.bot(bots.create(ws, "PluginLinkBot"))
      local ctx2 = { bot = bot2, home = bots.dir(bot2), turn = Turn.new(), notify = function() end,
        approve = function() return true end }
      local bdir = bots.dir(bot2)
      local function refuses_links(where)
        local rr, rok = call("read_plugin", { id = "good-one", slug = "board" }, ctx2)
        eq(rok, false); assert(rr:find("is a link", 1, true) or rr:find("escapes", 1, true), where .. ": " .. rr)
        local sr, sok = call("save_plugin", { id = "good-one", slug = "board", data = '{"x":9}' }, ctx2)
        eq(sok, false); assert(sr:find("is a link", 1, true) or sr:find("escapes", 1, true), where .. ": " .. sr)
      end
      util.write_file(outside .. "/leak.json", '{"x":1}')
      assert(core.mkdir(bdir .. "/docs"))
      assert(os.execute(("ln -s %q %q"):format(outside, bdir .. "/docs/plugins")))
      refuses_links("docs/plugins")
      assert(os.remove(bdir .. "/docs/plugins"))
      assert(core.mkdir(bdir .. "/docs/plugins"))
      assert(os.execute(("ln -s %q %q"):format(outside, bdir .. "/docs/plugins/good-one")))
      refuses_links("docs/plugins/good-one")
      assert(os.remove(bdir .. "/docs/plugins/good-one"))
      assert(core.mkdir(bdir .. "/docs/plugins/good-one"))
      assert(os.execute(("ln -s %q %q"):format(outside .. "/leak.json", bdir .. "/docs/plugins/good-one/board.json")))
      refuses_links("docs/plugins/good-one/board.json")
      assert(util.read_file(outside .. "/leak.json", 1024) == '{"x":1}')
    end

    -- Changing a file on disk turns it back to pending, drops skill, and refuses view.
    util.write_file(tmp .. "/plugins/good-one/view.html", "<h1>Edited</h1>")
    eq(plugins.get("good-one").state, "pending")
    eq(#plugins.approved(), 0) -- a change on disk takes it out of home at once
    eq(tools.ADDED.plugins.auto, false) -- and takes the documents group out of Auto
    eq(has_skill("plugins/good-one/SKILL.md"), false)
    local ok_v2, err_v2 = pcall(plugins.view, "good-one")
    eq(ok_v2, false); eq(err_v2.status, 403)

    -- The startup sync brings an approved skill back and drops a changed one.
    eq(plugins.approve("good-one", plugins.review("good-one").checksum).state, "approved")
    eq(has_skill("plugins/good-one/SKILL.md"), true)
    skills.register("plugins/good-one/SKILL.md", nil) -- as a fresh process would start
    eq(has_skill("plugins/good-one/SKILL.md"), false)
    eq(plugins.sync(), true)
    eq(has_skill("plugins/good-one/SKILL.md"), true)
    util.write_file(tmp .. "/plugins/good-one/view.html", "<h1>Changed again</h1>")
    eq(plugins.sync(), true)
    eq(has_skill("plugins/good-one/SKILL.md"), false)
    eq(#plugins.approved(), 0)

    -- Re-approve then revoke -> pending and skill gone.
    eq(plugins.approve("good-one", plugins.review("good-one").checksum).state, "approved")
    eq(has_skill("plugins/good-one/SKILL.md"), true)
    eq(#plugins.approved(), 1)
    eq(plugins.revoke("good-one").state, "pending")
    eq(has_skill("plugins/good-one/SKILL.md"), false)
    eq(#plugins.approved(), 0)
    eq(call("list_plugins", {}), "(no approved plugins yet)")

    -- Cap of 32 plugins: the 33rd and later are listed as a problem, not silently dropped.
    local before = #plugins.list()
    for i = 1, 35 do
      write_plugin(("z-%02d"):format(i), {
        ["plugin.json"] = ('{"id":"z-%02d","title":"Z %d"}'):format(i, i),
        ["view.html"] = "<p>ok</p>",
      })
    end
    local listed = plugins.list()
    eq(#listed, before + 35)
    local too_many = 0
    for _, item in ipairs(listed) do
      if item.problem and item.problem:find("too many plugins", 1, true) then
        too_many = too_many + 1
        assert(item.problem:find("32", 1, true), item.problem)
      end
    end
    assert(too_many >= 1)
    eq(too_many, before + 35 - 32)
    eq(#listed - too_many, 32)
  end, debug.traceback)

  store.set_setting("plugins", "")
  config.dir = orig_dir
  rm_tree(tmp)
  rm_tree(outside)
  if not ok then error(type(err) == "table" and err.message or err, 0) end
end)

test("plugins: package tools in the manifest, caps and checksum", function()
  local plugins = require("teia.service.plugins")
  local config = require("teia.config")
  local orig_dir = config.dir
  local tmp = tmp_root .. "/teia-test-plugin-tools-" .. util.random_hex()
  assert(core.mkdir(tmp .. "/plugins"))
  config.dir = function() return tmp end

  local function write_plugin(folder, files)
    local dir = tmp .. "/plugins/" .. folder
    assert(core.mkdir(dir))
    for name, content in pairs(files) do util.write_file(dir .. "/" .. name, content) end
    return dir
  end
  local function add_tool(dir, name, json, code, test)
    if not core.stat(dir .. "/tools") then assert(core.mkdir(dir .. "/tools")) end
    util.write_file(dir .. "/tools/" .. name .. ".json", json)
    util.write_file(dir .. "/tools/" .. name .. ".lua", code or "return 1")
    util.write_file(dir .. "/tools/" .. name .. ".test.lua", test or "assert(tool({}) == 1)")
  end

  local ok, err = xpcall(function()
    local spec = '{"description":"Moves a card","parameters":{"card":{"type":"string","description":"id"}},"required":["card"]}'
    local dir = write_plugin("pkg", {
      ["plugin.json"] = '{"id":"pkg","title":"Pkg","permissions":["project.read"],"tools":["move_card"]}',
      ["view.html"] = "<h1>Pkg</h1>",
    })
    add_tool(dir, "move_card", spec, "return args.card", 'assert(tool({ card = "a" }) == "a")')

    write_plugin("bad-type", { ["plugin.json"] = '{"id":"bad-type","title":"B","tools":"x"}', ["view.html"] = "<p>x</p>" })
    write_plugin("bad-name", { ["plugin.json"] = '{"id":"bad-name","title":"B","tools":["1move"]}', ["view.html"] = "<p>x</p>" })
    write_plugin("dup", { ["plugin.json"] = '{"id":"dup","title":"B","tools":["a","a"]}', ["view.html"] = "<p>x</p>" })
    local many = {}
    for i = 1, 9 do many[i] = "tool_" .. i end
    write_plugin("many", { ["plugin.json"] = core.json_encode({ id = "many", title = "B", tools = core.json_array(many) }), ["view.html"] = "<p>x</p>" })
    write_plugin("missing", { ["plugin.json"] = '{"id":"missing","title":"B","tools":["ghost"]}', ["view.html"] = "<p>x</p>" })
    local d_bad = write_plugin("bad-access", { ["plugin.json"] = '{"id":"bad-access","title":"B","tools":["t"]}', ["view.html"] = "<p>x</p>" })
    add_tool(d_bad, "t", '{"description":"x","parameters":{},"required":[],"access":"admin"}')
    local d_spec = write_plugin("bad-spec", { ["plugin.json"] = '{"id":"bad-spec","title":"B","tools":["t"]}', ["view.html"] = "<p>x</p>" })
    add_tool(d_spec, "t", '{"parameters":{}}')
    local d_unknown = write_plugin("unknown-tool", { ["plugin.json"] = '{"id":"unknown-tool","title":"B","tools":["t"]}', ["view.html"] = "<p>x</p>" })
    add_tool(d_unknown, "t", '{"description":"x","parameters":{},"required":[],"returns":"number"}')
    local d_bigj = write_plugin("big-json", { ["plugin.json"] = '{"id":"big-json","title":"B","tools":["t"]}', ["view.html"] = "<p>x</p>" })
    add_tool(d_bigj, "t", '{"description":"' .. ("x"):rep(4 * 1024 + 1) .. '","parameters":{},"required":[]}')
    local d_bigl = write_plugin("big-lua", { ["plugin.json"] = '{"id":"big-lua","title":"B","tools":["t"]}', ["view.html"] = "<p>x</p>" })
    add_tool(d_bigl, "t", '{"description":"x","parameters":{},"required":[]}', ("x"):rep(16 * 1024 + 1))
    local d_bigt = write_plugin("big-test", { ["plugin.json"] = '{"id":"big-test","title":"B","tools":["t"]}', ["view.html"] = "<p>x</p>" })
    add_tool(d_bigt, "t", '{"description":"x","parameters":{},"required":[]}', "return 1", ("x"):rep(16 * 1024 + 1))
    if not util.is_windows then
      local d_link = write_plugin("tools-link", { ["plugin.json"] = '{"id":"tools-link","title":"B","tools":["t"]}', ["view.html"] = "<p>x</p>" })
      assert(core.mkdir(tmp .. "/outside-tools"))
      assert(os.execute(("ln -s %q %q"):format(tmp .. "/outside-tools", d_link .. "/tools")))
    end

    local by_id = {}
    for _, item in ipairs(plugins.list()) do by_id[item.id] = item end
    assert(by_id["bad-type"].problem:find("tools must be a list", 1, true), by_id["bad-type"].problem)
    assert(by_id["bad-name"].problem:find("invalid tool name", 1, true), by_id["bad-name"].problem)
    assert(by_id["dup"].problem:find("duplicate tool", 1, true), by_id["dup"].problem)
    assert(by_id["many"].problem:find("at most 8 tools", 1, true), by_id["many"].problem)
    assert(by_id["missing"].problem:find("missing tools directory", 1, true), by_id["missing"].problem)
    assert(by_id["bad-access"].problem:find("access must be one of", 1, true), by_id["bad-access"].problem)
    assert(by_id["bad-spec"].problem:find("description is required", 1, true), by_id["bad-spec"].problem)
    assert(by_id["unknown-tool"].problem == 'unknown key "returns" in tools/t.json', by_id["unknown-tool"].problem)
    assert(by_id["big-json"].problem:find("exceeds the limit of 4096 bytes", 1, true), by_id["big-json"].problem)
    assert(by_id["big-lua"].problem:find("exceeds the limit of 16384 bytes", 1, true), by_id["big-lua"].problem)
    assert(by_id["big-test"].problem:find("exceeds the limit of 16384 bytes", 1, true), by_id["big-test"].problem)
    if not util.is_windows then
      assert(by_id["tools-link"].problem:find("tools directory is a link", 1, true), by_id["tools-link"].problem)
    end
    eq(by_id["pkg"].state, "pending")
    eq(by_id["pkg"].problem, nil)

    -- What each permission lets a tool call, before any sandbox is involved.
    eq(table.concat(plugins.allow_for({ "project.read" }), ","), "read,list,find,search")
    eq(table.concat(plugins.allow_for({ "delegate" }), ","), "spawn,cancel")
    eq(#plugins.allow_for({}), 0)

    -- The review shows every tool file and the checksum covers them.
    local rev = plugins.review("pkg")
    eq(#rev.tools, 1)
    eq(rev.tools[1].name, "move_card")
    eq(rev.tools[1].access, "write")
    assert(rev.tools[1].json:find("Moves a card", 1, true), rev.tools[1].json)
    eq(rev.tools[1].code, "return args.card")
    eq(rev.tools[1].test, 'assert(tool({ card = "a" }) == "a")')
    local file_names = {}
    for _, f in ipairs(rev.files) do file_names[#file_names + 1] = f.name end
    eq(table.concat(file_names, ","), "plugin.json,view.html,tools/move_card.json,tools/move_card.lua,tools/move_card.test.lua")
    local h0 = rev.checksum
    util.write_file(dir .. "/tools/move_card.lua", "return 'changed'")
    assert(plugins.review("pkg").checksum ~= h0)
    util.write_file(dir .. "/tools/move_card.lua", "return args.card")
    eq(plugins.review("pkg").checksum, h0)
    util.write_file(dir .. "/view.html", "<h1>Pkg 2</h1>")
    assert(plugins.review("pkg").checksum ~= h0)
    util.write_file(dir .. "/view.html", "<h1>Pkg</h1>")
    eq(plugins.review("pkg").checksum, h0)
  end, debug.traceback)

  store.set_setting("plugins", "")
  config.dir = orig_dir
  rm_tree(tmp)
  if not ok then error(type(err) == "table" and err.message or err, 0) end
end)

test("plugins: a package tool cannot take a user tool's name", function()
  local plugins = require("teia.service.plugins")
  local config = require("teia.config")
  local tools = require("teia.tools")
  local orig_dir = config.dir
  local tmp = tmp_root .. "/teia-test-plugin-user-tool-" .. util.random_hex()
  assert(core.mkdir(tmp .. "/plugins"))
  config.dir = function() return tmp end

  local function write_plugin(folder, tool_name)
    local dir = tmp .. "/plugins/" .. folder
    assert(core.mkdir(dir))
    assert(core.mkdir(dir .. "/tools"))
    util.write_file(dir .. "/plugin.json", ('{"id":"%s","title":"%s","tools":["%s"]}'):format(folder, folder, tool_name))
    util.write_file(dir .. "/view.html", "<p>x</p>")
    util.write_file(dir .. "/tools/" .. tool_name .. ".json", '{"description":"x","parameters":{},"required":[]}')
    util.write_file(dir .. "/tools/" .. tool_name .. ".lua", "return 1")
    util.write_file(dir .. "/tools/" .. tool_name .. ".test.lua", "assert(tool({}) == 1)")
  end

  local ok, err = xpcall(function()
    write_plugin("kanban", "move_card")
    write_plugin("board", "move_card")

    -- A self-made tool with the exact registered name the first plugin would take.
    tools.register({ name = "kanban__move_card", user = true, description = "user tool",
      parameters = {}, required = {}, run = function() return "user" end })
    local by_id = {}
    for _, item in ipairs(plugins.list()) do by_id[item.id] = item end
    eq(by_id["kanban"].state, "problem")
    eq(by_id["kanban"].problem, 'tool "kanban__move_card" is already a tool of the user; rename the plugin or the tool')
    -- Another plugin with the same tool name is untouched: only the user's own name is reserved.
    eq(by_id["board"].state, "pending")
    eq(by_id["board"].problem, nil)
    eq(tools.get("board__move_card"), nil) -- pending: nothing registered yet
    eq(tools.get("kanban__move_card").user, true) -- the user's tool is still the one there
    tools.unregister("kanban__move_card")

    -- Without the user tool the same plugin scans clean.
    by_id = {}
    for _, item in ipairs(plugins.list()) do by_id[item.id] = item end
    eq(by_id["kanban"].problem, nil)
    eq(by_id["kanban"].state, "pending")
  end, debug.traceback)

  tools.unregister("kanban__move_card")
  tools.unregister("board__move_card")
  store.set_setting("plugins", "")
  plugins.sync()
  config.dir = orig_dir
  rm_tree(tmp)
  if not ok then error(type(err) == "table" and err.message or err, 0) end
end)

if not util.is_macos and not util.is_windows then
test("plugins: package tools register, obey permissions and run their test", function()
  local plugins = require("teia.service.plugins")
  local config = require("teia.config")
  local skills = require("teia.skills")
  local tools = require("teia.tools")
  local orig_dir = config.dir
  local tmp = tmp_root .. "/teia-test-plugin-run-" .. util.random_hex()
  assert(core.mkdir(tmp .. "/plugins"))
  config.dir = function() return tmp end

  local function write_plugin(folder, manifest, spec, code, test)
    local dir = tmp .. "/plugins/" .. folder
    assert(core.mkdir(dir))
    util.write_file(dir .. "/plugin.json", manifest)
    util.write_file(dir .. "/view.html", "<p>x</p>")
    assert(core.mkdir(dir .. "/tools"))
    util.write_file(dir .. "/tools/probe.json", spec)
    util.write_file(dir .. "/tools/probe.lua", code)
    util.write_file(dir .. "/tools/probe.test.lua", test)
    return dir
  end
  local probe = '{"description":"Reads a file","parameters":{"path":{"type":"string","description":"p"}},"required":["path"]}'

  local function has_skill(rel)
    for _, s in ipairs(skills.list()) do if s.path == rel then return true end end
    return false
  end

  local ok, err = xpcall(function()
    -- No permission: the test itself says read is refused, and the registered tool cannot read.
    local pure = write_plugin("pure", '{"id":"pure","title":"Pure","tools":["probe"]}', probe,
      'return teia.read(args.path)',
      'local ok, e = pcall(tool, { path = "plugin.json" }); assert(not ok and tostring(e):find("may not call read"), tostring(e))')
    local hp = plugins.review("pure").checksum
    eq(plugins.approve("pure", hp).state, "approved")
    local t = tools.get("pure__probe")
    assert(t, "tool not registered")
    eq(t.access, "write")
    eq(t.capability, "write_project")
    eq(t.bot, true); eq(t.web, true)
    eq(table.concat(tools.GROUPS["plugins_pure"], ","), "pure__probe")
    eq(tools.ADDED["plugins_pure"].name, "plugins_pure")
    eq(tools.ADDED["plugins_pure"].auto, true) -- a bot gets the plugin group under Auto too
    local r, rok = tools.call("pure__probe", core.json_encode({ path = "plugin.json" }),
      { bot = true, cwd = pure, turn = Turn.new(), approve = function() return true end })
    eq(rok, false); assert(r:find("may not call read", 1, true), r)

    -- A failing test refuses the approval and registers nothing.
    write_plugin("fails", '{"id":"fails","title":"Fails","tools":["probe"]}',
      '{"description":"x","parameters":{},"required":[]}', "return 1", "assert(tool({}) == 2)")
    local hf = plugins.review("fails").checksum
    local okf, errf = pcall(plugins.approve, "fails", hf)
    eq(okf, false); eq(errf.status, 400)
    assert(errf.message:find("failed its test", 1, true), errf.message)
    assert(errf.message:find("assert", 1, true), errf.message)
    eq(plugins.get("fails").state, "pending")
    eq(tools.get("fails__probe"), nil)

    -- project.read lets the tool read, both in its test and when it runs.
    local reader = write_plugin("reader", '{"id":"reader","title":"Reader","permissions":["project.read"],"tools":["probe"]}',
      probe, 'return teia.read(args.path)', 'assert(tool({ path = "plugin.json" }):find("reader", 1, true))')
    util.write_file(reader .. "/SKILL.md", "---\nname: reader\ndescription: Reader\n---\n# Reader\n")
    local hr = plugins.review("reader").checksum
    eq(plugins.approve("reader", hr).state, "approved")
    assert(tools.get("reader__probe"))
    eq(has_skill("plugins/reader/SKILL.md"), true)
    local rr, rok2 = tools.call("reader__probe", core.json_encode({ path = "plugin.json" }),
      { bot = true, cwd = reader, turn = Turn.new(), approve = function() return true end })
    eq(rok2, true); assert(rr:find("reader", 1, true), rr)

    -- A change on disk is re-read by the next call, before anyone reads the plugin: the tool refuses,
    -- drops the skill and the tools it registered, and names the plugin to review again.
    util.write_file(reader .. "/tools/probe.lua", "return 'changed'")
    local changed, changed_ok = tools.call("reader__probe", core.json_encode({ path = "plugin.json" }),
      { bot = true, cwd = reader, turn = Turn.new(), approve = function() return true end })
    eq(changed_ok, false)
    assert(changed:find("reader", 1, true), changed)
    assert(changed:find("review", 1, true), changed)
    eq(tools.get("reader__probe"), nil)
    eq(tools.GROUPS["plugins_reader"], nil)
    eq(has_skill("plugins/reader/SKILL.md"), false)

    -- Approving again with a stale checksum after the code changed is refused.
    util.write_file(reader .. "/tools/probe.lua", "return 'changed'")
    eq(plugins.get("reader").state, "pending")
    local ok_stale, err_stale = pcall(plugins.approve, "reader", hr)
    eq(ok_stale, false); eq(err_stale.status, 409)

    -- Revoke drops the tool and its group.
    plugins.revoke("pure")
    eq(tools.get("pure__probe"), nil)
    eq(tools.GROUPS["plugins_pure"], nil)
  end, debug.traceback)

  store.set_setting("plugins", "")
  config.dir = orig_dir
  rm_tree(tmp)
  if not ok then error(type(err) == "table" and err.message or err, 0) end
end)

test("plugins: a tool refuses and unregisters when the plugins directory cannot be read", function()
  local plugins = require("teia.service.plugins")
  local config = require("teia.config")
  local skills = require("teia.skills")
  local tools = require("teia.tools")
  local Turn = require("teia.turn")
  local orig_dir = config.dir
  local tmp = tmp_root .. "/teia-test-plugin-confine-" .. util.random_hex()
  assert(core.mkdir(tmp .. "/plugins"))
  config.dir = function() return tmp end

  local function has_skill(rel)
    for _, s in ipairs(skills.list()) do if s.path == rel then return true end end
    return false
  end

  local ok, err = xpcall(function()
    local dir = tmp .. "/plugins/confined"
    assert(core.mkdir(dir))
    assert(core.mkdir(dir .. "/tools"))
    util.write_file(dir .. "/plugin.json", '{"id":"confined","title":"Confined","tools":["probe"]}')
    util.write_file(dir .. "/view.html", "<p>x</p>")
    util.write_file(dir .. "/SKILL.md", "---\nname: confined\ndescription: Confined\n---\n# Confined\n")
    util.write_file(dir .. "/tools/probe.json", '{"description":"x","parameters":{},"required":[]}')
    util.write_file(dir .. "/tools/probe.lua", "return 1")
    util.write_file(dir .. "/tools/probe.test.lua", "assert(tool({}) == 1)")
    eq(plugins.approve("confined", plugins.review("confined").checksum).state, "approved")
    assert(tools.get("confined__probe"))
    eq(has_skill("plugins/confined/SKILL.md"), true)

    -- The plugins directory becomes a link: reading the plugin raises, and the call must still refuse and
    -- drop what the plugin registered, instead of escaping as a raw error that leaves the tool registered.
    assert(os.rename(tmp .. "/plugins", tmp .. "/plugins-real"))
    assert(os.execute(("ln -s %q %q"):format(tmp .. "/plugins-real", tmp .. "/plugins")))
    local r, rok = tools.call("confined__probe", "{}",
      { bot = true, cwd = dir, turn = Turn.new(), approve = function() return true end })
    eq(rok, false)
    assert(r:find("confined", 1, true), r)
    assert(r:find("Settings > Plugins", 1, true), r)
    assert(r:find("link", 1, true), r)
    eq(tools.get("confined__probe"), nil)
    eq(tools.GROUPS["plugins_confined"], nil)
    eq(has_skill("plugins/confined/SKILL.md"), false)

    assert(os.remove(tmp .. "/plugins"))
    assert(os.rename(tmp .. "/plugins-real", tmp .. "/plugins"))
  end, debug.traceback)

  store.set_setting("plugins", "")
  config.dir = orig_dir
  rm_tree(tmp)
  if not ok then error(type(err) == "table" and err.message or err, 0) end
end)

test("plugins: a vanished folder drops its approval and everything it registered", function()
  local plugins = require("teia.service.plugins")
  local config = require("teia.config")
  local skills = require("teia.skills")
  local tools = require("teia.tools")
  local orig_dir = config.dir
  local tmp = tmp_root .. "/teia-test-plugin-gone-" .. util.random_hex()
  assert(core.mkdir(tmp .. "/plugins"))
  config.dir = function() return tmp end

  local function has_skill(rel)
    for _, s in ipairs(skills.list()) do if s.path == rel then return true end end
    return false
  end

  local function write_gone()
    local dir = tmp .. "/plugins/gone"
    assert(core.mkdir(dir))
    assert(core.mkdir(dir .. "/tools"))
    util.write_file(dir .. "/plugin.json", '{"id":"gone","title":"Gone","permissions":[],"tools":["probe"]}')
    util.write_file(dir .. "/view.html", "<p>x</p>")
    util.write_file(dir .. "/SKILL.md", "---\nname: gone\ndescription: Gone\n---\n# Gone\n")
    util.write_file(dir .. "/tools/probe.json", '{"description":"x","parameters":{},"required":[]}')
    util.write_file(dir .. "/tools/probe.lua", "return 1")
    util.write_file(dir .. "/tools/probe.test.lua", "assert(tool({}) == 1)")
    return dir
  end

  local ok, err = xpcall(function()
    local dir = write_gone()
    local h = plugins.review("gone").checksum
    eq(plugins.approve("gone", h).state, "approved")
    assert(tools.get("gone__probe"))
    eq(tools.GROUPS["plugins_gone"][1], "gone__probe")
    eq(has_skill("plugins/gone/SKILL.md"), true)

    -- Reading one plugin when its folder has vanished drops its skill, tools and group at once.
    rm_tree(dir)
    eq(plugins.get("gone"), nil)
    eq(tools.get("gone__probe"), nil)
    eq(tools.GROUPS["plugins_gone"], nil)
    eq(has_skill("plugins/gone/SKILL.md"), false)

    -- The approval record outlives find_entry, but a scan prunes it, so the same bytes are pending.
    assert(core.json_decode(store.setting("plugins"))["gone"] ~= nil)
    plugins.scan()
    eq(core.json_decode(store.setting("plugins"))["gone"], nil)
    write_gone()
    eq(plugins.get("gone").state, "pending")
  end, debug.traceback)

  store.set_setting("plugins", "")
  config.dir = orig_dir
  rm_tree(tmp)
  if not ok then error(type(err) == "table" and err.message or err, 0) end
end)

test("plugins: approving a plugin runs its rules in the sandbox", function()
  local plugins = require("teia.service.plugins")
  local config = require("teia.config")
  local orig_dir = config.dir
  local tmp = tmp_root .. "/teia-test-plugin-rule-approve-" .. util.random_hex()
  assert(core.mkdir(tmp .. "/plugins"))
  config.dir = function() return tmp end

  local function write_rule_plugin(folder, code)
    local dir = tmp .. "/plugins/" .. folder
    assert(core.mkdir(dir))
    assert(core.mkdir(dir .. "/rules"))
    util.write_file(dir .. "/plugin.json", core.json_encode({
      id = folder, title = folder,
      rules = { { id = "check", title = "Check", on = "delegate", run = "check.lua" } },
    }))
    util.write_file(dir .. "/view.html", "<p>x</p>")
    util.write_file(dir .. "/rules/check.lua", code)
    return dir
  end

  local ok, err = xpcall(function()
    -- A rule that gives no usable answer is refused, names the rule, and is not approved.
    write_rule_plugin("no-answer", "return 42")
    local ok1, e1 = pcall(plugins.approve, "no-answer", plugins.review("no-answer").checksum)
    eq(ok1, false); eq(e1.status, 400)
    assert(e1.message:find("no-answer/check", 1, true), e1.message)
    eq(plugins.get("no-answer").state, "pending")

    -- A Lua syntax error is refused too.
    write_rule_plugin("bad-syntax", "return {")
    local ok2, e2 = pcall(plugins.approve, "bad-syntax", plugins.review("bad-syntax").checksum)
    eq(ok2, false); eq(e2.status, 400)
    assert(e2.message:find("bad-syntax/check", 1, true), e2.message)
    eq(plugins.get("bad-syntax").state, "pending")

    -- A deny without a reason is not the contract either.
    write_rule_plugin("deny-empty", "return { decision = 'deny' }")
    local ok3, e3 = pcall(plugins.approve, "deny-empty", plugins.review("deny-empty").checksum)
    eq(ok3, false); eq(e3.status, 400)
    eq(plugins.get("deny-empty").state, "pending")

    -- A deny with a reason is a legitimate rule: the plugin is approved.
    write_rule_plugin("deny-rule", "return { decision = 'deny', reason = 'no' }")
    eq(plugins.approve("deny-rule", plugins.review("deny-rule").checksum).state, "approved")
    plugins.revoke("deny-rule")
  end, debug.traceback)

  store.set_setting("plugins", "")
  config.dir = orig_dir
  rm_tree(tmp)
  if not ok then error(type(err) == "table" and err.message or err, 0) end
end)
end

test("plugin rules: manifest, checksum, types and the delegation check", function()
  local plugins = require("teia.service.plugins")
  require("teia.service.plugin_rules")
  require("teia.service.model_filter")
  local config = require("teia.config")
  local delegation = require("teia.delegation")
  local extensions = require("teia.service.extensions")
  local policy = require("teia.policy")
  local Turn = require("teia.turn")

  local orig_dir = config.dir
  local tmp = tmp_root .. "/teia-test-plugin-rules-" .. util.random_hex()
  assert(core.mkdir(tmp .. "/plugins"))
  config.dir = function() return tmp end

  local function write_plugin(folder, files)
    local dir = tmp .. "/plugins/" .. folder
    assert(core.mkdir(dir))
    for name, content in pairs(files) do
      local sub = name:match("^(.-)/")
      if sub and not core.stat(dir .. "/" .. sub) then assert(core.mkdir(dir .. "/" .. sub)) end
      util.write_file(dir .. "/" .. name, content)
    end
    return dir
  end
  local function manifest(id, extra)
    local m = { id = id, title = id }
    for k, v in pairs(extra or {}) do m[k] = v end
    return core.json_encode(m)
  end

  local rule_settings = {
    { key = "mode", type = "text", default = "allow" },
    { key = "label", type = "text", default = "limit" },
    { key = "max", type = "number", default = 3 },
    { key = "strict", type = "boolean", default = false },
    { key = "action", type = "select", options = { "block", "warn" }, default = "block" },
    { key = "tags", type = "list", default = { "a" } },
  }
  local rule_code = "local s = args.settings\n" ..
    "if s.mode == 'allow' then return { decision = 'allow' } end\n" ..
    "if s.mode == 'deny' then return { decision = 'deny', reason = 'refused by ' .. s.label } end\n" ..
    "if s.mode == 'garbage' then return 42 end\n" ..
    "error('rule exploded on purpose')"

  local ok, err = xpcall(function()
    local dir = write_plugin("kanban", {
      ["plugin.json"] = core.json_encode({ id = "kanban", title = "Kanban", version = "1.0",
        rules = { { id = "limit", title = "Card limit", on = "delegate", run = "limit.lua", settings = rule_settings } } }),
      ["view.html"] = "<h1>Kanban</h1>",
      ["rules/limit.lua"] = rule_code,
    })

    write_plugin("bad-rule-id", { ["plugin.json"] = manifest("bad-rule-id", { rules = { { id = "1bad", title = "x", on = "delegate", run = "a.lua" } } }), ["view.html"] = "<p>x</p>" })
    write_plugin("bad-on", { ["plugin.json"] = manifest("bad-on", { rules = { { id = "r", title = "x", on = "start", run = "a.lua" } } }), ["view.html"] = "<p>x</p>" })
    write_plugin("missing-run", { ["plugin.json"] = manifest("missing-run", { rules = { { id = "r", title = "x", on = "delegate", run = "ghost.lua" } } }), ["view.html"] = "<p>x</p>" })
    write_plugin("bad-settings", { ["plugin.json"] = manifest("bad-settings", { rules = { { id = "r", title = "x", on = "delegate", run = "a.lua", settings = { { key = "x", type = "nope" } } } } }), ["view.html"] = "<p>x</p>" })
    write_plugin("bad-select", { ["plugin.json"] = manifest("bad-select", { rules = { { id = "r", title = "x", on = "delegate", run = "a.lua", settings = { { key = "x", type = "select", options = { "a", "b" }, default = "c" } } } } }), ["view.html"] = "<p>x</p>" })
    write_plugin("unknown-rule", { ["plugin.json"] = manifest("unknown-rule", { rules = { { id = "r", title = "x", on = "delegate", run = "a.lua", when = "x" } } }), ["view.html"] = "<p>x</p>" })
    write_plugin("unknown-field", { ["plugin.json"] = manifest("unknown-field", { rules = { { id = "r", title = "x", on = "delegate", run = "a.lua", settings = { { key = "x", type = "text", placeholder = "y" } } } } }), ["view.html"] = "<p>x</p>" })
    write_plugin("options-text", { ["plugin.json"] = manifest("options-text", { rules = { { id = "r", title = "x", on = "delegate", run = "a.lua", settings = { { key = "x", type = "text", options = { "a" } } } } } }), ["view.html"] = "<p>x</p>" })
    local many = core.json_array()
    for i = 1, 5 do many[i] = { id = "r" .. i, title = "x", on = "delegate", run = "a.lua" } end
    write_plugin("many-rules", { ["plugin.json"] = manifest("many-rules", { rules = many }), ["view.html"] = "<p>x</p>" })

    local by_id = {}
    for _, item in ipairs(plugins.list()) do by_id[item.id] = item end
    assert(by_id["bad-rule-id"].problem:find("invalid rule id", 1, true), by_id["bad-rule-id"].problem)
    assert(by_id["bad-on"].problem:find("on must be delegate", 1, true), by_id["bad-on"].problem)
    assert(by_id["missing-run"].problem:find("missing rules directory", 1, true), by_id["missing-run"].problem)
    assert(by_id["bad-settings"].problem:find("type must be one of", 1, true), by_id["bad-settings"].problem)
    assert(by_id["bad-select"].problem:find("default must be one of its options", 1, true), by_id["bad-select"].problem)
    assert(by_id["unknown-rule"].problem == 'unknown key "when" in rule "r" in plugin.json', by_id["unknown-rule"].problem)
    assert(by_id["unknown-field"].problem:find('unknown key "placeholder" in settings field "x"', 1, true), by_id["unknown-field"].problem)
    assert(by_id["options-text"].problem == "rule r: settings field x: options is only allowed for a select field", by_id["options-text"].problem)
    assert(by_id["many-rules"].problem:find("at most 4 rules", 1, true), by_id["many-rules"].problem)

    local rev = plugins.review("kanban")
    eq(#rev.rules, 1)
    eq(rev.rules[1].id, "limit"); eq(rev.rules[1].file, "rules/limit.lua"); eq(rev.rules[1].code, rule_code)
    eq(rev.rules[1].settings[1].key, "mode")
    local names = {}
    for _, f in ipairs(rev.files) do names[#names + 1] = f.name end
    eq(table.concat(names, ","), "plugin.json,view.html,rules/limit.lua")
    local h0 = rev.checksum
    util.write_file(dir .. "/rules/limit.lua", "return { decision = 'allow' }")
    assert(plugins.review("kanban").checksum ~= h0)
    util.write_file(dir .. "/rules/limit.lua", rule_code)
    eq(plugins.review("kanban").checksum, h0)

    -- Not registered while pending. On a platform with a sandbox, approving registers the type and
    -- revoking drops it; one without cannot approve a plugin with rules at all (checked below).
    eq(extensions.spec("kanban/limit"), nil)
    if not util.is_macos and not util.is_windows then
      eq(plugins.approve("kanban", h0).state, "approved")
      local spec = extensions.spec("kanban/limit")
      assert(spec, "rule type not registered")
      eq(spec.title, "Card limit"); eq(spec.plugin, "kanban"); eq(spec.builtin, false); eq(spec.workspace, true)
      eq(#spec.fields, 6)
      local d = spec.defaults()
      eq(d.mode, "allow"); eq(d.max, 3); eq(d.strict, false); eq(d.action, "block"); eq(d.tags[1], "a")
      eq(spec.check(d).max, 3)
      throws("unknown setting", spec.check, { mode = "allow", label = "x", max = 1, strict = false, action = "block", tags = {}, extra = true })
      throws("is missing", spec.check, { mode = "allow" })
      throws("must be a number", spec.check, { mode = "allow", label = "x", max = "3", strict = false, action = "block", tags = {} })
      eq(plugins.revoke("kanban").state, "pending")
      eq(extensions.spec("kanban/limit"), nil)
    end

    -- Register refuses a duplicate; a built-in can never be replaced or dropped; a plain type can be.
    throws("already registered", extensions.register,
      { name = "model-filter", title = "x", defaults = function() return {} end, check = function(s) return s end })
    throws("cannot unregister", extensions.unregister, "model-filter")
    local tn = "temp-" .. util.random_hex()
    extensions.register({ name = tn, title = "Temp", defaults = function() return {} end, check = function(s) return s end })
    assert(extensions.spec(tn))
    eq(extensions.unregister(tn), true)
    eq(extensions.spec(tn), nil)

    if not util.is_macos and not util.is_windows then
      eq(plugins.approve("kanban", plugins.review("kanban").checksum).state, "approved")
      local ws = store.create_workspace("rule-ws-" .. util.random_hex())
      local bot_id = store.create_bot(ws, "RuleBot", "rule-bot-" .. util.random_hex())
      local chat_id = store.create_chat(core.cwd(), "m", ws)
      local fields = { mode = "deny", label = "no cards", max = 1, strict = false, action = "block", tags = {} }
      local inst = extensions.create(ws, { type = "kanban/limit", parent_key = "chat:" .. chat_id, settings = fields })
      local asked = 0
      local ctx = { cwd = core.cwd(), chat = chat_id, bot = store.bot(bot_id), workspace = ws,
        turn = Turn.new(), notify = function() end, approve = function() asked = asked + 1; return true end }
      local function authorize()
        local o = { agent = "aranha", mode = "edit", cwd = core.cwd(), prompt = "p" }
        local a, e = pcall(delegation.authorize, o, ctx)
        return a, e, o
      end
      local function set(mode)
        fields = { mode = mode, label = "no cards", max = 1, strict = false, action = "block", tags = {} }
        extensions.update(inst.id, { settings = fields })
      end

      asked = 0
      local a, e, o = authorize()
      eq(a, false); eq(asked, 0) -- the rule refuses before the question is asked
      assert(tostring(e):find("refused by no cards", 1, true), tostring(e))
      assert(tostring(e):find("kanban/limit", 1, true), tostring(e))
      assert(tostring(e):find("#" .. inst.id, 1, true), tostring(e))
      eq(o.alone, true)

      asked = 0
      set("allow"); a, e, o = authorize(); eq(a, true); eq(o.alone, true); eq(asked, 1)
      set("garbage"); asked = 0; a, e = authorize(); eq(a, false); eq(asked, 0); assert(tostring(e):find("gave no answer", 1, true), tostring(e))
      set("error"); a, e = authorize(); eq(a, false); assert(tostring(e):find("rule exploded", 1, true), tostring(e))

      -- With a policy the check still runs, before the question and after the cwd is resolved.
      set("deny"); ctx.policy = policy.preset("ask"); asked = 0
      a, e = authorize(); eq(a, false); eq(asked, 0); assert(tostring(e):find("refused by no cards", 1, true), tostring(e))
      ctx.policy = nil

      -- Revoking drops the type and the check: the same plan goes through.
      plugins.revoke("kanban")
      eq(extensions.spec("kanban/limit"), nil)
      a, e, o = authorize(); eq(a, true)
    end
  end, debug.traceback)

  store.set_setting("plugins", "")
  config.dir = orig_dir
  rm_tree(tmp)
  plugins.sync() -- drop any rule type left in the registry
  if not ok then error(type(err) == "table" and err.message or err, 0) end
end)

if not util.is_macos and not util.is_windows then
test("plugin rules: a changed plugin drops what it registered when a rule refuses", function()
  local plugins = require("teia.service.plugins")
  require("teia.service.plugin_rules")
  require("teia.service.model_filter")
  local config = require("teia.config")
  local delegation = require("teia.delegation")
  local extensions = require("teia.service.extensions")
  local skills = require("teia.skills")
  local tools = require("teia.tools")
  local Turn = require("teia.turn")

  local orig_dir = config.dir
  local tmp = tmp_root .. "/teia-test-plugin-rule-drift-" .. util.random_hex()
  assert(core.mkdir(tmp .. "/plugins"))
  config.dir = function() return tmp end

  local function has_skill(rel)
    for _, s in ipairs(skills.list()) do if s.path == rel then return true end end
    return false
  end

  local dir = tmp .. "/plugins/drift"
  assert(core.mkdir(dir))
  assert(core.mkdir(dir .. "/rules"))
  assert(core.mkdir(dir .. "/tools"))
  util.write_file(dir .. "/plugin.json", core.json_encode({
    id = "drift", title = "Drift", tools = { "probe" },
    rules = { { id = "check", title = "Check", on = "delegate", run = "check.lua" } },
  }))
  util.write_file(dir .. "/view.html", "<p>x</p>")
  util.write_file(dir .. "/SKILL.md", "---\nname: drift\ndescription: Drift\n---\n# Drift\n")
  util.write_file(dir .. "/rules/check.lua", "return { decision = 'allow' }")
  util.write_file(dir .. "/tools/probe.json", '{"description":"x","parameters":{},"required":[]}')
  util.write_file(dir .. "/tools/probe.lua", "return 1")
  util.write_file(dir .. "/tools/probe.test.lua", "assert(tool({}) == 1)")

  local ok, err = xpcall(function()
    eq(plugins.approve("drift", plugins.review("drift").checksum).state, "approved")
    assert(tools.get("drift__probe"))
    eq(tools.GROUPS["plugins_drift"][1], "drift__probe")
    eq(has_skill("plugins/drift/SKILL.md"), true)
    assert(extensions.spec("drift/check"))

    local ws = store.create_workspace("drift-ws-" .. util.random_hex())
    local bot_id = store.create_bot(ws, "DriftBot", "drift-bot-" .. util.random_hex())
    local chat_id = store.create_chat(core.cwd(), "m", ws)
    extensions.create(ws, { type = "drift/check", parent_key = "chat:" .. chat_id, settings = {} })
    local ctx = { cwd = core.cwd(), chat = chat_id, bot = store.bot(bot_id), workspace = ws,
      turn = Turn.new(), notify = function() end, approve = function() return true end }
    local o = { agent = "aranha", mode = "edit", cwd = core.cwd(), prompt = "p" }
    local a, e = pcall(delegation.authorize, o, ctx)
    eq(a, true) -- the rule allows the worker

    -- A change on disk: the rule refuses because the plugin is no longer approved at that checksum, and
    -- everything the plugin registered goes away with it, not only on the next full scan.
    util.write_file(dir .. "/rules/check.lua", "return { decision = 'deny', reason = 'changed' }")
    a, e = pcall(delegation.authorize, o, ctx)
    eq(a, false)
    assert(tostring(e):find("no longer approved", 1, true), tostring(e))
    assert(tostring(e):find("drift/check", 1, true), tostring(e))
    eq(tools.get("drift__probe"), nil)
    eq(tools.GROUPS["plugins_drift"], nil)
    eq(has_skill("plugins/drift/SKILL.md"), false)
    eq(extensions.spec("drift/check"), nil)
  end, debug.traceback)

  store.set_setting("plugins", "")
  config.dir = orig_dir
  rm_tree(tmp)
  plugins.sync()
  if not ok then error(type(err) == "table" and err.message or err, 0) end
end)

test("plugin rules: tool_call hook approves, denies, respects off, and drops on disk change", function()
  local plugins = require("teia.service.plugins")
  require("teia.service.plugin_rules")
  require("teia.service.model_filter")
  require("teia.service.workflows")
  local config = require("teia.config")
  local extensions = require("teia.service.extensions")
  local tools = require("teia.tools")
  local Turn = require("teia.turn")

  local orig_dir = config.dir
  local tmp = tmp_root .. "/teia-test-plugin-tool-rule-" .. util.random_hex()
  assert(core.mkdir(tmp .. "/plugins"))
  config.dir = function() return tmp end

  local dir = tmp .. "/plugins/guard"
  assert(core.mkdir(dir))
  assert(core.mkdir(dir .. "/rules"))
  util.write_file(dir .. "/plugin.json", core.json_encode({
    id = "guard", title = "Guard",
    rules = {
      {
        id = "gate", title = "Tool gate", on = "tool_call", run = "gate.lua",
        settings = { { key = "mode", type = "text", default = "allow" } },
      },
    },
  }))
  util.write_file(dir .. "/view.html", "<p>guard</p>")
  util.write_file(dir .. "/rules/gate.lua",
    "if args.event ~= 'tool_call' then error('expected tool_call') end\n" ..
    "if type(args.tool) ~= 'table' or type(args.tool.name) ~= 'string' or type(args.tool.args) ~= 'table' then error('missing tool') end\n" ..
    "if args.settings.mode == 'deny' then return { decision = 'deny', reason = 'blocked by test rule' } end\n" ..
    "return { decision = 'allow' }\n")

  local ran = 0
  tools.register({
    name = "guard_probe_tool",
    description = "probe tool for tool_call rule",
    parameters = { x = { type = "number", description = "x" } },
    required = {},
    run = function()
      ran = ran + 1
      return "probe-ok"
    end,
  })

  local ok, err = xpcall(function()
    eq(plugins.approve("guard", plugins.review("guard").checksum).state, "approved")

    local hooks = {}
    for _, t in ipairs(extensions.types()) do hooks[t.name] = t.hook end
    eq(hooks["guard/gate"], "tool_call")
    eq(hooks["model-filter"], "delegate")
    eq(hooks["workflow"], "workflow")

    local ws = store.create_workspace("guard-ws-" .. util.random_hex())
    local bot_id = store.create_bot(ws, "GuardBot", "guard-bot-" .. util.random_hex())
    local chat_id = store.create_chat(core.cwd(), "m", ws)
    local inst = extensions.create(ws, {
      type = "guard/gate",
      parent_key = "chat:" .. chat_id,
      settings = { mode = "deny" },
    })
    local ctx = {
      cwd = core.cwd(), chat = chat_id, bot = store.bot(bot_id), workspace = ws,
      turn = Turn.new(), notify = function() end, approve = function() return true end,
    }

    local res, ok_call = tools.call("guard_probe_tool", '{"x":1}', ctx)
    eq(ok_call, false)
    assert(res:find("blocked by test rule", 1, true), res)
    eq(ran, 0)

    extensions.update(inst.id, { settings = { mode = "allow" } })
    res, ok_call = tools.call("guard_probe_tool", '{"x":1}', ctx)
    eq(ok_call, true)
    eq(res, "probe-ok")
    eq(ran, 1)

    extensions.update(inst.id, { off = true, settings = { mode = "deny" } })
    res, ok_call = tools.call("guard_probe_tool", '{"x":1}', ctx)
    eq(ok_call, true)
    eq(res, "probe-ok")
    eq(ran, 2)

    extensions.update(inst.id, { off = false, settings = { mode = "allow" } })
    util.write_file(dir .. "/rules/gate.lua", "return { decision = 'allow' }")
    res, ok_call = tools.call("guard_probe_tool", '{"x":1}', ctx)
    eq(ok_call, false)
    assert(res:find("no longer approved", 1, true), res)
    eq(ran, 2)
    eq(extensions.spec("guard/gate"), nil)
  end, debug.traceback)

  tools.unregister("guard_probe_tool")
  store.set_setting("plugins", "")
  config.dir = orig_dir
  rm_tree(tmp)
  plugins.sync()
  if not ok then error(type(err) == "table" and err.message or err, 0) end
end)

test("plugin rules: delegate.rewrite supports rewrite and ask decisions, enforces permission and ordering", function()
  if util.is_macos or util.is_windows then return end
  local plugins = require("teia.service.plugins")
  require("teia.service.plugin_rules")
  local config = require("teia.config")
  local delegation = require("teia.delegation")
  local extensions = require("teia.service.extensions")
  local Turn = require("teia.turn")

  local orig_dir = config.dir
  local tmp = tmp_root .. "/teia-test-plugin-rewrite-" .. util.random_hex()
  assert(core.mkdir(tmp .. "/plugins"))
  config.dir = function() return tmp end

  local function write_plugin(folder, manifest_tbl, rule_code)
    local dir = tmp .. "/plugins/" .. folder
    assert(core.mkdir(dir))
    assert(core.mkdir(dir .. "/rules"))
    util.write_file(dir .. "/plugin.json", core.json_encode(manifest_tbl))
    util.write_file(dir .. "/rules/rule.lua", rule_code)
    return dir
  end

  local ok, err = xpcall(function()
    -- 1. Without delegate.rewrite, a rule returning "rewrite" is refused on approve().
    write_plugin("no-perm", {
      id = "no-perm", title = "No Perm",
      rules = { { id = "rw", title = "RW", on = "delegate", run = "rule.lua" } },
    }, "return { decision = 'rewrite', worker = { model = 'fake/m2' } }\n")
    local no_perm_rev = plugins.review("no-perm")
    throws("delegate.rewrite", plugins.approve, "no-perm", no_perm_rev.checksum)

    -- 2. With delegate.rewrite, rewrite and ask decisions work and enforce allowed worker keys.
    write_plugin("z-rewriter", {
      id = "z-rewriter", title = "Rewriter",
      permissions = { "delegate.rewrite" },
      rules = {
        {
          id = "rw", title = "Rewriter", on = "delegate", run = "rule.lua",
          settings = { { key = "mode", type = "text", default = "rewrite" } },
        },
      },
    },
      "local m = args.settings.mode\n" ..
      "if m == 'rewrite' then\n" ..
      "  return { decision = 'rewrite', worker = { agent = 'claude', model = 'fake/m2', effort = 'high' }, note = 'switched' }\n" ..
      "elseif m == 'bad-mode' then\n" ..
      "  return { decision = 'rewrite', worker = { mode = 'edit' } }\n" ..
      "elseif m == 'bad-cwd' then\n" ..
      "  return { decision = 'rewrite', worker = { cwd = '/tmp' } }\n" ..
      "elseif m == 'ask' then\n" ..
      "  return { decision = 'ask', question = 'Pick one', options = { { label = 'A', agent = 'claude', model = 'm1' }, { label = 'B', agent = 'claude', model = 'm2' } }, default = 2 }\n" ..
      "elseif m == 'block-target' then\n" ..
      "  return { decision = 'rewrite', worker = { agent = 'claude', model = 'blocked-model' } }\n" ..
      "end\n" ..
      "return { decision = 'allow' }\n")
    eq(plugins.approve("z-rewriter", plugins.review("z-rewriter").checksum).state, "approved")

    local ws = store.create_workspace("rw-ws-" .. util.random_hex())
    local bot_id = store.create_bot(ws, "RwBot", "rw-bot-" .. util.random_hex())
    local chat_id = store.create_chat(core.cwd(), "m", ws)
    local inst = extensions.create(ws, {
      type = "z-rewriter/rw", parent_key = "chat:" .. chat_id, settings = { mode = "rewrite" },
    })

    local notes, asks = {}, {}
    local approve_fn = function() return true end
    local function make_ctx(with_approve)
      return {
        cwd = core.cwd(), chat = chat_id, bot = store.bot(bot_id), workspace = ws,
        turn = Turn.new(),
        notify = function(msg) notes[#notes + 1] = msg end,
        approve = with_approve and function(q, opts)
          asks[#asks + 1] = { q = q, opts = opts }
          return approve_fn(q, opts)
        end or nil,
      }
    end
    local function authorize(with_approve)
      local o = { agent = "aranha", mode = "edit", cwd = core.cwd(), prompt = "p" }
      local a, e = pcall(delegation.authorize, o, make_ctx(with_approve))
      return a, e, o
    end

    -- Rewrite applies agent, model, effort and notifies with note.
    notes = {}
    local a, e, o = authorize(true)
    eq(a, true)
    eq(o.agent, "claude"); eq(o.model, "fake/m2"); eq(o.effort, "high")
    assert(#notes >= 1 and notes[1]:find("switched", 1, true), tostring(notes[1]))

    -- Forbidden worker keys (mode, cwd) are refused.
    extensions.update(inst.id, { settings = { mode = "bad-mode" } })
    a, e = authorize(true)
    eq(a, false)
    assert(tostring(e):find('unknown worker key "mode"', 1, true), tostring(e))

    extensions.update(inst.id, { settings = { mode = "bad-cwd" } })
    a, e = authorize(true)
    eq(a, false)
    assert(tostring(e):find('unknown worker key "cwd"', 1, true), tostring(e))

    -- Ask decision: passes options to ctx.approve and applies chosen option.
    extensions.update(inst.id, { settings = { mode = "ask" } })
    approve_fn = function(q) return q == "Pick one" and "2" or true end
    asks = {}
    a, e, o = authorize(true)
    eq(a, true)
    assert(#asks >= 1)
    eq(asks[1].q, "Pick one")
    assert(type(asks[1].opts) == "table" and #asks[1].opts == 3)
    eq(asks[1].opts[1].label, "A"); eq(asks[1].opts[2].label, "B"); eq(asks[1].opts[2].default, true)
    eq(asks[1].opts[3].id, "cancel")
    eq(o.agent, "claude"); eq(o.model, "m2")

    -- Ask decision: refuses when user declines.
    approve_fn = function() return false end
    a, e = authorize(true)
    eq(a, false)
    assert(tostring(e):find("did not authorize", 1, true), tostring(e))

    -- Ask decision: refuses when ctx.approve is nil (non-interactive).
    a, e = authorize(false)
    eq(a, false)
    assert(tostring(e):find("no interactive approval", 1, true), tostring(e))

    -- 3. Ordering check: a-blocker sorts before z-rewriter alphabetically, yet z-rewriter
    -- (having delegate.rewrite) runs first and rewrites model to "blocked-model", then
    -- a-blocker sees "blocked-model" and refuses the delegation.
    write_plugin("a-blocker", {
      id = "a-blocker", title = "Blocker",
      rules = { { id = "deny", title = "Deny", on = "delegate", run = "rule.lua" } },
    },
      "if args.worker.model == 'blocked-model' then\n" ..
      "  return { decision = 'deny', reason = 'model was blocked after rewrite' }\n" ..
      "end\n" ..
      "return { decision = 'allow' }\n")
    eq(plugins.approve("a-blocker", plugins.review("a-blocker").checksum).state, "approved")
    extensions.create(ws, { type = "a-blocker/deny", parent_key = "chat:" .. chat_id, settings = {} })
    extensions.update(inst.id, { settings = { mode = "block-target" } })

    a, e = authorize(true)
    eq(a, false)
    assert(tostring(e):find("model was blocked after rewrite", 1, true), tostring(e))
  end, debug.traceback)

  store.set_setting("plugins", "")
  config.dir = orig_dir
  rm_tree(tmp)
  plugins.sync()
  if not ok then error(type(err) == "table" and err.message or err, 0) end
end)

test("plugins: view is optional for rule-only or tool-only plugins", function()
  local plugins = require("teia.service.plugins")
  require("teia.service.plugin_rules")
  local config = require("teia.config")
  local extensions = require("teia.service.extensions")

  local orig_dir = config.dir
  local tmp = tmp_root .. "/teia-test-plugin-viewless-" .. util.random_hex()
  assert(core.mkdir(tmp .. "/plugins"))
  config.dir = function() return tmp end

  local rule_dir = tmp .. "/plugins/ruleonly"
  assert(core.mkdir(rule_dir))
  assert(core.mkdir(rule_dir .. "/rules"))
  util.write_file(rule_dir .. "/plugin.json", core.json_encode({
    id = "ruleonly", title = "Rule Only",
    rules = {
      { id = "check", title = "Check", on = "delegate", run = "check.lua" },
    },
  }))
  util.write_file(rule_dir .. "/rules/check.lua", "return { decision = 'allow' }\n")

  local bare_dir = tmp .. "/plugins/bare"
  assert(core.mkdir(bare_dir))
  util.write_file(bare_dir .. "/plugin.json", core.json_encode({
    id = "bare", title = "Bare",
  }))

  local ok, err = xpcall(function()
    local rule_entry = plugins.get("ruleonly")
    eq(rule_entry.state, "pending")
    eq(rule_entry.problem, nil)

    local rev = plugins.review("ruleonly")
    eq(rev.view, nil)

    local app = plugins.approve("ruleonly", rev.checksum)
    eq(app.state, "approved")
    assert(extensions.spec("ruleonly/check") ~= nil)

    for _, a in ipairs(plugins.approved()) do
      assert(a.id ~= "ruleonly", "viewless plugin should not appear in plugins.approved()")
    end

    local v_ok, v_err = pcall(plugins.view, "ruleonly")
    eq(v_ok, false)
    eq(v_err.status, 404)

    local bare_entry = plugins.get("bare")
    eq(bare_entry.state, "problem")
    assert(type(bare_entry.problem) == "string" and #bare_entry.problem > 0)
  end, debug.traceback)

  store.set_setting("plugins", "")
  config.dir = orig_dir
  rm_tree(tmp)
  plugins.sync()
  if not ok then error(type(err) == "table" and err.message or err, 0) end
end)

test("guardrails: model-guard, protected-paths, command-safety, and prompt-gate", function()
  require("teia.service.guardrails")
  require("teia.tools_fs")
  require("teia.tools_code")
  local delegation = require("teia.delegation")
  local extensions = require("teia.service.extensions")
  local tools = require("teia.tools")
  local Turn = require("teia.turn")

  local by_name = {}
  for _, t in ipairs(extensions.types()) do by_name[t.name] = t end
  local expected = {
    ["guardrails/model-guard"] = "delegate",
    ["guardrails/protected-paths"] = "tool_call",
    ["guardrails/command-safety"] = "tool_call",
    ["guardrails/prompt-gate"] = "delegate",
  }
  for name, hook in pairs(expected) do
    local t = by_name[name]
    assert(t, "missing extension type: " .. name)
    eq(t.builtin, true)
    eq(t.plugin, "guardrails")
    eq(t.hook, hook)
  end

  local tmp = tmp_root .. "/teia-test-guardrails-" .. util.random_hex()
  assert(core.mkdir(tmp .. "/src"))
  assert(core.mkdir(tmp .. "/third_party"))
  util.write_file(tmp .. "/src/main.c", "int main(void) { return 0; }\n")
  util.write_file(tmp .. "/third_party/foo.c", "int foo(void) { return 1; }\n")
  util.write_file(tmp .. "/.env", "SECRET=1\n")

  local ws = store.create_workspace("guardrails-ws-" .. util.random_hex())
  local bot_id = store.create_bot(ws, "GuardrailsBot", "guardrails-bot-" .. util.random_hex())
  local chat_id = store.create_chat(tmp, "m", ws)
  local ctx = {
    cwd = tmp, chat = chat_id, bot = store.bot(bot_id), workspace = ws,
    turn = Turn.new(), notify = function() end, approve = function() return true end,
  }

  local ok, err = xpcall(function()
    -- guardrails/model-guard
    local mg = extensions.create(ws, {
      type = "guardrails/model-guard",
      parent_key = "chat:" .. chat_id,
      settings = {
        blocked_models = { "opus" },
        blocked_agents = { "codex" },
        read_only_agents = { "claude" },
      },
    })
    local d_ok, d_err = pcall(delegation.authorize, {
      agent = "aranha", model = "claude-opus-4", mode = "edit", cwd = tmp, prompt = "do work",
    }, ctx)
    eq(d_ok, false)
    assert(tostring(d_err):find("blocked model", 1, true), tostring(d_err))

    d_ok, d_err = pcall(delegation.authorize, {
      agent = "codex", model = "gpt-5", mode = "read", cwd = tmp, prompt = "do work",
    }, ctx)
    eq(d_ok, false)
    assert(tostring(d_err):find("blocked agent", 1, true), tostring(d_err))

    d_ok, d_err = pcall(delegation.authorize, {
      agent = "claude", model = "claude-sonnet-4", mode = "edit", cwd = tmp, prompt = "do work",
    }, ctx)
    eq(d_ok, false)
    assert(tostring(d_err):find("only in read mode", 1, true), tostring(d_err))

    d_ok = pcall(delegation.authorize, {
      agent = "claude", model = "claude-sonnet-4", mode = "read", cwd = tmp, prompt = "do work",
    }, ctx)
    eq(d_ok, true)

    extensions.update(mg.id, { off = true })
    d_ok = pcall(delegation.authorize, {
      agent = "codex", model = "claude-opus-4", mode = "edit", cwd = tmp, prompt = "do work",
    }, ctx)
    eq(d_ok, true)

    -- guardrails/protected-paths
    local pp = extensions.create(ws, {
      type = "guardrails/protected-paths",
      parent_key = "chat:" .. chat_id,
      settings = { paths = { "third_party/", ".env" }, block_read = false },
    })
    local res, t_ok = tools.call("edit_file", core.json_encode({
      path = "third_party/foo.c", old_text = "return 1;", new_text = "return 2;",
    }), ctx)
    eq(t_ok, false)
    assert(res:find("protected-paths", 1, true), res)

    res, t_ok = tools.call("write_file", core.json_encode({
      path = ".env", content = "SECRET=2\n",
    }), ctx)
    eq(t_ok, false)
    assert(res:find("protected-paths", 1, true), res)

    res, t_ok = tools.call("edit_file", core.json_encode({
      path = "src/main.c", old_text = "return 0;", new_text = "return 42;",
    }), ctx)
    eq(t_ok, true)

    res, t_ok = tools.call("read_file", core.json_encode({ path = ".env" }), ctx)
    eq(t_ok, true)

    extensions.update(pp.id, { settings = { paths = { "third_party/", ".env" }, block_read = true } })
    res, t_ok = tools.call("read_file", core.json_encode({ path = ".env" }), ctx)
    eq(t_ok, false)
    assert(res:find("protected-paths", 1, true), res)
    extensions.update(pp.id, { off = true })

    -- guardrails/command-safety
    local cs = extensions.create(ws, {
      type = "guardrails/command-safety",
      parent_key = "chat:" .. chat_id,
      settings = { blocked_patterns = { "rm -rf", "git push --force" } },
    })
    res, t_ok = tools.call("run_command", core.json_encode({ command = "git push --force" }), ctx)
    eq(t_ok, false)
    assert(res:find("command-safety", 1, true), res)

    res, t_ok = tools.call("run_command", core.json_encode({ command = "rm -rf /tmp/x" }), ctx)
    eq(t_ok, false)
    assert(res:find("command-safety", 1, true), res)

    res, t_ok = tools.call("run_command", core.json_encode({ command = "git status" }), ctx)
    eq(t_ok, true)
    extensions.update(cs.id, { off = true })

    -- guardrails/prompt-gate
    extensions.create(ws, {
      type = "guardrails/prompt-gate",
      parent_key = "chat:" .. chat_id,
      settings = { min_chars = 40, edit_only = true },
    })
    d_ok, d_err = pcall(delegation.authorize, {
      agent = "aranha", mode = "edit", cwd = tmp, prompt = "short prompt",
    }, ctx)
    eq(d_ok, false)
    assert(tostring(d_err):find("prompt-gate", 1, true), tostring(d_err))

    d_ok = pcall(delegation.authorize, {
      agent = "aranha", mode = "read", cwd = tmp, prompt = "short prompt",
    }, ctx)
    eq(d_ok, true)

    d_ok = pcall(delegation.authorize, {
      agent = "aranha", mode = "edit", cwd = tmp,
      prompt = "Investigate and fix the bug in src/main.c with unit tests.",
    }, ctx)
    eq(d_ok, true)
  end, debug.traceback)

  rm_tree(tmp)
  if not ok then error(type(err) == "table" and err.message or err, 0) end
end)
end

-- Plugin skills get their own budget: they are appended after every other skill, never replacing one.
test("skills: plugin skills have a separate budget", function()
  local skills = require("teia.skills")
  local made = {}
  local function add(rel)
    skills.register(rel, "---\nname: " .. rel .. "\ndescription: d\n---\n# x\n")
    made[#made + 1] = rel
  end
  local ok, err = xpcall(function()
    for i = 1, 35 do add(("zz-budget-%02d/SKILL.md"):format(i)) end
    for i = 1, 20 do add(("plugins/budget-%02d/SKILL.md"):format(i)) end
    local plain, plugin, found = 0, 0, {}
    for _, s in ipairs(skills.list()) do
      if s.path:sub(1, 8) == "plugins/" then
        plugin = plugin + 1
      else
        plain = plain + 1
        found[s.path] = true
      end
    end
    -- Every non-plugin stays; the plugin list is capped on its own.
    for i = 1, 35 do eq(found[("zz-budget-%02d/SKILL.md"):format(i)], true) end
    assert(plain >= 41, plain)
    eq(plugin, 8)
  end, debug.traceback)
  for _, rel in ipairs(made) do skills.register(rel, nil) end
  if not ok then error(type(err) == "table" and err.message or err, 0) end
end)

-- An inactive plugin skill is filtered out before the budget is spent, so an active one is not lost.
test("skills: plugin skill budget counts only active skills", function()
  local skills = require("teia.skills")
  local made = {}
  local function add(rel, groups)
    skills.register(rel, "---\nname: " .. rel .. "\ndescription: d\n---\n# x\n", groups and { groups = groups })
    made[#made + 1] = rel
  end
  local ok, err = xpcall(function()
    for i = 1, 10 do add(("plugins/aa-idle-%02d/SKILL.md"):format(i), { "idle" }) end
    for i = 1, 8 do add(("plugins/zz-on-%02d/SKILL.md"):format(i), { "on" }) end
    -- Without a filter the inactive ones sort first and spend the 8-skill plugin budget.
    local all, idle = 0, 0
    for _, s in ipairs(skills.list()) do
      if s.path:sub(1, 8) == "plugins/" then
        all = all + 1
        if s.path:find("aa%-idle") then idle = idle + 1 end
      end
    end
    eq(all, 8); assert(idle > 0, "the inactive skills sort first")
    -- For a conversation with only the "on" group the inactive are gone and the active ones fit.
    local on = 0
    for _, s in ipairs(skills.list({ active_groups = { on = true } })) do
      if s.path:sub(1, 8) == "plugins/" then
        assert(s.path:find("zz%-on"), s.path)
        on = on + 1
      end
    end
    eq(on, 8)
  end, debug.traceback)
  for _, rel in ipairs(made) do skills.register(rel, nil) end
  if not ok then error(type(err) == "table" and err.message or err, 0) end
end)

test("plugins: a vanished skill past the plugin budget is still dropped", function()
  local plugins = require("teia.service.plugins")
  local config = require("teia.config")
  local skills = require("teia.skills")
  local orig_dir = config.dir
  local tmp = tmp_root .. "/teia-test-plugin-skill-drop-" .. util.random_hex()
  assert(core.mkdir(tmp .. "/plugins"))
  config.dir = function() return tmp end

  local function write_skill_plugin(id)
    local dir = tmp .. "/plugins/" .. id
    assert(core.mkdir(dir))
    util.write_file(dir .. "/plugin.json", ('{"id":"%s","title":"%s"}'):format(id, id))
    util.write_file(dir .. "/view.html", "<p>x</p>")
    util.write_file(dir .. "/SKILL.md", ("---\nname: %s\ndescription: d\n---\n# %s\n"):format(id, id))
    return dir
  end

  local ok, err = xpcall(function()
    local ids = {}
    for i = 1, 9 do
      local id = ("skill-%02d"):format(i)
      ids[#ids + 1] = id
      write_skill_plugin(id)
      eq(plugins.approve(id, plugins.review(id).checksum).state, "approved")
    end
    -- All nine are readable even though skills.list() only shows eight.
    for _, id in ipairs(ids) do
      local rel = "plugins/" .. id .. "/SKILL.md"
      eq(skills.read_info(rel).path, rel)
    end
    -- skills.list() cuts the last one on purpose; the bug is that it also hid it from the drop.
    local listed = {}
    for _, s in ipairs(skills.list()) do listed[s.path] = true end
    eq(listed["plugins/skill-01/SKILL.md"], true)
    eq(listed["plugins/skill-09/SKILL.md"], nil)

    -- Remove the folder that sorts last: skills.list() never saw its skill, so only the plugin's own
    -- registry can drop it.
    rm_tree(tmp .. "/plugins/skill-09")
    plugins.scan()
    eq(pcall(skills.read_info, "plugins/skill-09/SKILL.md"), false)
    for i = 1, 8 do
      local id = ("skill-%02d"):format(i)
      local rel = "plugins/" .. id .. "/SKILL.md"
      eq(skills.read_info(rel).path, rel)
    end
  end, debug.traceback)

  store.set_setting("plugins", "")
  plugins.sync() -- with the temporary config, to drop what the scan registered
  config.dir = orig_dir
  rm_tree(tmp)
  if not ok then error(type(err) == "table" and err.message or err, 0) end
end)

test("mcp_client and mcp_servers: stdio probe, tool registration, call_tool, toggle, and remove", function()
  local config = require("teia.config")
  local tools = require("teia.tools")
  local mcp_servers = require("teia.service.mcp_servers")

  local orig_dir = config.dir
  local tmp = tmp_root .. "/teia-test-mcp-" .. util.random_hex()
  assert(core.mkdir(tmp))
  config.dir = function() return tmp end

  local script_path = tmp .. "/fake_mcp.lua"
  util.write_file(script_path, [[
local core = require("teia.core")
while true do
  local line = io.read("*l")
  if not line then break end
  if line:match("%S") then
    local msg = core.json_decode(line)
    if type(msg) == "table" and msg.id ~= nil then
      local res
      if msg.method == "initialize" then
        res = {
          protocolVersion = "2024-11-05",
          capabilities = {},
          serverInfo = { name = "fake-mcp", version = "1.0" },
        }
      elseif msg.method == "tools/list" then
        res = {
          tools = {
            {
              name = "echo",
              description = "Echo input text",
              inputSchema = {
                type = "object",
                properties = { text = { type = "string", description = "Text to echo" } },
                required = { "text" },
              },
            },
          },
        }
      elseif msg.method == "tools/call" then
        local text = msg.params and msg.params.arguments and msg.params.arguments.text or ""
        res = { content = { { type = "text", text = "echo:" .. tostring(text) } } }
      else
        res = {}
      end
      io.write(assert(core.json_encode({ jsonrpc = "2.0", id = msg.id, result = res })) .. "\n")
      io.flush()
    end
  end
end
]])

  local ok, err = xpcall(function()
    local saved = mcp_servers.save({
      id = "demo",
      command = assert(core.exepath()),
      args = { script_path },
    })
    eq(saved.id, "demo")
    eq(saved.enabled, true)
    assert(core.stat(tmp .. "/mcp.json"), "mcp.json should be persisted")

    local probed = mcp_servers.probe("demo")
    eq(probed.status, "connected")
    eq(#probed.tools, 1)
    eq(probed.tools[1].name, "echo")
    assert(tools.GROUPS["mcp_demo"], "group mcp_demo should be registered")
    eq(tools.GROUPS["mcp_demo"][1], "mcp_demo__echo")

    local denied_res, denied_ok = tools.call("mcp_demo__echo", '{"text":"hi"}', {
      approve = function() return false end,
    })
    eq(denied_ok, false)
    assert(denied_res:find("did not authorize", 1, true), denied_res)

    local ok_res, ok_flag = tools.call("mcp_demo__echo", '{"text":"hi"}', {
      approve = function() return true end,
    })
    eq(ok_flag, true)
    eq(ok_res, "echo:hi")

    local toggled = mcp_servers.toggle("demo", false)
    eq(toggled.enabled, false)
    eq(toggled.status, "disabled")
    eq(tools.GROUPS["mcp_demo"], nil)

    local removed = mcp_servers.remove("demo")
    eq(removed.ok, true)
    eq(#mcp_servers.list().servers, 0)
    local raw = assert(util.read_file(tmp .. "/mcp.json", 4096))
    local decoded = assert(core.json_decode(raw))
    eq(next(decoded.mcpServers), nil)
  end, debug.traceback)

  pcall(mcp_servers.shutdown)
  config.dir = orig_dir
  rm_tree(tmp)
  if not ok then error(type(err) == "table" and err.message or err, 0) end
end)

test("mcp_discover: reads Claude, Gemini, OpenCode, and Codex configs without leaking secrets", function()
  local mcp_discover = require("teia.service.mcp_discover")
  local fake_home = tmp_root .. "/teia-test-discover-" .. util.random_hex()
  assert(core.mkdir(fake_home))
  assert(core.mkdir(fake_home .. "/.gemini"))
  assert(core.mkdir(fake_home .. "/.config"))
  assert(core.mkdir(fake_home .. "/.config/opencode"))
  assert(core.mkdir(fake_home .. "/.codex"))

  local ok, err = xpcall(function()
    util.write_file(fake_home .. "/.claude.json", assert(core.json_encode({
      mcpServers = {
        ["Claude Tools"] = {
          command = "node",
          args = { "srv.js" },
          env = { SECRET_KEY = "super-secret" },
        },
        broken = "not-a-table",
      },
    })))

    util.write_file(fake_home .. "/.gemini/settings.json", assert(core.json_encode({
      mcpServers = {
        gemHttp = {
          httpUrl = "https://example.com/mcp",
          headers = { Authorization = "Bearer top-secret" },
        },
      },
    })))

    util.write_file(fake_home .. "/.config/opencode/opencode.json", assert(core.json_encode({
      mcp = {
        localSrv = {
          type = "local",
          command = { "bun", "x", "oc-srv" },
        },
        remoteSrv = {
          type = "remote",
          url = "https://opencode.example/mcp",
        },
      },
    })))

    util.write_file(fake_home .. "/.codex/config.toml", [[
[mcp_servers.my_codex]
command = "npx"
args = ["-y", "srv"]
env = { TOKEN = "codex-secret" }
]])

    local res = mcp_discover.discover(fake_home)
    assert(type(res) == "table" and type(res.servers) == "table", "expected servers table")
    eq(#res.servers, 5)

    local by_key = {}
    for _, s in ipairs(res.servers) do
      by_key[s.source .. ":" .. s.id] = s
    end

    local claude = assert(by_key["claude:claude-tools"], "missing claude server")
    eq(claude.transport, "stdio")
    eq(claude.command, "node")
    eq(claude.args[1], "srv.js")
    eq(claude.has_env, true)

    local codex = assert(by_key["codex:my_codex"], "missing codex server")
    eq(codex.transport, "stdio")
    eq(codex.command, "npx")
    eq(codex.args[1], "-y")
    eq(codex.args[2], "srv")
    eq(codex.has_env, true)

    local gemini = assert(by_key["gemini:gemhttp"], "missing gemini server")
    eq(gemini.transport, "http")
    eq(gemini.url, "https://example.com/mcp")
    eq(gemini.has_env, true)

    local oc_local = assert(by_key["opencode:localsrv"], "missing opencode local server")
    eq(oc_local.transport, "stdio")
    eq(oc_local.command, "bun")
    eq(oc_local.args[1], "x")
    eq(oc_local.args[2], "oc-srv")
    eq(oc_local.has_env, false)

    local oc_remote = assert(by_key["opencode:remotesrv"], "missing opencode remote server")
    eq(oc_remote.transport, "http")
    eq(oc_remote.url, "https://opencode.example/mcp")
    eq(oc_remote.has_env, false)

    local encoded = assert(core.json_encode(res))
    for _, secret in ipairs({ "super-secret", "top-secret", "codex-secret", "SECRET_KEY", "Authorization" }) do
      assert(not encoded:find(secret, 1, true), "secret leaked in discover output: " .. secret)
    end
  end, debug.traceback)

  rm_tree(fake_home)
  if not ok then error(type(err) == "table" and err.message or err, 0) end
end)

test("llm: prompt caching for anthropic and openrouter anthropic/*, self-healing, and cache_write", function()
  local llm = require("teia.llm")
  local anthropic = require("teia.providers.anthropic")
  local openrouter = require("teia.providers.openrouter")
  local turn = require("teia.turn")
  eq(anthropic.prompt_cache, "anthropic")
  eq(openrouter.prompt_cache, "anthropic_models")

  local orig_http = core.http
  local sent = {}
  local next_status, next_body
  core.http = function(o)
    sent[#sent + 1] = teia.json.decode(o.body)
    if next_status and next_status ~= 200 then
      o.on_data(next_body, next_status)
      o.on_done(next_status)
      next_status, next_body = nil, nil
    else
      local sse = 'data: {"choices":[{"delta":{"content":"ok"},"finish_reason":"stop"}],"usage":{"prompt_tokens":100,"completion_tokens":10,"cache_read_input_tokens":40,"cache_creation_input_tokens":25}}\n\n'
      o.on_data(sse, 200)
      o.on_done(200)
    end
    return { cancel = function() end }
  end

  local ok, err = xpcall(function()
    local function complete(provider, messages)
      return llm.complete(provider, messages, nil, { turn = turn.new(), on_text = function() end })
    end

    local messages = {
      { role = "system", content = "sys" },
      { role = "user", content = "u1" },
      { role = "assistant", content = "a1" },
      { role = "tool", tool_call_id = "c1", content = "t1" },
      { role = "assistant", content = "a2" },
      { role = "user", content = { { type = "text", text = "u2" }, { type = "image_url", image_url = { url = "data:image/png;base64,AA==" } } } },
    }
    local p_anth = { name = "anthropic", model = "claude-sonnet-4-6", base_url = "https://api.anthropic.com/v1", prompt_cache = anthropic.prompt_cache }
    local msg, info = complete(p_anth, messages)
    eq(msg.content, "ok")
    eq(info.usage.cache_hit, 40)
    eq(info.usage.cache_write, 25)

    -- Stored messages must not be mutated.
    eq(type(messages[1].content), "string")
    eq(type(messages[4].content), "string")
    eq(messages[6].content[2].cache_control, nil)

    local req = sent[#sent].messages
    -- Breakpoints at system (1), previous cacheable frontier tool (4), and final user (6) => 3 total.
    eq(req[1].content[1].cache_control.type, "ephemeral")
    eq(type(req[2].content), "string")
    eq(type(req[3].content), "string")
    eq(req[4].content[1].cache_control.type, "ephemeral")
    eq(type(req[5].content), "string")
    eq(req[6].content[1].cache_control, nil)
    eq(req[6].content[2].cache_control.type, "ephemeral")

    -- OpenRouter applies cache_control only for anthropic/* models.
    local p_or_claude = { name = "openrouter", model = "anthropic/claude-sonnet-4.6", base_url = "https://openrouter.ai/api/v1", prompt_cache = openrouter.prompt_cache }
    complete(p_or_claude, { { role = "system", content = "sys" }, { role = "user", content = "hi" } })
    eq(sent[#sent].messages[1].content[1].cache_control.type, "ephemeral")
    eq(sent[#sent].messages[2].content[1].cache_control.type, "ephemeral")

    local p_or_ds = { name = "openrouter", model = "deepseek/deepseek-v4.1-flash", base_url = "https://openrouter.ai/api/v1", prompt_cache = openrouter.prompt_cache }
    complete(p_or_ds, { { role = "system", content = "sys" }, { role = "user", content = "hi" } })
    eq(type(sent[#sent].messages[1].content), "string")
    eq(type(sent[#sent].messages[2].content), "string")

    -- Self-healing: HTTP 400 mentioning cache_control retries without it and remembers for that model.
    local p_heal = { name = "anthropic", model = "claude-heal-test", base_url = "https://api.anthropic.com/v1", prompt_cache = "anthropic" }
    next_status, next_body = 400, '{"error":{"message":"unknown field cache_control"}}'
    local before = #sent
    msg = complete(p_heal, { { role = "system", content = "sys" }, { role = "user", content = "hi" } })
    eq(msg.content, "ok")
    eq(#sent, before + 2)
    eq(sent[before + 1].messages[1].content[1].cache_control.type, "ephemeral")
    eq(type(sent[before + 2].messages[1].content), "string")

    -- Subsequent request for the same model skips cache_control immediately.
    complete(p_heal, { { role = "system", content = "sys" }, { role = "user", content = "again" } })
    eq(#sent, before + 3)
    eq(type(sent[before + 3].messages[1].content), "string")
  end, debug.traceback)

  core.http = orig_http
  if not ok then error(type(err) == "table" and err.message or err, 0) end
end)

test("llm and agent: reasoning_turn_only keeps current turn reasoning and strips earlier turns", function()
  local llm, agent = require("teia.llm"), require("teia.agent")
  local deepseek = require("teia.providers.deepseek")
  local turn = require("teia.turn")
  eq(deepseek.reasoning_turn_only, true)

  local p = { name = "deepseek", ref = "deepseek/deepseek-reasoner", model = "deepseek-reasoner",
    base_url = "https://api.deepseek.com/v1", reasoning_turn_only = deepseek.reasoning_turn_only }

  -- Direct omits_reasoning checks.
  local a_tc = { role = "assistant", content = core.null, tool_calls = { { id = "c1" } }, reasoning_content = "step" }
  eq(llm.omits_reasoning(p, a_tc, nil, true), false)
  eq(llm.omits_reasoning(p, a_tc, nil, false), true)
  eq(llm.omits_reasoning(p, a_tc, "fill", false), false)

  -- Multi-turn prepare via llm.complete.
  local orig_http = core.http
  local sent = {}
  core.http = function(o)
    sent[#sent + 1] = teia.json.decode(o.body)
    o.on_data('data: {"choices":[{"delta":{"content":"ok"},"finish_reason":"stop"}]}\n\n', 200)
    o.on_done(200)
    return { cancel = function() end }
  end
  local ok, err = xpcall(function()
    local msgs = {
      { role = "user", content = "turn 1" },
      { role = "assistant", content = core.null, tool_calls = { { id = "c1", type = "function", ["function"] = { name = "list_dir", arguments = "{}" } } }, reasoning_content = "OLD-TURN" },
      { role = "tool", tool_call_id = "c1", content = "files" },
      { role = "assistant", content = "done 1", reasoning_content = "OLD-FINAL" },
      { role = "user", content = "turn 2" },
      { role = "assistant", content = core.null, tool_calls = { { id = "c2", type = "function", ["function"] = { name = "list_dir", arguments = "{}" } } }, reasoning_content = "CURR-TURN" },
      { role = "tool", tool_call_id = "c2", content = "files 2" },
    }
    local fake_tools = { { type = "function", ["function"] = { name = "list_dir", parameters = { type = "object" } } } }
    llm.complete(p, msgs, fake_tools, { turn = turn.new(), on_text = function() end })
    local req = sent[#sent].messages
    eq(req[2].reasoning_content, nil)
    eq(req[4].reasoning_content, nil)
    eq(req[6].reasoning_content, "CURR-TURN")

    -- End-to-end with agent.new: earlier turn reasoning is stripped in agent's view too.
    local orig_complete, agent_sent = llm.complete, {}
    llm.complete = function(_, m)
      agent_sent[#agent_sent + 1] = teia.json.decode(teia.json.encode(m))
      return { role = "assistant", content = "ans", reasoning_content = "THINK" }, {}
    end
    local ok2, err2 = xpcall(function()
      local s = agent.new({ provider = p, cwd = core.cwd() })
      s:run("q1", turn.new(), { text = function() end, notify = function() end, retry = function() end })
      local s2 = agent.new({ provider = p, cwd = core.cwd(), resume = s.chat_id })
      s2:run("q2", turn.new(), { text = function() end, notify = function() end, retry = function() end })
      local last_msgs = agent_sent[#agent_sent]
      for _, m in ipairs(last_msgs) do
        if m.role == "assistant" then eq(m.reasoning_content, nil) end
      end
    end, debug.traceback)
    llm.complete = orig_complete
    if not ok2 then error(err2, 0) end
  end, debug.traceback)

  core.http = orig_http
  if not ok then error(type(err) == "table" and err.message or err, 0) end
end)

test("agent: user_tasks stay out of system prompt and deduplicate in user teia_extra", function()
  local llm, agent, store = require("teia.llm"), require("teia.agent"), require("teia.store")
  local turn = require("teia.turn")
  local orig_complete, sent = llm.complete, {}
  llm.complete = function(_, messages)
    sent[#sent + 1] = teia.json.decode(teia.json.encode(messages))
    return { role = "assistant", content = "ok" }, {}
  end
  local ok, err = xpcall(function()
    local p = { name = "p", ref = "p/m", model = "m", base_url = "https://api.example.com/v1" }
    local s = agent.new({ provider = p, cwd = core.cwd() })
    local tid = store.create_task({ chat = s.chat_id, by_user = true, agent = "opencode", prompt = "background job" })
    assert(tid)
    s:run("first", turn.new(), { text = function() end, notify = function() end, retry = function() end })
    local m1 = sent[#sent]
    assert(not m1[1].content:find("Tasks the user started here without you", 1, true), "system prompt must not include user_tasks")
    assert(m1[#m1].content:find("Tasks the user started here without you", 1, true), "user message must include user_tasks")
    assert(m1[#m1].content:find("background job", 1, true))

    -- Unchanged tasks are not re-appended on the next turn.
    s:run("second", turn.new(), { text = function() end, notify = function() end, retry = function() end })
    local m2 = sent[#sent]
    assert(not m2[#m2].content:find("Tasks the user started here without you", 1, true), "unchanged user_tasks should not repeat")
  end, debug.traceback)
  llm.complete = orig_complete
  if not ok then error(type(err) == "table" and err.message or err, 0) end
end)

test("agent: ui.tool_end follows ui.tool with the call id", function()
  local llm, agent = require("teia.llm"), require("teia.agent")
  require("teia.tools_fs")
  local turn = require("teia.turn")
  local orig_complete, calls = llm.complete, 0
  llm.complete = function()
    calls = calls + 1
    if calls == 1 then
      return { role = "assistant", content = core.null, tool_calls = { { id = "call_7", type = "function",
        ["function"] = { name = "list_dir", arguments = '{"path":"."}' } } } }, {}
    end
    return { role = "assistant", content = "done" }, {}
  end
  local ok, err = xpcall(function()
    local p = { name = "p", ref = "p/m", model = "m", base_url = "http://example.invalid/v1" }
    local s = agent.new({ provider = p, cwd = core.cwd(), tool_groups = { "search" } })
    local seen = {}
    local ui = { text = function() end, notify = function() end, retry = function() end, tool_error = function() end,
      approve = function() return true end,
      tool = function(name, _, id) seen[#seen + 1] = { kind = "tool", name = name, id = id } end,
      tool_end = function(id, name, ran, dur_ms)
        seen[#seen + 1] = { kind = "tool_end", id = id, name = name, ok = ran, dur_ms = dur_ms }
      end }
    eq(s:run("list", turn.new(), ui), "done")
    eq(#seen, 2)
    eq(seen[1].kind, "tool"); eq(seen[1].name, "list_dir"); eq(seen[1].id, "call_7")
    eq(seen[2].kind, "tool_end"); eq(seen[2].name, "list_dir"); eq(seen[2].id, "call_7")
    eq(seen[2].ok, true)
    assert(type(seen[2].dur_ms) == "number" and seen[2].dur_ms >= 0, seen[2].dur_ms)
  end, debug.traceback)
  llm.complete = orig_complete
  if not ok then error(type(err) == "table" and err.message or err, 0) end
end)

test("agent: ui.reason is called for the reasoning in deltas", function()
  local llm, agent = require("teia.llm"), require("teia.agent")
  local turn = require("teia.turn")
  local orig_complete = llm.complete
  llm.complete = function(_, _, _, o)
    o.on_reason("think")
    o.on_text("ans")
    return { role = "assistant", content = "ans" }, {}
  end
  local ok, err = xpcall(function()
    local p = { name = "p", ref = "p/m", model = "m", base_url = "http://example.invalid/v1" }
    local s = agent.new({ provider = p, cwd = core.cwd() })
    local reason, text = {}, {}
    local ui = { text = function(x) text[#text + 1] = x end, notify = function() end, retry = function() end,
      approve = function() return true end, reason = function(x) reason[#reason + 1] = x end }
    eq(s:run("q", turn.new(), ui), "ans")
    eq(#reason, 1); eq(reason[1], "think")
    eq(table.concat(text), "ans")
  end, debug.traceback)
  llm.complete = orig_complete
  if not ok then error(type(err) == "table" and err.message or err, 0) end
end)

test("context: openai and gemini context_lookup resolve windows without cross-origin headers", function()
  local context = require("teia.context")
  local openai = require("teia.providers.openai")
  local gemini = require("teia.providers.gemini")
  eq(openai.context_url, "https://openrouter.ai/api/v1/models")
  eq(gemini.context_url, "https://openrouter.ai/api/v1/models")

  context.forget()
  local list = { data = {
    { id = "openai/gpt-5", context_length = 400000 },
    { id = "openai/gpt-4o", context_length = 128000 },
    { id = "google/gemini-2.5-pro", context_length = 1048576 },
  } }
  with_http({ ["/api/v1/models"] = list }, function(asked)
    local po1 = { name = "openai", model = "gpt-5", base_url = openai.base_url, context_url = openai.context_url,
      context_lookup = openai.context_lookup, api_key = "sk-openai-secret" }
    local po2 = { name = "openai", model = "gpt-4o-2024-11-20", base_url = openai.base_url, context_url = openai.context_url,
      context_lookup = openai.context_lookup, api_key = "sk-openai-secret" }
    local pg = { name = "gemini", model = "gemini-2.5-pro", base_url = gemini.base_url, context_url = gemini.context_url,
      context_lookup = gemini.context_lookup, api_key = "sk-gemini-secret" }

    eq(context.window(po1), 400000)
    eq(context.window(po2), 128000)
    eq(context.window(pg), 1048576)
    eq(#asked, 1)
    assert(not asked[1].headers:find("sk-openai-secret", 1, true))
    assert(not asked[1].headers:find("sk-gemini-secret", 1, true))
  end)
  context.forget()
end)

test("json: core.utf8 and util.utf8 validate and sanitize UTF-8", function()
  local repl = "\239\191\189"
  for _, fn in ipairs({ core.utf8, util.utf8 }) do
    eq(fn(""), "")
    eq(fn("hello café \240\159\154\128"), "hello café \240\159\154\128")
    eq(fn("a\0b\0c"), "a\0b\0c")
    eq(fn("\128"), repl)
    eq(fn("\192\128"), repl .. repl)
    eq(fn("\224\128\128"), repl .. repl .. repl)
    eq(fn("\237\160\128"), repl .. repl .. repl) -- U+D800 surrogate
    eq(fn("\244\144\128\128"), repl .. repl .. repl .. repl) -- > U+10FFFF
    eq(fn("\194"), repl)
    eq(fn("\226\130"), repl .. repl)
    eq(fn("\240\159\152"), repl .. repl .. repl)
    eq(fn("ok\255café\237\160\128!"), "ok" .. repl .. "café" .. repl .. repl .. repl .. "!")
  end
end)

test("json: core.json_encode sorts object keys deterministically", function()
  eq(core.json_encode({ z = 1, a = 2, m = 3 }), '{"a":2,"m":3,"z":1}')
  eq(core.json_encode({ ab = 1, a = 2, ["\195\169"] = 3, b = 4 }), '{"a":2,"ab":1,"b":4,"\195\169":3}')

  local big, expected_parts = {}, {}
  for i = 50, 1, -1 do
    local k = ("k%02d"):format(i)
    big[k] = i
  end
  for i = 1, 50 do
    expected_parts[i] = ('"k%02d":%d'):format(i, i)
  end
  eq(core.json_encode(big), "{" .. table.concat(expected_parts, ",") .. "}")

  local bad, err = core.json_encode({ a = 1, [2] = "x" })
  eq(bad, nil)
  assert(type(err) == "string")
end)

test("context: disk cache and single decode populate contexts, prices, and efforts", function()
  local catalog = require("teia.catalog")
  local context = require("teia.context")
  local effort = require("teia.effort")
  local prices = require("teia.prices")
  local store = require("teia.store")
  local tmp = tmp_root .. "/teia-ctx-disk-" .. util.random_hex()
  assert(core.mkdir(tmp))
  local orig_path, orig_ttl = store.path, context.catalog_ttl_ms
  store.path = function() return tmp .. "/teia.db" end
  context.forget(); effort.forget(); catalog.forget("prices")

  local ok, err = xpcall(function()
    local url = "https://catalog.example.test/v1/models"
    local p = { name = "disktest", model = "m1", base_url = "https://catalog.example.test/v1", context_url = url }
    local payload = { data = {
      {
        id = "m1",
        context_length = 65536,
        pricing = { prompt = "0.000001", completion = "0.000002" },
        reasoning_parameters = { efforts = { "low", "high" }, default_effort = "low" },
      },
    } }

    with_http({ ["/v1/models"] = payload }, function(asked)
      eq(context.window(p), 65536)
      eq(#asked, 1)
    end)

    local disk_file = tmp .. "/contexts-url-" .. core.sha256(url):sub(1, 16) .. ".json"
    assert(core.stat(disk_file) ~= nil, "disk cache file must exist")
    local pr = prices.of("disktest/m1")
    assert(pr and pr.input == 1e-6 and pr.output == 2e-6)
    local ef = effort.remembered("provider-disktest")
    assert(ef.m1 and #ef.m1.levels == 2 and ef.m1.default == "low")

    -- Clear in-memory cache; disk cache should serve both known() and window() with 0 HTTP requests.
    context.forget()
    with_http({ ["/v1/models"] = payload }, function(asked2)
      eq(context.known(p), 65536)
      eq(context.window(p), 65536)
      eq(#asked2, 0)
    end)

    -- Expired TTL forces a re-fetch.
    context.forget()
    context.catalog_ttl_ms = 0
    with_http({ ["/v1/models"] = payload }, function(asked3)
      eq(context.window(p), 65536)
      eq(#asked3, 1)
    end)
  end, debug.traceback)

  context.catalog_ttl_ms = orig_ttl
  store.path = orig_path
  context.forget(); effort.forget(); catalog.forget("prices")
  rm_tree(tmp)
  if not ok then error(err, 0) end
end)

test("agent: Session:run parallel startup attaches git state and handles cancellation", function()
  local llm, agent, changes = require("teia.llm"), require("teia.agent"), require("teia.changes")
  local turn = require("teia.turn")
  local orig_complete, orig_state = llm.complete, changes.state
  local sent = {}
  llm.complete = function(_, messages)
    sent[#sent + 1] = teia.json.decode(teia.json.encode(messages))
    return { role = "assistant", content = "ok" }, {}
  end
  changes.state = function() return " M file.lua" end

  local ok, err = xpcall(function()
    local p = { name = "p", ref = "p/m", model = "m", base_url = "https://api.example.com/v1" }
    local s = agent.new({ provider = p, cwd = core.cwd() })
    local ans = s:run("hello", turn.new(), { text = function() end, notify = function() end, retry = function() end })
    eq(ans, "ok")
    local last = sent[#sent]
    assert(last[#last].content:find("[working tree at the start of this message]", 1, true))
    assert(last[#last].content:find(" M file.lua", 1, true))

    local t = turn.new()
    changes.state = function()
      t:cancel()
      return nil
    end
    local ans2, err2 = s:run("cancelled", t, { text = function() end, notify = function() end, retry = function() end })
    eq(ans2, nil)
    eq(err2, "cancelled")
  end, debug.traceback)

  llm.complete = orig_complete
  changes.state = orig_state
  if not ok then error(err, 0) end
end)

if not util.is_macos and not util.is_windows then
test("runlua.register_method / unregister_method: custom method, reserved names, and job.allow", function()
  local was_loaded = package.loaded["teia.service.mcp_servers"] ~= nil
  if was_loaded then pcall(package.loaded["teia.service.mcp_servers"].shutdown) end

  local ok, err = xpcall(function()
    for _, reserved in ipairs({ "read", "exec", "done", "timer", "print", "spawn", "cancel" }) do
      eq(pcall(runlua.register_method, reserved, function() end), false)
    end
    eq(pcall(runlua.register_method, "bad-name", function() end), false)
    eq(pcall(runlua.register_method, "custom_ok", "not_a_function"), false)

    runlua.register_method("mcp_list", function(a)
      return "custom:" .. tostring(a and a.server or "")
    end)

    local r = runlua.run('return teia.mcp_list("alpha")', {
      cwd = core.cwd(), turn = Turn.new(), notify = function() end, approve = function() return true end,
    })
    eq(r.ok, true)
    eq(r.value, "custom:alpha")

    local denied = runlua.run({ code = 'return teia.mcp_list("alpha")', allow = { "read" } }, {
      cwd = core.cwd(), turn = Turn.new(), notify = function() end, approve = function() return true end,
    })
    assert(not denied.ok)
    assert(denied.error:find("may not call mcp_list", 1, true), denied.error)

    runlua.unregister_method("mcp_list")
    local removed = runlua.run('return teia.mcp_list("alpha")', {
      cwd = core.cwd(), turn = Turn.new(), notify = function() end, approve = function() return true end,
    })
    assert(not removed.ok)
    assert(removed.error:find("unknown request", 1, true), removed.error)
  end, debug.traceback)

  if was_loaded then
    package.loaded["teia.service.mcp_servers"] = nil
    require("teia.service.mcp_servers")
  end
  if not ok then error(err, 0) end
end)
end

if not util.is_macos and not util.is_windows then
test("run_lua MCP Code Mode: teia.mcp_list, teia.mcp_call, approvals, and security gates", function()
  local config = require("teia.config")
  local tools = require("teia.tools")
  local policy = require("teia.policy")
  local mcp_servers = require("teia.service.mcp_servers")

  local orig_dir = config.dir
  local tmp = tmp_root .. "/teia-test-mcp-codemode-" .. util.random_hex()
  assert(core.mkdir(tmp))
  config.dir = function() return tmp end

  local script_path = tmp .. "/fake_mcp.lua"
  util.write_file(script_path, [[
local core = require("teia.core")
while true do
  local line = io.read("*l")
  if not line then break end
  if line:match("%S") then
    local msg = core.json_decode(line)
    if type(msg) == "table" and msg.id ~= nil then
      local res
      if msg.method == "initialize" then
        res = {
          protocolVersion = "2024-11-05",
          capabilities = {},
          serverInfo = { name = "fake-mcp", version = "1.0" },
        }
      elseif msg.method == "tools/list" then
        res = {
          tools = {
            {
              name = "echo",
              description = "Echo input text",
              inputSchema = {
                type = "object",
                properties = { text = { type = "string", description = "Text to echo" } },
                required = { "text" },
              },
            },
          },
        }
      elseif msg.method == "tools/call" then
        local text = msg.params and msg.params.arguments and msg.params.arguments.text or ""
        res = { content = { { type = "text", text = "echo:" .. tostring(text) } } }
      else
        res = {}
      end
      io.write(assert(core.json_encode({ jsonrpc = "2.0", id = msg.id, result = res })) .. "\n")
      io.flush()
    end
  end
end
]])

  local function run_cm(code, opts)
    opts = opts or {}
    local job = type(code) == "table" and code or { code = code }
    return runlua.run(job, {
      cwd = core.cwd(),
      turn = Turn.new(),
      notify = function() end,
      policy = opts.policy,
      approve = opts.approve or function() return false end,
    })
  end

  local ok, err = xpcall(function()
    mcp_servers.save({
      id = "cm_demo",
      command = assert(core.exepath()),
      args = { script_path },
    })

    -- 1. teia.mcp_list() returns idle server without spawning
    local r_list = run_cm('return teia.mcp_list()')
    eq(r_list.ok, true)
    local list_val = core.json_decode(r_list.value)
    eq(#list_val, 1)
    eq(list_val[1].id, "cm_demo")
    eq(list_val[1].status, "idle")
    eq(#list_val[1].tools, 0)

    -- 2. teia.mcp_list("cm_demo") on an idle server requires approval, connects on demand,
    --    does NOT mutate tools.GROUPS, and does NOT ask again once connected
    local list_asked, list_kind = 0, nil
    local r_one_denied = run_cm('return teia.mcp_list("cm_demo")', {
      approve = function(_, kind) list_asked = list_asked + 1; list_kind = kind; return false end,
    })
    assert(not r_one_denied.ok)
    eq(list_asked, 1)
    eq(list_kind, "cmd")
    assert(r_one_denied.error:find("did not authorize connecting", 1, true), r_one_denied.error)

    list_asked = 0
    local r_one = run_cm('return teia.mcp_list("cm_demo")', {
      approve = function(_, kind) list_asked = list_asked + 1; list_kind = kind; return true end,
    })
    eq(r_one.ok, true)
    eq(list_asked, 1)
    eq(list_kind, "cmd")
    local one_val = core.json_decode(r_one.value)
    eq(one_val.id, "cm_demo")
    eq(one_val.status, "connected")
    eq(#one_val.tools, 1)
    eq(one_val.tools[1].name, "echo")
    eq(one_val.tools[1].description, "Echo input text")
    eq(one_val.tools[1].inputSchema.type, "object")
    eq(tools.GROUPS["mcp_cm_demo"], nil)

    local list_asked_again = 0
    local r_one_again = run_cm('return teia.mcp_list("cm_demo")', {
      approve = function() list_asked_again = list_asked_again + 1; return false end,
    })
    eq(r_one_again.ok, true)
    eq(list_asked_again, 0)

    -- 3. teia.mcp_call asks ctx.approve(..., "cmd")
    local asked_kind
    local r_denied = run_cm('return teia.mcp_call("cm_demo", "echo", { text = "hello" })', {
      approve = function(_, kind) asked_kind = kind; return false end,
    })
    assert(not r_denied.ok)
    eq(asked_kind, "cmd")
    assert(r_denied.error:find("did not authorize", 1, true), r_denied.error)

    local r_ok = run_cm('return teia.mcp_call("cm_demo", "echo", { text = "hello" })', {
      approve = function() return true end,
    })
    eq(r_ok.ok, true)
    eq(r_ok.value, "echo:hello")

    -- 4. Security gates: policy.READ_ONLY denies both
    local ro_list = run_cm('return teia.mcp_list()', { policy = policy.READ_ONLY })
    assert(not ro_list.ok)
    assert(ro_list.error:find("policy denies run_command", 1, true), ro_list.error)

    local ro_call = run_cm('return teia.mcp_call("cm_demo", "echo", { text = "hi" })', {
      policy = policy.READ_ONLY, approve = function() return true end,
    })
    assert(not ro_call.ok)
    assert(ro_call.error:find("policy denies run_command", 1, true), ro_call.error)

    -- 5. tools.register_check blocks teia.mcp_call
    local check_id = "test_mcp_codemode_guard"
    tools.register_check(check_id, function(name)
      if name == "mcp_cm_demo__echo" then error("guardrail blocked mcp tool", 0) end
    end)
    local ok_chk, err_chk = pcall(function()
      local r_chk = run_cm('return teia.mcp_call("cm_demo", "echo", { text = "hi" })', {
        approve = function() return true end,
      })
      assert(not r_chk.ok)
      assert(r_chk.error:find("guardrail blocked mcp tool", 1, true), r_chk.error)
    end)
    tools.unregister_check(check_id)
    if not ok_chk then error(err_chk) end

    -- 6. job.test denies both
    local test_list = run_cm({ code = 'return true', test = 'teia.mcp_list() return tool()' })
    assert(not test_list.ok)
    assert(test_list.error:find("tests cannot access MCP servers", 1, true), test_list.error)

    local test_call = run_cm({ code = 'return true', test = 'teia.mcp_call("cm_demo", "echo", { text = "x" }) return tool()' })
    assert(not test_call.ok)
    assert(test_call.error:find("tests cannot access MCP servers", 1, true), test_call.error)

    -- 7. job.workflow denies both
    local wf_list = run_cm({ code = 'return teia.mcp_list()', workflow = { methods = {} } })
    assert(not wf_list.ok)
    assert(wf_list.error:find("workflows cannot access MCP servers", 1, true), wf_list.error)

    local wf_call = run_cm({ code = 'return teia.mcp_call("cm_demo", "echo", { text = "x" })', workflow = { methods = {} } }, {
      approve = function() return true end,
    })
    assert(not wf_call.ok)
    assert(wf_call.error:find("workflows cannot access MCP servers", 1, true), wf_call.error)

    -- 8. job.allow = { "read" } denies both
    local allow_list = run_cm({ code = 'return teia.mcp_list()', allow = { "read" } })
    assert(not allow_list.ok)
    assert(allow_list.error:find("may not call mcp_list", 1, true), allow_list.error)

    local allow_call = run_cm({ code = 'return teia.mcp_call("cm_demo", "echo", { text = "x" })', allow = { "read" } })
    assert(not allow_call.ok)
    assert(allow_call.error:find("may not call mcp_call", 1, true), allow_call.error)

    -- 9. Disabled server is omitted from mcp_list() and refused by mcp_list("cm_demo") and mcp_call
    mcp_servers.toggle("cm_demo", false)
    local dis_list = run_cm('return teia.mcp_list()')
    eq(dis_list.ok, true)
    eq(#core.json_decode(dis_list.value), 0)

    local dis_one = run_cm('return teia.mcp_list("cm_demo")')
    assert(not dis_one.ok)
    assert(dis_one.error:find("is not enabled", 1, true), dis_one.error)

    local dis_call = run_cm('return teia.mcp_call("cm_demo", "echo", { text = "x" })', {
      approve = function() return true end,
    })
    assert(not dis_call.ok)
    assert(dis_call.error:find("is not enabled", 1, true), dis_call.error)
  end, debug.traceback)

  pcall(mcp_servers.shutdown)
  pcall(mcp_servers.remove, "cm_demo")
  config.dir = orig_dir
  rm_tree(tmp)
  if not ok then error(type(err) == "table" and err.message or err, 0) end
end)
end

test("term: width counts cells of UTF-8 text", function()
  local width = require("teia.term.width")

  eq(width.width(""), 0)
  eq(width.width("abc"), 3)
  eq(width.width("café"), 4)
  eq(width.width("e\204\129"), 1) -- 'e' + combining acute accent U+0301
  eq(width.width("日本"), 4)
  eq(width.width("😀"), 2)
  eq(width.width("\240\159\152\128"), 2)
  eq(width.width("✓"), 1)
  eq(width.width("✗"), 1)
  eq(width.width("a\tb"), 3)
  eq(width.width("\255\254"), 2) -- invalid UTF-8 bytes count 1 cell each

  eq(width.expand_tabs("a\tb\tc", 8), "a       b       c")
  eq(width.expand_tabs("日本\tx", 8), "日本    x")

  local c1, cut1 = width.cut("café!", 4)
  eq(c1, "café")
  eq(cut1, true)
  local c2, cut2 = width.cut("日本", 3)
  eq(c2, "日")
  eq(cut2, true)
  local c3, cut3 = width.cut("abc", 5)
  eq(c3, "abc")
  eq(cut3, false)

  eq(width.elide("abcdef", 4), "abc…")
  eq(width.elide("abc", 4), "abc")
  eq(width.elide("abc", 0), "")

  local w1 = width.wrap("hello world", 10)
  eq(#w1, 2)
  eq(w1[1], "hello")
  eq(w1[2], "world")

  local w2 = width.wrap("supercalifragilistic", 10)
  eq(#w2, 2)
  eq(w2[1], "supercalif")
  eq(w2[2], "ragilistic")

  local w3 = width.wrap("café com pão", 8)
  eq(#w3, 2)
  eq(w3[1], "café com")
  eq(w3[2], "pão")

  local w4 = width.wrap("ab", 0)
  eq(#w4, 2)
  eq(w4[1], "a")
  eq(w4[2], "b")

  local w5 = width.wrap("", 10)
  eq(#w5, 1)
  eq(w5[1], "")

  local wt = width.wrap("a\tb", 16)
  eq(#wt, 1)
  eq(wt[1], "a       b")

  -- ANSI CSI sequences count 0 cells, never split mid-escape, and close/reopen SGR.
  local painted = "\27[36mabcdef\27[0m"
  eq(width.strip(painted), "abcdef")
  eq(width.width(painted), 6)
  local ac, acut = width.cut(painted, 4)
  eq(ac, "\27[36mabcd\27[0m")
  eq(acut, true)
  eq(width.elide(painted, 4), "\27[36mabc\27[0m…")
  eq(width.width(width.elide(painted, 4)), 4)

  local aw = width.wrap("\27[36mhello world\27[0m", 5)
  eq(#aw, 2)
  eq(aw[1], "\27[36mhello\27[0m")
  eq(aw[2], "\27[36mworld\27[0m")

  -- Trailing space at wrap boundary yields an extra empty line for the cursor.
  local ws = width.wrap("hello ", 5)
  eq(#ws, 2)
  eq(ws[1], "hello")
  eq(ws[2], "")
end)

test("term: theme paints names and drops color when disabled", function()
  local theme = require("teia.term.theme")
  local prev = theme.enabled()

  theme.enabled(true)
  local painted = theme.paint("dim", "x")
  assert(painted:find("\27[", 1, true), painted)
  assert(painted:find("x", 1, true), painted)
  assert(painted:sub(-#theme.reset) == theme.reset)

  local combined = theme.paint("bold accent", "hi")
  assert(combined:find("\27[1m", 1, true), combined)
  assert(combined:find("\27[36m", 1, true), combined)
  assert(combined:find("hi", 1, true), combined)

  theme.enabled(false)
  eq(theme.paint("dim", "x"), "x")
  eq(theme.paint("bold accent", "hi"), "hi")
  throws("unknown theme style", theme.paint, "nonexistent", "x")

  theme.enabled(prev)
end)

test("term: keys decodes sequences and splits across feeds", function()
  local keys = require("teia.term.keys")
  local t = 0
  local dec = keys.new({ esc_ms = 30, now = function() return t end })

  local function feed_all(chunks)
    local out = {}
    for _, chunk in ipairs(chunks) do
      for _, ev in ipairs(dec.feed(chunk)) do out[#out + 1] = ev end
    end
    return out
  end

  local evs = feed_all({ "\27", "[A", "\27[B", "\27OC", "\27OD", "\27[H", "\27[F", "\27[3~", "\127", "\t", "\r", "\1", "\3", "\27[13;2u", "\27a", "x" })
  local expected = {
    "up", "down", "right", "left", "home", "end", "delete",
    "backspace", "tab", "enter", "ctrl-a", "ctrl-c", "shift-enter", "alt-a", "text",
  }
  eq(#evs, #expected)
  for i, k in ipairs(expected) do eq(evs[i].key, k) end
  eq(evs[#evs].text, "x")
  local modified = dec.feed("\27[1;5C\27[1;5D\27[1;3C\27[1;3D\27\127\27\8\27[27;2;13~")
  for i, k in ipairs({ "ctrl-right", "ctrl-left", "alt-right", "alt-left", "alt-backspace", "alt-backspace", "shift-enter" }) do
    eq(modified[i].key, k)
  end

  -- Split bracketed paste across feeds, keeping raw content untouched.
  local p1 = dec.feed("\27[200~hello\n\27[31m")
  eq(#p1, 0)
  local p2 = dec.feed("world\27[201~!")
  eq(#p2, 2)
  eq(p2[1].key, "paste")
  eq(p2[1].text, "hello\n\27[31mworld")
  eq(p2[2].key, "text")
  eq(p2[2].text, "!")

  -- Lone Esc only resolves after esc_ms via flush().
  t = 100
  eq(#dec.feed("\27"), 0)
  t = 110
  eq(#dec.flush(), 0)
  t = 130
  local fl = dec.flush()
  eq(#fl, 1)
  eq(fl[1].key, "esc")
end)

test("term: keys default esc_ms (100ms), truncated CSI, and paste cap/flush", function()
  local keys = require("teia.term.keys")
  local t = 0
  local dec = keys.new({ now = function() return t end })

  -- Default esc_ms is 100 ms.
  eq(#dec.feed("\27"), 0)
  t = 50
  eq(#dec.flush(), 0)
  t = 150
  local fl = dec.flush()
  eq(#fl, 1)
  eq(fl[1].key, "esc")

  -- Truncated CSI recovers as unknown on flush and does not wedge the decoder.
  t = 200
  eq(#dec.feed("\27["), 0)
  t = 250
  eq(#dec.flush(), 0)
  t = 310
  fl = dec.flush()
  eq(#fl, 1)
  eq(fl[1].key, "unknown")
  eq(fl[1].text, "\27[")
  local after = dec.feed("a")
  eq(#after, 1)
  eq(after[1].key, "text")
  eq(after[1].text, "a")

  -- Bracketed paste with PASTE_END split across feeds.
  t = 400
  eq(#dec.feed("\27[200~hi\27[20"), 0)
  local split_end = dec.feed("1~!")
  eq(#split_end, 2)
  eq(split_end[1].key, "paste")
  eq(split_end[1].text, "hi")
  eq(split_end[2].key, "text")
  eq(split_end[2].text, "!")

  -- Oversized paste hits the 256 KB cap, emits paste, and exits paste mode.
  local big = dec.feed("\27[200~" .. string.rep("x", 260 * 1024))
  eq(#big, 1)
  eq(big[1].key, "paste")
  eq(#big[1].text, 256 * 1024)
  local post_big = dec.feed("z")
  eq(#post_big, 1)
  eq(post_big[1].key, "text")
  eq(post_big[1].text, "z")

  -- Unterminated paste recovers on flush after timeout.
  t = 500
  eq(#dec.feed("\27[200~unclosed"), 0)
  t = 650
  fl = dec.flush()
  eq(#fl, 1)
  eq(fl[1].key, "paste")
  eq(fl[1].text, "unclosed")
  local post_flush = dec.feed("k")
  eq(#post_flush, 1)
  eq(post_flush[1].key, "text")
  eq(post_flush[1].text, "k")
end)

test("core: tty fallbacks, resize registration, and handled interrupt", function()
  local cols, rows = core.tty_size(-1)
  assert(cols >= 1 and cols <= 10000 and rows >= 1 and rows <= 10000)
  local env_cols, env_rows = tonumber(os.getenv("COLUMNS")), tonumber(os.getenv("LINES"))
  if env_cols and env_cols >= 1 and env_cols <= 10000 then eq(cols, env_cols) end
  if env_rows and env_rows >= 1 and env_rows <= 10000 then eq(rows, env_rows) end
  if not core.isatty(0) then
    eq(core.tty_raw(0, true), false)
    eq(core.tty_raw(0, false), true)
  end
  assert(core.on_resize(function() end))
  assert(core.on_resize(nil))
  local called = false
  core.on_interrupt(function() called = true; return true end)
  core.interrupt()
  assert(called)
end)

test("core: tty_info reports terminal capabilities", function()
  assert(type(core.tty_info) == "function")
  local info = core.tty_info()
  assert(type(info) == "table")
  eq(type(info.console), "boolean")
  eq(type(info.vt_out), "boolean")
  eq(type(info.vt_in), "boolean")
  eq(type(info.wt), "boolean")
  if not core.isatty(0) or not core.isatty(1) then
    eq(info.console, false)
  end
  if not util.is_windows then
    eq(info.vt_out, true)
    eq(info.vt_in, true)
    eq(info.wt, false)
  end
end)

test("core: tty_alt remembers the alternate screen", function()
  assert(type(core.tty_alt) == "function")
  eq(core.tty_alt(), false)
  eq(core.tty_alt(true), true)
  eq(core.tty_alt(), true)
  eq(core.tty_alt(false), true)
  eq(core.tty_alt(), false)
end)

test("term: editor type-ahead, approval guard, ctrl-d, and eof", function()
  local editor = require("teia.term.editor")
  local future = require("teia.future")
  local t = 1000
  local stdin_cb
  local fake_screen = {
    enter = function() end,
    live = function() end,
    commit = function() end,
    touch = function() end,
    clear = function() end,
    close = function() end,
  }
  local ed = editor.new({
    screen = fake_screen,
    now = function() return t end,
    timer = function() end,
    stdin = function(cb) stdin_cb = cb end,
    raw = function() return true end,
    on_resize = function() end,
    cols = function() return 80 end,
    rows = function() return 24 end,
    interrupt = function() _G.term_interrupt_count = (_G.term_interrupt_count or 0) + 1 end,
  })
  assert(ed:open())
  stdin_cb("\3")
  eq(_G.term_interrupt_count, 1)

  -- Type-ahead before keyseq and keys within 150 ms do not answer approval.
  stdin_cb("a")
  local ans
  local done = future.new()
  future.go(function()
    ans = ed:keyseq({ y = true, n = true, a = true })
    done:resolve(true)
  end)
  -- Yield once so the spawned keyseq coroutine runs up to wait_done().
  local tick = future.new()
  require("teia.core").timer(0, function() tick:resolve(true) end)
  tick:wait_done()
  t = 1050
  stdin_cb("a") -- within 150 ms guard -> forwarded to type-ahead
  stdin_cb("\127") -- backspace -> forwarded to type-ahead (removes second 'a')
  stdin_cb("\4") -- ctrl-d -> dropped, must not enter type-ahead
  t = 1160
  stdin_cb("y") -- after 150 ms guard -> answers keyseq
  done:wait_done()
  eq(ans, "y")

  -- Enter in type-ahead preserves remaining events for the next line(), and
  -- EOF flushes remaining type-ahead text before returning nil.
  stdin_cb("oi\rmais")
  eq(ed:line("> "), "aoi") -- 'a' + 'a' + backspace = 'a', then "oi"

  -- Draft can be cleared while line() is suspended, and Ctrl-C never enters type-ahead.
  local draft_done = future.new()
  local draft_line
  future.go(function() draft_line = ed:line("> "); draft_done:resolve(true) end)
  local draft_tick = future.new()
  core.timer(0, function() draft_tick:resolve(true) end)
  draft_tick:wait_done()
  stdin_cb("abc")
  assert(ed:has_draft())
  assert(ed:clear_draft())
  assert(not ed:has_draft())
  stdin_cb("z\r")
  draft_done:wait_done()
  eq(draft_line, "z")
  stdin_cb(nil)
  eq(ed:line("> "), nil)
  _G.term_interrupt_count = nil
  ed:close()
end)

test("term: editor moves in a multi-line draft before the history", function()
  local editor = require("teia.term.editor")
  local future = require("teia.future")
  local t = 1000
  local stdin_cb
  local timers = {}
  local last_live = {}
  local last_cursor
  local fake_screen = {
    enter = function() end,
    live = function(_, lines, cursor)
      last_live = lines
      last_cursor = cursor
    end,
    commit = function() end,
    touch = function() end,
    clear = function() end,
    close = function() end,
  }
  local history = { "old1", "old2" }
  local ed = editor.new({
    screen = fake_screen,
    history = history,
    now = function() return t end,
    timer = function(_, fn) timers[#timers + 1] = fn end,
    stdin = function(cb) stdin_cb = cb end,
    raw = function() return true end,
    on_resize = function() end,
    cols = function() return 80 end,
    rows = function() return 24 end,
  })
  assert(ed:open())

  local done = future.new()
  local line
  future.go(function() line = ed:line("> "); done:resolve(true) end)
  local tick = future.new()
  core.timer(0, function() tick:resolve(true) end)
  tick:wait_done()

  local width = require("teia.term.width")
  local function strip_line(l) return width.strip(l or "") end

  -- Build "aaaa\nb\ncccc" and move up from col 4 through shorter line "b" to "aaaa".
  stdin_cb("aaaa\27\rb\27\rcccc")
  stdin_cb("\27[A") -- to "b" (clamped to col 1)
  stdin_cb("\27[A") -- to "aaaa" (goal_col 4 preserved)
  stdin_cb("!")     -- "aaaa!\nb\ncccc"
  assert(strip_line(last_live[2]):find("> aaaa!", 1, true), last_live[2])
  assert(strip_line(last_live[3]):find("  b", 1, true), last_live[3])
  assert(strip_line(last_live[4]):find("  cccc", 1, true), last_live[4])

  -- On first line of draft, Up enters history ("old2", then "old1"), Down returns.
  stdin_cb("\27[A")
  assert(strip_line(last_live[2]):find("> old2", 1, true), last_live[2])
  stdin_cb("\27[A")
  assert(strip_line(last_live[2]):find("> old1", 1, true), last_live[2])
  stdin_cb("\27[B")
  assert(strip_line(last_live[2]):find("> old2", 1, true), last_live[2])
  stdin_cb("\27[B")
  assert(strip_line(last_live[2]):find("> aaaa!", 1, true), last_live[2])
  stdin_cb("\r")
  done:wait_done()
  eq(line, "aaaa!\nb\ncccc")

  -- Multi-line history item: Up moves inside the item before jumping to older history.
  local ed2 = editor.new({
    screen = fake_screen,
    history = { "old2", "x\ny" },
    now = function() return t end,
    timer = function(_, fn) timers[#timers + 1] = fn end,
    stdin = function(cb) stdin_cb = cb end,
    raw = function() return true end,
    on_resize = function() end,
    cols = function() return 80 end,
    rows = function() return 24 end,
  })
  assert(ed2:open())
  done = future.new()
  future.go(function() line = ed2:line("> "); done:resolve(true) end)
  tick = future.new()
  core.timer(0, function() tick:resolve(true) end)
  tick:wait_done()

  stdin_cb("\27[A") -- loads "x\ny" at end (row 3 in box: top border + x + y)
  assert(strip_line(last_live[2]):find("> x", 1, true), last_live[2])
  assert(strip_line(last_live[3]):find("  y", 1, true), last_live[3])
  eq(last_cursor.row, 3)
  stdin_cb("\27[A") -- moves to line "x" inside item (not "old2")
  assert(strip_line(last_live[2]):find("> x", 1, true), last_live[2])
  eq(last_cursor.row, 2)
  stdin_cb("\27[A") -- now on first line -> loads "old2"
  assert(strip_line(last_live[2]):find("> old2", 1, true), last_live[2])
  stdin_cb("\r")
  done:wait_done()
  eq(line, "old2")
  ed2:close()
  ed:close()
end)

test("term: editor word motion and alt-backspace (utf8)", function()
  local editor = require("teia.term.editor")
  local future = require("teia.future")
  local stdin_cb
  local fake_screen = {
    enter = function() end,
    live = function() end,
    commit = function() end,
    touch = function() end,
    clear = function() end,
    close = function() end,
  }
  local ed = editor.new({
    screen = fake_screen,
    now = function() return 1000 end,
    timer = function() end,
    stdin = function(cb) stdin_cb = cb end,
    raw = function() return true end,
    on_resize = function() end,
    cols = function() return 80 end,
    rows = function() return 24 end,
  })
  assert(ed:open())

  local done = future.new()
  local line
  future.go(function() line = ed:line("> "); done:resolve(true) end)
  local tick = future.new()
  core.timer(0, function() tick:resolve(true) end)
  tick:wait_done()

  stdin_cb("oi café ação")
  stdin_cb("\27[1;5D") -- ctrl-left -> before "ação"
  stdin_cb("[")
  stdin_cb("\27b")     -- alt-b -> before "café"
  stdin_cb("{")
  stdin_cb("\27f")     -- alt-f -> after "café"
  stdin_cb("}")
  stdin_cb("\27[1;5C") -- ctrl-right -> end of "ação"
  stdin_cb("\27\127")  -- alt-backspace -> deletes "ação" cleanly
  stdin_cb("\r")
  done:wait_done()
  eq(line, "oi {café} [")

  -- alt-backspace stops at punctuation, whereas ctrl-w deletes by whitespace.
  done = future.new()
  future.go(function() line = ed:line("> "); done:resolve(true) end)
  tick = future.new()
  core.timer(0, function() tick:resolve(true) end)
  tick:wait_done()
  stdin_cb("foo bar-baz")
  stdin_cb("\27\127") -- deletes "baz"
  stdin_cb("qux")
  stdin_cb("\23")      -- ctrl-w deletes "bar-qux"
  stdin_cb("\r")
  done:wait_done()
  eq(line, "foo ")
  ed:close()
end)

test("term: editor Tab cycles completions", function()
  local editor = require("teia.term.editor")
  local future = require("teia.future")
  local t = 1000
  local stdin_cb
  local timers = {}
  local last_live = {}
  local last_cursor
  local fake_screen = {
    enter = function() end,
    live = function(_, lines, cursor)
      last_live = lines
      last_cursor = cursor
    end,
    commit = function() end,
    touch = function() end,
    clear = function() end,
    close = function() end,
  }
  local ed = editor.new({
    screen = fake_screen,
    now = function() return t end,
    timer = function(_, fn) timers[#timers + 1] = fn end,
    stdin = function(cb) stdin_cb = cb end,
    raw = function() return true end,
    on_resize = function() end,
    cols = function() return 80 end,
    rows = function() return 24 end,
    completions = function(prefix)
      local out = {}
      for _, item in ipairs({
        { name = "/model", description = "switch model" },
        { name = "/compact", description = "compact history" },
      }) do
        if item.name:sub(1, #prefix) == prefix then out[#out + 1] = item end
      end
      return out
    end,
  })
  assert(ed:open())

  local done = future.new()
  local line
  future.go(function() line = ed:line("> "); done:resolve(true) end)
  local tick = future.new()
  core.timer(0, function() tick:resolve(true) end)
  tick:wait_done()

  local width = require("teia.term.width")
  stdin_cb("/")
  stdin_cb("\t") -- Tab 1: keeps common prefix "/", opens list
  assert(width.strip(last_live[2]):find("> /", 1, true), last_live[2])
  assert(#last_live >= 5)
  stdin_cb("\t") -- Tab 2: /model
  assert(width.strip(last_live[2]):find("> /model", 1, true), last_live[2])
  stdin_cb("\t") -- Tab 3: /compact
  assert(width.strip(last_live[2]):find("> /compact", 1, true), last_live[2])
  stdin_cb("\27[Z") -- Shift-Tab: back to /model
  assert(width.strip(last_live[2]):find("> /model", 1, true), last_live[2])

  -- Esc closes the completion list while keeping the current draft.
  stdin_cb("\27")
  t = t + 200
  timers[#timers]()
  assert(width.strip(last_live[2]):find("> /model", 1, true), last_live[2])
  eq(#last_live, 3)

  -- Typing after Tab filters the still-open list.
  stdin_cb("\x15/") -- Ctrl-U then "/"
  stdin_cb("\t")
  assert(#last_live >= 5)
  stdin_cb("m")
  assert(width.strip(last_live[2]):find("> /m", 1, true), last_live[2])
  assert(#last_live >= 4)
  stdin_cb("\27")
  t = t + 200
  timers[#timers]()
  eq(#last_live, 3)
  stdin_cb("\r")
  done:wait_done()
  eq(line, "/m")
  ed:close()
end)

test("term: editor shows completions while typing a slash", function()
  local editor, future = require("teia.term.editor"), require("teia.future")
  local stdin_cb, live, t, timers = nil, {}, 1000, {}
  local fake_screen = { enter = function() end, live = function(_, lines) live = lines end,
    commit = function() end, close = function() end, touch = function() end, clear = function() end }
  local ed = editor.new({ screen = fake_screen, stdin = function(cb) stdin_cb = cb end,
    raw = function() return true end, timer = function(_, fn) timers[#timers + 1] = fn end, on_resize = function() end,
    now = function() return t end,
    cols = function() return 80 end, rows = function() return 24 end,
    completions = function(prefix)
      local out = {}
      for i = 1, 20 do
        local name = "/item" .. i
        if name:sub(1, #prefix) == prefix then out[#out + 1] = { name = name } end
      end
      return out
    end })
  assert(ed:open())
  local done, line = future.new()
  future.go(function() line = ed:line("> "); done:resolve(true) end)
  local tick = future.new(); core.timer(0, function() tick:resolve(true) end); tick:wait_done()
  stdin_cb("/")
  assert(#live >= 4, "picker should appear as soon as slash is typed")
  assert(table.concat(live, "\n"):find("more", 1, true))
  stdin_cb("i")
  assert(table.concat(live, "\n"):find("/item", 1, true))
  stdin_cb("\27"); t = t + 200; timers[#timers]()
  assert(#live == 3)
  stdin_cb("\127"); assert(#live >= 4, "editing the slash should reopen the picker")
  stdin_cb("i")
  stdin_cb("\r"); done:wait_done(); eq(line, "/i")
  ed:close()
end)

test("term: editor modal_key drops unknown keys and skips the guard", function()
  local editor, future = require("teia.term.editor"), require("teia.future")
  local stdin_cb, t = nil, 1000
  local fake_screen = { enter = function() end, live = function() end, commit = function() end,
    close = function() end, touch = function() end, clear = function() end }
  local ed = editor.new({ screen = fake_screen, stdin = function(cb) stdin_cb = cb end,
    raw = function() return true end, timer = function() end, on_resize = function() end,
    now = function() return t end, cols = function() return 80 end, rows = function() return 24 end })
  assert(ed:open())
  local ans, done = nil, future.new()
  future.go(function() ans = ed:modal_key({ esc = true, enter = true }); done:resolve(true) end)
  local tick = future.new(); core.timer(0, function() tick:resolve(true) end); tick:wait_done()
  stdin_cb("x")
  t = 1001
  stdin_cb("\r")
  done:wait_done(); eq(ans, "enter")
  local line_done, line = future.new()
  future.go(function() line = ed:line("> "); line_done:resolve(true) end)
  tick = future.new(); core.timer(0, function() tick:resolve(true) end); tick:wait_done()
  stdin_cb("\r"); line_done:wait_done(); eq(line, "")
  ed:close()
end)

test("term: editor draws a box with borders and a hint", function()
  local editor = require("teia.term.editor")
  local future = require("teia.future")
  local theme = require("teia.term.theme")
  local width = require("teia.term.width")

  local function run_case(utf_flag, rows_val)
    local stdin_cb
    local last_live, last_cursor
    local fake_screen = {
      enter = function() end,
      live = function(_, lines, cursor)
        last_live = lines
        last_cursor = cursor
      end,
      commit = function() end,
      touch = function() end,
      clear = function() end,
      close = function() end,
    }
    local ed = editor.new({
      screen = fake_screen,
      theme = theme.new(false),
      utf = utf_flag,
      now = function() return 1000 end,
      timer = function() end,
      stdin = function(cb) stdin_cb = cb end,
      raw = function() return true end,
      on_resize = function() end,
      cols = function() return 40 end,
      rows = function() return rows_val end,
      hint = function() return "Enter send" end,
      status = function() return "p/m" end,
    })
    assert(ed:open())
    local done = future.new()
    future.go(function() ed:line(utf_flag and "❯ " or "> "); done:resolve(true) end)
    local tick = future.new()
    core.timer(0, function() tick:resolve(true) end)
    tick:wait_done()
    stdin_cb("x")
    local snap_live, snap_cursor = last_live, last_cursor
    stdin_cb("\r")
    done:wait_done()
    ed:close()
    return snap_live, snap_cursor
  end

  local u_live, u_cur = run_case(true, 24)
  eq(u_live[1], "╭" .. string.rep("─", 38) .. "╮")
  assert(u_live[2]:find("^│ ❯ x%s+│$"), u_live[2])
  eq(width.width(u_live[2]), 40)
  eq(u_live[3], "╰" .. string.rep("─", 38) .. "╯")
  eq(u_live[4], "Enter send")
  eq(u_live[5], "p/m")
  eq(u_cur.row, 2)
  eq(u_cur.col, 6)

  local a_live, a_cur = run_case(false, 24)
  eq(a_live[1], "+" .. string.rep("-", 38) .. "+")
  assert(a_live[2]:find("^| > x%s+|$"), a_live[2])
  eq(a_live[3], "+" .. string.rep("-", 38) .. "+")
  eq(a_live[4], "Enter send")
  eq(a_live[5], "p/m")
  eq(a_cur.row, 2)
  eq(a_cur.col, 6)

  -- Small terminal (rows = 5) degrades to unboxed layout.
  local s_live, s_cur = run_case(false, 5)
  eq(s_live[1], "> x")
  eq(s_live[2], "Enter send")
  eq(s_live[3], "p/m")
  eq(s_cur.row, 1)
  eq(s_cur.col, 4)
end)

test("term: editor box clips a long draft to the tail", function()
  local editor = require("teia.term.editor")
  local future = require("teia.future")
  local theme = require("teia.term.theme")
  local width = require("teia.term.width")

  local stdin_cb
  local last_live, last_cursor
  local fake_screen = {
    enter = function() end,
    live = function(_, lines, cursor)
      last_live = lines
      last_cursor = cursor
    end,
    commit = function() end,
    touch = function() end,
    clear = function() end,
    close = function() end,
  }
  local ed = editor.new({
    screen = fake_screen,
    theme = theme.new(false),
    utf = true,
    now = function() return 1000 end,
    timer = function() end,
    stdin = function(cb) stdin_cb = cb end,
    raw = function() return true end,
    on_resize = function() end,
    cols = function() return 40 end,
    rows = function() return 24 end,
  })
  assert(ed:open())
  local done = future.new()
  future.go(function() ed:line("❯ "); done:resolve(true) end)
  local tick = future.new()
  core.timer(0, function() tick:resolve(true) end)
  tick:wait_done()

  local parts = {}
  for i = 1, 12 do parts[i] = "l" .. i end
  stdin_cb(table.concat(parts, "\27\r"))

  -- 12 lines with MAX_BOX = 8 -> 4 hidden lines, top border shows "… 4 lines".
  eq(#last_live, 10) -- top border + 8 content + bottom border
  assert(last_live[1]:find("… 4 lines", 1, true), last_live[1])
  assert(last_live[2]:find("l5", 1, true), last_live[2])
  assert(last_live[9]:find("l12", 1, true), last_live[9])
  eq(last_cursor.row, 9)

  -- Moving cursor above the visible tail clamps it to the first visible line.
  for _ = 1, 11 do stdin_cb("\27[A") end
  eq(last_cursor.row, 2)

  stdin_cb("\r")
  done:wait_done()
  ed:close()
end)

test("term: screen commits to the scrollback and repaints only the live region", function()
  local screen = require("teia.term.screen")
  local buf = {}
  local timers = {}
  local paint_lines = { "p1" }
  local s = screen.new({
    out = function(chunk) buf[#buf + 1] = chunk end,
    cols = function() return 80 end,
    rows = function() return 10 end,
    paint = function() return paint_lines end,
    timer = function(ms, fn) timers[#timers + 1] = { ms = ms, fn = fn } end,
  })
  local function output() return table.concat(buf) end

  s:enter()
  assert(output():find("\27[?25l", 1, true))
  assert(output():find("\27[?2004h", 1, true))

  s:live({ "a", "b" })
  local after_first = #output()
  assert(output():find("\27[?2026h", 1, true))
  assert(output():find("a\r\nb\r\n", 1, true))
  assert(output():find("\27[?2026l", 1, true))

  -- Identical live lines must not write anything.
  s:live({ "a", "b" })
  eq(#output(), after_first)

  -- Changing live region moves up 2 lines and erases to end.
  s:live({ "a", "c" })
  local delta = output():sub(after_first + 1)
  assert(delta:find("\27[2A", 1, true), delta)
  assert(delta:find("\27[J", 1, true), delta)
  assert(delta:find("a\r\nc\r\n", 1, true), delta)

  -- Commit clears live region and writes permanent scrollback without sync wrapper.
  local before_commit = #output()
  s:commit({ "x" })
  local committed = output():sub(before_commit + 1)
  assert(committed:find("\27[2A\27[J", 1, true), committed)
  assert(committed:find("x\r\n", 1, true), committed)
  assert(not committed:find("\27[?2026h", 1, true))

  -- Live region with 50 lines on rows=10 slices from top and never moves up > 9 lines.
  local many = {}
  for i = 1, 50 do many[i] = "line" .. i end
  s:live(many)
  local before_second_many = #output()
  many[50] = "line50-updated"
  s:live(many)
  local second_many = output():sub(before_second_many + 1)
  assert(second_many:find("\27[9A", 1, true), second_many)
  assert(not second_many:find("\27[10A", 1, true), second_many)
  assert(not second_many:find("line1\r\n", 1, true), second_many)
  assert(second_many:find("line50-updated\r\n", 1, true), second_many)

  -- Coalescing: 5 touch() calls schedule only 1 timer and repaint once.
  for _ = 1, 5 do s:touch() end
  eq(#timers, 1)
  eq(timers[1].ms, 33)
  local before_timer = #output()
  timers[1].fn()
  local after_timer = output():sub(before_timer + 1)
  assert(after_timer:find("p1\r\n", 1, true), after_timer)

  local before_leave = #output()
  s:leave()
  local left = output():sub(before_leave + 1)
  assert(left:find("\27[?2004l", 1, true), left)
  assert(left:find("\27[?25h", 1, true), left)
  s:leave()
  eq(#output(), before_leave + #left)

  local quiet = {}
  local q = screen.new({ out = function(chunk) quiet[#quiet + 1] = chunk end, sync = false, paste = false })
  q:enter(); q:live({ "x" }); q:leave()
  local quiet_out = table.concat(quiet)
  assert(not quiet_out:find("\27[?2026h", 1, true))
  assert(not quiet_out:find("\27[?2004h", 1, true))
end)

test("term: full enters the alternate screen and paints only changed rows", function()
  local full = require("teia.term.full")
  local chunks, timers = {}, {}
  local s = full.new({ out = function(v) chunks[#chunks + 1] = v end,
    cols = function() return 20 end, rows = function() return 8 end,
    timer = function(ms, fn) timers[#timers + 1] = { ms = ms, fn = fn } end })
  local output = function() return table.concat(chunks) end
  s:enter()
  assert(output():find("\27[?1049h", 1, true) and output():find("\27[?25l", 1, true))
  s:commit({ "a", "b" })
  eq(timers[1].ms, 33); timers[1].fn()
  assert(output():find("a\27[0m", 1, true) and output():find("b\27[0m", 1, true))
  local before = #output()
  s:paint_now()
  eq(#output(), before)
  s:live({ "footer", "status" })
  local before_footer = #output()
  s:live({ "footer", "changed" })
  local delta = output():sub(before_footer + 1)
  assert(delta:find("\27[8;1H", 1, true), delta)
  assert(not delta:find("\27[7;1H", 1, true), delta)
  assert(not output():find("\27[K", 1, true))
  s:leave()
  assert(output():find("\27[?1049l", 1, true) and output():find("\27[?25h", 1, true))
  local n = #output(); s:close(); s:close(); eq(#output(), n)
end)

test("term: full keeps a transcript, scrolls and caps it", function()
  local full = require("teia.term.full")
  local chunks, timers = {}, {}
  local s = full.new({ out = function(v) chunks[#chunks + 1] = v end,
    cols = function() return 30 end, rows = function() return 8 end, max_transcript = 12,
    timer = function(_, fn) timers[#timers + 1] = fn end })
  local function output() return table.concat(chunks) end
  s:live({ "box", "status" }); s:commit({ "l1", "l2", "l3", "l4", "l5", "l6", "l7", "l8", "l9", "l10" }); timers[1]()
  eq(s:scrolled(), 0)
  s:scroll_by(-3); eq(s:scrolled(), 3)
  assert(output():find("l5", 1, true) and output():find("l7", 1, true))
  s:scroll_by(-100); eq(s:scrolled(), 4)
  s:scroll_by(100); eq(s:scrolled(), 0)
  s:scroll_by(-2); local old = s:scrolled(); s:commit({ "new1", "new2" }); eq(s:scrolled(), old + 2)
  timers[#timers]()
  s:commit({ "x1", "x2", "x3", "x4", "x5" }); timers[#timers]()
  s:scroll_to_bottom()
  assert(output():find("x5", 1, true))
  local last = chunks[#chunks]
  assert(not last:find("l1\27[0m", 1, true))
end)

test("term: full places the cursor from live() and clips the footer to its tail", function()
  local full = require("teia.term.full")
  local chunks = {}
  local cols, rows = 30, 8
  local s = full.new({ out = function(v) chunks[#chunks + 1] = v end,
    cols = function() return cols end, rows = function() return rows end })
  local output = function() return table.concat(chunks) end
  s:live({ "one", "two" }, { row = 2, col = 5 })
  assert(output():find("\27[8;5H\27[?25h", 1, true), output())
  s:live({ "one", "two" })
  assert(output():find("\27[?25l", 1, true))
  local ten = {}; for i = 1, 10 do ten[i] = "f" .. i end
  s:live(ten, { row = 1, col = 2 })
  assert(output():find("f6\27[0m", 1, true) and output():find("f10\27[0m", 1, true))
  assert(not output():find("f5\27[0m", 1, true))
  s:live(ten, { row = 9, col = 2 })
  assert(output():find("\27[7;2H\27[?25h", 1, true))
  s:live(ten, { row = 2, col = 2 })
  assert(output():find("\27[?25l", 1, true))
end)

test("term: full tail lines sit in the viewport below the transcript", function()
  local full = require("teia.term.full")
  local chunks = {}
  local s = full.new({ out = function(v) chunks[#chunks + 1] = v end,
    cols = function() return 30 end, rows = function() return 8 end })
  s:live({ "footer" }); s:commit({ "a", "b", "c", "d" }); s:tail({ "aberto" })
  local output = table.concat(chunks)
  for _, line in ipairs({ "a", "b", "c", "d", "aberto" }) do assert(output:find(line .. "\27[0m", 1, true), output) end
  s:tail({})
  assert(not chunks[#chunks]:find("aberto", 1, true))
end)

test("term: full cuts long lines and redraws everything on resize", function()
  local full, width = require("teia.term.full"), require("teia.term.width")
  local chunks = {}; local cols = 40
  local s = full.new({ out = function(v) chunks[#chunks + 1] = v end,
    cols = function() return cols end, rows = function() return 8 end })
  s:commit({ string.rep("x", 200), "other" }); s:paint_now()
  local output = table.concat(chunks)
  local cut = output:match("x+\27%[0m")
  assert(cut and width.width(cut) <= 40)
  local before = #output; cols = 30; s:paint_now()
  local delta = table.concat(chunks):sub(before + 1)
  local count = 0; for _ in delta:gmatch("\27%[%d+;1H\27%[2K") do count = count + 1 end
  eq(count, 8)
  for line in delta:gmatch("\27%[%d+;1H\27%[2K(.-)\27%[0m") do assert(width.width(line) <= 30) end
  assert(delta:find("\27[0m", 1, true))
end)

test("term: full handles tiny rows and clear()", function()
  local full = require("teia.term.full")
  for _, rows in ipairs({ 3, 5 }) do
    local chunks = {}
    local s = full.new({ out = function(v) chunks[#chunks + 1] = v end,
      cols = function() return 20 end, rows = function() return rows end })
    s:live({ "one", "two", "three", "four" }); s:commit({ "kept" }); s:paint_now()
    local before = #table.concat(chunks)
    s:clear()
    local delta = table.concat(chunks):sub(before + 1)
    assert(delta:find("\27[2J\27[H", 1, true))
    local count = 0; for _ in delta:gmatch("\27%[%d+;1H\27%[2K") do count = count + 1 end
    assert(count <= rows)
    assert(delta:find("kept", 1, true))
  end
end)

test("term: full resets the transcript and repaints", function()
  local full = require("teia.term.full")
  local chunks = {}
  local s = full.new({ out = function(v) chunks[#chunks + 1] = v end,
    cols = function() return 40 end, rows = function() return 8 end })
  s:live({ "editor footer" }, { row = 1, col = 2 })
  s:commit({ "old transcript" })
  s:reset()
  local last = chunks[#chunks]
  assert(last:find("editor footer", 1, true), last)
  assert(not last:find("old transcript", 1, true), last)
  eq(s:scrolled(), 0)
end)

test("term: full modal draws a centered box and hides the cursor", function()
  local full = require("teia.term.full")
  local chunks = {}
  local s = full.new({ out = function(v) chunks[#chunks + 1] = v end,
    cols = function() return 50 end, rows = function() return 12 end, utf = true })
  s:live({ "footer" }, { row = 1, col = 2 })
  s:modal({ "linha 1", "linha 2" }, { title = "Help" })
  s:paint_now()
  local frame = table.concat(chunks)
  assert(frame:find("╭", 1, true) and frame:find("╰", 1, true), frame)
  assert(frame:find("Help", 1, true) and frame:find("linha 1", 1, true) and frame:find("linha 2", 1, true), frame)
  assert(frame:find("│", 1, true) and frame:find("\27[?25l", 1, true), frame)
  local ascii = full.new({ out = function(v) chunks[#chunks + 1] = v end,
    cols = function() return 50 end, rows = function() return 12 end, utf = false })
  ascii:modal({ "linha 1" }, { title = "Help" })
  frame = table.concat(chunks)
  assert(frame:find("+", 1, true) and frame:find("-", 1, true) and frame:find("|", 1, true), frame)
  s:modal(nil)
  frame = chunks[#chunks]
  assert(frame:find("footer", 1, true) and frame:find("\27[?25h", 1, true), frame)
end)

test("term: full modal scrolls and fits tiny rows", function()
  local full, width = require("teia.term.full"), require("teia.term.width")
  local chunks, rows, cols = {}, 10, 40
  local s = full.new({ out = function(v) chunks[#chunks + 1] = v end,
    cols = function() return cols end, rows = function() return rows end })
  local lines = {}; for i = 1, 30 do lines[i] = "content " .. i end
  s:modal(lines, { title = "Help" })
  local first = table.concat(chunks)
  assert(first:find("more", 1, true) and first:find("PageUp", 1, true), first)
  s:modal_scroll(5)
  local second = table.concat(chunks):sub(#first + 1)
  assert(second:find("content 6", 1, true), second)
  rows, cols = 5, 20
  s:modal(lines, { title = "Help" })
  local tiny = chunks[#chunks]
  local count = 0
  for line in tiny:gmatch("\27%[%d+;1H\27%[2K(.-)\27%[0m") do
    count = count + 1
    assert(width.width(line) <= cols, line)
  end
  assert(count <= rows)
end)

test("term: full shows the scroll indicator only when scrolled", function()
  local full = require("teia.term.full")
  local chunks = {}
  local s = full.new({ out = function(v) chunks[#chunks + 1] = v end,
    cols = function() return 40 end, rows = function() return 8 end,
    dim = function(v) return "<" .. v .. ">" end })
  s:live({ "footer" }); s:commit({ "a", "b", "c", "d", "e", "f", "g", "h" }); s:paint_now()
  assert(not table.concat(chunks):find("lines below", 1, true))
  s:scroll_by(-1)
  assert(table.concat(chunks):find("1 lines below", 1, true))
  assert(table.concat(chunks):find("PageDown", 1, true))
end)

test("term: history.build groups tools and cuts long runs", function()
  local history = require("teia.term.history")
  local entries, omitted = history.build({
    { role = "user", content = "hello" },
    { role = "assistant", content = "", tool_calls = { { id = "c1", ["function"] = { name = "read_file", arguments = '{"path":"a"}' } } } },
    { role = "tool", tool_call_id = "c1", content = "file text" },
    { role = "assistant", content = "hidden", teia_compacted_ack = true },
    { role = "assistant", content = "# answer" },
    { role = "user", content = "", teia_images = { "image-id" } },
    { role = "assistant", tool_calls = { { id = "c2", ["function"] = { name = "write", arguments = "{}" } } } },
  })
  eq(omitted, 0); eq(#entries, 5)
  eq(entries[1].role, "user"); eq(entries[1].text, "hello")
  eq(entries[2].role, "tool"); eq(entries[2].name, "read_file"); eq(entries[2].text, "file text")
  eq(entries[3].role, "assistant"); eq(entries[3].text, "# answer")
  eq(entries[4].text, "[image]")
  eq(entries[5].role, "tool"); eq(entries[5].text, nil)
  local cut, n = history.build({ { role = "user", content = "a" }, { role = "assistant", content = "b" },
    { role = "user", content = "c" } }, { max_entries = 2 })
  eq(#cut, 2); eq(n, 1); eq(cut[1].text, "b")
  local long = history.build({ { role = "user", content = string.rep("x", 4100) } })
  assert(#long[1].text <= 4003)
end)

test("term: history.render renders markdown and caps the total", function()
  local history = require("teia.term.history")
  local theme, width = require("teia.term.theme"), require("teia.term.width")
  local entries = { { role = "user", text = "a user message that wraps around the terminal" },
    { role = "assistant", text = "# T\n\n- one\n- two" },
    { role = "tool", name = "read_file", args = "{}", text = "result" } }
  local lines = history.render(entries, { cols = 60, theme = theme.new(false), utf = true })
  assert(lines[1]:find("❯", 1, true), lines[1])
  assert(table.concat(lines, "\n"):find("T", 1, true))
  assert(not lines[3]:find("#", 1, true), table.concat(lines, "\n"))
  assert(width.width(width.strip(lines[#lines])) <= 60)
  local many = {}; for i = 1, 1500 do many[i] = { role = "assistant", text = "line " .. i .. "\n\nmore" } end
  local capped = history.render(many, { cols = 60, theme = theme.new(false), utf = false, max_total = 80 })
  assert(#capped <= 80 and capped[1]:find("earlier lines", 1, true), #capped)
  local plain = history.render(entries, { cols = 60, theme = theme.new(false), utf = false })
  assert(not table.concat(plain):find("\27[", 1, true))
end)

test("term: logo draws block letters and falls back", function()
  local logo, width = require("teia.term.logo"), require("teia.term.width")
  local block = logo.lines(80, true)
  eq(#block, 6)
  for _, line in ipairs(block) do
    assert(width.width(line) <= 28, width.width(line) .. " |" .. line .. "|")
    assert(line:sub(-1) ~= " ", "|" .. line .. "|")
  end
  assert(block[1]:find("^█"), block[1])
  assert(block[1]:find("████████╗", 1, true), block[1])
  eq(#logo.lines(28, true), 0)
  eq(#logo.lines(20, true), 0)

  local ascii = logo.lines(80, false)
  eq(#ascii, 5)
  for _, line in ipairs(ascii) do
    assert(width.width(line) <= 21, width.width(line) .. " |" .. line .. "|")
    assert(not line:find("[\128-\255]"), line)
  end
  eq(#logo.lines(21, false), 0)
  eq(#logo.lines(10, false), 0)
end)

test("term: banner shows name, version and model", function()
  local chat_ui, width = require("teia.term.chat_ui"), require("teia.term.width")
  local screen = { commit = function() end, live = function() end, touch = function() end,
    clear = function() end, close = function() end }
  local ui = chat_ui.ui({ screen = screen, editor = { close = function() end }, cols = function() return 80 end, rows = function() return 24 end,
    color = false, utf = true, provider = function() return { ref = "fake/m1" } end,
    session = function() return { cwd = "/tmp/project" } end })
  local lines = ui._banner({ version = "1.2.3", model = "fake/m1", cwd = "/tmp/project", id = 12 }, 80)
  local text = table.concat(lines, "\n")
  assert(text:find("teia", 1, true) and text:find("1.2.3", 1, true) and text:find("fake/m1", 1, true), text)
  assert(text:find("#12", 1, true), text)
  -- The wordmark in block letters, six rows of at most 28 cells.
  assert(lines[1]:find("████████╗", 1, true), lines[1])
  assert(width.width(lines[1]) <= 28 and lines[6]:find("╚═╝", 1, true), text)
  -- At 40 columns the block still fits; narrower than the art there is none.
  local medium = ui._banner({ version = "1.2.3", model = "fake/m1", cwd = "/tmp/project", id = 12 }, 40)
  for _, line in ipairs(medium) do assert(width.width(line) <= 40, line) end
  assert(not table.concat(medium):find("\27[", 1, true))
  assert(medium[1]:find("████████╗", 1, true), medium[1])
  local narrow = ui._banner({ version = "1.2.3", model = "fake/m1", cwd = "/tmp/project", id = 12 }, 20)
  for _, line in ipairs(narrow) do assert(width.width(line) <= 20, line) end
  assert(narrow[1]:find("teia", 1, true) and not narrow[1]:find("█", 1, true), narrow[1])
  ui.close()

  -- Plain terminals get the ASCII wordmark, wide and narrow.
  local ascii = chat_ui.ui({ screen = screen, editor = { close = function() end }, cols = function() return 80 end, rows = function() return 24 end,
    color = false, utf = false, provider = function() return { ref = "fake/m1" } end,
    session = function() return { cwd = "/tmp/project" } end })
  local alines = ascii._banner({ version = "1.2.3", model = "fake/m1", cwd = "/tmp/project", id = 12 }, 80)
  local aart = table.concat({ alines[1], alines[2], alines[3], alines[4], alines[5] }, "\n")
  assert(alines[1]:find("##### ##### ###", 1, true) and alines[5]:find("##### ### #   #", 1, true), aart)
  assert(not aart:find("[\128-\255]"), aart)
  assert(not ascii._banner({ version = "1.2.3" }, 21)[1]:find("#", 1, true))
  ascii.close()
end)

test("term: md renders paragraphs, headings and inline", function()
  local md = require("teia.term.md")
  local theme = require("teia.term.theme")

  local th_color = theme.new(true)
  local m = md.new({ cols = function() return 24 end, theme = th_color, utf = true })
  m:feed("# Main\n\n### Sub\n\nHello **bold** *it* _also_ snake_case `code` [link](https://x.y) and *unclosed.\n")
  local lines = m:render()

  -- Headings strip # and apply heading / bold accent styles.
  assert(lines[1]:find("\27[1;37m", 1, true), lines[1])
  assert(lines[1]:find("Main", 1, true), lines[1])
  assert(not lines[1]:find("#", 1, true), lines[1])
  assert(lines[3]:find("\27[1m", 1, true) and lines[3]:find("\27[36m", 1, true), lines[3])
  assert(lines[3]:find("Sub", 1, true), lines[3])

  local joined = table.concat(lines, "\n")
  assert(joined:find("\27[1mbold\27[0m", 1, true), joined)
  assert(joined:find("\27[2mit\27[0m", 1, true), joined)
  assert(joined:find("\27[2malso\27[0m", 1, true), joined)
  assert(joined:find("snake_case", 1, true), joined)
  assert(joined:find("\27[35mcode\27[0m", 1, true), joined)
  assert(joined:find("\27[4;36mlink\27[0m", 1, true), joined)
  assert(joined:find("\27[2m", 1, true) and joined:find("(https://x.y)\27[0m", 1, true), joined)
  assert(joined:find("*unclosed.", 1, true), joined)

  -- Without color: no ANSI escapes and no markdown markers.
  local th_plain = theme.new(false)
  local mp = md.new({ cols = function() return 20 end, theme = th_plain, utf = false })
  mp:feed("# Head\n\nA **bold** `c` [t](u) paragraph that wraps cleanly.\n")
  local plines = mp:render()
  local pjoined = table.concat(plines, "\n")
  assert(not pjoined:find("\27[", 1, true), pjoined)
  assert(not pjoined:find("#", 1, true), pjoined)
  assert(not pjoined:find("**", 1, true), pjoined)
  assert(not pjoined:find("`", 1, true), pjoined)
  assert(pjoined:find("Head", 1, true), pjoined)
  assert(pjoined:find("A bold c t (u)", 1, true), pjoined)
  assert(#plines >= 4, "expected wrapped lines")
end)

test("term: md lists, quotes and code fences", function()
  local md = require("teia.term.md")
  local theme = require("teia.term.theme")
  local th = theme.new(false)
  local cols = 18

  local m = md.new({ cols = function() return cols end, theme = th, utf = true })
  m:feed("- first item wraps here\n  - nested\n1. ordered\n- [ ] todo\n- [x] done\n\n> quoted text\n\n---\n\n```lua\nlocal very_long_identifier = 123\n")
  local res = m:lines()
  assert(res.open_index == #res.blocks, "unclosed code fence must stay open")
  eq(res.blocks[res.open_index].kind, "code")

  local lines = m:render()
  local joined = table.concat(lines, "\n")
  assert(joined:find("• first item wraps", 1, true), joined)
  assert(joined:find("\n  here", 1, true), joined)
  assert(joined:find("  - nested", 1, true), joined)
  assert(joined:find("1. ordered", 1, true), joined)
  assert(joined:find("• [ ] todo", 1, true), joined)
  assert(joined:find("• [x] done", 1, true), joined)
  assert(joined:find("│ quoted text", 1, true), joined)
  assert(joined:find(string.rep("─", cols), 1, true), joined)
  assert(joined:find("  lua\n", 1, true), joined)
  -- Code line of 32 chars cut at cols-2=16 into 2 chunks (16 + 16), without indent on continuation.
  assert(joined:find("  local very_long_\nidentifier = 123", 1, true), joined)

  -- Resize re-renders closed blocks to the new width.
  cols = 10
  local rlines = m:render()
  assert(table.concat(rlines, "\n"):find(string.rep("─", 10), 1, true))

  -- With color on, known languages are highlighted while visible text stays identical.
  local width = require("teia.term.width")
  local mc = md.new({ cols = 80, theme = theme.new(true), utf = true })
  mc:feed("```lua\nlocal x = \"hi\" -- c\n```\n")
  local clines = mc:render()
  eq(#clines, 2)
  assert(clines[2]:find("\27[1m", 1, true), clines[2])
  assert(clines[2]:find("\27[32m", 1, true), clines[2])
  assert(clines[2]:find("\27[2m", 1, true), clines[2])
  eq(width.strip(clines[2]), "  local x = \"hi\" -- c")
end)

test("term: md is incremental", function()
  local md = require("teia.term.md")
  local theme = require("teia.term.theme")
  local m = md.new({ cols = 80, theme = theme.new(false), utf = true })

  m:feed("par1\n\n")
  local r1 = m:lines()
  eq(#r1.blocks, 1)
  eq(r1.blocks[1].closed, true)
  eq(r1.open_index, nil)

  m:feed("## tit")
  local r2 = m:lines()
  eq(#r2.blocks, 2)
  eq(r2.blocks[2].closed, false)
  eq(r2.open_index, 2)

  m:feed("ulo\n")
  local r3 = m:lines()
  eq(#r3.blocks, 2)
  eq(r3.blocks[2].closed, true)
  eq(r3.open_index, nil)
  local final = m:render()
  eq(#final, 3)
  eq(final[1], "par1")
  eq(final[2], "")
  eq(final[3], "titulo")

  -- Streaming cost stays low across 500 deltas.
  local m2 = md.new({ cols = 80, theme = theme.new(true), utf = true })
  local t0 = core.hrtime()
  local delta = string.rep("word ", 20)
  for i = 1, 500 do
    m2:feed(delta .. (i % 10 == 0 and "\n\n" or ""))
    m2:take_closed()
    m2:render()
  end
  local elapsed_ms = core.hrtime() - t0
  assert(elapsed_ms < 2000, ("incremental render too slow: %.1f ms"):format(elapsed_ms))
end)

test("term: md take_closed drains once and ignores later resize", function()
  local md = require("teia.term.md")
  local theme = require("teia.term.theme")
  local cols = 20
  local m = md.new({ cols = function() return cols end, theme = theme.new(false), utf = true })

  m:feed("first block\n\nsecond")
  local c1 = m:take_closed()
  eq(#c1, 1)
  eq(c1[1], "first block")
  -- Drained blocks are not returned again.
  eq(#m:take_closed(), 0)

  -- Resizing after drain does not re-emit or re-wrap the drained block;
  -- only the open block re-wraps at the new width.
  cols = 6
  eq(#m:take_closed(), 0)
  local open1 = m:render()
  eq(#open1, 2)
  eq(open1[1], "")
  eq(open1[2], "second")

  m:feed(" paragraph\n\n")
  local c2 = m:take_closed()
  eq(#c2, 4)
  eq(c2[1], "")
  eq(c2[2], "second")
  eq(c2[3], "paragr")
  eq(c2[4], "aph")
  eq(#m:take_closed(), 0)
end)

test("term: md caps a huge answer", function()
  local md = require("teia.term.md")
  local theme = require("teia.term.theme")
  local m = md.new({ cols = 80, theme = theme.new(false), utf = true })

  local big = {}
  for i = 1, 500 do
    big[i] = "line " .. i
  end
  m:feed(table.concat(big, "\n\n") .. "\n")
  local lines = m:render()
  -- 500 paragraphs are under the 2000-line cap and render completely.
  eq(#lines, 999)
  eq(lines[999], "line 500")

  -- Explicit max_lines caps oversized output with a notice.
  local mc = md.new({ cols = 80, theme = theme.new(false), utf = true, max_lines = 400 })
  mc:feed(table.concat(big, "\n\n") .. "\n")
  local clines = mc:render()
  eq(#clines, 401)
  assert(clines[401]:find("more lines", 1, true), clines[401])

  -- Also cap a 40 KB single-line open block without newlines.
  mc:reset()
  mc:feed(string.rep("abcdefghi ", 4100))
  local lines2 = mc:render()
  assert(#lines2 <= 401, "expected cap on 40 KB open block, got " .. #lines2)
  assert(lines2[#lines2]:find("more lines", 1, true), lines2[#lines2])
end)

test("term: md renders tables", function()
  local md = require("teia.term.md")
  local theme = require("teia.term.theme")
  local width = require("teia.term.width")

  local function bar_positions(s)
    local clean = width.strip(s)
    local pos = {}
    local col = 0
    local i = 1
    while i <= #clean do
      local b = clean:byte(i)
      local len = (b < 0x80) and 1 or (b < 0xE0) and 2 or (b < 0xF0) and 3 or 4
      local ch = clean:sub(i, i + len - 1)
      if ch == "│" or ch == "├" or ch == "┼" or ch == "┤" then
        pos[#pos + 1] = col
      end
      col = col + width.width(ch)
      i = i + len
    end
    return pos
  end

  local m = md.new({ cols = 80, theme = theme.new(true), utf = true })
  m:feed("| Name | Align | Num |\n| :--- | :---: | ---: |\n| foo | x | 7 |\n| 中文 | center | 1234 |\n| a \\| b | y | 9 |\n\n")
  local lines = m:render()
  eq(#lines, 5)
  assert(lines[1]:find("\27[1;37m", 1, true), lines[1])
  assert(lines[1]:find("\27[2m│\27[0m", 1, true), lines[1])
  assert(lines[2]:find("├", 1, true) and lines[2]:find("┼", 1, true) and lines[2]:find("┤", 1, true), lines[2])

  local joined = width.strip(table.concat(lines, "\n"))
  assert(joined:find("Name", 1, true), joined)
  assert(joined:find("中文", 1, true), joined)
  assert(joined:find("a | b", 1, true), joined)
  assert(not joined:find(":---", 1, true), joined)
  assert(not joined:find("---:", 1, true), joined)

  -- All rows (including header, separator, and CJK row) share exact column bar positions.
  local expected_bars = bar_positions(lines[1])
  eq(#expected_bars, 4)
  for i = 2, #lines do
    local bp = bar_positions(lines[i])
    eq(#bp, #expected_bars)
    for j = 1, #expected_bars do
      eq(bp[j], expected_bars[j])
    end
  end

  -- Right-aligned numbers are padded on the left; centered header/cells have spaces on both sides.
  local row1_clean = width.strip(lines[3])
  assert(row1_clean:find("   7 │", 1, true), row1_clean)

  -- Narrow terminal (cols = 40) elides wide cells with … and never exceeds cols.
  local mn = md.new({ cols = 40, theme = theme.new(false), utf = true })
  mn:feed("| Column One | Very Long Description Here | Value |\n| --- | --- | ---: |\n| alpha | this_is_a_very_long_cell_value_that_must_elide | 42 |\n\n")
  local nlines = mn:render()
  eq(#nlines, 3)
  assert(table.concat(nlines, "\n"):find("…", 1, true), table.concat(nlines, "\n"))
  for i = 1, #nlines do
    assert(width.width(nlines[i]) <= 40, ("line %d exceeded 40 cols: %d"):format(i, width.width(nlines[i])))
  end

  -- Streaming: feed in two chunks with incomplete last row, then close.
  local ms = md.new({ cols = 60, theme = theme.new(false), utf = false })
  ms:feed("col1 | col2\n--- | ---\nval1 | ")
  local r1 = ms:lines()
  eq(r1.open_index, #r1.blocks)
  eq(r1.blocks[r1.open_index].kind, "table")
  local slines1 = ms:render()
  assert(table.concat(slines1, "\n"):find("val1", 1, true))
  assert(not table.concat(slines1, "\n"):find("\27[", 1, true))
  assert(slines1[2]:find("+", 1, true), slines1[2])

  ms:feed("val2\n\nafter\n")
  local r2 = ms:lines()
  eq(r2.blocks[1].kind, "table")
  eq(r2.blocks[1].closed, true)
  local slines2 = ms:render()
  assert(table.concat(slines2, "\n"):find("val2", 1, true))
  assert(table.concat(slines2, "\n"):find("after", 1, true))
end)

test("term: git.parse parses branch, detached HEAD and dirty status", function()
  local git = require("teia.term.git")

  local r1 = git.parse("main\n", "")
  assert(r1 and r1.branch == "main" and r1.dirty == false)

  local r2 = git.parse("HEAD\n", "")
  assert(r2 and r2.branch == "HEAD" and r2.dirty == false)

  local r3 = git.parse("feat/x\r\n", " M foo.lua\n")
  assert(r3 and r3.branch == "feat/x" and r3.dirty == true)

  eq(git.parse("", " M foo.lua"), nil)
  eq(git.parse("   \n", ""), nil)
  eq(git.parse(nil, nil), nil)
end)

test("term: git.probe caches results within TTL", function()
  local git = require("teia.term.git")
  local future = require("teia.future")
  local done = future.new()
  local dir = core.cwd()
  git.probe(dir, function(res) done:resolve(res or false) end, true)
  done:wait_done()

  local sync_hit = false
  git.probe(dir, function() sync_hit = true end)
  assert(sync_hit, "expected cached git.probe to invoke callback synchronously")
end)

test("term: chat_ui status priority, context warn/err, spinner elapsed, diff wrap, and turn blanks", function()
  local chat_ui = require("teia.term.chat_ui")
  local context = require("teia.context")
  local width = require("teia.term.width")

  local committed = {}
  local fake_screen = {
    commit = function(_, lines)
      for _, l in ipairs(lines) do committed[#committed + 1] = l end
    end,
    live = function() end,
    touch = function() end,
    clear = function() end,
    close = function() end,
  }
  local fake_editor = {
    line = function() return "hi" end,
    on_turn_key = function() end,
    close = function() end,
  }

  local t_now = 1000
  local used_tok = 500
  local prov = { ref = "p/m", context = 1000 }

  local ui = chat_ui.ui({
    screen = fake_screen,
    editor = fake_editor,
    cols = function() return 80 end,
    rows = function() return 24 end,
    now = function() return t_now end,
    color = true,
    utf = true,
    git = { branch = "main", dirty = false },
    provider = function() return prov end,
    session = function()
      return {
        cwd = "/very/long/workspace/path/project",
        usage = { input = used_tok },
        totals = { requests = 1, cost = 0.0123, cost_untold = false },
      }
    end,
  })

  -- Status at cols = 40: model and context survive, cwd is tail-elided.
  local st40 = width.strip(ui._status(40))
  assert(width.width(st40) <= 40, st40)
  assert(st40:find("p/m", 1, true), st40)
  assert(st40:find("500/1.0k", 1, true), st40)
  assert(st40:find("…", 1, true) and st40:find("oject", 1, true), st40)

  -- Status at cols = 12: model and context remain standing when they fit (3 + 3 + 5 = 11 <= 12).
  used_tok = 99
  prov.context = 500
  local st12 = width.strip(ui._status(12))
  assert(width.width(st12) <= 12, st12)
  assert(st12:find("p/m", 1, true), st12)
  assert(st12:find("99/500", 1, true), st12)

  -- Context coloring: warn >= 80% (\27[33m) and err >= 95% (\27[31m).
  prov.context = 1000
  used_tok = 800
  assert(ui._status(80):find("\27[33m800/1.0k\27[0m", 1, true), ui._status(80))
  used_tok = 950
  assert(ui._status(80):find("\27[31m950/1.0k\27[0m", 1, true), ui._status(80))

  -- Hint line switches between idle and working modes.
  assert(ui._hint():find("Enter send", 1, true), ui._hint())
  -- Spinner elapsed time in paint_turn.
  ui.tool("read_file", "foo.lua", "c1")
  assert(ui._hint():find("working", 1, true), ui._hint())
  t_now = 2400
  local painted = ui:_paint()
  local sp_line = width.strip(painted[1])
  assert(sp_line:find("read_file", 1, true) and sp_line:find("1.4s", 1, true), sp_line)
  ui.tool_end("c1", "read_file", true, 1400)
  ui.finish()

  -- Turn blanks: read_line -> blank before first text/tool -> response -> blank on finish, no duplicates.
  committed = {}
  ui.read_line()
  ui.text("hello\n")
  ui.finish()
  eq(committed[1], "")
  eq(committed[2], "hello")
  eq(committed[3], "")
  eq(#committed, 3)

  -- Streaming text budget reserves footer lines (r - 8 = 16 for rows = 24).
  committed = {}
  ui.read_line()
  local long_para = {}
  for i = 1, 25 do long_para[i] = string.rep("w" .. i .. " ", 20) end
  ui.text(table.concat(long_para, " "))
  local streamed = ui:_paint()
  assert(#streamed <= 17, "expected <= 16 text + 1 status lines, got " .. #streamed)
  assert(#committed > 0, "expected overflow to commit to scrollback")
  ui.finish()

  -- build_question_lines keeps diff color across wrapped chunks and respects max_lines.
  local ql = ui._question("+long_added_line_that_wraps_twice", 10, 20)
  assert(#ql >= 2, "expected wrapped diff line")
  for _, line in ipairs(ql) do
    assert(line:find("\27[32m", 1, true), line)
  end
  local capped = ui._question("a\nb\nc\nd\ne", 3, 40)
  eq(#capped, 3)
  assert(capped[3]:find("more lines", 1, true), capped[3])
  assert(width.strip(ui._panel_header("edit", 40)):find("Approve edit", 1, true))
  assert(width.strip(ui._panel_header("cmd", 40)):find("Approve command", 1, true))
  assert(width.strip(ui._panel_header("read", 40)):find("Allow read", 1, true))
  assert(width.strip(ui._panel_header(nil, 40)):find("Approve", 1, true))
  assert(width.strip(ui._panel_header({ { id = "1", label = "One" } }, 40)):find("Choose", 1, true))

  ui.close()
end)

test("term: chat_ui approve uses a modal when the screen has one", function()
  local chat_ui, width = require("teia.term.chat_ui"), require("teia.term.width")
  local modal_calls, live, answers, clock = {}, {}, { "y" }, 0
  local screen = {
    commit = function() end, live = function(_, lines) live = lines end, touch = function() end,
    modal = function(_, lines, opts) modal_calls[#modal_calls + 1] = { lines = lines, opts = opts } end,
    modal_scroll = function() end, modal_scrolled = function() return 0 end,
  }
  local editor = {
    on_turn_key = function() end,
    modal_key = function() clock = clock + 200; return table.remove(answers, 1) end,
    close = function() end,
  }
  local ui = chat_ui.ui({ screen = screen, editor = editor, interactive = true,
    now = function() return clock end, cols = function() return 80 end, rows = function() return 24 end,
    color = false, utf = true })
  eq(ui.approve("Edit x?", "edit"), true)
  assert(modal_calls[1].opts.title:find("Approve edit", 1, true))
  assert(table.concat(modal_calls[1].lines, "\n"):find("Approve edit", 1, true))
  answers = { "esc" }
  eq(ui.approve("Edit x?", "edit"), false)
  answers = { "u" }
  eq(ui.approve("Limit?", "read", { limit = true }), "unlimited")
  assert(modal_calls[#modal_calls - 1].lines)
  ui.close()

  local inline_live, inline_answer, inline_saw_panel = {}, nil, false
  local inline_screen = { commit = function() end,
    live = function(_, lines)
      inline_live = lines
      for _, line in ipairs(lines) do if line:find("[y]es", 1, true) then inline_saw_panel = true end end
    end, touch = function() end }
  local inline_editor = { on_turn_key = function() end, keyseq = function() return "n" end, close = function() end }
  local inline = chat_ui.ui({ screen = inline_screen, editor = inline_editor, interactive = true,
    cols = function() return 80 end, rows = function() return 24 end, color = false })
  inline_answer = inline.approve("Edit x?", "edit")
  eq(inline_answer, false)
  assert(inline_saw_panel)
  inline.close()
end)

test("term: sessions format titles and dates", function()
  local sessions = require("teia.term.sessions")
  local width = require("teia.term.width")

  eq(sessions.title(core.json_encode({ role = "user", content = "hello\nworld" })), "hello world")
  eq(sessions.title(core.json_encode({ role = "user", content = "", teia_images = { "img1" } })), "[image]")
  eq(sessions.title("not json {"), "(empty)")
  eq(sessions.title(nil), "(empty)")

  local w = sessions.when(1700000000000)
  assert(w:match("^%d%d%d%d%-%d%d%-%d%d %d%d:%d%d$"), w)

  local l1 = sessions.line({ id = 12, when = "2026-02-14 18:02", title = "fix parser",
    model = "fake/m1", messages = 1, here = true }, true)
  local l2 = sessions.line({ id = 100, when = "2026-02-14 18:02", title = "longer title here",
    model = "openrouter/vendor/very-long-model", messages = 4, here = false }, true)
  assert(l1:sub(1, 2) == "* ", l1)
  assert(l2:sub(1, 2) == "  ", l2)
  assert(l1:find("1 msg", 1, true) and not l1:find("1 msgs", 1, true), l1)
  assert(l2:find("4 msgs", 1, true), l2)
  assert(l1:find('"fix parser"', 1, true), l1)
  -- Columns align by display width before the variable-length model tail.
  local m1_pos = width.width(l1:match("^(.-)fake/m1"))
  local m2_pos = width.width(l2:match("^(.-)openrouter/"))
  eq(m1_pos, m2_pos)

  eq(sessions.validate("12"), 12)
  eq(sessions.validate("abc"), nil)
  eq(sessions.validate("0"), nil)
  eq(sessions.validate("-3"), nil)
end)

test("term: chat_ui select returns the chosen item", function()
  local chat_ui = require("teia.term.chat_ui")
  local keys = { "down", "enter" }
  local modal_calls = {}
  local screen = {
    commit = function() end, live = function() end, touch = function() end,
    modal = function(_, lines, opts) modal_calls[#modal_calls + 1] = { lines = lines, opts = opts } end,
    modal_scroll = function() end, modal_scrolled = function() return 0 end,
  }
  local editor = {
    on_turn_key = function() end,
    modal_key = function() return table.remove(keys, 1) end,
    close = function() end,
  }
  local ui = chat_ui.ui({ screen = screen, editor = editor, interactive = true,
    cols = function() return 80 end, rows = function() return 24 end, color = false, utf = true })
  local items = { { id = 1, label = "one" }, { id = 2, label = "two" } }
  local chosen, ok_modal = ui.select("Pick", items, function(list, sel)
    local out = {}
    for i, it in ipairs(list) do out[i] = (i == sel and "> " or "  ") .. it.label end
    return out
  end)
  eq(ok_modal, true)
  eq(chosen.id, 2)
  assert(modal_calls[1].opts.title == "Pick")

  keys = { "esc" }
  local cancelled, ok_modal2 = ui.select("Pick", items)
  eq(ok_modal2, true)
  eq(cancelled, nil)
  ui.close()
end)

test("term: chat_ui wake_event, queued notify, and background worker hint", function()
  local chat_ui = require("teia.term.chat_ui")
  local committed = {}
  local screen = {
    commit = function(_, lines)
      for _, l in ipairs(lines) do committed[#committed + 1] = l end
    end,
    live = function() end,
    touch = function() end,
  }
  local active = false
  local suspended = false
  local suspend_ret = true
  local next_line = "ok"
  local EVENT = {}
  local editor = {
    EVENT = EVENT,
    prompt_active = function() return active end,
    suspend_line = function()
      if not active or not suspend_ret then return false end
      suspended = true
      return true
    end,
    line = function() return next_line end,
    close = function() end,
  }
  local live_workers = {}
  local ui = chat_ui.ui({
    screen = screen,
    editor = editor,
    interactive = true,
    cols = function() return 80 end,
    rows = function() return 24 end,
    color = false,
    utf = true,
    workers_live = function() return live_workers end,
  })

  -- (i) wake_event when prompt_active is false sets wake_pending; read_line returns nil, "event".
  active = false
  ui.wake_event()
  eq(suspended, false)
  local l1, w1 = ui.read_line()
  eq(l1, nil)
  eq(w1, "event")
  -- wake_pending was cleared, so next read_line calls editor:line.
  next_line = "hello"
  local l2, w2 = ui.read_line()
  eq(l2, "hello")
  eq(w2, nil)

  -- (ii) prompt_active true with suspend_line true suspends without setting wake_pending;
  -- editor:line returning EVENT yields nil, "event".
  active = true
  suspend_ret = true
  suspended = false
  ui.wake_event()
  eq(suspended, true)
  next_line = EVENT
  local l3, w3 = ui.read_line()
  eq(l3, nil)
  eq(w3, "event")
  -- Next read_line does not repeat "event" since wake_pending was not set.
  next_line = "after"
  local l4, w4 = ui.read_line()
  eq(l4, "after")
  eq(w4, nil)

  -- (iii) notify queued while prompt_active is true and flushed at the next read_line.
  committed = {}
  active = true
  ui.notify("queued_msg")
  eq(#committed, 0)
  active = false
  next_line = "done"
  local l5 = ui.read_line()
  eq(l5, "done")
  eq(#committed, 1)
  eq(committed[1], "queued_msg")

  -- (iv) format_hint: background worker only has no Ctrl-C; turn activity keeps Ctrl-C.
  live_workers = { { id = 1, agent = "sh", status = "running" } }
  local h_bg = ui._hint()
  assert(h_bg:find("1 worker running", 1, true), h_bg)
  assert(not h_bg:find("Ctrl-C", 1, true), h_bg)
  ui.text("streaming")
  local h_turn = ui._hint()
  assert(h_turn:find("Ctrl-C", 1, true), h_turn)
  ui.finish()
  live_workers = {}
  ui.close()
end)

test("term: chat_ui panel prints inline and uses a modal", function()
  local chat_ui = require("teia.term.chat_ui")
  local committed = {}
  local inline_screen = {
    commit = function(_, lines)
      for _, l in ipairs(lines) do committed[#committed + 1] = l end
    end,
    live = function() end,
    touch = function() end,
  }
  local inline = chat_ui.ui({ screen = inline_screen, editor = { close = function() end },
    cols = function() return 80 end, rows = function() return 24 end, color = false, utf = true })
  inline.panel("Usage", { "a", "b" })
  eq(committed[1], "a")
  eq(committed[2], "b")
  inline.close()

  local modal_calls = {}
  local modal_screen = {
    commit = function() end,
    live = function() end,
    touch = function() end,
    modal = function(_, lines, opts) modal_calls[#modal_calls + 1] = { lines = lines, opts = opts } end,
    modal_scroll = function() end,
    modal_scrolled = function() return 0 end,
  }
  local modal_editor = {
    on_turn_key = function() end,
    modal_key = function() return "esc" end,
    close = function() end,
  }
  local full = chat_ui.ui({ screen = modal_screen, editor = modal_editor, interactive = true,
    cols = function() return 80 end, rows = function() return 24 end, color = false, utf = true })
  full.panel("Usage", { "a", "b" })
  assert(#modal_calls >= 1)
  eq(modal_calls[1].opts.title, "Usage")
  eq(modal_calls[1].lines[1], "a")
  eq(modal_calls[1].lines[2], "b")
  full.close()
end)

test("term: banner uses ASCII separators when utf is off", function()
  local chat_ui = require("teia.term.chat_ui")
  local screen = { commit = function() end, live = function() end, touch = function() end,
    clear = function() end, close = function() end }
  local ascii = chat_ui.ui({ screen = screen, editor = { close = function() end },
    cols = function() return 80 end, rows = function() return 24 end, color = false, utf = false })
  local lines = ascii._banner({ version = "1.2.3", model = "fake/m1", cwd = "/tmp/project", id = 12, resumed = 4 }, 80)
  local details = lines[#lines - 1]
  assert(details:find(" | ", 1, true), details)
  assert(not details:find("·", 1, true), details)
  ascii.close()
end)

test("term: chat model_items and effort_items build pick lists", function()
  local term_chat = require("teia.term.chat")
  local models = term_chat._model_items({
    { name = "openrouter", model = "openai/gpt-4o", description = "OR" },
    { name = "local", description = "no default model" },
  }, "fake/m1")
  eq(#models, 2)
  eq(models[1].ref, "openrouter/openai/gpt-4o")
  eq(models[1].current, false)
  eq(models[2].ref, "fake/m1")
  eq(models[2].current, true)

  local efforts = term_chat._effort_items("high")
  eq(efforts[1].level, "default")
  eq(efforts[1].current, false)
  local saw_high = false
  for _, e in ipairs(efforts) do
    if e.level == "high" then
      eq(e.current, true)
      saw_high = true
    end
  end
  assert(saw_high)
  local def_efforts = term_chat._effort_items(nil)
  eq(def_efforts[1].current, true)
end)

test("term: hl highlights lua, sh and unknown languages", function()
  local hl = require("teia.term.hl")
  local theme = require("teia.term.theme")
  local width = require("teia.term.width")

  local th_color = theme.new(true)
  local th_plain = theme.new(false)

  assert(hl.lang("lua") and hl.lang("LUA") and hl.lang("bash") and hl.lang("py"))
  assert(not hl.lang("brainfuck") and not hl.lang(""))

  local lua_src = 'local n = 42 -- "hi" print(n) "ok"'
  local lua_hi = hl.line("lua", lua_src, th_color)
  assert(lua_hi:find("\27[1m\27[36mlocal\27[0m", 1, true), lua_hi)
  assert(lua_hi:find("\27[36m42\27[0m", 1, true), lua_hi)
  assert(lua_hi:find("\27[2m-- \"hi\" print(n) \"ok\"\27[0m", 1, true), lua_hi)
  eq(width.strip(lua_hi), lua_src)

  local lua_call = 'print("hi")'
  local lua_call_hi = hl.line("Lua", lua_call, th_color)
  assert(lua_call_hi:find("\27[1;36mprint\27[0m", 1, true), lua_call_hi)
  assert(lua_call_hi:find("\27[32m\"hi\"\27[0m", 1, true), lua_call_hi)
  eq(width.strip(lua_call_hi), lua_call)

  -- Without color, output has no escapes and equals input.
  eq(hl.line("lua", lua_src, th_plain), lua_src)

  -- Shell: keywords, variables, strings, comments, unclosed string to EOL.
  local sh_src = 'echo "$HOME" # note'
  local sh_hi = hl.line("sh", sh_src, th_color)
  assert(sh_hi:find("\27[1m\27[36mecho\27[0m", 1, true), sh_hi)
  assert(sh_hi:find("\27[32m\"$HOME\"\27[0m", 1, true), sh_hi)
  assert(sh_hi:find("\27[2m# note\27[0m", 1, true), sh_hi)
  eq(width.strip(sh_hi), sh_src)

  local unclosed = 'local s = "unterminated'
  eq(width.strip(hl.line("lua", unclosed, th_color)), unclosed)

  -- Unknown language is painted entirely with "code".
  local unk = hl.line("unknown", "x = 1", th_color)
  eq(unk, "\27[35mx = 1\27[0m")
  eq(hl.line("unknown", "x = 1", th_plain), "x = 1")
end)

test("term: workers live snapshot and lines", function()
  local workers = require("teia.term.workers")
  local now_ms = 10000
  local snapshot = {
    [12] = { agent = "aranha", status = "running", seen_model = "m1", started = now_ms - 2000, opts = { mode = "edit", model = "fallback" } },
    [5] = { agent = "claude", status = "queued", started = nil, opts = { mode = "read", model = "sonnet" } },
  }
  local activities = {
    [12] = {
      { title = "read_file", detail = "old.lua" },
      { title = "edit_file", detail = "a.lua" },
    },
  }
  local live = workers.live(snapshot, function(id) return activities[id] end, now_ms)
  eq(#live, 2)
  eq(live[1].id, 5)
  eq(live[1].agent, "claude")
  eq(live[1].model, "sonnet")
  eq(live[1].elapsed_s, nil)
  eq(live[1].last, nil)
  eq(live[2].id, 12)
  eq(live[2].model, "m1")
  assert(live[2].elapsed_s and live[2].elapsed_s > 0, tostring(live[2].elapsed_s))
  eq(live[2].last, "edit_file a.lua")

  local l_run = workers.line({ id = 12, status = "running", agent = "aranha", model = "fake/m1",
    started_at = 1000, ended_at = 2200, prompt = "fix\nparser" }, true, 3000)
  assert(l_run:find("#12", 1, true), l_run)
  assert(l_run:find("running", 1, true), l_run)
  assert(l_run:find("1.2s", 1, true), l_run)
  assert(l_run:find("aranha[fake/m1]", 1, true), l_run)
  assert(l_run:find('"fix parser"', 1, true), l_run)

  local lbl_queued = workers.label({ status = "queued", agent = "aranha", prompt = "wait" }, 3000)
  assert(lbl_queued:find("queued", 1, true), lbl_queued)
  assert(lbl_queued:find(" - ", 1, true) or lbl_queued:find("  -  ", 1, true), lbl_queued)
  assert(lbl_queued:find("aranha", 1, true) and not lbl_queued:find("[", 1, true), lbl_queued)
end)

test("term: chat_ui shows live workers in the status line", function()
  local chat_ui = require("teia.term.chat_ui")
  local width = require("teia.term.width")

  local live_list = {
    { id = 7, agent = "aranha", model = "m1", status = "running", mode = "edit", elapsed_s = 1.2, last = "edit a.lua" },
  }
  local recent_rows = {
    { id = 3, status = "succeeded", agent = "aranha", model = "m1", started_at = 1000, ended_at = 2000, prompt = "done task" },
  }
  local committed = {}
  local ui = chat_ui.ui({
    screen = {
      commit = function(_, lines) for _, l in ipairs(lines) do committed[#committed + 1] = l end end,
      live = function() end, touch = function() end, clear = function() end,
    },
    editor = { line = function() return "hi" end, on_turn_key = function() end, close = function() end },
    cols = function() return 80 end,
    rows = function() return 24 end,
    color = true,
    utf = true,
    git = { branch = "main", dirty = false },
    provider = function() return { ref = "p/m", context = 1000 } end,
    session = function() return { cwd = "/tmp/proj", chat_id = 1 } end,
    workers_live = function() return live_list end,
    workers_recent = function() return recent_rows end,
  })

  local st = ui._status(80)
  assert(width.strip(st):find("1 worker", 1, true), st)
  assert(st:find("\27[33m1 worker\27[0m", 1, true), st)

  local painted = table.concat(ui:_paint(), "\n")
  local painted_plain = width.strip(painted)
  assert(painted_plain:find("#7", 1, true) and painted_plain:find("aranha[m1]", 1, true), painted_plain)
  assert(painted_plain:find("edit a.lua", 1, true), painted_plain)

  local wlines = ui._workers_lines()
  eq(#wlines, 2)
  assert(wlines[1]:find("#7", 1, true), wlines[1])
  assert(wlines[2]:find("#3", 1, true), wlines[2])

  live_list = {}
  recent_rows = {}
  local st_empty = width.strip(ui._status(80))
  assert(not st_empty:find("worker", 1, true), st_empty)
  local painted_empty = width.strip(table.concat(ui:_paint(), "\n"))
  assert(not painted_empty:find("#7", 1, true), painted_empty)
  eq(#ui._workers_lines(), 0)
  ui.workers()
  assert(committed[#committed]:find("no workers", 1, true), committed[#committed])

  ui.close()
end)

test("background: delegate without listener runs inline and rejects explicit background=true", function()
  local tools = require("teia.tools")
  local Turn = require("teia.turn")
  local store = require("teia.store")
  require("teia.tools_agents")
  local chat = store.create_chat(core.cwd(), "fake/m1")
  local ctx = { cwd = core.cwd(), chat = chat, turn = Turn.new(), notify = function() end, approve = function() return true end }

  local res, ok = tools.call("delegate", core.json_encode({ tasks = { { agent = "sh", prompt = "echo inline-ok" } } }), ctx)
  eq(ok, true)
  assert(res:find("inline-ok", 1, true), res)
  local rows = store.query("SELECT delivered, status FROM tasks WHERE chat_id = ? ORDER BY id DESC LIMIT 1", chat)
  eq(#rows, 1)
  eq(rows[1].status, "succeeded")
  eq(rows[1].delivered, nil)

  local err_res, err_ok = tools.call("delegate", core.json_encode({ background = true, tasks = { { agent = "sh", prompt = "echo nope" } } }), ctx)
  eq(err_ok, false)
  assert(err_res:find("background", 1, true), err_res)
end)

test("background: with_kinds preserves top-level background parameter on delegate", function()
  local delegation = require("teia.delegation")
  local tools = require("teia.tools")
  require("teia.tools_agents")
  local id = "test-bg-kinds-" .. util.random_hex(4)
  delegation.register_chooser(id, {
    kinds = function() return { { name = "explore", when = "read only" } } end,
    choose = function(tasks) return tasks end,
  })
  local ok, err = pcall(function()
    local specs = tools.specs({ cwd = core.cwd(), allowed_tools = { names = { delegate = true } } })
    local del
    for _, s in ipairs(specs) do
      if s["function"] and s["function"].name == "delegate" then del = s["function"]; break end
    end
    assert(del, "delegate spec missing")
    local props = del.parameters.properties
    assert(props.background and props.background.type == "boolean", "background property missing")
    assert(props.tasks.items.properties.kind, "kind property missing")
  end)
  delegation.unregister_chooser(id)
  if not ok then error(err, 0) end
end)

test("background: watch + background=true returns immediately, survives turn:cancel, and delivers task event", function()
  local events = require("teia.events")
  local tools = require("teia.tools")
  local Turn = require("teia.turn")
  local store = require("teia.store")
  local worker = require("teia.worker")
  require("teia.tools_agents")

  local chat = store.create_chat(core.cwd(), "fake/m1")
  local got = {}
  local off = events.watch(chat, function(ev) got[#got + 1] = ev end)
  local ok, err = xpcall(function()
    local t1 = Turn.new()
    local ctx1 = { cwd = core.cwd(), chat = chat, turn = t1, notify = function() end, approve = function() return true end }
    local out, call_ok = tools.call("delegate", core.json_encode({
      background = true,
      tasks = { { agent = "sh", prompt = "sleep 0.15 && echo bg-done" } },
    }), ctx1)
    eq(call_ok, true)
    assert(out:find("started task #", 1, true), out)
    local id = tonumber(out:match("started task #(%d+)"))
    assert(id, out)

    -- Cancelling the originating turn must NOT cancel the background worker.
    t1:cancel()
    local w = worker.live[id]
    assert(w, "worker should still be live")
    local r = w:wait()
    eq(r.status, "succeeded")
    eq(r.text, "bg-done")

    local row = store.query("SELECT delivered, status FROM tasks WHERE id = ?", id)[1]
    eq(row.status, "succeeded")
    eq(row.delivered, 0)

    local task_ev
    for _, ev in ipairs(got) do
      if ev.kind == "task" and ev.id == id then task_ev = ev end
    end
    assert(task_ev, "expected task event")
    eq(task_ev.status, "succeeded")
    eq(task_ev.agent, "sh")
    assert(task_ev.text:find("#" .. id, 1, true), task_ev.text)

    -- With background=false, turn:cancel() still kills the worker.
    local t2 = Turn.new()
    local ctx2 = { cwd = core.cwd(), chat = chat, turn = t2, notify = function() end, approve = function() return true end }
    local o2 = require("teia.delegation").plan({ agent = "sh", prompt = "sleep 5", background = false }, ctx2)
    local w2 = require("teia.delegation").start(o2, ctx2)
    require("teia.future").sleep(0.05)
    t2:cancel()
    local r2 = w2:wait()
    assert(r2.status == "cancelled" or r2.status == "interrupted" or not r2.ok, r2.status)
  end, debug.traceback)
  off()
  if not ok then error(err, 0) end
end)

test("background: on_ask and quiet notices reach watcher with kind='notice' and start no turn", function()
  local events = require("teia.events")
  local delegation = require("teia.delegation")
  local Turn = require("teia.turn")
  local store = require("teia.store")

  local chat = store.create_chat(core.cwd(), "fake/m1")
  local got = {}
  local off = events.watch(chat, function(ev) got[#got + 1] = ev end)
  local ok, err = xpcall(function()
    local turn = Turn.new()
    local ctx = { cwd = core.cwd(), chat = chat, turn = turn, notify = function() end, approve = function() return true end }
    local o = delegation.plan({ agent = "sh", prompt = "sleep 0.35 && echo quiet-ok", background = true }, ctx)
    o.quiet = 0.05
    local w = delegation.start(o, ctx)
    o.on_ask(w, "need input")
    w:wait()
    local notices = 0
    for _, ev in ipairs(got) do
      if ev.kind == "notice" then notices = notices + 1 end
    end
    assert(notices >= 2, "expected on_ask and quiet notices, got " .. notices)
    eq(#store.query("SELECT id FROM messages WHERE chat_id = ?", chat), 0)
  end, debug.traceback)
  off()
  if not ok then error(err, 0) end
end)

test("background: Session:run injects undelivered tasks into user turn and marks delivered=1 once", function()
  local agent = require("teia.agent")
  local llm = require("teia.llm")
  local events = require("teia.events")
  local tools = require("teia.tools")
  local Turn = require("teia.turn")
  local store = require("teia.store")
  require("teia.tools_agents")

  local session = agent.new({ provider = { name = "fake", ref = "fake/m1" }, cwd = core.cwd() })
  local off = events.watch(session.chat_id, function() end)
  local orig = llm.complete
  local captured = {}
  local ok, err = xpcall(function()
    local ctx = { cwd = core.cwd(), chat = session.chat_id, turn = Turn.new(), notify = function() end, approve = function() return true end }
    local out, call_ok = tools.call("delegate", core.json_encode({ background = true, tasks = { { agent = "sh", prompt = "echo worker-payload" } } }), ctx)
    eq(call_ok, true)
    local id = tonumber(out:match("started task #(%d+)"))
    require("teia.worker").live[id]:wait()

    llm.complete = function(_, messages)
      captured[#captured + 1] = messages
      return { role = "assistant", content = "acknowledged" }, { finish = "stop" }
    end
    local ui = { text = function() end, tool = function() end, tool_error = function() end,
      notify = function() end, retry = function() end, approve = function() return true end }
    local ans = session:run("user hello", Turn.new(), ui)
    eq(ans, "acknowledged")
    eq(#captured, 1)
    local last = captured[1][#captured[1]]
    eq(last.role, "user")
    assert(last.content:find("user hello", 1, true), last.content)
    assert(last.content:find("worker-payload", 1, true), last.content)
    eq(store.query("SELECT delivered FROM tasks WHERE id = ?", id)[1].delivered, 1)

    local ans2 = session:run("second question", Turn.new(), ui)
    eq(ans2, "acknowledged")
    local last2 = captured[2][#captured[2]]
    assert(last2.content:find("second question", 1, true), last2.content)
    assert(not last2.content:find("worker-payload", 1, true), last2.content)
  end, debug.traceback)
  llm.complete = orig
  off()
  if not ok then error(err, 0) end
end)

test("background: event turn delivers undelivered tasks, strips internal fields, no-ops when empty, and empty text is not one", function()
  local agent = require("teia.agent")
  local llm = require("teia.llm")
  local events = require("teia.events")
  local tools = require("teia.tools")
  local chat_lua = require("teia.chat")
  local Turn = require("teia.turn")
  local store = require("teia.store")
  require("teia.tools_agents")

  local session = agent.new({ provider = { name = "fake", ref = "fake/m1" }, cwd = core.cwd() })
  local off = events.watch(session.chat_id, function() end)
  local orig = llm.complete
  local captured = {}
  local ok, err = xpcall(function()
    llm.complete = function(_, messages)
      captured[#captured + 1] = messages
      return { role = "assistant", content = "reported" }, { finish = "stop" }
    end
    local ui = { text = function() end, tool = function() end, tool_error = function() end, finish = function() end,
      notify = function() end, retry = function() end, approve = function() return true end }

    -- Nothing undelivered: an event turn returns nil without calling the model or appending messages.
    local ev_turn = Turn.new()
    ev_turn.event = true
    local empty_ans, empty_err = session:run(nil, ev_turn, ui)
    eq(empty_ans, nil); eq(empty_err, nil)
    eq(#captured, 0)
    eq(#session.messages, 0)

    local ctx = { cwd = core.cwd(), chat = session.chat_id, turn = Turn.new(), notify = function() end, approve = function() return true end }
    local out, call_ok = tools.call("delegate", core.json_encode({ background = true, tasks = { { agent = "sh", prompt = "echo event-payload" } } }), ctx)
    eq(call_ok, true)
    local id = tonumber(out:match("started task #(%d+)"))
    require("teia.worker").live[id]:wait()

    -- chat.run_turn with no input is what marks the turn as an event turn.
    local ans = chat_lua.run_turn(session, nil, ui)
    eq(ans, "reported")
    eq(#captured, 1)
    local sent_user = captured[1][#captured[1]]
    eq(sent_user.role, "user")
    eq(sent_user.teia_event, nil)
    eq(sent_user.teia_extra, nil)
    assert(sent_user.content:sub(1, 2) ~= "\n\n", sent_user.content)
    assert(sent_user.content:find("event-payload", 1, true), sent_user.content)

    -- Stored row keeps teia_event = true.
    local stored = core.json_decode(store.query("SELECT json FROM messages WHERE chat_id = ? ORDER BY id LIMIT 1", session.chat_id)[1].json)
    eq(stored.teia_event, true)

    -- Real empty text with no event flag is an ordinary turn: it reaches the model.
    local plain = Turn.new()
    eq(session:run("", plain, ui), "reported")
    eq(plain.event, nil)
    eq(#captured, 2)
  end, debug.traceback)
  llm.complete = orig
  off()
  if not ok then error(err, 0) end
end)

test("background: rollback on provider error keeps delivered=0 until first model answer arrives", function()
  local agent = require("teia.agent")
  local llm = require("teia.llm")
  local events = require("teia.events")
  local tools = require("teia.tools")
  local Turn = require("teia.turn")
  local store = require("teia.store")
  require("teia.tools_agents")

  local session = agent.new({ provider = { name = "fake", ref = "fake/m1" }, cwd = core.cwd() })
  local off = events.watch(session.chat_id, function() end)
  local orig = llm.complete
  local calls = 0
  local seen = {}
  local ok, err = xpcall(function()
    local ctx = { cwd = core.cwd(), chat = session.chat_id, turn = Turn.new(), notify = function() end, approve = function() return true end }
    local out, call_ok = tools.call("delegate", core.json_encode({ background = true, tasks = { { agent = "sh", prompt = "echo retry-payload" } } }), ctx)
    eq(call_ok, true)
    local id = tonumber(out:match("started task #(%d+)"))
    require("teia.worker").live[id]:wait()

    llm.complete = function(_, messages)
      calls = calls + 1
      seen[calls] = messages[#messages].content
      if calls == 1 then return nil, "HTTP 500" end
      return { role = "assistant", content = "recovered" }, { finish = "stop" }
    end
    local ui = { text = function() end, tool = function() end, tool_error = function() end,
      notify = function() end, retry = function() end, approve = function() return true end }

    local a1, e1 = session:run("try 1", Turn.new(), ui)
    eq(a1, nil); eq(e1, "HTTP 500")
    eq(store.query("SELECT delivered FROM tasks WHERE id = ?", id)[1].delivered, 0)

    local a2, e2 = session:run("try 2", Turn.new(), ui)
    eq(a2, "recovered"); eq(e2, nil)
    assert(seen[2]:find("retry-payload", 1, true), seen[2])
    eq(store.query("SELECT delivered FROM tasks WHERE id = ?", id)[1].delivered, 1)
  end, debug.traceback)
  llm.complete = orig
  off()
  if not ok then error(err, 0) end
end)

test("background: multiple finished tasks exceeding max_output are given equal cut shares", function()
  local agent = require("teia.agent")
  local llm = require("teia.llm")
  local events = require("teia.events")
  local tools = require("teia.tools")
  local Turn = require("teia.turn")
  require("teia.tools_agents")

  local session = agent.new({ provider = { name = "fake", ref = "fake/m1", context = 4000 }, cwd = core.cwd() })
  local off = events.watch(session.chat_id, function() end)
  local orig = llm.complete
  local captured
  local ok, err = xpcall(function()
    local ctx = { cwd = core.cwd(), chat = session.chat_id, turn = Turn.new(), notify = function() end, approve = function() return true end }
    local out, call_ok = tools.call("delegate", core.json_encode({
      background = true,
      tasks = {
        { agent = "sh", prompt = "python3 -c 'print(\"A\" * 6000)'" },
        { agent = "sh", prompt = "python3 -c 'print(\"B\" * 6000)'" },
      },
    }), ctx)
    eq(call_ok, true)
    for id_str in out:gmatch("started task #(%d+)") do
      require("teia.worker").live[tonumber(id_str)]:wait()
    end
    llm.complete = function(_, messages)
      captured = messages[#messages].content
      return { role = "assistant", content = "ok" }, { finish = "stop" }
    end
    local ui = { text = function() end, tool = function() end, tool_error = function() end,
      notify = function() end, retry = function() end, approve = function() return true end }
    session:run("check both", Turn.new(), ui)
    assert(captured:find("AAAA", 1, true) and captured:find("BBBB", 1, true), captured)
    local _, cuts = captured:gsub("%[cut; use read_task with id=", "")
    eq(cuts, 2)
  end, debug.traceback)
  llm.complete = orig
  off()
  if not ok then error(err, 0) end
end)

test("background: worker.cancel_all marks live running worker cancelled in store", function()
  local worker = require("teia.worker")
  local store = require("teia.store")
  local future = require("teia.future")
  local w = worker.spawn("sh", { prompt = "sleep 5", cwd = core.cwd() })
  future.sleep(0.05)
  eq(store.query("SELECT status FROM tasks WHERE id = ?", w.id)[1].status, "running")
  worker.cancel_all("teia exited")
  local row = store.query("SELECT status, error FROM tasks WHERE id = ?", w.id)[1]
  eq(row.status, "cancelled")
  eq(row.error, "teia exited")
end)

rm_tree(suite_cfg)
print(count .. " tests ok")
if #failed > 0 then error(#failed .. " FAILED (one may have broken those after it):\n  " .. table.concat(failed, "\n  "), 0) end
