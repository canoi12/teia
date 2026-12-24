-- API publica: local mico = require("mico") (tambem global nos scripts).
local core = require("mico.core")
local future = require("mico.future")
local worker = require("mico.worker")

local mico = {
  version = core.version,
  json = { encode = core.json_encode, decode = core.json_decode, array = core.json_array, null = core.null },
  agent = { register = worker.register, names = worker.names },
  tool = { register = require("mico.tools").register },
  sleep = future.sleep,
  spawn = worker.spawn,
}

-- Tarefas Lua concorrentes: local t = mico.go(fn, ...); t:wait() devolve os retornos de fn.
local Task = {}
Task.__index = Task
function mico.go(fn, ...)
  local t = setmetatable({ future = future.go(fn, ...), seen = false }, Task)
  t.future:on_done(function(f)
    -- Um erro que ninguem esperou nao pode sumir em silencio.
    if not f.value[1] and not t.seen then
      io.stderr:write("mico: erro em mico.go: ", tostring(f.value[2]), "\n")
    end
  end)
  return t
end
function Task:wait(timeout)
  self.seen = true
  if not self.future:wait_done(timeout) then return nil, "timeout" end
  local v = self.future.value
  if not v[1] then error(v[2], 0) end
  return unpack(v, 2, table.maxn(v))
end

function mico.set_parallel(n)
  assert(type(n) == "number" and n >= 1 and n <= 64, "paralelismo deve ficar entre 1 e 64")
  worker.max_parallel = math.floor(n)
end

local function remaining(deadline)
  return deadline and math.max(0, (deadline - core.hrtime()) / 1000)
end
local function deadline_of(opts)
  return opts and opts.timeout and core.hrtime() + opts.timeout * 1000
end

-- Resultados na ordem da lista. Quem nao terminou a tempo vem com ok = false e o
-- status atual; segundo retorno: true se todos terminaram.
function mico.wait_all(workers, opts)
  local deadline, results, all = deadline_of(opts), {}, true
  for i, w in ipairs(workers) do
    if w.future:wait_done(remaining(deadline)) then
      results[i] = w.result
    else
      all = false
      results[i] = { ok = false, id = w.id, agent = w.agent, status = w.status }
    end
  end
  return results, all
end

-- Primeiro a terminar: resultado, worker. Ou nil, "timeout".
function mico.wait_any(workers, opts)
  assert(#workers > 0, "wait_any precisa de ao menos um worker")
  local any = future.new()
  for _, w in ipairs(workers) do
    w.future:on_done(function() any:resolve(w) end)
  end
  if not any:wait_done(opts and opts.timeout) then return nil, "timeout" end
  return any.value.result, any.value
end

-- Comando comum (git, testes...), fora da fila de workers e sem registro no banco.
function mico.exec(argv, opts)
  opts = opts or {}
  local done, out, err = future.new(), {}, {}
  local proc, e = core.process({
    argv = argv, cwd = opts.cwd, env = opts.env, stdin = opts.stdin, max_output = opts.max_output,
    timeout_ms = (opts.timeout or 120) * 1000,
    on_stdout = function(s) out[#out + 1] = s end,
    on_stderr = function(s) err[#err + 1] = s end,
    on_exit = function(code, signal, reason)
      done:resolve({
        ok = code == 0 and signal == 0 and not reason, code = code, signal = signal, reason = reason,
        stdout = table.concat(out), stderr = table.concat(err),
      })
    end,
  })
  if not proc then return { ok = false, stdout = "", stderr = "", error = e } end
  done:wait_done()
  return done.value
end

return mico
