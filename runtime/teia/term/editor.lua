-- Raw-mode line editor for the terminal UI.
-- Owns core.stdin and core.on_resize once opened.
-- Type-ahead policy: keys arriving while a turn runs (before an approval
-- prompt opens) are queued for the next editor:line() and never answer
-- approval prompts; keyseq() only consumes events that arrive after it opens.

local core = require("teia.core")
local future = require("teia.future")
local keys = require("teia.term.keys")
local width = require("teia.term.width")

local M = {}

local function utf8_prev(s, pos)
  if pos <= 1 then return 1 end
  local i = pos - 1
  while i > 1 do
    local b = s:byte(i)
    if b < 0x80 or b >= 0xC0 then break end
    i = i - 1
  end
  return i
end

local function utf8_next(s, pos)
  if pos > #s then return #s + 1 end
  local b = s:byte(pos)
  if b < 0x80 then return pos + 1 end
  if b >= 0xC2 and b <= 0xDF then return math.min(#s + 1, pos + 2) end
  if b >= 0xE0 and b <= 0xEF then return math.min(#s + 1, pos + 3) end
  if b >= 0xF0 and b <= 0xF4 then return math.min(#s + 1, pos + 4) end
  return pos + 1
end

local function line_start(s, pos)
  if pos <= 1 then return 1 end
  local i = pos - 1
  while i >= 1 do
    if s:byte(i) == 10 then return i + 1 end
    i = i - 1
  end
  return 1
end

local function line_end(s, pos)
  local nl = s:find("\n", pos, true)
  return nl or (#s + 1)
end

-- Wraps prompt + buf into display lines and computes the 1-indexed (row, col)
-- of byte offset pos inside those display lines.
local function layout_draft(prompt, buf, pos, cols)
  cols = math.max(2, cols or 80)
  local pw = width.width(prompt)
  local cont_prefix = string.rep(" ", pw)
  if pw >= cols - 1 then
    prompt = ""
    cont_prefix = ""
    pw = 0
  end
  local avail = math.max(1, cols - pw)
  local out = {}
  local cur_row, cur_col = 1, pw + 1

  local idx = 1
  local lnum = 1
  while true do
    local nl = buf:find("\n", idx, true)
    local seg_end = nl or (#buf + 1)
    local seg = buf:sub(idx, seg_end - 1)
    local wrapped = width.wrap(seg, avail)
    if #wrapped == 0 then wrapped = { "" } end

    -- Track cursor position if pos falls within [idx, seg_end].
    local seg_offset = 0
    for w_i, w_line in ipairs(wrapped) do
      local pfx = (lnum == 1 and w_i == 1) and prompt or cont_prefix
      out[#out + 1] = pfx .. w_line
      local w_start = idx + seg_offset
      local w_end = w_start + #w_line
      if pos >= w_start and pos <= w_end then
        -- Note: if wrap_line dropped a space between wrapped lines, pos might
        -- land right on that space; clamp to end of current wrapped line.
        local before = w_line:sub(1, math.max(0, pos - w_start))
        cur_row = #out
        cur_col = pw + width.width(before) + 1
      end
      -- Advance past wrapped slice (plus any single space eaten by wrap_line).
      seg_offset = seg_offset + #w_line
      if seg:byte(seg_offset + 1) == 0x20 and w_i < #wrapped then
        local next_w = wrapped[w_i + 1]
        if seg:sub(seg_offset + 2, seg_offset + 1 + #next_w) == next_w then
          seg_offset = seg_offset + 1
        end
      end
    end

    if not nl then break end
    idx = nl + 1
    lnum = lnum + 1
  end

  return out, { row = cur_row, col = cur_col }
end

function M.new(opts)
  opts = opts or {}
  local screen = opts.screen
  local get_cols = opts.cols or function() return (core.tty_size and core.tty_size(1)) or 80 end
  local get_rows = opts.rows or function()
    if not core.tty_size then return 24 end
    local _, r = core.tty_size(1)
    return r or 24
  end
  local history = opts.history or {}
  local get_status = opts.status

  local ed = {}
  local opened = false
  local closed = false
  local eof = false
  local decoder = nil
  local typeahead = {}
  local esc_gen = 0

  -- Active waiter: either line_waiter or key_waiter.
  local line_waiter = nil
  local key_waiter = nil

  local dispatch_event

  local function schedule_esc_flush()
    esc_gen = esc_gen + 1
    local gen = esc_gen
    core.timer(35, function()
      if closed or gen ~= esc_gen or not decoder then return end
      for _, ev in ipairs(decoder:flush()) do
        dispatch_event(ev)
      end
    end)
  end

  dispatch_event = function(ev)
    if key_waiter then
      key_waiter.on_event(ev)
    elseif line_waiter then
      line_waiter.on_event(ev)
    else
      typeahead[#typeahead + 1] = ev
    end
  end

  function ed:open()
    if opened then return true end
    if not core.tty_raw or not core.tty_raw(0, true) then
      return false
    end
    opened = true
    screen:enter()
    decoder = keys.new({ esc_ms = 30 })
    core.stdin(function(bytes)
      if closed then return end
      if not bytes then
        eof = true
        if key_waiter then key_waiter.on_eof()
        elseif line_waiter then line_waiter.on_eof() end
        return
      end
      local evs = decoder:feed(bytes)
      for _, ev in ipairs(evs) do
        dispatch_event(ev)
      end
      if bytes:find("\27", 1, true) then
        schedule_esc_flush()
      end
    end)
    if core.on_resize then
      core.on_resize(function()
        if closed then return end
        if line_waiter then
          line_waiter.render()
        else
          screen:touch()
        end
      end)
    end
    return true
  end

  function ed:line(prompt)
    if closed then return nil end
    if eof and #typeahead == 0 then return nil end
    prompt = prompt or "> "

    local buf = ""
    local pos = 1
    local hist_idx = nil
    local saved_draft = ""
    local done = future.new()

    local function render()
      local c = get_cols()
      local lines, cursor = layout_draft(prompt, buf, pos, c)
      if get_status then
        local st = get_status(c)
        if st and st ~= "" then
          lines[#lines + 1] = st
        end
      end
      screen:live(lines, cursor)
    end

    local function handle_event(ev)
      if done.done then return end
      local k = ev.key
      if k == "text" then
        buf = buf:sub(1, pos - 1) .. ev.text .. buf:sub(pos)
        pos = pos + #ev.text
        hist_idx = nil
      elseif k == "paste" then
        local clean = (ev.text or ""):gsub("\r\n", "\n"):gsub("\r", "\n"):gsub("\t", "  ")
        buf = buf:sub(1, pos - 1) .. clean .. buf:sub(pos)
        pos = pos + #clean
        hist_idx = nil
      elseif k == "backspace" then
        if pos > 1 then
          local p = utf8_prev(buf, pos)
          buf = buf:sub(1, p - 1) .. buf:sub(pos)
          pos = p
          hist_idx = nil
        end
      elseif k == "delete" then
        if pos <= #buf then
          local n = utf8_next(buf, pos)
          buf = buf:sub(1, pos - 1) .. buf:sub(n)
          hist_idx = nil
        end
      elseif k == "left" then
        pos = utf8_prev(buf, pos)
      elseif k == "right" then
        pos = utf8_next(buf, pos)
      elseif k == "home" or k == "ctrl-a" then
        pos = line_start(buf, pos)
      elseif k == "end" or k == "ctrl-e" then
        pos = line_end(buf, pos)
      elseif k == "ctrl-u" then
        local ls = line_start(buf, pos)
        buf = buf:sub(1, ls - 1) .. buf:sub(pos)
        pos = ls
        hist_idx = nil
      elseif k == "ctrl-k" then
        local le = line_end(buf, pos)
        buf = buf:sub(1, pos - 1) .. buf:sub(le)
        hist_idx = nil
      elseif k == "ctrl-w" then
        local ls = line_start(buf, pos)
        local p = pos
        while p > ls and buf:sub(p - 1, p - 1):match("%s") do p = p - 1 end
        while p > ls and not buf:sub(p - 1, p - 1):match("%s") do p = p - 1 end
        buf = buf:sub(1, p - 1) .. buf:sub(pos)
        pos = p
        hist_idx = nil
      elseif k == "ctrl-l" then
        screen:clear()
      elseif k == "tab" then
        buf = buf:sub(1, pos - 1) .. "  " .. buf:sub(pos)
        pos = pos + 2
        hist_idx = nil
      elseif k == "shift-enter" or k == "alt-enter" then
        buf = buf:sub(1, pos - 1) .. "\n" .. buf:sub(pos)
        pos = pos + 1
        hist_idx = nil
      elseif k == "enter" then
        if pos == #buf + 1 and buf:sub(-1) == "\\" then
          buf = buf:sub(1, -2) .. "\n"
          pos = #buf + 1
        else
          if buf:match("%S") and history[#history] ~= buf then
            history[#history + 1] = buf
          end
          local committed = layout_draft(prompt, buf, pos, get_cols())
          screen:commit(committed)
          done:resolve(buf)
          return
        end
      elseif k == "up" then
        if #history > 0 then
          if not hist_idx then
            saved_draft = buf
            hist_idx = #history
          elseif hist_idx > 1 then
            hist_idx = hist_idx - 1
          end
          buf = history[hist_idx]
          pos = #buf + 1
        end
      elseif k == "down" then
        if hist_idx then
          if hist_idx < #history then
            hist_idx = hist_idx + 1
            buf = history[hist_idx]
          else
            hist_idx = nil
            buf = saved_draft
          end
          pos = #buf + 1
        end
      elseif k == "esc" or k == "ctrl-c" then
        buf = ""
        pos = 1
        hist_idx = nil
      elseif k == "ctrl-d" then
        if buf == "" then
          screen:commit({})
          done:resolve(nil)
          return
        end
      end
      render()
    end

    line_waiter = {
      on_event = handle_event,
      on_eof = function()
        if not done.done then
          screen:commit({})
          done:resolve(nil)
        end
      end,
      render = render,
    }

    -- Drain any type-ahead queued while a turn was running.
    if #typeahead > 0 then
      local queued = typeahead
      typeahead = {}
      for _, ev in ipairs(queued) do
        handle_event(ev)
        if done.done then break end
      end
    end

    if not done.done then
      render()
      done:wait_done()
    end
    line_waiter = nil
    return done.value
  end

  function ed:keyseq(valid, turn)
    if closed or eof then return nil end
    if turn and turn.cancelled then return nil end
    local done = future.new()

    key_waiter = {
      on_event = function(ev)
        if done.done then return end
        local k = ev.key
        if k == "text" then
          local ch = ev.text
          if valid[ch] then
            done:resolve(ch)
            return
          elseif ch and valid[ch:lower()] then
            done:resolve(ch:lower())
            return
          else
            -- Preserve typed text that is not a valid answer as type-ahead.
            typeahead[#typeahead + 1] = ev
          end
        elseif valid[k] then
          done:resolve(k)
        end
      end,
      on_eof = function()
        if not done.done then done:resolve(nil) end
      end,
    }

    local off = turn and turn:on_cancel(function()
      if not done.done then done:resolve(nil) end
    end)
    done:wait_done()
    if off then off() end
    key_waiter = nil
    return done.value
  end

  function ed:close()
    if closed then return end
    closed = true
    esc_gen = esc_gen + 1
    if line_waiter then line_waiter.on_eof() end
    if key_waiter then key_waiter.on_eof() end
    if screen then screen:close() end
    if opened and core.tty_raw then
      core.tty_raw(0, false)
    end
  end

  return ed
end

return M
