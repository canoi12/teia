-- Testes do runtime com agentes falsos (sh). Rodar: mico tests/run.lua
local store = require("mico.store")
local core = require("mico.core")
local count = 0
local function test(name, fn)
  local t0 = core.hrtime()
  local ok, err = xpcall(fn, debug.traceback)
  if not ok then error("FALHOU: " .. name .. "\n" .. err, 0) end
  count = count + 1
  print(("ok  %-52s %5.0f ms"):format(name, core.hrtime() - t0))
end
local function eq(a, b) if a ~= b then error(("esperado %s, veio %s"):format(tostring(b), tostring(a)), 2) end end
local function throws(pat, fn, ...)
  local ok, err = pcall(fn, ...)
  if ok or not tostring(err):find(pat) then error("esperava erro com '" .. pat .. "', veio " .. tostring(err), 2) end
end

-- O prompt e o proprio script sh.
mico.agent.register("sh", { command = function(o) return { argv = { "sh", "-c", o.prompt }, stdin = o.input } end })
local function sh(prompt, o) o = o or {}; o.prompt = prompt; return mico.spawn("sh", o) end

test("json: ida e volta", function()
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

test("worker: sucesso, texto e registro", function()
  local r = sh("echo um; echo dois"):wait()
  eq(r.ok, true); eq(r.status, "succeeded"); eq(r.text, "um\ndois")
  local t = store.query("SELECT * FROM tasks WHERE id = ?", r.id)[1]
  eq(t.status, "succeeded"); eq(t.text, "um\ndois")
  eq(store.query("SELECT count(*) n FROM events WHERE task_id = ?", r.id)[1].n, 2)
end)

test("worker: falha leva codigo e stderr", function()
  local r = sh("echo ruim >&2; exit 3"):wait()
  eq(r.ok, false); eq(r.status, "failed"); eq(r.exit_code, 3); eq(r.stderr, "ruim\n")
end)

test("worker: stdin grande e saida sem newline", function()
  eq(#sh("cat", { input = ("x"):rep(3e6) }):wait().text, 3e6)
end)

test("worker: filho que nao le stdin nao derruba o mico", function()
  eq(sh("exec 0<&-; echo ok", { input = ("x"):rep(3e6) }):wait().text, "ok")
end)

test("wait_all roda em paralelo e mantem a ordem", function()
  local t0 = core.hrtime()
  local r, all = mico.wait_all({ sh("sleep 0.4; echo a"), sh("sleep 0.2; echo b"), sh("echo c") })
  eq(all, true); eq(r[1].text .. r[2].text .. r[3].text, "abc")
  assert(core.hrtime() - t0 < 700, "nao rodou em paralelo")
end)

test("limite de paralelismo enfileira", function()
  mico.set_parallel(1)
  local a, b = sh("sleep 0.2"), sh("true")
  eq(a.status, "running"); eq(b.status, "queued")
  mico.wait_all({ a, b }); mico.set_parallel(4)
  assert(b.result.ok)
end)

test("wait_any devolve o primeiro", function()
  local slow, fast = sh("sleep 5"), sh("echo rapido")
  local r, w = mico.wait_any({ slow, fast })
  eq(w, fast); eq(r.text, "rapido"); slow:cancel()
  eq(slow:wait().status, "cancelled")
end)

test("wait com timeout nao mata o worker", function()
  local w = sh("sleep 0.4; echo fim")
  local r, why = w:wait(0.05); eq(r, nil); eq(why, "timeout")
  local rs, all = mico.wait_all({ w }, { timeout = 0.05 }); eq(all, false); eq(rs[1].status, "running")
  eq(w:wait().text, "fim")
end)

test("timeout encerra a arvore inteira", function()
  local pidfile = os.tmpname()
  local r = sh("sleep 30 & echo $! > " .. pidfile .. "; wait", { timeout = 0.2 }):wait()
  eq(r.status, "timeout")
  local pid = tonumber(io.open(pidfile):read("*a")); os.remove(pidfile)
  mico.sleep(0.1)
  eq(core.alive(pid), false)
end)

test("processo que ignora SIGTERM leva SIGKILL", function()
  local r = sh("trap '' TERM; while :; do sleep 0.1; done", { timeout = 0.1 }):wait()
  eq(r.status, "timeout"); assert(r.duration < 4)
end)

test("inatividade encerra, atividade renova", function()
  eq(sh("sleep 5", { idle_timeout = 0.2 }):wait().status, "idle_timeout")
  eq(sh("for i in 1 2 3 4 5; do sleep 0.1; echo $i; done", { idle_timeout = 0.4 }):wait().status, "succeeded")
end)

test("saida infinita e cortada", function()
  eq(sh("cat /dev/zero", { max_output = 100000 }):wait().status, "output_limit")
end)

test("neto segurando o pipe nao trava o fim", function()
  local r = sh("sleep 3 & echo pronto"):wait()
  eq(r.text, "pronto"); assert(r.duration < 2)
end)

test("cancelar antes de iniciar", function()
  mico.set_parallel(1)
  local a, b = sh("sleep 0.1"), sh("echo nunca")
  b:cancel(); eq(b:wait().status, "cancelled"); eq(b.result.text, nil)
  a:wait(); mico.set_parallel(4)
end)

test("erros de uso sao claros", function()
  throws("agente desconhecido", mico.spawn, "nao-existe", { prompt = "x" })
  throws("prompt", mico.spawn, "sh", {})
  throws("mode", mico.spawn, "sh", { prompt = "x", mode = "root" })
  assert(sh("true", { cwd = "/nao/existe" }):wait().error:find("cwd"))
  assert(mico.exec({ "comando-que-nao-existe" }).error:find("executar"))
  throws("mico.go", coroutine.wrap(function() mico.sleep(0.01) end))
end)

test("mico.go: retornos, erros e muitas tarefas", function()
  local a, b, c = mico.go(function(x) mico.sleep(0.01); return x, nil, 3 end, 1):wait()
  eq(a, 1); eq(b, nil); eq(c, 3)
  throws("bum", function() mico.go(function() error("bum") end):wait() end)
  local ts, sum = {}, 0
  for i = 1, 2000 do ts[i] = mico.go(function() mico.sleep(0.001); return i end) end
  for _, t in ipairs(ts) do sum = sum + t:wait() end
  eq(sum, 2001000)
end)

test("ambiente: profundidade e override", function()
  eq(mico.exec({ "sh", "-c", "echo $MICO_DEPTH$FOO" }, { env = { FOO = "x" } }).stdout, (core.depth + 1) .. "x\n")
end)

-- Formatos reais capturados de cada CLI.
local function parse(agent, lines)
  local p, r = require("mico.agents." .. agent), {}
  for _, l in ipairs(lines) do p.on_line(l, r) end
  return r
end
test("parser: claude", function()
  local r = parse("claude", { "lixo", '{"type":"system","subtype":"init","session_id":"s1"}',
    '{"type":"result","subtype":"success","is_error":false,"result":"banana","session_id":"s1","total_cost_usd":0.5,"usage":{"input_tokens":4,"cache_read_input_tokens":6,"output_tokens":3}}' })
  eq(r.text, "banana"); eq(r.session_id, "s1"); eq(r.cost_usd, 0.5); eq(r.usage.input, 10); eq(r.error, nil)
  eq(parse("claude", { '{"type":"result","subtype":"error_max_budget_usd","is_error":true}' }).error, "error_max_budget_usd")
end)
test("parser: opencode", function()
  local r = parse("opencode", { '{"type":"step_start","sessionID":"s"}', '{"type":"text","part":{"text":"rascunho"}}',
    '{"type":"step_finish","part":{"cost":0.1,"tokens":{"input":5,"output":1,"cache":{"read":2,"write":0}}}}',
    '{"type":"step_start","sessionID":"s"}', '{"type":"text","part":{"text":"final"}}',
    '{"type":"step_finish","part":{"cost":0.2,"tokens":{"input":5,"output":1}}}' })
  eq(r.text, "final"); eq(r.usage.input, 12); assert(math.abs(r.cost_usd - 0.3) < 1e-9)
  assert(parse("opencode", { '{"type":"error","error":{"type":"x","message":"sem credito"}}' }).error:find("sem credito"))
end)
test("parser: codex", function()
  local r = parse("codex", { '{"type":"thread.started","thread_id":"t"}',
    '{"type":"item.completed","item":{"type":"agent_message","text":"banana"}}',
    '{"type":"turn.completed","usage":{"input_tokens":9,"output_tokens":2}}' })
  eq(r.text, "banana"); eq(r.session_id, "t"); eq(r.usage.input, 9)
end)

print(count .. " testes ok")
