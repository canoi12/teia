-- Coding tools: direct file edits, writes, and shell commands with approval.
local config = require("teia.config")
local core = require("teia.core")
local diff = require("teia.diff")
local edit = require("teia.edit")
local exec = require("teia.exec")
local files = require("teia.files")
local future = require("teia.future")
local policy = require("teia.policy")
local tools = require("teia.tools")
local util = require("teia.util")

local MAX_FILE, MAX_OUT, MAX_BATCH = 1024 * 1024, 24000, 20
local OWN_MSG = "use write_own_file, save_plan or update_memory for your own directory"
local SKILLS_MSG = "@skills/ is read-only; read skills with read_file"

local M = {}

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

local function cap_text(s, limit)
  s = util.utf8(s or "")
  local c, cut = util.cut(s, limit)
  return cut and (c .. "\n... (truncated)") or c
end

-- Calls of one response run in parallel: without this, two changes to one file both start from the
-- same content and the second is refused after the user approved it.
local function with_file_locks(ctx, keys, fn)
  local locks = ctx.turn.locks or {}
  ctx.turn.locks = locks
  local mine = {}
  local function release()
    for i = #keys, 1, -1 do
      local k, f = keys[i], mine[i]
      if f then
        if locks[k] == f then locks[k] = nil end
        f:resolve(true)
      end
    end
  end
  for i = 1, #keys do
    local k, f = keys[i], future.new()
    local before = locks[k]
    locks[k] = f
    mine[i] = f
    if before then
      local ok_w, err_w = pcall(function() before:wait_done() end)
      if not ok_w then
        release()
        error(err_w, 0)
      end
    end
  end
  local ok, res = pcall(function()
    if ctx.turn.cancelled then error("cancelled", 0) end
    return fn()
  end)
  release()
  if not ok then error(res, 0) end
  return res
end

local function with_file_lock(ctx, path, fn)
  return with_file_locks(ctx, { util.path_key(path) }, fn)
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

-- A warning, never a failure, about a .json or .lua file that stopped parsing. old: nil if it is new.
local function parse_warning(path, old, new)
  local lower = path:lower():gsub("\\", "/")
  local name = lower:match("[^/]*$")
  local is_lua = name:match("%.lua$") ~= nil
  local parse
  if is_lua then
    -- A new file may use syntax newer than LuaJIT's. "t": never load bytecode.
    if not old then return "" end
    parse = function(s) return load(s, "@" .. path, "t") end
  elseif name:match("%.json$") then
    -- These allow comments.
    if name:match("^tsconfig") or name:match("^jsconfig") or name == "devcontainer.json"
      or ("/" .. lower):find("/.vscode/", 1, true) then return "" end
    parse = function(s)
      local v, err = core.json_decode((s:gsub("^\239\187\191", "")))
      return v ~= nil, err
    end
  else
    return ""
  end
  local ok, err = parse(new)
  if ok or old and not parse(old) then return "" end
  local hint = is_lua and " (read @skills/lua/SKILL.md for Lua 5.1 / LuaJIT specifics)" or ""
  return ("\nwarning: %s %s: %s%s"):format(path, old and "no longer parses" or "does not parse",
    util.cut(util.utf8(util.oneline(tostring(err or "invalid JSON"), 200)), 200), hint)
end

-- The interface of teia runs with everything the page can do, approvals included. Changing it is
-- asked every time: "interface" is a kind of question no approval level answers by itself.
local function edit_question(full, decision)
  local conf = core.realpath(config.dir())
  if conf and util.inside(full, conf .. "/runtime") then return "ask", "interface", 20000 end
  return decision, "edit"
end

local MAX_EDITS = 50

