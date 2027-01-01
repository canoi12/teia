-- Terminal UI implementing the agent ui contract over screen and editor.
local context = require("teia.context")
local core = require("teia.core")
local effort = require("teia.effort")
local future = require("teia.future")
local git = require("teia.term.git")
local md = require("teia.term.md")
local theme = require("teia.term.theme")
local util = require("teia.util")
local width = require("teia.term.width")

local M = {}

local SPINNER_UTF = { "⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏" }
local SPINNER_ASCII = { "-", "\\", "|", "/" }

local function utf_locale()
  local v = os.getenv("LC_ALL") or os.getenv("LC_CTYPE") or os.getenv("LANG") or ""
  return v:upper():find("UTF") ~= nil
end

local function shorten_cwd(cwd)
  if not cwd or cwd == "" then return "" end
  local home = os.getenv("HOME")
  if home and home ~= "" and cwd:sub(1, #home) == home then
    local rest = cwd:sub(#home + 1)
    if rest == "" or rest:sub(1, 1) == "/" then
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

  local is_color = core.isatty(1) and not os.getenv("NO_COLOR")
  local th = theme.new(is_color)
  local is_utf = not os.getenv("NO_COLOR") and utf_locale()
  local frames = is_utf and SPINNER_UTF or SPINNER_ASCII

  local MAX_TURN_LINES = 400
  local MAX_REASON_BYTES = 32 * 1024
  local md_view = md.new({
    cols = function() return math.max(1, get_cols()) end,
    theme = th,
    utf = is_utf,
    max_lines = MAX_TURN_LINES,
  })
  local has_text = false
  local md_capped = false
  local committed_text_lines = 0
  local reason_buf = ""
  local reason_expanded = false
  local git_info = nil
  local running = {}
  local spinner_idx = 1
  local spinner_active = false
  local spinner_gen = 0
  local last_totals = nil
  local last_context = nil
  local approval_panel = nil
  local closed = false

  -- Only "edit" and "cmd" may be session-approved with 'a'; other kinds
  -- (read, write, delete, steps, tool, interface, canvas, worker, nil)
  -- are security boundaries and always ask.
  local always_allow = {}

  local function format_status(cols)
    local provider = opts.provider and opts.provider()
    local session = opts.session and opts.session()
    local parts = {}
    if provider and provider.ref then
      parts[#parts + 1] = provider.ref
      local eff = effort.resolve("aranha", require("teia.agents.aranha"), provider.ref, provider.effort)
      if eff and eff ~= "" then
        parts[#parts + 1] = eff
      end
    end
    local cwd = shorten_cwd((session and session.cwd) or core.cwd())
    if cwd ~= "" then parts[#parts + 1] = cwd end
    if git_info and git_info.branch then
      parts[#parts + 1] = git_info.branch .. (git_info.dirty and "*" or "")
    end

    local used_tok = last_context or (session and session.usage and session.usage.input)
    local win = provider and context.cached(provider)
    if used_tok and win then
      parts[#parts + 1] = util.fmt_tokens(used_tok) .. "/" .. util.fmt_tokens(win)
    elseif used_tok then
      parts[#parts + 1] = util.fmt_tokens(used_tok)
    elseif win then
      parts[#parts + 1] = util.fmt_tokens(win)
    end

    local totals = last_totals or (session and session.totals)
    if totals and not totals.cost_untold and totals.requests and totals.requests > 0 then
      parts[#parts + 1] = util.fmt_cost(totals.cost)
    end

    if #parts == 0 then return "" end
    local sep = utf_locale() and " · " or " | "
    return th.paint("dim", width.elide(table.concat(parts, sep), math.max(1, cols or 80)))
  end

  local function flush_text_to_scrollback()
    if not has_text then return end
    if not md_capped then
      local lines = md_view:render()
      if committed_text_lines < #lines then
        local tail = {}
        for i = committed_text_lines + 1, #lines do
          tail[#tail + 1] = lines[i]
        end
        if #tail > 0 then
          screen:commit(tail)
        end
      end
    end
    md_view:reset()
    has_text = false
    md_capped = false
    committed_text_lines = 0
  end

  local function paint_turn()
    local c = math.max(1, get_cols())
    local r = math.max(4, get_rows())
    local out = {}

    if has_text and not md_capped then
      local lines, closed_count = md_view:render()
      if committed_text_lines > #lines then
        committed_text_lines = #lines
      end

      -- Cap committed markdown at MAX_TURN_LINES per turn; commit the notice once
      -- and ignore further display updates for the rest of the turn.
      if #lines > MAX_TURN_LINES then
        local chunk = {}
        for i = committed_text_lines + 1, #lines do
          chunk[#chunk + 1] = lines[i]
        end
        if #chunk > 0 then
          screen:commit(chunk)
        end
        committed_text_lines = #lines
        md_capped = true
        md_view:reset()
      else
        if closed_count > committed_text_lines then
          local chunk = {}
          for i = committed_text_lines + 1, closed_count do
            chunk[#chunk + 1] = lines[i]
          end
          committed_text_lines = closed_count
          screen:commit(chunk)
        end

        local max_text = math.max(1, r - 3)
        local remaining = #lines - committed_text_lines
        if remaining > max_text then
          local to_commit = remaining - max_text
          local chunk = {}
          for i = committed_text_lines + 1, committed_text_lines + to_commit do
            chunk[#chunk + 1] = lines[i]
          end
          committed_text_lines = committed_text_lines + to_commit
          screen:commit(chunk)
        end

        for i = committed_text_lines + 1, #lines do
          out[#out + 1] = lines[i]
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
          for i = 1, show do
            out[#out + 1] = th.paint("dim", wrapped[i])
          end
          local ell = is_utf and "… " or "... "
          out[#out + 1] = th.paint("dim", ell .. (#wrapped - show) .. " lines")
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
      out[#out + 1] = width.elide(line, c)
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

  local function tick_spinner()
    if closed or #running == 0 then
      spinner_active = false
      return
    end
    spinner_idx = (spinner_idx % #frames) + 1
    screen:touch()
    local gen = spinner_gen
    core.timer(120, function()
      if closed or gen ~= spinner_gen or #running == 0 then
        spinner_active = false
        return
      end
      tick_spinner()
    end)
  end

  local function start_spinner()
    if spinner_active or closed or #running == 0 then return end
    spinner_active = true
    local gen = spinner_gen
    core.timer(120, function()
      if closed or gen ~= spinner_gen or #running == 0 then
        spinner_active = false
        return
      end
      tick_spinner()
    end)
  end

  local function refresh_git(force)
    if closed then return end
    local session = opts.session and opts.session()
    local cwd = (session and session.cwd) or core.cwd()
    if not cwd or cwd == "" then return end
    git.probe(cwd, function(res)
      if closed then return end
      git_info = res
      screen:touch()
    end, force)
  end

  if editor and editor.on_turn_key then
    editor:on_turn_key(function(ev)
      if ev.key == "ctrl-r" and reason_buf ~= "" then
        reason_expanded = not reason_expanded
        if not approval_panel then screen:live(paint_turn()) end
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

  function ui.info(s)
    if closed then return end
    local c = math.max(1, get_cols())
    local lines = width.wrap(util.printable(s), c)
    for i = 1, #lines do
      lines[i] = th.paint("dim", lines[i])
    end
    screen:commit(lines)
  end

  function ui.notify(s)
    if closed then return end
    flush_text_to_scrollback()
    local c = math.max(1, get_cols())
    local lines = width.wrap(util.printable(s), c)
    for i = 1, #lines do
      lines[i] = th.paint("warn", lines[i])
    end
    screen:commit(lines)
    screen:touch()
  end

  function ui.reason(s)
    if closed or not s or s == "" then return end
    reason_buf = reason_buf .. s
    if #reason_buf > MAX_REASON_BYTES then
      reason_buf = reason_buf:sub(-MAX_REASON_BYTES)
    end
    screen:touch()
  end

  function ui.text(s)
    if closed or not s or s == "" then return end
    has_text = true
    if not md_capped then
      md_view:feed(util.printable(s))
    end
    screen:touch()
  end

  function ui.tool(name, args, id)
    if closed then return end
    flush_text_to_scrollback()
    running[#running + 1] = {
      id = id or name,
      name = name,
      args = (name == "delegate") and "" or util.oneline(args, 60),
      started = core.hrtime(),
    }
    start_spinner()
    screen:touch()
  end

  function ui.tool_end(id, name, ok, dur_ms)
    if closed then return end
    local key = id or name
    for i = #running, 1, -1 do
      if running[i].id == key or running[i].name == name then
        table.remove(running, i)
        break
      end
    end
    if #running == 0 then
      spinner_active = false
      spinner_gen = spinner_gen + 1
    end
    local icon = ok and th.paint("ok", "✓") or th.paint("err", "✗")
    local ms = dur_ms and (" " .. math.floor(dur_ms + 0.5) .. "ms") or ""
    local line = icon .. " " .. util.printable(name) .. th.paint("dim", ms)
    screen:commit({ width.elide(line, math.max(1, get_cols())) })
    if name == "edit_file" or name == "write_file" or name == "run_command" then
      refresh_git(true)
    end
    screen:touch()
  end

  function ui.tool_error(name, msg)
    if closed then return end
    flush_text_to_scrollback()
    local line = th.paint("err", "! " .. util.printable(name) .. ": " .. util.oneline(msg, 200))
    screen:commit(width.wrap(line, math.max(1, get_cols())))
    screen:touch()
  end

  function ui.retry(err, s)
    if closed then return end
    reason_buf = ""
    flush_text_to_scrollback()
    local msg = ("! %s; retrying in %.0fs"):format(util.oneline(err, 200), s)
    screen:commit(width.wrap(th.paint("warn", msg), math.max(1, get_cols())))
    screen:touch()
  end

  function ui.used(totals, ctx)
    last_totals = totals
    last_context = ctx
    if not closed then screen:touch() end
  end

  -- Formats question lines with diff coloring and caps them to fit rows - 3.
  local function build_question_lines(question, max_lines, cols)
    local raw_lines = {}
    local p = util.printable(question or "")
    for seg in (p .. "\n"):gmatch("(.-)\n") do
      for _, wl in ipairs(width.wrap(seg, math.max(1, cols - 2))) do
        local styled = wl
        if wl:sub(1, 1) == "+" and wl:sub(1, 3) ~= "+++" then
          styled = th.paint("ok", wl)
        elseif wl:sub(1, 1) == "-" and wl:sub(1, 3) ~= "---" then
          styled = th.paint("err", wl)
        elseif wl:sub(1, 2) == "@@" then
          styled = th.paint("accent", wl)
        end
        raw_lines[#raw_lines + 1] = "  " .. styled
      end
    end
    if #raw_lines > max_lines then
      local omitted = #raw_lines - (max_lines - 1)
      local capped = {}
      for i = 1, max_lines - 1 do
        capped[i] = raw_lines[i]
      end
      capped[#capped + 1] = th.paint("dim", ("  … %d more lines"):format(omitted))
      return capped
    end
    return raw_lines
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
    local c = math.max(20, get_cols())
    local r = math.max(6, get_rows())
    local max_panel = math.max(3, r - 3)
    local result = false

    if type(kind) == "table" and #kind > 0 then
      local sel = 1
      local valid = { up = true, down = true, enter = true, esc = true, ["ctrl-c"] = true }
      for idx = 1, math.min(9, #kind) do
        valid[tostring(idx)] = true
      end
      local q_budget = math.max(1, max_panel - #kind - 1)
      local q_lines = build_question_lines(question, q_budget, c)

      while true do
        local panel = {}
        for _, l in ipairs(q_lines) do panel[#panel + 1] = l end
        for idx, opt in ipairs(kind) do
          local mark = (idx == sel) and th.paint("accent", "> ") or "  "
          local lbl = ("%d. %s"):format(idx, util.printable(opt.label or opt.id or ""))
          if idx == sel then lbl = th.paint("bold", lbl) end
          panel[#panel + 1] = width.elide(mark .. lbl, c)
        end
        panel[#panel + 1] = th.paint("key", "? [1-9 / ↑↓ + Enter / Esc]")
        approval_panel = panel
        screen:live(paint_turn())

        local k = editor:keyseq(valid, turn)
        if not k or k == "esc" or k == "ctrl-c" then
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
      local q_lines = build_question_lines(question, math.max(1, max_panel - 1), c)
      local prompt_line, valid
      if info and info.limit then
        prompt_line = th.paint("key", "? [y]es / [n]o / [u]nlimited")
        valid = { y = true, n = true, u = true, esc = true, ["ctrl-c"] = true }
      elseif kind == "edit" or kind == "cmd" then
        prompt_line = th.paint("key", "? [y]es / [n]o / [a]lways")
        valid = { y = true, n = true, a = true, esc = true, ["ctrl-c"] = true }
      else
        prompt_line = th.paint("key", "? [y]es / [n]o")
        valid = { y = true, n = true, esc = true, ["ctrl-c"] = true }
      end
      q_lines[#q_lines + 1] = prompt_line
      approval_panel = q_lines
      screen:live(paint_turn())

      local k = editor:keyseq(valid, turn)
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
    screen:commit({})
  end

  function ui.read_line()
    return editor:line("> ")
  end

  function ui.close()
    if closed then return end
    closed = true
    spinner_active = false
    spinner_gen = spinner_gen + 1
    editor:close()
  end

  ui._paint = paint_turn
  ui._status = format_status
  return ui
end

return M
