-- Plain command, outside the worker queue and not recorded in the database.
local core = require("teia.core")
local future = require("teia.future")
local util = require("teia.util")

return function(argv, opts)
  opts = opts or {}
  local done, out, err = future.new(), {}, {}
  local proc, e = core.process({
    argv = util.resolve_argv(argv), cwd = opts.cwd, env = opts.env, stdin = opts.stdin, max_output = opts.max_output,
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
  local off = opts.turn and opts.turn:on_cancel(function() proc:kill() end)
  done:wait_done()
  if off then off() end
  return done.value
end
