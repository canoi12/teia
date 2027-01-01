-- Incremental Markdown renderer for the terminal UI.
-- Pure, no I/O: accepts streaming chunks and renders ANSI-styled lines wrapped to cols.

local hl = require("teia.term.hl")
local theme = require("teia.term.theme")
local width = require("teia.term.width")

local M = {}

local DEFAULT_MAX_LINES = 2000
local DEFAULT_MAX_OPEN_LINES = 200
local DEFAULT_MAX_OPEN_BYTES = 32768

-- Parses inline markdown into { { text = string, style = string|nil }, ... }.
-- Avoids matching underscores inside words (e.g. snake_case).
local function parse_inline(s)
  local spans = {}
  local buf = {}
  local i, len = 1, #s

  local function flush_plain()
    if #buf > 0 then
      spans[#spans + 1] = { text = table.concat(buf) }
      buf = {}
    end
  end

  while i <= len do
    local ch = s:sub(i, i)
    if ch == "`" then
      local j = s:find("`", i + 1, true)
      if j and j > i + 1 then
        flush_plain()
        spans[#spans + 1] = { text = s:sub(i + 1, j - 1), style = "code" }
        i = j + 1
      else
        buf[#buf + 1] = ch
        i = i + 1
      end
    elseif ch == "[" then
      local label, url, after = s:match("^%[([^%]%\n]+)%]%(([^%)%\n]+)%)()", i)
      if label then
        flush_plain()
        spans[#spans + 1] = { text = label, style = "link" }
        spans[#spans + 1] = { text = " (" .. url .. ")", style = "dim" }
        i = after
      else
        buf[#buf + 1] = ch
        i = i + 1
      end
    elseif ch == "*" and s:sub(i + 1, i + 1) == "*" then
      local j = s:find("**", i + 2, true)
      if j and j > i + 2
          and not s:sub(i + 2, i + 2):match("%s")
          and not s:sub(j - 1, j - 1):match("%s") then
        flush_plain()
        spans[#spans + 1] = { text = s:sub(i + 2, j - 1), style = "bold" }
        i = j + 2
      else
        buf[#buf + 1] = ch
        i = i + 1
      end
    elseif ch == "*" then
      local j = i + 1
      local found = nil
      while j <= len do
        if s:sub(j, j) == "*" and s:sub(j + 1, j + 1) ~= "*" then
          found = j
          break
        end
        j = j + 1
      end
      if found and found > i + 1
          and not s:sub(i + 1, i + 1):match("%s")
          and not s:sub(found - 1, found - 1):match("%s") then
        flush_plain()
        spans[#spans + 1] = { text = s:sub(i + 1, found - 1), style = "dim" }
        i = found + 1
      else
        buf[#buf + 1] = ch
        i = i + 1
      end
    elseif ch == "_" and s:sub(i + 1, i + 1) ~= "_" then
      local prev_word = i > 1 and s:sub(i - 1, i - 1):match("[%w_]")
      local found = nil
      if not prev_word then
        local j = i + 1
        while j <= len do
          if s:sub(j, j) == "_" and s:sub(j + 1, j + 1) ~= "_" then
            local next_word = j < len and s:sub(j + 1, j + 1):match("[%w_]")
            if not next_word then
              found = j
              break
            end
          end
          j = j + 1
        end
      end
      if found and found > i + 1
          and not s:sub(i + 1, i + 1):match("%s")
          and not s:sub(found - 1, found - 1):match("%s") then
        flush_plain()
        spans[#spans + 1] = { text = s:sub(i + 1, found - 1), style = "dim" }
        i = found + 1
      else
        buf[#buf + 1] = ch
        i = i + 1
      end
    else
      buf[#buf + 1] = ch
      i = i + 1
    end
  end

  flush_plain()
  if #spans == 0 then
    spans[1] = { text = "" }
  end
  return spans
end

local function paint_runs(runs, th, base_style)
  local out = {}
  for _, r in ipairs(runs) do
    local st = r.style or base_style
    if st then
      out[#out + 1] = th.paint(st, r.text)
    else
      out[#out + 1] = r.text
    end
  end
  return table.concat(out)
end

-- Wraps inline spans to first_cols (line 1) and rest_cols (lines 2..n),
-- measuring only visible cells via width.width / width.cut before painting ANSI.
local function wrap_spans(spans, first_cols, rest_cols, th, base_style)
  first_cols = math.max(1, first_cols)
  rest_cols = math.max(1, rest_cols or first_cols)

  -- Fast path: single unstyled span delegates directly to width.wrap.
  if #spans == 1 and not spans[1].style and first_cols == rest_cols then
    local wrapped = width.wrap(spans[1].text, first_cols)
    if base_style then
      for i = 1, #wrapped do
        wrapped[i] = th.paint(base_style, wrapped[i])
      end
    end
    return wrapped
  end

  -- Tokenize spans into runs of spaces or non-spaces, preserving style.
  local tokens = {}
  for _, sp in ipairs(spans) do
    local text = sp.text
    local pos = 1
    while pos <= #text do
      local s1, e1 = text:find(" +", pos)
      if s1 == pos then
        tokens[#tokens + 1] = { text = text:sub(s1, e1), style = sp.style, space = true }
        pos = e1 + 1
      elseif s1 then
        tokens[#tokens + 1] = { text = text:sub(pos, s1 - 1), style = sp.style, space = false }
        pos = s1
      else
        tokens[#tokens + 1] = { text = text:sub(pos), style = sp.style, space = false }
        break
      end
    end
  end

  local lines = {}
  local cur_runs = {}
  local cur_w = 0
  local limit = first_cols

  local function push_run(text, style)
    if text == "" then return end
    local last = cur_runs[#cur_runs]
    if last and last.style == style then
      last.text = last.text .. text
    else
      cur_runs[#cur_runs + 1] = { text = text, style = style }
    end
  end

  local function flush_line()
    -- Drop trailing spaces on wrapped lines.
    while #cur_runs > 0 and cur_runs[#cur_runs].text:match("^ +$") do
      cur_runs[#cur_runs] = nil
    end
    lines[#lines + 1] = paint_runs(cur_runs, th, base_style)
    cur_runs = {}
    cur_w = 0
    limit = rest_cols
  end

  for _, tok in ipairs(tokens) do
    if tok.space then
      local sw = #tok.text
      if cur_w > 0 then
        if cur_w + sw <= limit then
          push_run(tok.text, tok.style)
          cur_w = cur_w + sw
        else
          flush_line()
        end
      end
    else
      local rem = tok.text
      while rem ~= "" do
        local rw = width.width(rem)
        if cur_w + rw <= limit then
          push_run(rem, tok.style)
          cur_w = cur_w + rw
          rem = ""
        elseif cur_w > 0 then
          flush_line()
        else
          local head, was_cut = width.cut(rem, limit)
          if head == "" then
            -- Wide character on 1-column terminal still must advance.
            local _, cp_end = rem:find("^[\0-\127\194-\244][\128-\191]*")
            head = rem:sub(1, cp_end or 1)
            was_cut = #head < #rem
          end
          push_run(head, tok.style)
          flush_line()
          rem = was_cut and rem:sub(#head + 1) or ""
        end
      end
    end
  end

  if #cur_runs > 0 or #lines == 0 then
    lines[#lines + 1] = paint_runs(cur_runs, th, base_style)
  end
  return lines
end

local function match_fence_open(line)
  local fence, lang = line:match("^%s*(```+)%s*(.-)%s*$")
  if fence then return fence:sub(1, 1), #fence, lang end
  fence, lang = line:match("^%s*(~~~+)%s*(.-)%s*$")
  if fence then return fence:sub(1, 1), #fence, lang end
  return nil
end

local function is_fence_close(line, fchar, flen)
  local pat = "^%s*(" .. fchar .. "+)%s*$"
  local run = line:match(pat)
  return run ~= nil and #run >= flen
end

local function match_heading(line)
  local hashes, text = line:match("^%s*(#+)%s+(.-)%s*$")
  if hashes and #hashes >= 1 and #hashes <= 6 then
    return #hashes, text
  end
  return nil
end

local function is_rule(line)
  if line:match("^%s*%-%s*%-%s*%-[%-%s]*$") then return true end
  if line:match("^%s*%*%s*%*%s*%*[%*%s]*$") then return true end
  if line:match("^%s*_%s*_%s*_[_%s]*$") then return true end
  return false
end

local function match_list_item(line)
  local sp, mk, rest = line:match("^(%s*)([%-%*%+])%s+(.*)$")
  if sp then return sp, mk, rest, false end
  sp, mk, rest = line:match("^(%s*)(%d+[%.%)])%s+(.*)$")
  if sp then return sp, mk, rest, true end
  return nil
end

-- Parses a GFM table delimiter row (e.g. "| :--- | :---: | ---: |").
-- Returns an array of "left" | "center" | "right" or nil.
local function parse_table_delim(line)
  if not line:find("|", 1, true) or not line:find("-", 1, true) then
    return nil
  end
  local s = line:match("^%s*(.-)%s*$")
  if s:sub(1, 1) == "|" then s = s:sub(2) end
  if s:sub(-1) == "|" then s = s:sub(1, -2) end
  if s == "" then return nil end

  local aligns = {}
  local pos = 1
  while true do
    local bar = s:find("|", pos, true)
    local cell = bar and s:sub(pos, bar - 1) or s:sub(pos)
    local tok = cell:match("^%s*(.-)%s*$")
    if not tok:match("^:?%-+:?$") then return nil end
    local left = tok:sub(1, 1) == ":"
    local right = tok:sub(-1) == ":"
    if left and right then
      aligns[#aligns + 1] = "center"
    elseif right then
      aligns[#aligns + 1] = "right"
    else
      aligns[#aligns + 1] = "left"
    end
    if not bar then break end
    pos = bar + 1
  end
  if #aligns == 0 then return nil end
  return aligns
end

-- Splits a table row into trimmed cell strings, respecting escaped pipes (\|).
local function split_table_row(line)
  local s = line:match("^%s*(.-)%s*$")
  if s:sub(1, 1) == "|" then s = s:sub(2) end
  if s:sub(-1) == "|" and s:sub(-2, -2) ~= "\\" then
    s = s:sub(1, -2)
  end
  local cells = {}
  local buf = {}
  local i, len = 1, #s
  while i <= len do
    local ch = s:sub(i, i)
    if ch == "\\" and s:sub(i + 1, i + 1) == "|" then
      buf[#buf + 1] = "|"
      i = i + 2
    elseif ch == "|" then
      cells[#cells + 1] = table.concat(buf):match("^%s*(.-)%s*$")
      buf = {}
      i = i + 1
    else
      buf[#buf + 1] = ch
      i = i + 1
    end
  end
  cells[#cells + 1] = table.concat(buf):match("^%s*(.-)%s*$")
  return cells
end

local function render_table(block, cols, th, utf)
  local aligns = block.aligns or {}
  local hcells = split_table_row(block.header or "")
  local rows = {}
  local ncols = math.max(#aligns, #hcells)
  for i = 1, #block.raw_lines do
    local r = split_table_row(block.raw_lines[i])
    rows[i] = r
    if #r > ncols then ncols = #r end
  end
  if ncols == 0 then return { "" } end

  local function paint_cell(text, style)
    if text == "" then return "" end
    return paint_runs(parse_inline(text), th, style)
  end

  local painted_h = {}
  local col_w = {}
  for c = 1, ncols do
    local pc = paint_cell(hcells[c] or "", "heading")
    painted_h[c] = pc
    col_w[c] = math.max(1, width.width(pc))
  end

  local painted_rows = {}
  for i = 1, #rows do
    local pr = {}
    local r = rows[i]
    for c = 1, ncols do
      local pc = paint_cell(r[c] or "", nil)
      pr[c] = pc
      local w = width.width(pc)
      if w > col_w[c] then col_w[c] = w end
    end
    painted_rows[i] = pr
  end

  -- Shrink widest columns first so the whole table fits within cols.
  local overhead = 3 * ncols + 1
  local avail = cols - overhead
  if avail < ncols then
    for c = 1, ncols do col_w[c] = 1 end
  else
    local total = 0
    for c = 1, ncols do total = total + col_w[c] end
    while total > avail do
      local best = 1
      for c = 2, ncols do
        if col_w[c] > col_w[best] then best = c end
      end
      if col_w[best] <= 1 then break end
      col_w[best] = col_w[best] - 1
      total = total - 1
    end
  end

  local vbar = th.paint("dim", utf and "│" or "|")
  local hch = utf and "─" or "-"
  local sleft = utf and "├" or "|"
  local smid = utf and "┼" or "+"
  local sright = utf and "┤" or "|"

  local function format_row(cells)
    local parts = { vbar }
    for c = 1, ncols do
      local cell = cells[c] or ""
      local target = col_w[c]
      if width.width(cell) > target then
        cell = width.elide(cell, target)
      end
      local cw = width.width(cell)
      local pad = math.max(0, target - cw)
      local align = aligns[c] or "left"
      local aligned
      if align == "right" then
        aligned = string.rep(" ", pad) .. cell
      elseif align == "center" then
        local lpad = math.floor(pad / 2)
        aligned = string.rep(" ", lpad) .. cell .. string.rep(" ", pad - lpad)
      else
        aligned = cell .. string.rep(" ", pad)
      end
      parts[#parts + 1] = " " .. aligned .. " "
      parts[#parts + 1] = vbar
    end
    local line = table.concat(parts)
    if width.width(line) > cols then
      line = width.cut(line, cols)
    end
    return line
  end

  local sep_parts = { sleft }
  for c = 1, ncols do
    sep_parts[#sep_parts + 1] = string.rep(hch, col_w[c] + 2)
    sep_parts[#sep_parts + 1] = (c < ncols) and smid or sright
  end
  local sep_line = th.paint("dim", table.concat(sep_parts))
  if width.width(sep_line) > cols then
    sep_line = width.cut(sep_line, cols)
  end

  local out = { format_row(painted_h), sep_line }
  for i = 1, #painted_rows do
    out[#out + 1] = format_row(painted_rows[i])
  end
  return out
end

local function render_block(block, cols, th, utf)
  local kind = block.kind
  if kind == "table" then
    return render_table(block, cols, th, utf)
  elseif kind == "heading" then
    local style = (block.level <= 2) and "heading" or "bold accent"
    local wrapped = width.wrap(block.text, cols)
    for i = 1, #wrapped do
      wrapped[i] = th.paint(style, wrapped[i])
    end
    return wrapped
  elseif kind == "rule" then
    local ch = utf and "─" or "-"
    return { th.paint("dim", string.rep(ch, cols)) }
  elseif kind == "code" then
    local out = {}
    if block.lang and block.lang ~= "" and not block.cont then
      out[#out + 1] = "  " .. th.paint("dim", block.lang)
    end
    -- Cut long code lines at cols - 2 (cols on continuations) so code is never
    -- word-wrapped, and omit indentation on empty/continuation lines for copying.
    local use_hl = hl.lang(block.lang) and (not th.enabled or th.enabled())
    local max_w = math.max(1, cols - 2)
    for _, raw in ipairs(block.raw_lines) do
      local expanded = width.expand_tabs(raw, 4)
      if expanded == "" then
        out[#out + 1] = ""
      else
        local rem = expanded
        local first = true
        while rem ~= "" do
          local limit = first and max_w or cols
          local head, was_cut = width.cut(rem, limit)
          if head == "" then
            local _, cp_end = rem:find("^[\0-\127\194-\244][\128-\191]*")
            head = rem:sub(1, cp_end or 1)
            was_cut = #head < #rem
          end
          local painted = use_hl and hl.line(block.lang, head, th) or th.paint("code", head)
          out[#out + 1] = (first and "  " or "") .. painted
          rem = was_cut and rem:sub(#head + 1) or ""
          first = false
        end
      end
    end
    if #out == 0 then
      out[1] = ""
    end
    return out
  elseif kind == "quote" then
    local prefix = utf and "│ " or "| "
    local text = table.concat(block.raw_lines, " ")
    local spans = parse_inline(text)
    local wrapped = wrap_spans(spans, math.max(1, cols - 2), math.max(1, cols - 2), th, "quote")
    for i = 1, #wrapped do
      wrapped[i] = th.paint("quote", prefix) .. wrapped[i]
    end
    return wrapped
  elseif kind == "list" then
    local items = {}
    for _, raw in ipairs(block.raw_lines) do
      local sp, mk, rest, ordered = match_list_item(raw)
      if sp then
        items[#items + 1] = { sp = sp, mk = mk, ordered = ordered, text = rest }
      elseif #items > 0 then
        items[#items].text = items[#items].text .. " " .. raw:match("^%s*(.-)%s*$")
      end
    end
    local out = {}
    for _, it in ipairs(items) do
      local level = math.floor(#it.sp / 2)
      local base = string.rep(" ", level * 2)
      local marker
      if it.ordered then
        marker = it.mk
      elseif utf then
        marker = (level % 2 == 0) and "•" or "-"
      else
        marker = "-"
      end
      local task, body = it.text:match("^%[([ xX])%]%s*(.*)$")
      local task_prefix = task and ("[" .. (task == " " and " " or "x") .. "] ") or ""
      local content = task and body or it.text
      local first_prefix = base .. marker .. " " .. task_prefix
      local cont_indent = base .. "  "
      local spans = parse_inline(content)
      local wrapped = wrap_spans(
        spans,
        math.max(1, cols - width.width(first_prefix)),
        math.max(1, cols - width.width(cont_indent)),
        th
      )
      for i = 1, #wrapped do
        out[#out + 1] = (i == 1 and first_prefix or cont_indent) .. wrapped[i]
      end
    end
    return out
  else
    local text = table.concat(block.raw_lines, " ")
    local spans = parse_inline(text)
    return wrap_spans(spans, cols, cols, th)
  end
end

function M.new(opts)
  opts = opts or {}
  local get_cols = type(opts.cols) == "function" and opts.cols or function() return opts.cols or 80 end
  local th = opts.theme or theme
  local utf = opts.utf ~= false
  local max_lines = opts.max_lines or DEFAULT_MAX_LINES
  local max_open_lines = opts.max_open_lines or DEFAULT_MAX_OPEN_LINES
  local max_open_bytes = opts.max_open_bytes or DEFAULT_MAX_OPEN_BYTES

  local closed_blocks = {}
  local open_block = nil
  local partial = ""
  local had_output = false

  local function close_open(cols)
    if not open_block then return end
    local b = open_block
    open_block = nil
    b.closed = true
    b.lines = render_block(b, cols, th, utf)
    b.rendered_cols = cols
    closed_blocks[#closed_blocks + 1] = b
  end

  local function add_open_line(line, cols)
    open_block.raw_lines[#open_block.raw_lines + 1] = line
    open_block.bytes = open_block.bytes + #line + 1
    if #open_block.raw_lines >= max_open_lines or open_block.bytes >= max_open_bytes then
      local was_code = open_block.kind == "code"
      local fchar, flen = open_block.fence_char, open_block.fence_len
      close_open(cols)
      if was_code then
        open_block = {
          kind = "code",
          fence_char = fchar,
          fence_len = flen,
          lang = "",
          cont = true,
          raw_lines = {},
          bytes = 0,
        }
      end
    end
  end

  local function process_line(line)
    local cols = math.max(1, get_cols())

    if open_block and open_block.kind == "code" then
      if is_fence_close(line, open_block.fence_char, open_block.fence_len) then
        close_open(cols)
      else
        add_open_line(line, cols)
      end
      return
    end

    if line:match("^%s*$") then
      close_open(cols)
      return
    end

    local fchar, flen, lang = match_fence_open(line)
    if fchar then
      close_open(cols)
      open_block = {
        kind = "code",
        fence_char = fchar,
        fence_len = flen,
        lang = lang,
        raw_lines = {},
        bytes = 0,
      }
      return
    end

    if open_block and open_block.kind == "table" then
      if line:find("|", 1, true) then
        add_open_line(line, cols)
        return
      end
      close_open(cols)
    end

    if open_block and open_block.kind == "paragraph" and #open_block.raw_lines >= 1 then
      local prev = open_block.raw_lines[#open_block.raw_lines]
      if prev:find("|", 1, true) then
        local aligns = parse_table_delim(line)
        if aligns then
          if #open_block.raw_lines > 1 then
            open_block.raw_lines[#open_block.raw_lines] = nil
            open_block.bytes = open_block.bytes - (#prev + 1)
            close_open(cols)
          else
            open_block = nil
          end
          open_block = {
            kind = "table",
            header = prev,
            aligns = aligns,
            raw_lines = {},
            bytes = 0,
          }
          return
        end
      end
    end

    local hlevel, htext = match_heading(line)
    if hlevel then
      close_open(cols)
      local b = { kind = "heading", level = hlevel, text = htext, closed = true }
      b.lines = render_block(b, cols, th, utf)
      b.rendered_cols = cols
      closed_blocks[#closed_blocks + 1] = b
      return
    end

    if is_rule(line) then
      close_open(cols)
      local b = { kind = "rule", closed = true }
      b.lines = render_block(b, cols, th, utf)
      b.rendered_cols = cols
      closed_blocks[#closed_blocks + 1] = b
      return
    end

    local qtext = line:match("^%s*>%s?(.*)$")
    if qtext then
      if open_block and open_block.kind ~= "quote" then close_open(cols) end
      if not open_block then
        open_block = { kind = "quote", raw_lines = {}, bytes = 0 }
      end
      add_open_line(qtext, cols)
      return
    end

    local lsp = match_list_item(line)
    if lsp then
      if open_block and open_block.kind ~= "list" then close_open(cols) end
      if not open_block then
        open_block = { kind = "list", raw_lines = {}, bytes = 0 }
      end
      add_open_line(line, cols)
      return
    end

    if open_block and open_block.kind == "list" and line:match("^%s+%S") then
      add_open_line(line, cols)
      return
    end

    if open_block and open_block.kind ~= "paragraph" then close_open(cols) end
    if not open_block then
      open_block = { kind = "paragraph", raw_lines = {}, bytes = 0 }
    end
    add_open_line(line, cols)
  end

  -- Builds a temporary block representation for the trailing partial line (no \n yet).
  local function build_open_snapshot()
    if not open_block and partial == "" then return nil end
    if open_block then
      if partial == "" then return open_block end
      if open_block.kind == "code" then
        if is_fence_close(partial, open_block.fence_char, open_block.fence_len) then
          return open_block
        end
        local lines = {}
        for i = 1, #open_block.raw_lines do lines[i] = open_block.raw_lines[i] end
        lines[#lines + 1] = partial
        return { kind = "code", lang = open_block.lang, cont = open_block.cont, raw_lines = lines }
      elseif open_block.kind == "quote" then
        local qtext = partial:match("^%s*>%s?(.*)$")
        if qtext then
          local lines = {}
          for i = 1, #open_block.raw_lines do lines[i] = open_block.raw_lines[i] end
          lines[#lines + 1] = qtext
          return { kind = "quote", raw_lines = lines }
        end
      elseif open_block.kind == "list" then
        local lines = {}
        for i = 1, #open_block.raw_lines do lines[i] = open_block.raw_lines[i] end
        lines[#lines + 1] = partial
        return { kind = "list", raw_lines = lines }
      elseif open_block.kind == "table" then
        if partial:find("|", 1, true) and not match_fence_open(partial) then
          local lines = {}
          for i = 1, #open_block.raw_lines do lines[i] = open_block.raw_lines[i] end
          lines[#lines + 1] = partial
          return { kind = "table", header = open_block.header, aligns = open_block.aligns, raw_lines = lines }
        end
      elseif open_block.kind == "paragraph" then
        local lines = {}
        for i = 1, #open_block.raw_lines do lines[i] = open_block.raw_lines[i] end
        lines[#lines + 1] = partial
        return { kind = "paragraph", raw_lines = lines }
      end
      return open_block
    end

    local fchar, _, lang = match_fence_open(partial)
    if fchar then
      return { kind = "code", lang = lang, raw_lines = {} }
    end
    local hlevel, htext = match_heading(partial)
    if hlevel then
      return { kind = "heading", level = hlevel, text = htext }
    end
    if is_rule(partial) then
      return { kind = "rule" }
    end
    local qtext = partial:match("^%s*>%s?(.*)$")
    if qtext then
      return { kind = "quote", raw_lines = { qtext } }
    end
    if match_list_item(partial) then
      return { kind = "list", raw_lines = { partial } }
    end
    return { kind = "paragraph", raw_lines = { partial } }
  end

  local m = {}

  function m:feed(chunk)
    if not chunk or chunk == "" then return end
    partial = partial .. chunk:gsub("\r\n", "\n"):gsub("\r", "\n")
    while true do
      local nl = partial:find("\n", 1, true)
      if not nl then break end
      local line = partial:sub(1, nl - 1)
      partial = partial:sub(nl + 1)
      process_line(line)
    end
    -- Force-split huge single-line chunks without newlines so open parsing stays O(1).
    while #partial >= max_open_bytes do
      local cut_at = partial:sub(1, max_open_bytes):match(".*()%s") or max_open_bytes
      local head = partial:sub(1, cut_at)
      partial = partial:sub(cut_at + 1)
      process_line(head)
    end
  end

  function m:reset()
    closed_blocks = {}
    open_block = nil
    partial = ""
    had_output = false
  end

  -- Returns and discards lines of closed blocks not yet delivered.
  function m:take_closed()
    if #closed_blocks == 0 then return {} end
    local out = {}
    for i = 1, #closed_blocks do
      if had_output then
        out[#out + 1] = ""
      end
      local b = closed_blocks[i]
      for j = 1, #b.lines do
        out[#out + 1] = b.lines[j]
      end
      had_output = true
    end
    closed_blocks = {}
    return out
  end

  function m:lines()
    local cols = math.max(1, get_cols())
    local blocks = {}
    for i = 1, #closed_blocks do
      local b = closed_blocks[i]
      if b.rendered_cols ~= cols then
        b.lines = render_block(b, cols, th, utf)
        b.rendered_cols = cols
      end
      blocks[#blocks + 1] = b
    end

    local open_index = nil
    local snap = build_open_snapshot()
    if snap then
      local open_rendered = {
        kind = snap.kind,
        lines = render_block(snap, cols, th, utf),
        closed = false,
      }
      blocks[#blocks + 1] = open_rendered
      open_index = #blocks
    end

    return { blocks = blocks, open_index = open_index }
  end

  function m:render()
    local res = self:lines()
    local blocks = res.blocks
    local out = {}
    local closed_count = 0

    for i = 1, #blocks do
      if i > 1 or had_output then
        out[#out + 1] = ""
      end
      local b = blocks[i]
      for j = 1, #b.lines do
        out[#out + 1] = b.lines[j]
      end
      if b.closed then
        closed_count = #out
      end
    end

    if #out > max_lines then
      local omitted = #out - max_lines
      local capped = {}
      for i = 1, max_lines do
        capped[i] = out[i]
      end
      capped[#capped + 1] = th.paint("dim", ("… %d more lines"):format(omitted))
      out = capped
      if closed_count > max_lines then
        closed_count = max_lines + 1
      end
    end

    return out, closed_count
  end

  return m
end

return M