local function normalize_edits(a)
  if a.edits ~= nil then
    if a.old_text ~= nil or a.new_text ~= nil or a.replace_all ~= nil then
      error("pass either old_text/new_text or edits, not both", 0)
    end
    local n = #a.edits
    if n == 0 then error("edits must be a non-empty array", 0) end
    if n > MAX_EDITS then error(("too many edits (%d, max %d)"):format(n, MAX_EDITS), 0) end
    local count = 0
    for k in pairs(a.edits) do
      if type(k) ~= "number" or k < 1 or k > n or k % 1 ~= 0 then
        error("edits must be a dense array", 0)
      end
      count = count + 1
    end
    if count ~= n then error("edits must be a dense array", 0) end
    for i = 1, n do
      local item = a.edits[i]
      if type(item) ~= "table" then error(("edit %d must be an object"):format(i), 0) end
      if type(item.old_text) ~= "string" or item.old_text == "" then
        error(("edit %d: old_text must be a non-empty string"):format(i), 0)
      end
      if type(item.new_text) ~= "string" then
        error(("edit %d: new_text must be a string"):format(i), 0)
      end
      if item.old_text == item.new_text then
        error(("edit %d: new_text is identical to old_text"):format(i), 0)
      end
      if item.replace_all ~= nil and type(item.replace_all) ~= "boolean" then
        error(("edit %d: replace_all must be a boolean"):format(i), 0)
      end
    end
    return a.edits
  end
  if a.old_text == nil or a.new_text == nil then
    error("provide old_text and new_text, or edits", 0)
  end
  if a.old_text == "" then error("old_text cannot be empty", 0) end
  if a.old_text == a.new_text then error("new_text is identical to old_text", 0) end
  return { { old_text = a.old_text, new_text = a.new_text, replace_all = a.replace_all } }
end

function M.edit(a, ctx, opts)
  if opts and opts.check then tools.run_checks("edit_file", a, ctx) end
  local decision = policy.decide_for(ctx, "write_project", "ask")
  if decision == "deny" then error("policy denies write_project: cannot edit file", 0) end
  check_not_skills(a.path)
  local list = normalize_edits(a)
  local full = files.resolve(a.path, ctx, "Edit")
  if files.own(full, ctx) then error(OWN_MSG, 0) end
  local kind, max_preview
  decision, kind, max_preview = edit_question(full, decision)

  return with_file_lock(ctx, full, function()
    local st, err = core.stat(full)
    if not st then error(err, 0) end
    if st.type ~= "file" then error(a.path .. " is not a regular file", 0) end
    if st.size > MAX_FILE then error(("%s is too large (%d bytes, max %d)"):format(a.path, st.size, MAX_FILE), 0) end
    local old_content = util.read_file(full, MAX_FILE)
    if not old_content then error("cannot read " .. a.path, 0) end

    -- The excerpt of a failed match shows the file: only where reading it needs no question of its own.
    local readable = not files.secret(full) and policy.decide_for(ctx, "read_project", "allow") == "allow"
    local new_content, n, ranges = edit.apply(old_content, list, a.path, readable)
    if #new_content > MAX_FILE then error(("edited file too large (%d bytes, max %d)"):format(#new_content, MAX_FILE), 0) end

    if decision == "ask" then
      local preview = diff.unified(old_content, new_content, a.path, { max_bytes = max_preview or 3500 })
      if not ctx.approve("Edit " .. full .. "?\n" .. preview, kind) then
        error("the user did not authorize the edit", 0)
      end
    end
    if ctx.turn.cancelled then error("cancelled", 0) end
    if util.read_file(full, MAX_FILE) ~= old_content then
      error(a.path .. " changed while waiting for approval", 0)
    end
    util.write_file(full, new_content)
    local ranges_str = edit.format_ranges(ranges)
    local range_suffix = ranges_str ~= "" and ("; " .. ranges_str) or ""
    return ("edited %s (%d replacement%s)%s%s"):format(a.path, n, n == 1 and "" or "s",
      range_suffix, parse_warning(a.path, old_content, new_content))
  end)
end

