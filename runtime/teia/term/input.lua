local core = require("teia.core")
local future = require("teia.future")

local M = {}

-- Line-based input. The waiter gets the next line; nil at the end.
local lines, waiter, eof, started, partial = {}, nil, false, false, ""

local function start_input()
  if started then return end
  started = true
  core.stdin(function(s)
    if not s then
      if partial ~= "" then lines[#lines + 1] = partial; partial = "" end
      eof = true
    else
      partial = partial .. s
      while true do
        local l, rest = partial:match("^([^\n]*)\n(.*)$")
        if not l then break end
        lines[#lines + 1], partial = (l:gsub("\r$", "")), rest
      end
    end
    if waiter and (lines[1] or eof) then
      local w = waiter
      waiter = nil
      w:resolve(table.remove(lines, 1))
    end
  end)
end

function M.read(turn)
  if not turn and lines[1] then return table.remove(lines, 1) end
  if eof and not lines[1] then return nil end
  -- With turn (approval), lines typed before the question do not count as an answer.
  local held = lines
  lines = {}
  local f = future.new()
  waiter = f
  start_input()
  local off = turn and turn:on_cancel(function() waiter = nil; f:resolve(nil) end)
  f:wait_done()
  if off then off() end
  for i = #held, 1, -1 do table.insert(lines, 1, held[i]) end
  return f.value
end

return M
