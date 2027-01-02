local core = require("teia.core")
local chat_ui = require("teia.term.chat_ui")
local editor = require("teia.term.editor")
local full = require("teia.term.full")
local plain = require("teia.term.plain")
local screen = require("teia.term.screen")
local store = require("teia.store")
local util = require("teia.util")

local M = {}

local function utf_ok()
  local locale = (os.getenv("LC_ALL") or os.getenv("LC_CTYPE") or os.getenv("LANG") or ""):upper()
  return locale:find("UTF", 1, true) ~= nil or (util.is_windows and os.getenv("WT_SESSION") ~= nil)
end

function M.mode(opts)
  opts = opts or {}
  if opts.plain or os.getenv("TEIA_TERM") == "plain" or os.getenv("TERM") == "dumb"
      or not core.isatty(0) or not core.isatty(1) or not core.tty_raw then
    return "plain"
  end
  if core.tty_info then
    local info = core.tty_info()
    if not info.console or not info.vt_out then
      return "plain"
    end
  end
  return "tui"
end

function M.ui(opts)
  opts = opts or {}
  local mode = M.mode(opts)
  if mode == "plain" then
    local fallback = plain.ui(opts)
    -- Warn once when falling back due to missing VT output on a real console, not explicit plain flags.
    if not opts.plain and os.getenv("TEIA_TERM") ~= "plain" and os.getenv("TERM") ~= "dumb"
        and core.isatty(0) and core.isatty(1) and core.tty_info then
      local info = core.tty_info()
      if info.console and not info.vt_out then
        fallback.info("! this console does not support VT sequences; using plain output")
      end
    end
    return fallback
  end
  if mode == "tui" then
    local function get_cols() return (core.tty_size and core.tty_size(1)) or 80 end
    local function get_rows()
      if not core.tty_size then return 24 end
      local _, r = core.tty_size(1)
      return r or 24
    end
    local ui_ref
    local info = core.tty_info and core.tty_info() or nil
    -- Windows Terminal supports synchronized output (DEC 2026) and bracketed paste;
    -- legacy conhost may lack them depending on Windows version.
    local modern_console = not util.is_windows or (info and info.wt) or os.getenv("WT_SESSION") ~= nil
    local full_requested = opts.fullscreen or os.getenv("TEIA_TERM") == "fullscreen"
      or os.getenv("TEIA_FULLSCREEN") == "1" or os.getenv("TEIA_FULLSCREEN") == "true"
    local use_full = full_requested and modern_console
    local make_screen = use_full and full.new or screen.new
    local scr = make_screen({
      cols = get_cols,
      rows = get_rows,
      sync = modern_console,
      -- Bracketed paste requires VT input (ESC[200~ / ESC[201~) from the console.
      paste = modern_console and (info == nil or info.vt_in ~= false),
      dim = function(s) return s end,
      utf = utf_ok(),
      paint = function() return ui_ref and ui_ref._paint() or {} end,
    })
    -- Persistent prompt history lives in SQLite; fall back to an empty session history if unavailable.
    local ok_hist, hist = pcall(store.input_history, 500)
    if not ok_hist or type(hist) ~= "table" then hist = {} end
    local ed = editor.new({
      screen = scr,
      cols = get_cols,
      rows = get_rows,
      history = hist,
      on_submit = function(line) pcall(store.add_input_history, line) end,
      hint = function() return ui_ref and ui_ref._hint and ui_ref._hint() or "" end,
      status = function(c) return ui_ref and ui_ref._status(c) or "" end,
    })
    if not ed:open() then
      local fallback = plain.ui(opts)
      fallback.info("! raw mode unavailable; using plain mode")
      return fallback
    end
    ui_ref = chat_ui.ui({
      screen = scr,
      editor = ed,
      cols = get_cols,
      rows = get_rows,
      session = opts.session,
      provider = opts.provider,
      turn = opts.turn,
      interactive = opts.interactive,
      approve_edits = opts.approve_edits,
      approve_commands = opts.approve_commands,
    })
    if full_requested and not modern_console and opts.fullscreen then
      ui_ref.info("! this console cannot draw a full-screen UI; staying inline")
    end
    return ui_ref
  end
  error("unknown terminal mode: " .. tostring(mode), 0)
end

return M
