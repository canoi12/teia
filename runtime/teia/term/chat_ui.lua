-- Terminal UI implementing the agent ui contract over screen and editor.
local context = require("teia.context")
local core = require("teia.core")
local editor_mod = require("teia.term.editor")
local effort = require("teia.effort")
local future = require("teia.future")
local git = require("teia.term.git")
local history = require("teia.term.history")
local logo = require("teia.term.logo")
local md = require("teia.term.md")
local theme = require("teia.term.theme")
local util = require("teia.util")
local width = require("teia.term.width")
local workers = require("teia.term.workers")

local M = {}

local SPINNER_UTF = { "⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏" }
local SPINNER_ASCII = { "-", "\\", "|", "/" }

local function utf_locale()
  local v = os.getenv("LC_ALL") or os.getenv("LC_CTYPE") or os.getenv("LANG") or ""
  return v:upper():find("UTF") ~= nil
end

local function utf_ok()
  return utf_locale() or (util.is_windows and os.getenv("WT_SESSION") ~= nil)
end

local function shorten_cwd(cwd)
  if not cwd or cwd == "" then return "" end
  local home = util.home()
  local norm_cwd = cwd:gsub("\\", "/")
  local norm_home = home and home:gsub("\\", "/")
  if util.is_windows then norm_cwd, norm_home = norm_cwd:lower(), norm_home and norm_home:lower() end
  if norm_home and norm_home ~= "" and norm_cwd:sub(1, #norm_home) == norm_home then
    local rest = cwd:sub(#home + 1)
    if rest == "" or rest:sub(1, 1) == "/" or rest:sub(1, 1) == "\\" then
      return "~" .. rest
    end
  end
  return cwd
end

function M.ui(opts)
  opts = opts or {}
  local screen = opts.screen
  local editor = opts.editor
  local get_cols = opts.cols or function() return (core.tty_size and core.tty_size(1)) or 80 end
  local get_rows = opts.rows or function()
    if not core.tty_size then return 24 end
    local _, r = core.tty_size(1)
    return r or 24
  end
  local now = opts.now or core.hrtime
  local function get_live_workers()
    if opts.workers_live then return opts.workers_live() or {} end
    return workers.live_list(now())
  end
  local function get_recent_workers(limit, filter)
    if opts.workers_recent then return opts.workers_recent(limit, filter) or {} end
    return workers.recent(limit, filter)
  end

  local is_color = opts.color ~= nil and opts.color or (core.isatty(1) and not os.getenv("NO_COLOR"))
  local th = theme.new(is_color)
  local is_utf = opts.utf
  if is_utf == nil then is_utf = utf_ok() end
  local frames = is_utf and SPINNER_UTF or SPINNER_ASCII

  local MAX_TURN_LINES = 2000
  local MAX_REASON_BYTES = 32 * 1024
  local md_view = md.new({
    cols = function() return math.max(1, get_cols() - 1) end,
    theme = th,
    utf = is_utf,
    max_lines = MAX_TURN_LINES,
  })
  local has_text = false
  local md_capped = false
  local committed_open_lines = 0
  local total_committed_lines = 0
  local turn_started = false
  local last_blank = false
  local reason_buf = ""
  local reason_expanded = false
  local git_info = opts.git
  local running = {}
  local spinner_idx = 1
  local spinner_active = false
  local spinner_gen = 0
  local start_spinner
  local last_totals = nil
  local last_context = nil
  local approval_panel = nil
  local closed = false
  local active_modal = nil
  local wake_pending = false
  local pending_notices = {}
  local MAX_PENDING_NOTICES = 64

  -- Only "edit" and "cmd" may be session-approved with 'a'; other kinds
  -- (read, write, delete, steps, tool, interface, canvas, worker, nil)
  -- are security boundaries and always ask.
  local always_allow = {}

  local function elide_tail(s, max_w)
    if max_w < 1 then return "" end
    if width.width(s) <= max_w then return s end
    local ell = is_utf and "…" or "..."
    local ew = width.width(ell)
    if max_w <= ew then return width.cut(ell, max_w) end
    -- Prefer dropping leading path segments so the trailing directory names stay intact.
    local pos = 1
    while true do
      local slash = s:find("/", pos, true)
      if not slash then break end
      local candidate = ell .. s:sub(slash)
      if width.width(candidate) <= max_w then return candidate end
      pos = slash + 1
    end
    -- Fall back to trimming leading UTF-8 codepoints.
    local i = 1
    while i <= #s do
      local candidate = ell .. s:sub(i)
      if width.width(candidate) <= max_w then return candidate end
      i = i + 1
      while i <= #s do
        local b = s:byte(i)
        if b < 0x80 or b >= 0xC0 then break end
        i = i + 1
      end
    end
    return ell
  end

  local function format_status(cols)
    cols = math.max(1, cols or 80)
    local provider = opts.provider and opts.provider()
    local session = opts.session and opts.session()
    local segs = {}

    if provider and provider.ref then
      local ref = util.printable(provider.ref)
      segs.model = { text = ref, styled = th.paint("accent", ref) }
      local eff = effort.resolve("aranha", require("teia.agents.aranha"), provider.ref, provider.effort)
      if eff and eff ~= "" then
        segs.effort = { text = eff, styled = th.paint("dim", eff) }
      end
    end

    local cwd = shorten_cwd((session and session.cwd) or core.cwd())
    if cwd ~= "" then
      local p_cwd = util.printable(cwd)
      segs.cwd = { text = p_cwd, styled = th.paint("dim", p_cwd) }
    end

    if git_info and git_info.branch then
      local g = util.printable(git_info.branch) .. (git_info.dirty and "*" or "")
      segs.git = { text = g, styled = th.paint("key", g) }
    end

    local used_tok = last_context or (session and session.usage and session.usage.input)
    local win = provider and context.cached(provider)
    local ctx_text
    if used_tok and win then
      ctx_text = util.fmt_tokens(used_tok) .. "/" .. util.fmt_tokens(win)
    elseif used_tok then
      ctx_text = util.fmt_tokens(used_tok)
    elseif win then
      ctx_text = util.fmt_tokens(win)
    end
    if ctx_text then
      local ctx_style = "dim"
      if used_tok and win and win > 0 then
        local ratio = used_tok / win
        if ratio >= 0.95 then
          ctx_style = "err"
        elseif ratio >= 0.80 then
          ctx_style = "warn"
        end
      end
      segs.context = { text = ctx_text, styled = th.paint(ctx_style, ctx_text) }
    end

    local live_workers = get_live_workers()
    if #live_workers > 0 then
      local w_str = (#live_workers == 1) and "1 worker" or (tostring(#live_workers) .. " workers")
      segs.workers = { text = w_str, styled = th.paint("warn", w_str) }
    end

    local totals = last_totals or (session and session.totals)
    if totals and not totals.cost_untold and totals.requests and totals.requests > 0 then
      local c_str = util.fmt_cost(totals.cost)
      segs.cost = { text = c_str, styled = th.paint("dim", c_str) }
    end

    local order = { "model", "effort", "cwd", "git", "workers", "context", "cost" }
    local drop_order = { "cost", "git", "cwd", "effort", "workers", "context", "model" }
    local sep_raw = is_utf and " · " or " | "
    local sep_styled = th.paint("dim", sep_raw)
    local sep_w = width.width(sep_raw)

    local function measure_without_cwd()
      local w = 0
      local n = 0
      for _, k in ipairs(order) do
        if k ~= "cwd" and segs[k] then
          w = w + width.width(segs[k].text)
          n = n + 1
        end
      end
      return w, n
    end

    local function total_width()
      local w = 0
      local n = 0
      for _, k in ipairs(order) do
        if segs[k] then
          w = w + width.width(segs[k].text)
          n = n + 1
        end
      end
      if n > 1 then w = w + (n - 1) * sep_w end
      return w, n
    end

    local function try_elide_cwd()
      if not segs.cwd then return false end
      local other_w, other_n = measure_without_cwd()
      local sep_total = other_n * sep_w
      local avail = cols - other_w - sep_total
      if avail < 4 then return false end
      local elided = elide_tail(segs.cwd.text, avail)
      segs.cwd = { text = elided, styled = th.paint("dim", elided) }
      return total_width() <= cols
    end

    if total_width() > cols then
      if not try_elide_cwd() then
        for _, drop_key in ipairs(drop_order) do
          if segs[drop_key] then
            segs[drop_key] = nil
            local tw, n = total_width()
            if tw <= cols or n <= 1 then break end
            if segs.cwd and try_elide_cwd() then break end
          end
        end
      end
    end

    local out = {}
    for _, k in ipairs(order) do
      if segs[k] then
        out[#out + 1] = segs[k].styled
      end
    end
    if #out == 0 then return "" end
    return width.elide(table.concat(out, sep_styled), cols)
  end

  local function banner_lines(info, cols)
    info = info or {}
    cols = math.max(1, cols or get_cols())
    local out = {}
    local art = logo.lines(cols, is_utf)
    -- The block letters fade to dim at the base; the smaller ASCII drawing stays
    -- in one tone because fading it just breaks it up.
    local fade_from = #art == 6 and 5 or (#art + 1)
    for i, line in ipairs(art) do
      local style = i < fade_from and "accent" or "dim"
      out[#out + 1] = th.paint(style, width.elide(line, cols))
    end
    local name = th.paint("heading", "teia") .. " " .. th.paint("dim", util.printable(info.version or ""))
    out[#out + 1] = width.elide(name, cols)
    local details = {}
    if info.model then details[#details + 1] = util.printable(info.model) end
    if info.effort and info.effort ~= "" then details[#details + 1] = util.printable(info.effort) end
    if info.cwd and info.cwd ~= "" then details[#details + 1] = shorten_cwd(info.cwd) end
    local sep = is_utf and " · " or " | "
    if info.id then details[#details + 1] = info.resumed and ("resumed #" .. info.id .. sep .. info.resumed .. " messages") or ("#" .. info.id) end
    if #details > 0 then out[#out + 1] = th.paint("dim", width.elide(table.concat(details, sep), cols)) end
    local hint = is_utf and "Enter send · Alt+Enter newline · Tab complete · /help" or "Enter send | Alt+Enter newline | Tab complete | /help"
    out[#out + 1] = th.paint("dim", width.elide(hint, cols))
    return out
  end

  local function commit_lines(lines, skip)
    skip = skip or 0
    if #lines <= skip or md_capped then return end
    local chunk = {}
    for i = skip + 1, #lines do
      if total_committed_lines >= MAX_TURN_LINES then
        chunk[#chunk + 1] = th.paint("dim", (is_utf and "… " or "... ") .. "output truncated")
        md_capped = true
        md_view:reset()
        break
      end
      chunk[#chunk + 1] = lines[i]
      total_committed_lines = total_committed_lines + 1
    end
    if #chunk > 0 then
      screen:commit(chunk)
      last_blank = chunk[#chunk] == ""
    end
  end

  local function commit_blank()
    if not last_blank then
      screen:commit({ "" })
      last_blank = true
    end
  end

  local function begin_turn()
    if turn_started then return end
    turn_started = true
    commit_blank()
  end

  local function flush_text_to_scrollback()
    if screen.tail then screen:tail({}) end
    if not has_text then return end
    if not md_capped then
      local closed_lines = md_view:take_closed()
      if #closed_lines > 0 then
        local skip = math.min(committed_open_lines, #closed_lines)
        commit_lines(closed_lines, skip)
        committed_open_lines = 0
      end
      if not md_capped then
        local open_lines = md_view:render()
        local skip = math.min(committed_open_lines, #open_lines)
        commit_lines(open_lines, skip)
      end
    end
    md_view:reset()
    has_text = false
    md_capped = false
    committed_open_lines = 0
  end

  local function paint_turn()
    local c = math.max(1, get_cols() - 1)
    local r = math.max(4, get_rows())
    local out = {}

    if has_text and not md_capped then
      -- Drain closed blocks once into scrollback; only the open block stays in
      -- md_view and re-wraps on resize.
      local closed_lines = md_view:take_closed()
      if #closed_lines > 0 then
        local skip = math.min(committed_open_lines, #closed_lines)
        commit_lines(closed_lines, skip)
        committed_open_lines = 0
      end

      if not md_capped then
        local open_lines = md_view:render()
        if committed_open_lines > #open_lines then
          committed_open_lines = #open_lines
        end

        -- Reserve room for the live footer (2 borders + up to 4 draft lines + hint + status).
        local max_text = math.max(1, r - 8)
        local remaining = #open_lines - committed_open_lines
        if remaining > max_text then
          local to_commit = remaining - max_text
          local chunk = {}
          for i = committed_open_lines + 1, committed_open_lines + to_commit do
            chunk[#chunk + 1] = open_lines[i]
          end
          commit_lines(chunk, 0)
          committed_open_lines = committed_open_lines + to_commit
        end

        if screen.tail then
          local tail_lines = {}
          for i = committed_open_lines + 1, #open_lines do
            tail_lines[#tail_lines + 1] = open_lines[i]
          end
          screen:tail(tail_lines)
        elseif not md_capped then
          for i = committed_open_lines + 1, #open_lines do out[#out + 1] = open_lines[i] end
        end
      end
    end

    if reason_buf ~= "" then
      if not reason_expanded then
        local nlines = 1
        for _ in reason_buf:gmatch("\n") do nlines = nlines + 1 end
        local ell = is_utf and "… " or "... "
        local sep = is_utf and " · " or " | "
        local hint = ("%sthinking (%d %s)%sCtrl+R"):format(ell, nlines, nlines == 1 and "line" or "lines", sep)
        out[#out + 1] = th.paint("dim", width.elide(hint, c))
      else
        local wrapped = {}
        local p = util.printable(reason_buf)
        for seg in (p .. "\n"):gmatch("(.-)\n") do
          for _, wl in ipairs(width.wrap(seg, c)) do
            wrapped[#wrapped + 1] = wl
          end
        end
        local max_r = math.max(1, r - 4)
        if #wrapped > max_r then
          local show = math.max(1, max_r - 1)
          local skipped = #wrapped - show
          local ell = is_utf and "… " or "... "
          out[#out + 1] = th.paint("dim", ell .. skipped .. " earlier lines")
          for i = skipped + 1, #wrapped do
            out[#out + 1] = th.paint("dim", wrapped[i])
          end
        else
          for i = 1, #wrapped do
            out[#out + 1] = th.paint("dim", wrapped[i])
          end
        end
      end
    end

    for _, t in ipairs(running) do
      local sp = th.paint("accent", frames[spinner_idx])
      local line = sp .. " " .. util.printable(t.name)
      if t.args ~= "" then
        line = line .. " " .. th.paint("dim", t.args)
      end
      local elapsed_s = math.max(0, (now() - t.started) / 1000)
      line = line .. " " .. th.paint("dim", ("%.1fs"):format(elapsed_s))
      out[#out + 1] = width.elide(line, c)
    end

    local live_workers = get_live_workers()
    if #live_workers > 0 then
      start_spinner()
      local shown_w = math.min(#live_workers, 4)
      for i = 1, shown_w do
        local w = live_workers[i]
        local agent = util.printable(w.agent or "?")
        if w.model and w.model ~= "" then
          agent = agent .. "[" .. util.printable(w.model) .. "]"
        end
        local dur = w.elapsed_s and ("%.1fs"):format(w.elapsed_s) or util.printable(w.status or "queued")
        local line = ("  %s #%s %s %s"):format(frames[spinner_idx], tostring(w.id or "?"), agent, dur)
        if w.mode and w.mode ~= "" then line = line .. " " .. util.printable(w.mode) end
        if w.last and w.last ~= "" then
          line = line .. (is_utf and " — " or " - ") .. util.printable(w.last)
        end
        out[#out + 1] = th.paint("dim", width.elide(line, c))
      end
      if #live_workers > 4 then
        local ell = is_utf and "… " or "... "
        out[#out + 1] = th.paint("dim", width.elide("  " .. ell .. (#live_workers - 4) .. " more", c))
      end
    end

    if approval_panel then
      for _, line in ipairs(approval_panel) do
        out[#out + 1] = line
      end
    end

    local st = format_status(c)
    if st ~= "" then
      out[#out + 1] = st
    end
    return out
  end

  local function has_spinners()
    return #running > 0 or turn_started
  end

  local function tick_spinner()
    if closed or not has_spinners() then
      spinner_active = false
      return
    end
    spinner_idx = (spinner_idx % #frames) + 1
    screen:touch()
    local gen = spinner_gen
    core.timer(120, function()
      if closed or gen ~= spinner_gen or not has_spinners() then
        spinner_active = false
        return
      end
      tick_spinner()
    end)
  end

  start_spinner = function()
    if spinner_active or closed or not has_spinners() then return end
    spinner_active = true
    local gen = spinner_gen
    core.timer(120, function()
      if closed or gen ~= spinner_gen or not has_spinners() then
        spinner_active = false
        return
      end
      tick_spinner()
    end)
  end

  local function refresh_git(force)
    if closed or opts.git ~= nil then return end
    local session = opts.session and opts.session()
    local cwd = (session and session.cwd) or core.cwd()
    if not cwd or cwd == "" then return end
    git.probe(cwd, function(res)
      if closed then return end
      git_info = res
      screen:touch()
    end, force)
  end

  local function run_modal(build, title, valid, on_key, turn, guarded)
    if type(screen.modal) ~= "function" or not editor or not editor.modal_key then return nil end
    local state = { cancelled = false }
    local scroll = 0
    local function redraw()
      if state.cancelled or closed then return end
      local lines = type(build) == "function" and build() or build
      screen:modal(lines or {}, { title = title, scroll = scroll })
    end
    state.close = function()
      if state.cancelled then return false end
      state.cancelled = true
      screen:modal(nil)
      if editor.close_modal_key then editor:close_modal_key() end
      return true
    end
    active_modal = state
    local result
    local ok, err = xpcall(function()
      redraw()
      local opened_at = now()
      while not state.cancelled do
        local key = editor:modal_key(valid, {
          turn = turn,
          on_resize = redraw,
        })
        if not key then break end
        if guarded and (now() - opened_at) < 150 then
          -- Keep approval type-ahead out of the decision, matching keyseq().
        elseif key == "esc" or key == "q" then break
        elseif key == "page-up" or key == "page-down" then
          scroll = math.max(0, scroll + (key == "page-up" and -1 or 1))
          if screen.modal_scroll then
            screen:modal_scroll(key == "page-up" and -1 or 1)
            if screen.modal_scrolled then scroll = screen:modal_scrolled() end
          else redraw() end
        elseif on_key then
          local done, value = on_key(key)
          if done then result = value; break end
          redraw()
        elseif key == "enter" then
          result = true
          break
        end
      end
    end, function(e) return e end)
    screen:modal(nil)
    screen:touch()
    if active_modal == state then active_modal = nil end
    if not ok then error(err, 0) end
    if state.cancelled then return nil end
    return result
  end

  if editor and editor.on_turn_key then
    editor:on_turn_key(function(ev)
      if ev.key == "ctrl-r" then
        if reason_buf ~= "" then
          reason_expanded = not reason_expanded
          if not approval_panel then screen:live(paint_turn()) end
        end
        return true
      elseif ev.key == "ctrl-l" then
        screen:clear()
        if not approval_panel then screen:live(paint_turn()) end
        return true
      end
    end)
  end

  refresh_git(false)

  local ui = {}

  function ui.set_completions(fn)
    if editor and editor.set_completions then
      editor:set_completions(fn)
    end
  end

  function ui.help(text)
    local rendered = type(text) == "table" and table.concat(text, "\n") or tostring(text or "")
    if type(screen.modal) == "function" then
      local function help_lines()
        local out = {}
        local cols = math.max(1, get_cols() - 8)
        for line in (rendered .. "\n"):gmatch("(.-)\n") do
          for _, wrapped in ipairs(width.wrap(line, cols)) do out[#out + 1] = wrapped end
        end
        return out
      end
      run_modal(help_lines, "Help", { ["page-up"] = true, ["page-down"] = true,
        esc = true, q = true, enter = true }, nil, nil, false)
    else
      ui.info(rendered)
    end
  end

  local function build_workers_lines()
    local live = get_live_workers()
    local session = opts.session and opts.session()
    local chat_id = session and session.chat_id or nil
    local cwd = (session and session.cwd) or core.cwd()
    local recent = get_recent_workers(20, { chat_id = chat_id, cwd = cwd })
    if #live == 0 and #recent == 0 then return {} end
    local out, live_ids = {}, {}
    for _, w in ipairs(live) do
      live_ids[w.id] = true
      local agent = util.printable(w.agent or "?")
      if w.model and w.model ~= "" then
        agent = agent .. "[" .. util.printable(w.model) .. "]"
      end
      local dur = w.elapsed_s and ("%.1fs"):format(w.elapsed_s) or util.printable(w.status or "queued")
      local line = ("* #%s  %s  %s  %s"):format(
        tostring(w.id or "?"),
        util.printable(w.status or "running"),
        dur,
        agent
      )
      if w.mode and w.mode ~= "" then line = line .. "  " .. util.printable(w.mode) end
      if w.last and w.last ~= "" then
        line = line .. (is_utf and " — " or " - ") .. util.printable(w.last)
      end
      out[#out + 1] = line
    end
    for _, row in ipairs(recent) do
      if not live_ids[row.id] then
        out[#out + 1] = workers.line(row, is_utf)
      end
    end
    return out
  end

  function ui.workers()
    local lines = build_workers_lines()
    if #lines == 0 then
      ui.info("no workers")
      return
    end
    if type(screen.modal) == "function" and editor and editor.modal_key then
      local function modal_lines()
        local out = {}
        local cols = math.max(1, get_cols() - 8)
        for _, line in ipairs(lines) do
          for _, wrapped in ipairs(width.wrap(line, cols)) do
            out[#out + 1] = wrapped
          end
        end
        return out
      end
      run_modal(modal_lines, "Workers", { ["page-up"] = true, ["page-down"] = true,
        esc = true, q = true, enter = true }, nil, nil, false)
    else
      for _, line in ipairs(lines) do
        ui.info(line)
      end
    end
  end

  function ui.panel(title, lines)
    lines = type(lines) == "table" and lines or {}
    if type(screen.modal) == "function" and editor and editor.modal_key then
      local function modal_lines()
        local out = {}
        local cols = math.max(1, get_cols() - 8)
        for _, line in ipairs(lines) do
          for _, wrapped in ipairs(width.wrap(util.printable(tostring(line or "")), cols)) do
            out[#out + 1] = wrapped
          end
        end
        return out
      end
      run_modal(modal_lines, title, { ["page-up"] = true, ["page-down"] = true,
        esc = true, q = true, enter = true }, nil, nil, false)
    else
      for _, line in ipairs(lines) do
        ui.info(line)
      end
    end
  end

  function ui.select(title, items, render)
    if type(screen.modal) ~= "function" or not editor or not editor.modal_key then
      return nil, false
    end
    if type(items) ~= "table" or #items == 0 then
      return nil, true
    end
    local sel = 1
    local valid = { up = true, down = true, ["page-up"] = true, ["page-down"] = true,
      enter = true, esc = true, q = true }
    local function build()
      if render then return render(items, sel, th, is_utf) end
      local out = {}
      for i, item in ipairs(items) do
        local prefix = i == sel and (is_utf and "❯ " or "> ") or "  "
        local line = prefix .. tostring(item)
        out[#out + 1] = i == sel and th.paint("key", line) or line
      end
      return out
    end
    local chosen = run_modal(build, title, valid, function(key)
      if key == "up" then
        sel = sel > 1 and (sel - 1) or #items
      elseif key == "down" then
        sel = sel < #items and (sel + 1) or 1
      elseif key == "enter" then
        return true, items[sel]
      end
      return false
    end, nil, false)
    return chosen, true
  end

  function ui.refresh_git()
    refresh_git(true)
  end

  function ui.close_modal()
    if not active_modal or not active_modal.close then return false end
    return active_modal.close()
  end

  function ui.info(s)
    if closed then return end
    local c = math.max(1, get_cols() - 1)
    local lines = width.wrap(util.printable(s), c)
    for i = 1, #lines do
      lines[i] = th.paint("dim", lines[i])
    end
    screen:commit(lines)
    last_blank = #lines > 0 and lines[#lines] == ""
  end

  function ui.banner(info)
    if closed then return end
    local lines = banner_lines(info, math.max(1, get_cols() - 1))
    screen:commit(lines)
    last_blank = false
  end

  function ui.history(messages)
    if closed or type(messages) ~= "table" or #messages == 0 then return end
    local entries, omitted = history.build(messages, { utf = is_utf })
    if #entries == 0 then return end
    screen:commit(history.render(entries, { cols = math.max(1, get_cols() - 1), theme = th, utf = is_utf, omitted = omitted }))
    last_blank = false
  end

  function ui.reset()
    if screen.reset then screen:reset() end
    last_blank = false
  end

  local function emit_notify(s)
    if closed then return end
    flush_text_to_scrollback()
    local c = math.max(1, get_cols() - 1)
    local lines = width.wrap(util.printable(s), c)
    for i = 1, #lines do
      lines[i] = th.paint("warn", lines[i])
    end
    screen:commit(lines)
    last_blank = #lines > 0 and lines[#lines] == ""
    screen:touch()
  end

  local function flush_notices()
    if #pending_notices == 0 then return end
    local q = pending_notices
    pending_notices = {}
    for _, s in ipairs(q) do
      emit_notify(s)
    end
  end

  function ui.notify(s)
    if closed then return end
    if editor and editor.prompt_active and editor:prompt_active() then
      if #pending_notices >= MAX_PENDING_NOTICES then
        table.remove(pending_notices, 1)
      end
      pending_notices[#pending_notices + 1] = s
      return
    end
    emit_notify(s)
  end

  function ui.wake_event()
    if closed then return end
    if editor and editor.prompt_active and editor:prompt_active()
        and editor.suspend_line and editor:suspend_line() then
      return
    end
    wake_pending = true
  end

  function ui.reason(s)
    if closed or not s or s == "" then return end
    reason_buf = reason_buf .. s
    if #reason_buf > MAX_REASON_BYTES then
      local tail = reason_buf:sub(-MAX_REASON_BYTES)
      local i = 1
      while i <= #tail do
        local b = tail:byte(i)
        if b < 0x80 or b >= 0xC0 then break end
        i = i + 1
      end
      reason_buf = i > 1 and tail:sub(i) or tail
    end
    screen:touch()
  end

  function ui.text(s)
    if closed or not s or s == "" then return end
    begin_turn()
    if reason_buf ~= "" then
      reason_buf = ""
      reason_expanded = false
    end
    has_text = true
    if not md_capped then
      md_view:feed(util.printable(s))
    end
    screen:touch()
  end

  function ui.tool(name, args, id)
    if closed then return end
    begin_turn()
    reason_buf = ""
    reason_expanded = false
    flush_text_to_scrollback()
    running[#running + 1] = {
      id = id or name,
      name = name,
      args = (name == "delegate") and "" or util.oneline(args, 60),
      started = now(),
    }
    start_spinner()
    screen:touch()
  end

  function ui.tool_end(id, name, ok, dur_ms)
    if closed then return end
    -- Match by call id when present; falling back to name would remove the wrong parallel call.
    for i = #running, 1, -1 do
      if (id ~= nil and running[i].id == id) or (id == nil and running[i].name == name) then
        table.remove(running, i)
        break
      end
    end
    if not has_spinners() then
      spinner_active = false
      spinner_gen = spinner_gen + 1
    end
    local icon = ok and th.paint("ok", is_utf and "✓" or "+") or th.paint("err", is_utf and "✗" or "x")
    local ms = dur_ms and (" " .. math.floor(dur_ms + 0.5) .. "ms") or ""
    local line = icon .. " " .. util.printable(name) .. th.paint("dim", ms)
    screen:commit({ width.elide(line, math.max(1, get_cols() - 1)) })
    last_blank = false
    if name == "edit_file" or name == "write_file" or name == "run_command" then
      refresh_git(true)
    end
    screen:touch()
  end

  function ui.tool_error(name, msg)
    if closed then return end
    flush_text_to_scrollback()
    local line = th.paint("err", "! " .. util.printable(name) .. ": " .. util.oneline(msg, 200))
    screen:commit(width.wrap(line, math.max(1, get_cols() - 1)))
    last_blank = false
    screen:touch()
  end

  function ui.retry(err, s)
    if closed then return end
    reason_buf = ""
    flush_text_to_scrollback()
    local msg = ("! %s; retrying in %.0fs"):format(util.oneline(err, 200), s)
    screen:commit(width.wrap(th.paint("warn", msg), math.max(1, get_cols() - 1)))
    last_blank = false
    screen:touch()
  end

  function ui.used(totals, ctx)
    last_totals = totals
    last_context = type(ctx) == "table" and ctx.input or ctx
    if not closed then screen:touch() end
  end

  -- Clears cached turn usage so /clear and /compact do not show stale counts.
  function ui.reset_usage()
    last_totals = nil
    last_context = nil
    if not closed then screen:touch() end
  end

  -- Classifies each logical line once so wrapped diff continuations keep its color.
  local function build_question_lines(question, max_lines, cols)
    local raw_lines = {}
    local p = util.printable(question or "")
    for seg in (p .. "\n"):gmatch("(.-)\n") do
      local style = nil
      if seg:sub(1, 3) == "+++" or seg:sub(1, 3) == "---" then
        style = "dim"
      elseif seg:sub(1, 1) == "+" then
        style = "ok"
      elseif seg:sub(1, 1) == "-" then
        style = "err"
      elseif seg:sub(1, 2) == "@@" then
        style = "accent"
      end
      for _, wl in ipairs(width.wrap(seg, math.max(1, cols - 2))) do
        raw_lines[#raw_lines + 1] = "  " .. (style and th.paint(style, wl) or wl)
      end
    end
    if #raw_lines > max_lines then
      local omitted = #raw_lines - (max_lines - 1)
      local capped = {}
      for i = 1, max_lines - 1 do
        capped[i] = raw_lines[i]
      end
      local ell = is_utf and "… " or "... "
      capped[#capped + 1] = th.paint("dim", ("  %s%d more lines"):format(ell, omitted))
      return capped
    end
    return raw_lines
  end

  local function panel_header(kind, cols)
    local title
    if type(kind) == "table" and #kind > 0 then
      title = "Choose"
    elseif kind == "edit" then
      title = "Approve edit"
    elseif kind == "cmd" then
      title = "Approve command"
    elseif kind == "read" then
      title = "Allow read"
    else
      title = "Approve"
    end
    local dash = is_utf and "─" or "-"
    return width.elide(th.paint("dim", dash .. " ") .. th.paint("heading", title) .. th.paint("dim", " " .. dash), cols)
  end

  local last_approve = future.new()
  last_approve:resolve(true)

  function ui.approve(question, kind, info)
    if not opts.interactive then
      return (kind == "edit" and opts.approve_edits == true) or (kind == "cmd" and opts.approve_commands == true)
    end
    local turn = opts.turn and opts.turn()
    local mine, before = future.new(), last_approve
    last_approve = mine
    before:wait_done()

    if closed or (turn and turn.cancelled) then
      mine:resolve(true)
      return false
    end

    if type(kind) == "table" and kind.form ~= nil then
      ui.notify("(answer this in the page)")
      mine:resolve(true)
      return false
    end

    if type(kind) == "string" and (kind == "edit" or kind == "cmd") and always_allow[kind]
        and not (info and info.limit) then
      mine:resolve(true)
      return true
    end

    flush_text_to_scrollback()
    local result = false

    if type(screen.modal) == "function" then
      if type(kind) == "table" and #kind > 0 then
        local sel = 1
        local valid = { up = true, down = true, enter = true, esc = true,
          ["page-up"] = true, ["page-down"] = true, q = true }
        for idx = 1, math.min(9, #kind) do valid[tostring(idx)] = true end
        local function modal_lines()
          local c = math.max(1, get_cols() - 8)
          local out = { panel_header(kind, c) }
          for _, line in ipairs(build_question_lines(question, math.max(1, get_rows() - 7), c)) do out[#out + 1] = line end
          for idx, opt in ipairs(kind) do
            local mark = idx == sel and th.paint("accent", "> ") or "  "
            local label = ("%d. %s"):format(idx, util.printable(opt.label or opt.id or ""))
            if idx == sel then label = th.paint("bold", label) end
            out[#out + 1] = mark .. label
          end
          out[#out + 1] = th.paint("key", "? [1-9 / ↑↓ + Enter / Esc]")
          return out
        end
        result = run_modal(modal_lines, "Choose", valid, function(k)
          if k == "up" then sel = sel > 1 and sel - 1 or #kind
          elseif k == "down" then sel = sel < #kind and sel + 1 or 1
          elseif k == "enter" then return true, kind[sel].id
          else
            local idx = tonumber(k)
            if idx and kind[idx] then return true, kind[idx].id end
          end
          return false
        end, turn, true) or false
      else
        local prompt, valid = "? [y]es / [n]o", { y = true, n = true, esc = true, q = true,
          ["page-up"] = true, ["page-down"] = true }
        if info and info.limit then
          prompt, valid = "? [y]es / [n]o / [u]nlimited", { y = true, n = true, u = true, esc = true, q = true,
            ["page-up"] = true, ["page-down"] = true }
        elseif kind == "edit" or kind == "cmd" then
          prompt, valid = "? [y]es / [n]o / [a]lways", { y = true, n = true, a = true, esc = true, q = true,
            ["page-up"] = true, ["page-down"] = true }
        end
        local function modal_lines()
          local c = math.max(1, get_cols() - 8)
          local out = { panel_header(kind, c) }
          for _, line in ipairs(build_question_lines(question, math.max(1, get_rows() - 6), c)) do out[#out + 1] = line end
          out[#out + 1] = th.paint("key", prompt)
          return out
        end
        local answer = run_modal(modal_lines, panel_header(kind, math.max(1, get_cols() - 8)), valid, function(k)
          if k == "a" and (kind == "edit" or kind == "cmd") then
            always_allow[kind] = true
            return true, true
          elseif k == "u" and info and info.limit then return true, "unlimited"
          elseif k == "y" then return true, true
          elseif k == "n" then return true, false end
          return false
        end, turn, true)
        result = answer or false
      end
      mine:resolve(true)
      return result
    end

    -- Panel layout is rebuilt via on_resize (immediate SIGWINCH repaint while
    -- keyseq waits) and on each loop iteration (per-key recalculation).
    if type(kind) == "table" and #kind > 0 then
      local sel = 1
      -- On POSIX, Ctrl-C arrives as SIGINT via core.on_interrupt (tty keeps ISIG enabled).
      local valid = { up = true, down = true, enter = true, esc = true }
      for idx = 1, math.min(9, #kind) do
        valid[tostring(idx)] = true
      end

      local function rebuild_panel()
        local c = math.max(1, get_cols() - 1)
        local r = math.max(6, get_rows())
        local max_panel = math.max(3, r - 3)
        local q_budget = math.max(0, max_panel - #kind - 2)
        local panel = { panel_header(kind, c) }
        if q_budget > 0 then
          for _, l in ipairs(build_question_lines(question, q_budget, c)) do
            panel[#panel + 1] = l
          end
        end
        for idx, opt in ipairs(kind) do
          local mark = (idx == sel) and th.paint("accent", "> ") or "  "
          local lbl = ("%d. %s"):format(idx, util.printable(opt.label or opt.id or ""))
          if idx == sel then lbl = th.paint("bold", lbl) end
          panel[#panel + 1] = width.elide(mark .. lbl, c)
        end
        panel[#panel + 1] = width.elide(th.paint("key", "? [1-9 / ↑↓ + Enter / Esc]"), c)
        while #panel > max_panel do
          table.remove(panel, 1)
        end
        approval_panel = panel
      end

      local function on_resize()
        rebuild_panel()
        screen:live(paint_turn())
      end

      while true do
        rebuild_panel()
        screen:live(paint_turn())

        local k = editor:keyseq(valid, turn, on_resize)
        if not k or k == "esc" then
          result = false
          break
        elseif k == "up" then
          sel = sel > 1 and sel - 1 or #kind
        elseif k == "down" then
          sel = sel < #kind and sel + 1 or 1
        elseif k == "enter" then
          result = kind[sel].id
          break
        else
          local idx = tonumber(k)
          if idx and kind[idx] then
            result = kind[idx].id
            break
          end
        end
      end
    else
      -- On POSIX, Ctrl-C arrives as SIGINT via core.on_interrupt (tty keeps ISIG enabled).
      local prompt_raw, valid
      if info and info.limit then
        prompt_raw = th.paint("key", "? [y]es / [n]o / [u]nlimited")
        valid = { y = true, n = true, u = true, esc = true }
      elseif kind == "edit" or kind == "cmd" then
        prompt_raw = th.paint("key", "? [y]es / [n]o / [a]lways")
        valid = { y = true, n = true, a = true, esc = true }
      else
        prompt_raw = th.paint("key", "? [y]es / [n]o")
        valid = { y = true, n = true, esc = true }
      end

      local function rebuild_panel()
        local c = math.max(1, get_cols() - 1)
        local r = math.max(6, get_rows())
        local max_panel = math.max(3, r - 3)
        local panel = { panel_header(kind, c) }
        for _, l in ipairs(build_question_lines(question, math.max(1, max_panel - 2), c)) do
          panel[#panel + 1] = l
        end
        panel[#panel + 1] = width.elide(prompt_raw, c)
        while #panel > max_panel do
          table.remove(panel, 1)
        end
        approval_panel = panel
      end

      local function on_resize()
        rebuild_panel()
        screen:live(paint_turn())
      end

      rebuild_panel()
      screen:live(paint_turn())

      local k = editor:keyseq(valid, turn, on_resize)
      if k == "u" and info and info.limit then
        result = "unlimited"
      elseif k == "a" and (kind == "edit" or kind == "cmd") then
        always_allow[kind] = true
        result = true
      elseif k == "y" then
        result = true
      else
        result = false
      end
    end

    approval_panel = nil
    screen:live(paint_turn())
    mine:resolve(true)
    return result
  end

  function ui.finish()
    if closed then return end
    spinner_active = false
    spinner_gen = spinner_gen + 1
    running = {}
    approval_panel = nil
    reason_buf = ""
    reason_expanded = false
    flush_text_to_scrollback()
    flush_notices()
    if turn_started then
      commit_blank()
    end
    turn_started = false
    total_committed_lines = 0
    screen:live(paint_turn())
  end

  function ui.read_line()
    flush_notices()
    if wake_pending then
      wake_pending = false
      return nil, "event"
    end
    local line = editor:line(is_utf and "❯ " or "> ")
    wake_pending = false
    last_blank = false
    if line == (editor.EVENT or editor_mod.EVENT) then
      return nil, "event"
    end
    return line
  end

  function ui.clear_draft()
    return editor and editor:clear_draft() or false
  end

  function ui.close()
    if closed then return end
    if active_modal then active_modal.close() end
    closed = true
    spinner_active = false
    spinner_gen = spinner_gen + 1
    editor:close()
  end

  local function format_hint()
    if #running > 0 or turn_started or reason_buf ~= "" then
      return is_utf and "working… · Ctrl-C to interrupt" or "working... | Ctrl-C to interrupt"
    end
    local live_w = get_live_workers()
    if #live_w > 0 then
      local n = #live_w
      local label = n == 1 and "1 worker running" or (n .. " workers running")
      return is_utf and (label .. " · Enter send · /workers")
          or (label .. " | Enter send | /workers")
    end
    return is_utf and "Enter send · Alt+Enter newline · Tab complete · /help"
        or "Enter send | Alt+Enter newline | Tab complete | /help"
  end

  ui._paint = paint_turn
  ui._banner = banner_lines
  ui._status = format_status
  ui._hint = format_hint
  ui._question = build_question_lines
  ui._panel_header = panel_header
  ui._workers_lines = build_workers_lines
  return ui
end

return M
