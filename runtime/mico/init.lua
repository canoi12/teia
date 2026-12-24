-- Public API: local mico = require("mico") (also a global in scripts).
local core = require("mico.core")
local async = require("mico.async")
local future = require("mico.future")
local worker = require("mico.worker")

local mico = {
  version = core.version,
  json = { encode = core.json_encode, decode = core.json_decode, array = core.json_array, null = core.null },
  agent = { register = worker.register, names = worker.names },
  tool = { register = require("mico.tools").register },
  go = async.go, sleep = async.sleep, wait_all = async.wait_all, wait_any = async.wait_any,
  spawn = worker.spawn,
}

function mico.set_parallel(n)
  assert(type(n) == "number" and n >= 1 and n <= 64, "parallelism must be between 1 and 64")
  worker.max_parallel = math.floor(n)
end

-- Plain command (git, tests...), outside the worker queue and not recorded in the database.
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
