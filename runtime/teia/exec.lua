-- Plain command, outside the worker queue and not recorded in the database.
local core = require("teia.core")
local future = require("teia.future")
local util = require("teia.util")

-- Collects one stream. With keep = { head, tail } (bytes, tail > 0) only its start and its end stay in
-- memory. Returns the function that takes chunks and the one that returns text, total bytes.
local function collector(keep)
  local head, total = {}, 0
  if not keep then
    return function(s) head[#head + 1] = s; total = total + #s end,
      function() return table.concat(head), total end
  end
  -- The tail is a queue of chunks, joined only once: many small chunks stay linear.
  local queue, first, last, in_head, in_tail = {}, 1, 0, 0, 0
  return function(s)
    total = total + #s
    if in_head < keep.head then
      local part = s:sub(1, keep.head - in_head)
      head[#head + 1], in_head = part, in_head + #part
      s = s:sub(#part + 1)
    end
    if s == "" then return end
    if #s > keep.tail then s = s:sub(-keep.tail) end
    last = last + 1
    queue[last], in_tail = s, in_tail + #s
    while in_tail - #queue[first] >= keep.tail do
      in_tail = in_tail - #queue[first]
      queue[first], first = nil, first + 1
    end
  end, function()
    return table.concat(head) .. table.concat(queue, "", first, last):sub(-keep.tail), total
  end
end

-- With opts.keep, stdout_total and stderr_total above #stdout and #stderr say that the middle is gone.
return function(argv, opts)
  opts = opts or {}
  local done = future.new()
  local on_out, out = collector(opts.keep)
  local on_err, err = collector(opts.keep)
  local proc, e = core.process({
    argv = util.resolve_argv(argv), cwd = opts.cwd, env = opts.env, stdin = opts.stdin, max_output = opts.max_output,
    timeout_ms = (opts.timeout or 120) * 1000,
    on_stdout = on_out,
    on_stderr = on_err,
    on_exit = function(code, signal, reason)
      local r = { ok = code == 0 and signal == 0 and not reason, code = code, signal = signal, reason = reason }
      r.stdout, r.stdout_total = out()
      r.stderr, r.stderr_total = err()
      done:resolve(r)
    end,
  })
  if not proc then return { ok = false, stdout = "", stderr = "", error = e } end
  local off = opts.turn and opts.turn:on_cancel(function() proc:kill() end)
  done:wait_done()
  if off then off() end
  return done.value
end
