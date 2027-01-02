-- Raw-mode line editor for the terminal UI.
-- Owns core.stdin and core.on_resize once opened.
-- Type-ahead policy: keys arriving while a turn runs (before an approval
-- prompt opens) are queued for the next editor:line() and never answer
-- approval prompts; keyseq() only consumes events that arrive after it opens.

local core = require("teia.core")
local future = require("teia.future")
local keys = require("teia.term.keys")
local theme = require("teia.term.theme")
local util = require("teia.util")
local width = require("teia.term.width")

local M = {}
M.EVENT = {}

local function utf_locale()
  local v = os.getenv("LC_ALL") or os.getenv("LC_CTYPE") or os.getenv("LANG") or ""
  return v:upper():find("UTF") ~= nil
end

local function utf_ok()
  return utf_locale() or (util.is_windows and os.getenv("WT_SESSION") ~= nil)
end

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

-- Word bytes: ASCII alphanumerics, '_', and any UTF-8 multibyte byte (>= 0x80).
local function is_word_byte(b)
  if not b then return false end
  return (b >= 0x30 and b <= 0x39)
      or (b >= 0x41 and b <= 0x5A)
      or (b >= 0x61 and b <= 0x7A)
      or b == 0x5F
      or b >= 0x80
end

local function word_left(s, pos)
  local p = pos
  while p > 1 and not is_word_byte(s:byte(p - 1)) do
    p = p - 1
  end
  while p > 1 and is_word_byte(s:byte(p - 1)) do
    p = p - 1
  end
  return p
end

local function word_right(s, pos)
  local len = #s
  local p = pos
  while p <= len and not is_word_byte(s:byte(p)) do
    p = p + 1
  end
  while p <= len and is_word_byte(s:byte(p)) do
    p = p + 1
  end
  return p
end