function M.write(a, ctx, opts)
  if opts and opts.check then tools.run_checks("write_file", a, ctx) end
  local decision = policy.decide_for(ctx, "write_project", "ask")
  if decision == "deny" then error("policy denies write_project: cannot write file", 0) end
  check_not_skills(a.path)
  if #a.content > MAX_FILE then error(("content too large (%d bytes, max %d)"):format(#a.content, MAX_FILE), 0) end
  local full, missing = resolve_write_target(a.path, ctx)
  local kind, max_preview
  decision, kind, max_preview = edit_question(full, decision)

  return with_file_lock(ctx, full, function()
    local st = core.stat(full)
    local exists, old_content, preview = st ~= nil, nil, nil
    if exists then
      if st.type ~= "file" then error(a.path .. " is not a regular file", 0) end
      if st.size > MAX_FILE then error(("%s is too large (%d bytes, max %d)"):format(a.path, st.size, MAX_FILE), 0) end
      old_content = util.read_file(full, MAX_FILE)
      if not old_content then error("cannot read " .. a.path, 0) end
      preview = diff.unified(old_content, a.content, a.path, { max_bytes = max_preview or 3500 })
      if preview == "" then preview = "(no changes)" end
    else
      preview = cap_text(a.content, max_preview or 2000)
    end

    if decision == "ask" and not ctx.approve((exists and "Overwrite " or "Create ") .. full .. "?\n" .. preview, kind) then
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
    if a.content == old_content then return ("no changes: %s already has this content"):format(a.path) end
    util.write_file(full, a.content)
    return ("%s %s (%d bytes)%s"):format(exists and "overwrote" or "created", a.path, #a.content,
      parse_warning(a.path, old_content, a.content))
  end)
end

