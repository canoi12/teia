-- Coding tools: direct file edits, writes, and shell commands with approval.
local core = require("teia.core")
local diff = require("teia.diff")
local exec = require("teia.exec")
local files = require("teia.files")
local future = require("teia.future")
local policy = require("teia.policy")
local tools = require("teia.tools")
local util = require("teia.util")

local MAX_FILE, MAX_OUT = 1024 * 1024, 24000
local OWN_MSG = "use write_own_file, save_plan or update_memory for your own directory"
local SKILLS_MSG = "@skills/ is read-only; read skills with read_file"

local function check_not_skills(path)
  if type(path) == "string" and (path == "@skills" or path:sub(1, 8) == "@skills/") then error(SKILLS_MSG, 0) end
end

local function join(dir, name) return dir == "/" and ("/" .. name) or (dir .. "/" .. name) end

local function check_no_symlinks(cur, ctx)
  local roots = {}
  if ctx.roots then
    for _, r in ipairs(ctx.roots()) do
      local rr = core.realpath(r.path)
      if rr then roots[util.path_key(rr)] = true end
    end
    local hr = ctx.home and core.realpath(ctx.home)
    if hr then roots[util.path_key(hr)] = true end
  else
    local cr = core.realpath(ctx.cwd)
    if cr then roots[util.path_key(cr)] = true end
  end
  local p = cur
  while p and p ~= "/" and not p:match("^[A-Za-z]:[/\\]?$") do
    local pr = core.realpath(p)
    if pr and roots[util.path_key(pr)] then break end
    local pd, pn = p:match("^(.*)[/\\]([^/\\]+)$")
    if not pn or pd == "" then break end
    if pd:match("^[A-Za-z]:$") then pd = pd .. "/" end
    if pn ~= "." and pn ~= ".." then
      local pdr = core.realpath(pd)
      if pdr and util.is_link(pdr, pn) then error("cannot write through a symlink", 0) end
    end
    p = pd
  end
end