-- Finds the UTF-8 boundary in [ls, le] closest to target_col display cells.
local function col_to_pos(s, ls, le, target_col)
  local p = ls
  local col = 0
  while p < le do
    local np = utf8_next(s, p)
    local cw = width.width(s:sub(p, np - 1))
    if col + cw > target_col then
      if (target_col - col) < (col + cw - target_col) then
        return p
      end
      return np
    end
    col = col + cw
    p = np
  end
  return le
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
  local on_submit = opts.on_submit
  local get_status = opts.status
  local get_hint = opts.hint
  local th = opts.theme or theme.new(core.isatty(1) and not os.getenv("NO_COLOR"))
  local is_utf = opts.utf
  if is_utf == nil then is_utf = utf_ok() end
  local completions_fn = opts.completions
  local now = opts.now or core.hrtime
  local set_timer = opts.timer or core.timer
  local set_stdin = opts.stdin or core.stdin
  local set_raw = opts.raw or core.tty_raw
  local set_resize = opts.on_resize or core.on_resize
  local interrupt = opts.interrupt or core.interrupt
  local esc_ms = opts.esc_ms or 100
  local approve_guard_ms = opts.approve_guard_ms or 150
  local turn_key_fn = nil

  local ed = { EVENT = M.EVENT }
  local opened = false
  local closed = false
  local eof = false
  local decoder = nil
  local typeahead = {}
  local esc_gen = 0

  -- Active waiter: either line_waiter or key_waiter.
  local line_waiter = nil
  local key_waiter = nil
  local active_buf

  local dispatch_event

  function ed:set_completions(fn)
    completions_fn = fn
  end

  function ed:on_turn_key(fn)
    turn_key_fn = fn
  end

  local function schedule_esc_flush()
    esc_gen = esc_gen + 1
    local gen = esc_gen
    set_timer(esc_ms + 5, function()
      if closed or gen ~= esc_gen or not decoder then return end
      for _, ev in ipairs(decoder:flush()) do
        dispatch_event(ev)
      end
    end)
  end

  dispatch_event = function(ev)
    -- Raw Windows consoles deliver Ctrl-C as a key because processed input is disabled.
    if ev.key == "ctrl-c" then
      if interrupt then interrupt() end
      return
    end
    if key_waiter and key_waiter.modal then
      key_waiter.on_event(ev)
      return
    end
    if (ev.key == "page-up" or ev.key == "page-down") and screen.scroll_page then
      screen:scroll_page(ev.key == "page-up" and -1 or 1)
      return
    end
    if key_waiter then
      key_waiter.on_event(ev)
    elseif line_waiter then
      line_waiter.on_event(ev)
    elseif turn_key_fn and turn_key_fn(ev) then
      -- Consumed by the active turn UI (e.g. Ctrl-R reasoning toggle).
    elseif ev.key ~= "ctrl-d" then
      -- Ignore Ctrl-D while idle/during a turn so it cannot close the prompt later.
      typeahead[#typeahead + 1] = ev
    end
  end

  function ed:open()
    if opened then return true end
    if not set_raw or not set_raw(0, true) then
      return false
    end
    opened = true
    screen:enter()
    decoder = keys.new({ esc_ms = esc_ms, now = now })
    set_stdin(function(bytes)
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
    if set_resize then
      set_resize(function()
        if closed then return end
        if line_waiter then
          line_waiter.render()
        elseif key_waiter and key_waiter.on_resize then
          key_waiter.on_resize()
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
    active_buf = buf
    local pos = 1
    local hist_idx = nil
    local saved_draft = ""
    local goal_col = nil
    local comp_items = nil
    local comp_idx = nil
    local comp_prefix = nil
    local comp_dismissed = false
    local done = future.new()

    local function common_prefix(items)
      local p = items[1].name or ""
      for i = 2, #items do
        local s = items[i].name or ""
        local n = math.min(#p, #s)
        local j = 1
        while j <= n and p:byte(j) == s:byte(j) do j = j + 1 end
        p = p:sub(1, j - 1)
        if p == "" then break end
      end
      return p
    end

    local function format_completions(items, cols, rows, selected)
      local max_lines = math.max(1, math.min(9, (rows or 24) - 6))
      local more = #items > max_lines
      local show = more and math.max(0, math.min(8, max_lines - 1)) or math.min(#items, 8, max_lines)
      local name_w = 0
      for i = 1, show do
        local nw = width.width(items[i].name or "")
        if nw > name_w then name_w = nw end
      end
      local out = {}
      for i = 1, show do
        local name = items[i].name or ""
        local desc = util.oneline(items[i].description or "", math.max(10, cols - name_w - 4))
        local pad = string.rep(" ", math.max(2, name_w - width.width(name) + 2))
        local style = (selected == i) and "bold" or "accent"
        local line = th.paint(style, name) .. pad .. th.paint("dim", desc)
        out[#out + 1] = width.elide(line, math.max(1, cols - 1))
      end
      if more then
        out[#out + 1] = th.paint("dim", ("… %d more"):format(#items - show))
      end
      return out
    end

    local function render()
      active_buf = buf
      local c = math.max(1, get_cols())
      local r = math.max(1, get_rows())
      local use_box = r >= 6 and c >= 6
      local lines, cursor

      if not use_box then
        lines, cursor = layout_draft(prompt, buf, pos, math.max(1, c - 1))
      else
        local inner_w = math.max(1, c - 4)
        local draft_lines, draft_cursor = layout_draft(prompt, buf, pos, inner_w)
        local max_box = (r < 10) and 1 or math.min(8, math.max(2, r - 8))
        local total = #draft_lines
        local start_idx = math.max(1, total - max_box + 1)
        local hidden = start_idx - 1

        local tl, tr, bl, br, h, v
        if is_utf then
          tl, tr, bl, br, h, v = "╭", "╮", "╰", "╯", "─", "│"
        else
          tl, tr, bl, br, h, v = "+", "+", "+", "+", "-", "|"
        end

        local top_border
        if hidden > 0 and r >= 10 then
          local ell = is_utf and "…" or "..."
          local label = (" %s %d %s "):format(ell, hidden, hidden == 1 and "line" or "lines")
          local lw = width.width(label)
          if 1 + lw <= c - 2 then
            top_border = th.paint("dim", tl .. h .. label .. string.rep(h, c - 2 - 1 - lw) .. tr)
          end
        end
        if not top_border then
          top_border = th.paint("dim", tl .. string.rep(h, c - 2) .. tr)
        end

        lines = { top_border }
        local left_pad = th.paint("dim", v .. " ")
        local right_pad = th.paint("dim", " " .. v)
        for i = start_idx, total do
          local content = width.elide(draft_lines[i], inner_w)
          local cw = width.width(content)
          if cw < inner_w then
            content = content .. string.rep(" ", inner_w - cw)
          end
          lines[#lines + 1] = left_pad .. content .. right_pad
        end
        lines[#lines + 1] = th.paint("dim", bl .. string.rep(h, c - 2) .. br)

        local vis_row = math.max(1, math.min(total - start_idx + 1, draft_cursor.row - start_idx + 1))
        cursor = {
          row = vis_row + 1,
          col = math.min(c - 1, draft_cursor.col + 2),
        }
      end

      if comp_items and #comp_items > 0 then
        for _, cl in ipairs(format_completions(comp_items, c, r, comp_idx)) do
          lines[#lines + 1] = cl
        end
      end
      if get_hint then
        local hint = get_hint(c)
        if hint and hint ~= "" then
          lines[#lines + 1] = th.paint("dim", width.elide(hint, math.max(1, c - 1)))
        end
      end
      if get_status then
        local st = get_status(c)
        if st and st ~= "" then
          lines[#lines + 1] = width.elide(st, math.max(1, c - 1))
        end
      end
      screen:live(lines, cursor)
      return lines, cursor
    end

    local function handle_event(ev)
      if done.done then return end
      local k = ev.key
      local had_comp = comp_items ~= nil and #comp_items > 0
      local changed_buf = false
      if k ~= "up" and k ~= "down" then
        goal_col = nil
      end
      if k == "text" then
        buf = buf:sub(1, pos - 1) .. ev.text .. buf:sub(pos)
        pos = pos + #ev.text
        hist_idx = nil
        changed_buf = true
      elseif k == "paste" then
        local clean = util.printable(ev.text or ""):gsub("\r\n", "\n"):gsub("\r", "\n"):gsub("\t", "  ")
        buf = buf:sub(1, pos - 1) .. clean .. buf:sub(pos)
        pos = pos + #clean
        hist_idx = nil
        changed_buf = clean ~= ""
      elseif k == "backspace" then
        if pos > 1 then
          local p = utf8_prev(buf, pos)
          buf = buf:sub(1, p - 1) .. buf:sub(pos)
          pos = p
          hist_idx = nil
          changed_buf = true
        end
      elseif k == "alt-backspace" then
        local p = word_left(buf, pos)
        if p < pos then
          buf = buf:sub(1, p - 1) .. buf:sub(pos)
          pos = p
          hist_idx = nil
        end
      elseif k == "delete" then
        if pos <= #buf then
          local n = utf8_next(buf, pos)
          buf = buf:sub(1, pos - 1) .. buf:sub(n)
          hist_idx = nil
          changed_buf = true
        end
      elseif k == "left" then
        pos = utf8_prev(buf, pos)
      elseif k == "right" then
        pos = utf8_next(buf, pos)
      elseif k == "ctrl-left" or k == "alt-left" or k == "alt-b" then
        pos = word_left(buf, pos)
      elseif k == "ctrl-right" or k == "alt-right" or k == "alt-f" then
        pos = word_right(buf, pos)
      elseif k == "home" or k == "ctrl-a" then
        pos = line_start(buf, pos)
      elseif k == "end" or k == "ctrl-e" then
        pos = line_end(buf, pos)
      elseif k == "ctrl-u" then
        local ls = line_start(buf, pos)
        if pos > ls then
          buf = buf:sub(1, ls - 1) .. buf:sub(pos)
          pos = ls
          hist_idx = nil
          changed_buf = true
        end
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
        if comp_items and #comp_items == 1 then
          buf = (comp_items[1].name or "") .. " "
          pos = #buf + 1
          hist_idx = nil
          comp_items, comp_idx, comp_prefix = nil, nil, nil
          comp_dismissed = false
        elseif comp_items and #comp_items > 1 then
          if comp_idx == nil then
            local lcp = common_prefix(comp_items)
            comp_prefix = buf
            if #lcp > #buf then
              buf = lcp
              pos = #buf + 1
              hist_idx = nil
              comp_prefix = lcp
            end
            comp_idx = 0
          else
            comp_idx = (comp_idx % #comp_items) + 1
            buf = comp_items[comp_idx].name or ""
            pos = #buf + 1
            hist_idx = nil
          end
        elseif completions_fn and buf:match("^/[^%s]*$") then
          local matches = completions_fn(buf) or {}
          if #matches == 1 then
            buf = matches[1].name .. " "
            pos = #buf + 1
            hist_idx = nil
            comp_items = nil
            comp_idx = nil
            comp_prefix = nil
            comp_dismissed = false
          elseif #matches > 1 then
            local lcp = common_prefix(matches)
            comp_prefix = buf
            if #lcp > #buf then
              buf = lcp
              pos = #buf + 1
              hist_idx = nil
              comp_prefix = lcp
            end
            comp_items = matches
            comp_idx = 0
          else
            comp_items = nil
            comp_idx = nil
            comp_prefix = nil
          end
        else
          buf = buf:sub(1, pos - 1) .. "  " .. buf:sub(pos)
          pos = pos + 2
          hist_idx = nil
        end
      elseif k == "shift-tab" then
        if comp_items and #comp_items > 1 then
          if comp_idx == nil or comp_idx == 0 then comp_idx = #comp_items
          else comp_idx = (comp_idx - 2) % #comp_items + 1 end
          buf = comp_items[comp_idx].name or ""
          pos = #buf + 1
          hist_idx = nil
        end
      elseif k == "shift-enter" or k == "alt-enter" then
        buf = buf:sub(1, pos - 1) .. "\n" .. buf:sub(pos)
        pos = pos + 1
        hist_idx = nil
        changed_buf = true
      elseif k == "enter" then
        if pos == #buf + 1 and buf:sub(-1) == "\\" then
          buf = buf:sub(1, -2) .. "\n"
          pos = #buf + 1
        else
          if screen.scroll_to_bottom then screen:scroll_to_bottom() end
          if buf:match("%S") and history[#history] ~= buf then
            history[#history + 1] = buf
            if on_submit then pcall(on_submit, buf) end
          end
          local committed = layout_draft(prompt, buf, pos, math.max(1, get_cols() - 1))
          screen:commit(committed)
          done:resolve(buf)
          return
        end
      elseif k == "up" then
        local ls = line_start(buf, pos)
        if ls > 1 then
          goal_col = goal_col or width.width(buf:sub(ls, pos - 1))
          local prev_le = ls - 1
          local prev_ls = line_start(buf, prev_le)
          pos = col_to_pos(buf, prev_ls, prev_le, goal_col)
        elseif #history > 0 then
          goal_col = nil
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
        local le = line_end(buf, pos)
        if le <= #buf then
          local ls = line_start(buf, pos)
          goal_col = goal_col or width.width(buf:sub(ls, pos - 1))
          local next_ls = le + 1
          local next_le = line_end(buf, next_ls)
          pos = col_to_pos(buf, next_ls, next_le, goal_col)
        elseif hist_idx then
          goal_col = nil
          if hist_idx < #history then
            hist_idx = hist_idx + 1
            buf = history[hist_idx]
          else
            hist_idx = nil
            buf = saved_draft
          end
          pos = #buf + 1
        end
      -- On POSIX, Ctrl-C arrives as SIGINT via core.on_interrupt (tty keeps ISIG enabled).
      elseif k == "esc" then
        if had_comp then
          comp_items, comp_idx, comp_prefix = nil, nil, nil
          comp_dismissed = true
        else
          buf = ""
          pos = 1
          hist_idx = nil
          changed_buf = true
        end
      elseif k == "ctrl-d" then
        if buf == "" then
          screen:commit({})
          done:resolve(nil)
          return
        end
      end
      if changed_buf then
        comp_items, comp_idx, comp_prefix = nil, nil, nil
        comp_dismissed = false
      end
      if changed_buf and completions_fn and buf:match("^/[^%s]*$") and not comp_dismissed then
        comp_items = completions_fn(buf) or {}
        comp_idx = nil
      elseif changed_buf and not buf:match("^/[^%s]*$") then
        comp_items, comp_idx, comp_prefix = nil, nil, nil
        comp_dismissed = false
      end
      render()
    end

    if screen.set_repaint then screen:set_repaint(render) end

    line_waiter = {
      on_event = handle_event,
      clear_draft = function()
        buf, pos, hist_idx, goal_col, comp_items, comp_idx, comp_prefix = "", 1, nil, nil, nil, nil, nil
        render()
      end,
      suspend = function()
        if not done.done then done:resolve(M.EVENT) end
      end,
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
      for i, ev in ipairs(queued) do
        handle_event(ev)
        if done.done then
          -- Preserve events after Enter for the next line() call.
          for j = i + 1, #queued do
            typeahead[#typeahead + 1] = queued[j]
          end
          break
        end
      end
    end

    if not done.done then
      if eof then
        -- Stdin already hit EOF before line() opened: flush any remaining
        -- type-ahead text as the final line, then return nil on the next call.
        if buf ~= "" then
          screen:commit(layout_draft(prompt, buf, pos, math.max(1, get_cols() - 1)))
          done:resolve(buf)
        else
          screen:commit({})
          done:resolve(nil)
        end
      else
        render()
        done:wait_done()
      end
    end
    if screen.set_repaint then screen:set_repaint(nil) end
    line_waiter = nil
    active_buf = nil
    -- The full-screen backend uses tail as the streaming block; clear it before the next turn.
    screen:live({})
    return done.value
  end

  function ed:prompt_active() return line_waiter ~= nil end
  function ed:suspend_line()
    if not line_waiter or self:has_draft() then return false end
    line_waiter.suspend()
    return true
  end
  function ed:has_draft() return active_buf ~= nil and active_buf ~= "" end
  function ed:clear_draft()
    if not self:has_draft() then return false end
    -- Keep mutation beside line()'s local cursor and history state.
    line_waiter.clear_draft()
    return true
  end

  function ed:keyseq(valid, turn, on_resize)
    if closed or eof then return nil end
    if turn and turn.cancelled then return nil end
    local done = future.new()
    -- Ignore response keys for ~150 ms after the prompt opens so rapid
    -- type-ahead (e.g. 'a') cannot accidentally approve a tool or session.
    local opened_at = now()

    key_waiter = {
      on_resize = on_resize,
      on_event = function(ev)
        if done.done then return end
        local k = ev.key
        local guarded = (now() - opened_at) < approve_guard_ms
        if not guarded then
          if k == "text" then
            local ch = ev.text
            if valid[ch] then
              done:resolve(ch)
              return
            elseif ch and valid[ch:lower()] then
              done:resolve(ch:lower())
              return
            end
          elseif valid[k] then
            done:resolve(k)
            return
          end
        end
        -- Forward all non-answer events (including backspace, paste, arrows,
        -- enter, and guarded keys) to type-ahead in arrival order; ignore
        -- ctrl-d so it never closes the chat after the turn ends.
        if k ~= "ctrl-d" then
          typeahead[#typeahead + 1] = ev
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

  function ed:modal_key(valid, opts)
    opts = opts or {}
    if closed or eof or (opts.turn and opts.turn.cancelled) then return nil end
    local done = future.new()
    local waiter = {
      modal = true,
      on_resize = opts.on_resize,
      on_event = function(ev)
        if done.done then return end
        local k = ev.key
        if k == "text" then
          local ch = ev.text
          if valid[ch] then done:resolve(ch)
          elseif ch and valid[ch:lower()] then done:resolve(ch:lower()) end
        elseif valid[k] then
          done:resolve(k)
        end
      end,
      on_eof = function() if not done.done then done:resolve(nil) end end,
    }
    key_waiter = waiter
    local off = opts.turn and opts.turn:on_cancel(function()
      if not done.done then done:resolve(nil) end
    end)
    waiter.cancel = function() if not done.done then done:resolve(nil) end end
    done:wait_done()
    if off then off() end
    if key_waiter == waiter then key_waiter = nil end
    return done.value
  end

  function ed:close_modal_key()
    if key_waiter and key_waiter.modal then
      key_waiter.cancel()
      return true
    end
    return false
  end

  function ed:close()
    if closed then return end
    closed = true
    esc_gen = esc_gen + 1
    if line_waiter then line_waiter.on_eof() end
    if key_waiter then key_waiter.on_eof() end
    if screen then screen:close() end
    if opened and set_raw then
      set_raw(0, false)
    end
  end

  return ed
end

return M
