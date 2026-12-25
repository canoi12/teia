-- Pure Lua unified diff helper, bounded in work and output size.
local util = require("mico.util")

local M = {}

local function split_lines(s)
  local t = {}
  if s == "" then return t end
  local from = 1
  while true do
    local nl = s:find("\n", from, true)
    if not nl then
      if from <= #s then t[#t + 1] = s:sub(from) end
      break
    end
    t[#t + 1] = s:sub(from, nl - 1)
    from = nl + 1
  end
  return t
end

local function compute_ops(a, b, pre, suf, ctx, max_bytes)
  local na, nb = #a - pre - suf, #b - pre - suf
  local ops = {}
  local function push(op, text, ia, ib) ops[#ops + 1] = { op = op, text = text, a = ia, b = ib } end
  for k = math.max(1, pre - ctx + 1), pre do push(" ", a[k], k, k) end

  if na * nb > 0 and na * nb <= 160000 then
    local dp = {}
    for i = 1, na + 1 do
      local row = {}
      for j = 1, nb + 1 do row[j] = 0 end
      dp[i] = row
    end
    for i = na, 1, -1 do
      local ai, cur, nxt = a[pre + i], dp[i], dp[i + 1]
      for j = nb, 1, -1 do
        cur[j] = ai == b[pre + j] and (nxt[j + 1] + 1) or (nxt[j] >= cur[j + 1] and nxt[j] or cur[j + 1])
      end
    end
    local i, j = 1, 1
    while i <= na and j <= nb do
      if a[pre + i] == b[pre + j] then
        push(" ", a[pre + i], pre + i, pre + j); i = i + 1; j = j + 1
      elseif dp[i + 1][j] >= dp[i][j + 1] then
        push("-", a[pre + i], pre + i, pre + j); i = i + 1
      else
        push("+", b[pre + j], pre + i, pre + j); j = j + 1
      end
    end
    while i <= na do push("-", a[pre + i], pre + i, pre + j); i = i + 1 end
    while j <= nb do push("+", b[pre + j], pre + i, pre + j); j = j + 1 end
  else
    -- Huge changed region or pure insert/delete: emit removals then additions, bounded by max_bytes.
    local bytes = 0
    for i = 1, na do
      push("-", a[pre + i], pre + i, pre + 1)
      bytes = bytes + #a[pre + i] + 2
      if bytes > max_bytes then break end
    end
    for j = 1, nb do
      push("+", b[pre + j], pre + na + 1, pre + j)
      bytes = bytes + #b[pre + j] + 2
      if bytes > max_bytes then break end
    end
  end

  for k = #a - suf + 1, math.min(#a, #a - suf + ctx) do
    push(" ", a[k], k, #b - (#a - k))
  end
  return ops
end

function M.unified(old_text, new_text, label, opts)
  if old_text == new_text then return "" end
  opts = opts or {}
  local ctx = opts.context ~= nil and opts.context or 3
  local max_bytes = opts.max_bytes or 4000
  label = label or "file"

  local a, b = split_lines(old_text), split_lines(new_text)
  local pre, suf = 0, 0
  while pre < #a and pre < #b and a[pre + 1] == b[pre + 1] do pre = pre + 1 end
  while pre + suf < #a and pre + suf < #b and a[#a - suf] == b[#b - suf] do suf = suf + 1 end

  local out = { "--- a/" .. label, "+++ b/" .. label }
  if #a - pre - suf == 0 and #b - pre - suf == 0 then
    out[3] = "\\ No newline at end of file"
  else
    local ops = compute_ops(a, b, pre, suf, ctx, max_bytes)
    local hunks = {}
    for idx, o in ipairs(ops) do
      if o.op ~= " " then
        local hs, he = math.max(1, idx - ctx), math.min(#ops, idx + ctx)
        local last = hunks[#hunks]
        if last and hs <= last[2] + 1 then last[2] = he else hunks[#hunks + 1] = { hs, he } end
      end
    end
    for _, h in ipairs(hunks) do
      local old_n, new_n = 0, 0
      for idx = h[1], h[2] do
        if ops[idx].op ~= "+" then old_n = old_n + 1 end
        if ops[idx].op ~= "-" then new_n = new_n + 1 end
      end
      local first = ops[h[1]]
      out[#out + 1] = ("@@ -%d,%d +%d,%d @@"):format(
        old_n == 0 and (first.a - 1) or first.a, old_n,
        new_n == 0 and (first.b - 1) or first.b, new_n)
      for idx = h[1], h[2] do out[#out + 1] = ops[idx].op .. ops[idx].text end
    end
  end

  local res = table.concat(out, "\n")
  if #res <= max_bytes then return res end
  local suffix = "\n... (truncated)"
  if max_bytes <= #suffix then return (util.cut(suffix, max_bytes)) end
  return (util.cut(res, max_bytes - #suffix)) .. suffix
end

return M