local function resolve_write_target(path, ctx)
  if path == "" or path:sub(-1) == "/" or (util.is_windows and path:sub(-1) == "\\") then error("invalid file path", 0) end
  local abs = files.absolute(path, ctx):gsub("//+", "/")
  local dir, name = abs:match("^(.*)[/\\]([^/\\]+)$")
  if not name or name == "" or name == "." or name == ".." then error("invalid file path", 0) end
  if dir == "" then
    dir = "/"
  elseif dir:match("^[A-Za-z]:$") then
    dir = dir .. "/"
  end

  local cur, missing = dir, {}
  while not core.stat(cur) do
    local p, seg = cur:match("^(.*)[/\\]([^/\\]+)$")
    if not seg or seg == "" or seg == "." or seg == ".." then error("invalid file path", 0) end
    missing[#missing + 1] = seg
    if not p or p == "" then
      cur = "/"
    elseif p:match("^[A-Za-z]:$") then
      cur = p .. "/"
    else
      cur = p
    end
  end
  local cst = core.stat(cur)
  if not cst or cst.type ~= "dir" then error(cur .. " is not a directory", 0) end

  check_no_symlinks(cur, ctx)
  local base_real = files.resolve(cur, ctx, "Write")
  if #missing == 0 and util.is_link(base_real, name) then error("cannot write through a symlink", 0) end

  local full = base_real
  for i = #missing, 1, -1 do full = join(full, missing[i]) end
  full = join(full, name)

  if #missing == 0 and core.stat(abs) then
    local real = files.resolve(path, ctx, "Write")
    if real ~= full then error("cannot write through a symlink", 0) end
  end
  if files.own(base_real, ctx) or files.own(full, ctx) then error(OWN_MSG, 0) end
  return full, missing
end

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

local function replace_literal(text, old, new, all, path, readable)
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

local function cap_text(s, limit)
  s = util.utf8(s or "")
  local c, cut = util.cut(s, limit)
  return cut and (c .. "\n... (truncated)") or c
end

-- Calls of one response run in parallel: without this, two changes to one file both start from the
-- same content and the second is refused after the user approved it.
local function with_file_lock(ctx, path, fn)
  local locks = ctx.turn.locks or {}
  ctx.turn.locks = locks
  local key, mine = util.path_key(path), future.new()
  local before = locks[key]
  locks[key] = mine
  if before then before:wait_done() end
  local ok, res = pcall(function()
    if ctx.turn.cancelled then error("cancelled", 0) end
    return fn()
  end)
  if locks[key] == mine then locks[key] = nil end
  mine:resolve(true)
  if not ok then error(res, 0) end
  return res
end

-- At most n bytes from the end, without splitting a character.
local function suffix(s, n)
  if #s <= n then return s end
  local i = #s - n + 1
  while i <= #s and s:byte(i) >= 0x80 and s:byte(i) < 0xC0 do i = i + 1 end
  return s:sub(i)
end

-- s is a stream as exec kept it with keep, total its real size; limit <= keep.head + keep.tail - 8.
local function head_and_tail(s, total, limit, keep)
  local head, tail
  if total == #s then
    s = util.utf8(s)
    if #s <= limit then return s end
    head, tail, total = s, s, #s
  else
    head, tail = util.utf8(s:sub(1, keep.head)), util.utf8(s:sub(-keep.tail))
  end
  head = util.cut(head, math.floor(limit / 3))
  tail = suffix(tail, limit - math.floor(limit / 3))
  return ("%s\n... (%d bytes omitted) ...\n%s"):format(head, total - #head - #tail, tail)
end

tools.register({
  name = "edit_file", access = "write", capability = "write_project",
  description = "Replaces exact literal text in an existing file. Asks approval with a diff preview.",
  parameters = {
    path = { type = "string", description = "Path relative to the project (or <project>/... for bots)" },
    old_text = { type = "string", description = "Exact literal text to find and replace" },
    new_text = { type = "string", description = "Replacement text" },
    replace_all = { type = "boolean", description = "Replace every occurrence instead of requiring a unique match" },
  },
  required = { "path", "old_text", "new_text" },
  run = function(a, ctx)
    local decision = policy.decide_for(ctx, "write_project", "ask")
    if decision == "deny" then error("policy denies write_project: cannot edit file", 0) end
    check_not_skills(a.path)
    if a.old_text == "" then error("old_text cannot be empty", 0) end
    if a.old_text == a.new_text then error("new_text is identical to old_text", 0) end
    local full = files.resolve(a.path, ctx, "Edit")
    if files.own(full, ctx) then error(OWN_MSG, 0) end

    return with_file_lock(ctx, full, function()
      local st, err = core.stat(full)
      if not st then error(err, 0) end
      if st.type ~= "file" then error(a.path .. " is not a regular file", 0) end
      if st.size > MAX_FILE then error(("%s is too large (%d bytes, max %d)"):format(a.path, st.size, MAX_FILE), 0) end
      local old_content = util.read_file(full, MAX_FILE)
      if not old_content then error("cannot read " .. a.path, 0) end

      -- The excerpt of a failed match shows the file: only where reading it needs no question of its own.
      local readable = not files.secret(full) and policy.decide_for(ctx, "read_project", "allow") == "allow"
      local new_content, n = replace_literal(old_content, a.old_text, a.new_text, a.replace_all, a.path, readable)
      if #new_content > MAX_FILE then error(("edited file too large (%d bytes, max %d)"):format(#new_content, MAX_FILE), 0) end

      local preview = diff.unified(old_content, new_content, a.path, { max_bytes = 3500 })
      if decision == "ask" and not ctx.approve("Edit " .. full .. "?\n" .. preview, "edit") then
        error("the user did not authorize the edit", 0)
      end
      if ctx.turn.cancelled then error("cancelled", 0) end
      if util.read_file(full, MAX_FILE) ~= old_content then
        error(a.path .. " changed while waiting for approval", 0)
      end
      util.write_file(full, new_content)
      return ("edited %s (%d replacement%s)\n%s"):format(a.path, n, n == 1 and "" or "s", preview)
    end)
  end,
})

tools.register({
  name = "write_file", access = "write", capability = "write_project",
  description = "Creates or overwrites a file. Asks approval with a preview or diff.",
  parameters = {
    path = { type = "string", description = "Path relative to the project (or <project>/... for bots)" },
    content = { type = "string", description = "Full file content to write" },
  },
  required = { "path", "content" },
  run = function(a, ctx)
    local decision = policy.decide_for(ctx, "write_project", "ask")
    if decision == "deny" then error("policy denies write_project: cannot write file", 0) end
    check_not_skills(a.path)
    if #a.content > MAX_FILE then error(("content too large (%d bytes, max %d)"):format(#a.content, MAX_FILE), 0) end
    local full, missing = resolve_write_target(a.path, ctx)

    return with_file_lock(ctx, full, function()
      local st = core.stat(full)
      local exists, old_content, preview = st ~= nil, nil, nil
      if exists then
        if st.type ~= "file" then error(a.path .. " is not a regular file", 0) end
        if st.size > MAX_FILE then error(("%s is too large (%d bytes, max %d)"):format(a.path, st.size, MAX_FILE), 0) end
        old_content = util.read_file(full, MAX_FILE)
        if not old_content then error("cannot read " .. a.path, 0) end
        preview = diff.unified(old_content, a.content, a.path, { max_bytes = 3500 })
        if preview == "" then preview = "(no changes)" end
      else
        preview = cap_text(a.content, 2000)
      end

      if decision == "ask" and not ctx.approve((exists and "Overwrite " or "Create ") .. full .. "?\n" .. preview, "edit") then
        error("the user did not authorize the write", 0)
      end
      if ctx.turn.cancelled then error("cancelled", 0) end

      if exists then
        if util.read_file(full, MAX_FILE) ~= old_content then
          error(a.path .. " changed while waiting for approval", 0)
        end
      elseif core.stat(full) then
        error(a.path .. " was created while waiting for approval", 0)
      end

      local parent, name = full:match("^(.*)[/\\]([^/\\]+)$")
      if #missing > 0 and parent and parent ~= "" then assert(core.mkdir(parent)) end
      if parent and util.is_link(parent, name) then error("cannot write through a symlink", 0) end
      util.write_file(full, a.content)
      return ("%s %s (%d bytes)"):format(exists and "overwrote" or "created", a.path, #a.content)
    end)
  end,
})

tools.register({
  name = "run_command", access = "write", capability = "run_command",
  description = "Runs a shell command in the project directory after user approval.",
  parameters = {
    command = { type = "string", description = "Shell command to execute" },
    cwd = { type = "string", description = "Working directory (default: project root)" },
    timeout = { type = "number", description = "Timeout in seconds (default 60, max 300)" },
  },
  required = { "command" },
  run = function(a, ctx)
    local decision = policy.decide_for(ctx, "run_command", "ask")
    if decision == "deny" then error("policy denies run_command: cannot run command", 0) end
    if not a.command:match("%S") then error("command cannot be empty", 0) end
    local timeout = a.timeout or 60
    if timeout ~= timeout or timeout <= 0 then error("timeout must be positive", 0) end
    if timeout > 300 then timeout = 300 end

    local dir = files.resolve(a.cwd or ".", ctx, "Run command in")
    if files.own(dir, ctx) then error("commands cannot run in your own directory", 0) end
    local st = core.stat(dir)
    if not st or st.type ~= "dir" then error((a.cwd or ".") .. " is not a directory", 0) end

    if decision == "ask" and not ctx.approve(("Run command in %s?\n%s"):format(dir, a.command), "cmd") then
      error("the user did not authorize the command", 0)
    end
    if ctx.turn.cancelled then error("cancelled", 0) end

    local argv = util.is_windows and { "cmd.exe", "/C", a.command } or { "/bin/sh", "-c", a.command }
    -- The end of a command's output says why it failed, so it gets the larger share. The 4 spare bytes
    -- keep a character split by exec out of what is shown.
    local max = ctx.max_output or MAX_OUT
    local keep = { head = math.floor(max / 3) + 4, tail = math.floor(max * 2 / 3) + 4 }
    local r = exec(argv, { cwd = dir, timeout = timeout, keep = keep, turn = ctx.turn })
    if ctx.turn.cancelled then error("cancelled", 0) end
    if r.error then error(r.error, 0) end

    local head = r.reason and ("stopped: " .. r.reason)
      or (r.signal and r.signal ~= 0) and ("signal " .. r.signal)
      or ("exit " .. (r.code or 0))
    local out, err = r.stdout, r.stderr
    -- Each stream may use half; what one leaves unused goes to the other.
    local half = math.floor(max / 2)
    local function need(text, total) return total <= half and math.min(#util.utf8(text), half) or half end
    local out_limit, err_limit = max - need(err, r.stderr_total), max - need(out, r.stdout_total)
    if out ~= "" and err ~= "" then
      return head .. "\n" .. head_and_tail(out, r.stdout_total, out_limit, keep)
        .. "\n[stderr]\n" .. head_and_tail(err, r.stderr_total, err_limit, keep)
    elseif out ~= "" then
      return head .. "\n" .. head_and_tail(out, r.stdout_total, out_limit, keep)
    elseif err ~= "" then
      return head .. "\n[stderr]\n" .. head_and_tail(err, r.stderr_total, err_limit, keep)
    end
    return head .. "\n(no output)"
  end,
})
