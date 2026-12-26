-- Literal text replacement and the errors that guide a model to the right old_text.
local files = require("teia.files")
local util = require("teia.util")

local M = {}

-- Why old_text was not found. Only reports: an approximate match is never edited.
local MAX_EXCERPT, MAX_ANCHORS = 1100, 60

local function split(s)
  local out = {}
  for l in files.lines(s) do out[#out + 1] = l end
  return out
end

local function squeeze(l) return (l:gsub("%s+", "")) end

local function excerpt(lines, first, count)
  local out, size = {}, 0
  for i = math.max(1, first), math.min(#lines, first + count - 1) do
    local text, was_cut = util.cut(util.utf8(lines[i]), 300)
    local row = i .. "\t" .. text .. (was_cut and " [line cut]" or "")
    size = size + #row + 1
    if size > MAX_EXCERPT then break end
    out[#out + 1] = row
  end
  return table.concat(out, "\n")
end

-- Calls fn with each word and each punctuation mark of l: "a + b" and "a * b" are different lines.
local function tokens(l, fn)
  l = l:lower()
  for w in l:gmatch("[%w_]+") do fn(w) end
  for c in l:gmatch("[^%w_%s]") do fn(c) end
end

-- The first line of the window of the file most like old, and whether only whitespace differs.
-- Linear in the file: each of its lines is looked up in a small table made from old.
local function similar(lines, old)
  local want = split(old)
  local anchors, total = {}, 0
  for j, l in ipairs(want) do
    local key = squeeze(l)
    if key ~= "" and total < MAX_ANCHORS then
      anchors[key] = anchors[key] or {}
      -- Repeated lines would make the votes quadratic.
      if #anchors[key] < 4 then
        anchors[key][#anchors[key] + 1], total = j, total + 1
      end
    end
  end
  if total == 0 then return end

  local squeezed, votes, best, score = {}, {}, nil, 0
  for i, l in ipairs(lines) do
    squeezed[i] = squeeze(l)
    local at = anchors[squeezed[i]]
    if at then
      -- Braces and "end" are everywhere and say little about the place.
      local weight = #squeezed[i] > 3 and 100 or 1
      for _, j in ipairs(at) do
        local s = i - j + 1
        votes[s] = (votes[s] or 0) + weight
        if votes[s] > score or votes[s] == score and s < best then best, score = s, votes[s] end
      end
    end
  end

  if best then
    local same = best >= 1
    for j, l in ipairs(want) do
      same = same and squeezed[best + j - 1] == squeeze(l)
    end
    if same then return best, #want, true end
    if score >= 100 then return best, #want, false end
  end

  -- No line is equal: take the line that shares most tokens with the richest line of old.
  local words, anchor, count = {}, 1, 0
  for j, l in ipairs(want) do
    local set, n = {}, 0
    tokens(l, function(w)
      if not set[w] and n < 20 then set[w], n = true, n + 1 end
    end)
    if n > count then words, anchor, count = set, j, n end
  end
  if count == 0 then return end
  local at, hits = nil, math.ceil(count / 2) - 1
  for i, l in ipairs(lines) do
    local n, seen = 0, {}
    tokens(l, function(w)
      if words[w] and not seen[w] then seen[w], n = true, n + 1 end
    end)
    if n > hits then at, hits = i, n end
  end
  if at then return at - anchor + 1, #want, false end
end

local function not_found(text, old, path, readable)
  local msg = "old_text not found in " .. path
  local numbered, any = true, false
  for l in files.lines(old) do
    if l ~= "" then any, numbered = true, numbered and l:match("^%s*%d+\t") ~= nil end
  end
  if any and numbered then
    msg = msg .. "\nold_text has read_file's line numbers: remove the \"N<tab>\" prefix of each line"
    old = old:gsub("^%s*%d+\t", ""):gsub("\n%s*%d+\t", "\n")
    if text:find(old, 1, true) then return msg end
  end
  if not readable then return msg .. "\nread the file again" end
  local lines = split(text)
  local first, count, same = similar(lines, old)
  if not first then return msg .. "\nnothing similar there: read the file again" end
  if same and text:find("\r\n", 1, true) and not old:find("\r", 1, true) and old:find("\n", 1, true) then
    msg = msg .. "\nthe file has CRLF line endings: put \\r before each newline, or edit one line at a time"
  elseif same then
    msg = msg .. "\nonly whitespace or indentation differs; copy the text exactly, without line numbers"
  else
    msg = msg .. "\nmost similar place; copy the text exactly, without line numbers"
  end
  -- A line of context on each side.
  return msg .. ":\n" .. excerpt(lines, first - 1, math.min(count, 18) + 2)
end

local function match_lines(text, old)
  local out, line, counted, pos = {}, 1, 1, 1
  while #out < 5 do
    local s, e = text:find(old, pos, true)
    if not s then break end
    line = line + select(2, text:sub(counted, s - 1):gsub("\n", ""))
    out[#out + 1], counted, pos = line, s, e + 1
  end
  return table.concat(out, ", ")
end

function M.replace(text, old, new, all, path, readable)
  local parts, pos, n = {}, 1, 0
  while true do
    local s, e = text:find(old, pos, true)
    if not s then break end
    n = n + 1
    parts[#parts + 1] = text:sub(pos, s - 1)
    parts[#parts + 1] = new
    pos = e + 1
  end
  if n == 0 then error(not_found(text, old, path, readable), 0) end
  if n > 1 and not all then
    error(("old_text appears %d times (lines %s%s); provide more surrounding context or set replace_all = true")
      :format(n, match_lines(text, old), n > 5 and ", ..." or ""), 0)
  end
  parts[#parts + 1] = text:sub(pos)
  return table.concat(parts), n
end

return M