function M.edit_batch(ops, ctx, opts)
  if type(ops) ~= "table" then error("ops must be a non-empty array", 0) end
  local n_ops = #ops
  if n_ops == 0 or n_ops > MAX_BATCH then
    error(("ops must have 1 to %d items (got %d)"):format(MAX_BATCH, n_ops), 0)
  end
  local kcount = 0
  for k in pairs(ops) do
    if type(k) ~= "number" or k < 1 or k > n_ops or k % 1 ~= 0 then
      error("ops must be a dense array", 0)
    end
    kcount = kcount + 1
  end
  if kcount ~= n_ops then error("ops must be a dense array", 0) end

  local decision = policy.decide_for(ctx, "write_project", "ask")
  if decision == "deny" then error("policy denies write_project: cannot edit files", 0) end

  local items, seen, keys = {}, {}, {}
  local batch_decision, batch_kind, batch_max_preview = decision, "edit", nil

  for i = 1, n_ops do
    local op = ops[i]
    if type(op) ~= "table" then error(("operation %d must be an object"):format(i), 0) end
    if type(op.path) ~= "string" or op.path == "" then
      error(("operation %d: path must be a non-empty string"):format(i), 0)
    end
    check_not_skills(op.path)

    local kind, list
    if op.content ~= nil and op.old_text == nil and op.new_text == nil and op.edits == nil and op.replace_all == nil then
      kind = "write"
      if type(op.content) ~= "string" then error(("operation %d: content must be a string"):format(i), 0) end
      if #op.content > MAX_FILE then
        error(("operation %d: content too large (%d bytes, max %d)"):format(i, #op.content, MAX_FILE), 0)
      end
    elseif op.content == nil then
      kind = "edit"
      local ok_n, list_or_err = pcall(normalize_edits, op)
      if not ok_n then
        error(("operation %d (%s): %s (use {path, old_text, new_text}, {path, edits}, or {path, content})"):format(i, op.path, list_or_err), 0)
      end
      list = list_or_err
    else
      error(("operation %d: pass either content (write) or old_text/new_text/edits (edit), not both"):format(i), 0)
    end

    if opts and opts.check then tools.run_checks(kind == "write" and "write_file" or "edit_file", op, ctx) end

    local full, missing
    if kind == "edit" then
      full = files.resolve(op.path, ctx, "Edit")
      if files.own(full, ctx) then error(OWN_MSG, 0) end
    else
      full, missing = resolve_write_target(op.path, ctx)
    end

    local pkey = util.path_key(full)
    local prev = seen[pkey]
    if prev then
      if prev.kind == "edit" and kind == "edit" then
        if #prev.list + #list > MAX_EDITS then
          error(("too many edits for %s (max %d)"):format(op.path, MAX_EDITS), 0)
        end
        for _, e in ipairs(list) do
          prev.list[#prev.list + 1] = e
        end
      else
        error(("duplicate target path %s in batch: cannot combine write with another operation on the same file"):format(op.path), 0)
      end
    else
      keys[#keys + 1] = pkey

      local _, qk, mp = edit_question(full, decision)
      if qk == "interface" then
        batch_decision, batch_kind, batch_max_preview = "ask", "interface", mp or 20000
      end

      local item = {
        kind = kind, path = op.path, full = full, missing = missing,
        list = list, content = op.content,
      }
      seen[pkey] = item
      items[#items + 1] = item
    end
  end

  table.sort(keys)

  return with_file_locks(ctx, keys, function()
    local n_files = #items
    local total_budget = batch_max_preview or 6000
    local per_item = math.max(300, math.floor(total_budget / n_files))
    local previews = {}

    for i = 1, n_files do
      local it = items[i]
      if it.kind == "edit" then
        local st, err = core.stat(it.full)
        if not st then error(err, 0) end
        if st.type ~= "file" then error(it.path .. " is not a regular file", 0) end
        if st.size > MAX_FILE then
          error(("%s is too large (%d bytes, max %d)"):format(it.path, st.size, MAX_FILE), 0)
        end
        local old_content = util.read_file(it.full, MAX_FILE)
        if not old_content then error("cannot read " .. it.path, 0) end
        local readable = not files.secret(it.full) and policy.decide_for(ctx, "read_project", "allow") == "allow"
        local new_content, n, ranges = edit.apply(old_content, it.list, it.path, readable)
        if #new_content > MAX_FILE then
          error(("edited file too large (%d bytes, max %d)"):format(#new_content, MAX_FILE), 0)
        end
        it.old_content, it.new_content, it.n, it.ranges = old_content, new_content, n, ranges
        if batch_decision == "ask" then
          local d = diff.unified(old_content, new_content, it.path, { max_bytes = per_item })
          previews[#previews + 1] = ("--- %s (edit) ---\n%s"):format(it.path, d ~= "" and d or "(no changes)")
        end
      else
        local st = core.stat(it.full)
        it.exists = st ~= nil
        if it.exists then
          if st.type ~= "file" then error(it.path .. " is not a regular file", 0) end
          if st.size > MAX_FILE then
            error(("%s is too large (%d bytes, max %d)"):format(it.path, st.size, MAX_FILE), 0)
          end
          it.old_content = util.read_file(it.full, MAX_FILE)
          if not it.old_content then error("cannot read " .. it.path, 0) end
          if batch_decision == "ask" then
            local d = diff.unified(it.old_content, it.content, it.path, { max_bytes = per_item })
            previews[#previews + 1] = ("--- %s (overwrite) ---\n%s"):format(it.path, d ~= "" and d or "(no changes)")
          end
        elseif batch_decision == "ask" then
          previews[#previews + 1] = ("--- %s (create) ---\n%s"):format(it.path, cap_text(it.content, per_item))
        end
      end
    end

    if batch_decision == "ask" then
      local combined = cap_text(table.concat(previews, "\n\n"), total_budget)
      if not ctx.approve(("Apply %d file change%s?\n%s"):format(n_files, n_files == 1 and "" or "s", combined), batch_kind) then
        error("the user did not authorize the edit", 0)
      end
    end
    if ctx.turn.cancelled then error("cancelled", 0) end

    for i = 1, n_files do
      local it = items[i]
      if it.kind == "edit" or it.exists then
        if util.read_file(it.full, MAX_FILE) ~= it.old_content then
          error(it.path .. " changed while waiting for approval", 0)
        end
      elseif core.stat(it.full) ~= nil then
        error(it.path .. " was created while waiting for approval", 0)
      end
    end

    local summaries = {}
    for i = 1, n_files do
      local it = items[i]
      if it.kind == "edit" then
        util.write_file(it.full, it.new_content)
        local ranges_str = edit.format_ranges(it.ranges)
        local range_suffix = ranges_str ~= "" and ("; " .. ranges_str) or ""
        summaries[i] = ("edited %s (%d replacement%s)%s%s"):format(it.path, it.n, it.n == 1 and "" or "s",
          range_suffix, parse_warning(it.path, it.old_content, it.new_content))
      else
        local parent, name = it.full:match("^(.*)[/\\]([^/\\]+)$")
        if #it.missing > 0 and parent and parent ~= "" then assert(core.mkdir(parent)) end
        if parent and util.is_link(parent, name) then error("cannot write through a symlink", 0) end
        if it.content == it.old_content then
          summaries[i] = ("no changes: %s already has this content"):format(it.path)
        else
          util.write_file(it.full, it.content)
          summaries[i] = ("%s %s (%d bytes)%s"):format(it.exists and "overwrote" or "created", it.path, #it.content,
            parse_warning(it.path, it.old_content, it.content))
        end
      end
    end

    return { count = n_files, results = core.json_array(summaries), summary = table.concat(summaries, "\n") }
  end)
end

function M.exec(a, ctx, opts)
  if opts and opts.check then tools.run_checks("run_command", a, ctx) end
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

  local reason = r.reason
  if reason == "timeout" then
    reason = ("timeout after %gs%s"):format(timeout, timeout < 300 and "; a larger timeout can be passed (max 300)" or "")
  end
  local head = reason and ("stopped: " .. reason)
    or (r.signal and r.signal ~= 0) and ("signal " .. r.signal)
    or ("exit " .. (r.code or 0))
  -- What a POSIX shell means by these.
  if not util.is_windows and not r.reason and r.code == 127 then
    head = head .. " (command not found: check the name or whether it is installed)"
  elseif not util.is_windows and not r.reason and r.code == 126 then
    head = head .. " (command not executable)"
  end
  local out, err = r.stdout, r.stderr
  -- Each stream may use half; what one leaves unused goes to the other.
  local half = math.floor(max / 2)
  local function need(text, total) return total <= half and math.min(#util.utf8(text), half) or half end
  local out_limit, err_limit = max - need(err, r.stderr_total), max - need(out, r.stdout_total)
  local capped_out = out ~= "" and head_and_tail(out, r.stdout_total, out_limit, keep) or ""
  local capped_err = err ~= "" and head_and_tail(err, r.stderr_total, err_limit, keep) or ""
  local formatted_text
  if out ~= "" and err ~= "" then
    formatted_text = head .. "\n" .. capped_out .. "\n[stderr]\n" .. capped_err
  elseif out ~= "" then
    formatted_text = head .. "\n" .. capped_out
  elseif err ~= "" then
    formatted_text = head .. "\n[stderr]\n" .. capped_err
  elseif r.reason or (r.signal and r.signal ~= 0) then
    formatted_text = head .. "\n(no output)"
  else
    formatted_text = head .. (r.code == 0 and "\n(no output; the command succeeded)" or "\n(the command failed with no output)")
  end
  if opts and opts.structured then
    return {
      ok = (not r.reason and (r.signal or 0) == 0 and (r.code or 0) == 0),
      code = r.code,
      signal = r.signal,
      reason = r.reason,
      stdout = capped_out,
      stderr = capped_err,
      text = formatted_text,
    }
  end
  return formatted_text
end

tools.register({
  name = "edit_file", access = "write", capability = "write_project",
  advice = "read the file again and copy old_text exactly, with fewer lines, or use write_file",
  description = "Replaces text in a file.",
  parameters = {
    path = { type = "string", description = "File path" },
    old_text = { type = "string" },
    new_text = { type = "string" },
    replace_all = { type = "boolean" },
    edits = {
      type = "array",
      description = "Batch edits",
      items = {
        type = "object",
        required = { "old_text", "new_text" },
        properties = {
          old_text = { type = "string" },
          new_text = { type = "string" },
          replace_all = { type = "boolean" },
        },
      },
    },
  },
  required = { "path" },
  run = function(a, ctx) return M.edit(a, ctx) end,
})

tools.register({
  name = "write_file", access = "write", capability = "write_project",
  description = "Creates or overwrites a file. Asks approval with a preview or diff.",
  parameters = {
    path = { type = "string", description = "Path relative to the project (or <project>/... for bots)" },
    content = { type = "string", description = "Full file content to write" },
  },
  required = { "path", "content" },
  run = function(a, ctx) return M.write(a, ctx) end,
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
  run = function(a, ctx) return M.exec(a, ctx) end,
})

return M
