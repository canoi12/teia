-- Literal text replacement and the errors that guide a model to the right old_text.
local files = require("teia.files")
local util = require("teia.util")

local M = {}

-- Why old_text was not found. Only reports: an approximate match is never edited.
local MAX_EXCERPT, MAX_ANCHORS = 1100, 60

local function count_nl(s)
  local _, k = s:gsub("\n", "")
  return k
end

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

local function duplicate_error(text, line_nums, n, readable)
  local strs = {}
  for i = 1, math.min(5, #line_nums) do strs[i] = tostring(line_nums[i]) end
  local head = ("old_text appears %d times (lines %s%s); provide more surrounding context or set replace_all = true")
    :format(n, table.concat(strs, ", "), n > 5 and ", ..." or "")
  if not readable then return head end
  local lines = split(text)
  local blocks, size = {}, 0
  for i = 1, math.min(5, #line_nums) do
    local b = excerpt(lines, line_nums[i] - 1, 3)
    if b ~= "" then
      local add = #b + (#blocks > 0 and 4 or 1)
      if size + add > MAX_EXCERPT then break end
      blocks[#blocks + 1] = b
      size = size + add
    end
  end
  if #blocks == 0 then return head end
  return head .. "\n" .. table.concat(blocks, "\n--\n")
end

local function apply_spans(text, spans, rep)
  local parts, pos, cur_line, ranges = {}, 1, 1, {}
  local rep_nl = count_nl(rep)
  local rep_ends_nl = rep:sub(-1) == "\n" and rep_nl > 0
  for _, sp in ipairs(spans) do
    local pre = text:sub(pos, sp[1] - 1)
    parts[#parts + 1] = pre
    parts[#parts + 1] = rep
    cur_line = cur_line + count_nl(pre)
    local first_line = cur_line
    local last_line = first_line + rep_nl - (rep_ends_nl and 1 or 0)
    ranges[#ranges + 1] = { first_line, last_line }
    cur_line = first_line + rep_nl
    pos = sp[2] + 1
  end
  parts[#parts + 1] = text:sub(pos)
  return table.concat(parts), #spans, ranges
end

local function find_literal(text, needle)
  local spans, line_nums = {}, {}
  local pos, line, counted = 1, 1, 1
  while true do
    local s, e = text:find(needle, pos, true)
    if not s then break end
    spans[#spans + 1] = { s, e }
    if #line_nums < 5 then
      line = line + count_nl(text:sub(counted, s - 1))
      line_nums[#line_nums + 1], counted = line, s
    end
    pos = e + 1
  end
  return spans, line_nums
end

-- Safe fallback: normalize only trailing horizontal whitespace ([ \t]+ at end of lines)
-- while keeping leading indentation untouched.
local function find_rtrim(text, old)
  local old_lf = old:gsub("\r\n", "\n")
  local norm_old = old_lf:gsub("[ \t]+\n", "\n")
  local last_trimmed = false
  if norm_old:sub(-1) ~= "\n" then
    local trimmed_end, k = norm_old:gsub("[ \t]+$", "")
    if k > 0 then
      if trimmed_end:sub(-1) == "\n" then return {}, {} end
      norm_old = trimmed_end
      last_trimmed = true
    end
  end
  if not norm_old:match("%S") then return {}, {} end

  local lines_meta, norm_parts, norm_pos, orig_pos = {}, {}, 1, 1
  local len = #text
  while orig_pos <= len do
    local nl = text:find("\n", orig_pos, true)
    local orig_e = nl or len
    local orig_eol = nl and (nl > orig_pos and text:sub(nl - 1, nl - 1) == "\r" and "\r\n" or "\n") or ""
    local content_end = orig_e - #orig_eol
    local trimmed = text:sub(orig_pos, content_end):gsub("[ \t]+$", "")
    local norm_eol = orig_eol ~= "" and "\n" or ""
    local norm_s = norm_pos
    local norm_content_end = norm_s + #trimmed - 1
    local norm_e = norm_s + #trimmed + #norm_eol - 1
    lines_meta[#lines_meta + 1] = {
      orig_s = orig_pos,
      orig_e = orig_e,
      content_end = content_end,
      trimmed = trimmed,
      norm_s = norm_s,
      norm_content_end = norm_content_end,
      norm_e = norm_e,
      norm_eol = norm_eol,
    }
    norm_parts[#norm_parts + 1] = trimmed
    if norm_eol ~= "" then norm_parts[#norm_parts + 1] = norm_eol end
    norm_pos = norm_e + 1
    orig_pos = orig_e + 1
  end
  local norm_text = table.concat(norm_parts)

  local spans, line_nums = {}, {}
  local pos, li = 1, 1
  local old_has_indent = norm_old:match("^[ \t]") ~= nil
  while true do
    local ns, ne = norm_text:find(norm_old, pos, true)
    if not ns then break end
    while li <= #lines_meta and lines_meta[li].norm_e < ns do li = li + 1 end
    local lj = li
    while lj <= #lines_meta and lines_meta[lj].norm_e < ne do lj = lj + 1 end
    local l1, l2 = lines_meta[li], lines_meta[lj]
    local valid = l1 ~= nil and l2 ~= nil
    if valid and last_trimmed and ne ~= l2.norm_content_end then valid = false end
    if valid and old_has_indent and ns > l1.norm_s and l1.trimmed:sub(1, ns - l1.norm_s):match("^[ \t]+$") then
      valid = false
    end
    if valid then
      local os = ns <= l1.norm_content_end and (l1.orig_s + (ns - l1.norm_s)) or (l1.content_end + 1)
      local oe = (ne == l2.norm_e and l2.norm_eol == "\n") and l2.orig_e
        or (ne == l2.norm_content_end and l2.content_end)
        or (l2.orig_s + (ne - l2.norm_s))
      spans[#spans + 1] = { os, oe }
      if #line_nums < 5 then line_nums[#line_nums + 1] = li end
      pos = ne + 1
    else
      pos = ns + 1
    end
  end
  return spans, line_nums
end

local function match_or_fail(text, spans, line_nums, rep, all, readable)
  local n = #spans
  if n == 1 or (n > 1 and all) then
    return apply_spans(text, spans, rep)
  end
  if n > 1 then
    error(duplicate_error(text, line_nums, n, readable), 0)
  end
end

function M.replace(text, old, new, all, path, readable)
  local spans, line_nums = find_literal(text, old)
  local out, n, ranges = match_or_fail(text, spans, line_nums, new, all, readable)
  if out then return out, n, ranges end

  local is_crlf = text:find("\r\n", 1, true) ~= nil
  if is_crlf and not old:find("\r", 1, true) and old:find("\n", 1, true) then
    local old_crlf = old:gsub("\n", "\r\n")
    local new_crlf = new:gsub("\r\n", "\n"):gsub("\n", "\r\n")
    spans, line_nums = find_literal(text, old_crlf)
    out, n, ranges = match_or_fail(text, spans, line_nums, new_crlf, all, readable)
    if out then return out, n, ranges end
  end

  spans, line_nums = find_rtrim(text, old)
  if #spans > 0 then
    local rep = new
    if is_crlf and not rep:find("\r", 1, true) and rep:find("\n", 1, true) then
      rep = rep:gsub("\n", "\r\n")
    end
    out, n, ranges = match_or_fail(text, spans, line_nums, rep, all, readable)
    if out then return out, n, ranges end
  end

  error(not_found(text, old, path, readable), 0)
end

function M.apply(text, edits, path, readable)
  local cur, total_n, all_ranges = text, 0, {}
  local multi = #edits > 1
  for i, e in ipairs(edits) do
    local ok, next_text, n, ranges = pcall(M.replace, cur, e.old_text, e.new_text, e.replace_all, path, readable)
    if not ok then
      error(multi and ("edit %d: %s"):format(i, next_text) or next_text, 0)
    end
    cur = next_text
    total_n = total_n + n
    for _, r in ipairs(ranges) do all_ranges[#all_ranges + 1] = r end
  end
  return cur, total_n, all_ranges
end

function M.format_ranges(ranges)
  if not ranges or #ranges == 0 then return "" end
  local out, multi = {}, #ranges > 1
  for i = 1, math.min(6, #ranges) do
    local r = ranges[i]
    if r[1] == r[2] then
      out[#out + 1] = tostring(r[1])
    else
      out[#out + 1] = r[1] .. "-" .. r[2]
      multi = true
    end
  end
  local suffix = #ranges > 6 and ", ..." or ""
  return (multi and "lines " or "line ") .. table.concat(out, ", ") .. suffix
end

return M
