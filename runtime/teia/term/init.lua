local core = require("teia.core")
local chat_ui = require("teia.term.chat_ui")
local editor = require("teia.term.editor")
local plain = require("teia.term.plain")
local screen = require("teia.term.screen")
local store = require("teia.store")
local util = require("teia.util")

local M = {}

function M.mode(opts)
  opts = opts or {}
  if opts.plain or os.getenv("TEIA_TERM") == "plain" or os.getenv("TERM") == "dumb"
      or not core.isatty(0) or not core.isatty(1) or not core.tty_raw then
    return "plain"
  end
  return "tui"
end

function M.ui(opts)
  opts = opts or {}
  local mode = M.mode(opts)
  if mode == "plain" then return plain.ui(opts) end
  if mode == "tui" then
    local function get_cols() return (core.tty_size and core.tty_size(1)) or 80 end
    local function get_rows()
      if not core.tty_size then return 24 end
      local _, r = core.tty_size(1)
      return r or 24
    end
    local ui_ref
    local modern_console = not util.is_windows or os.getenv("WT_SESSION") ~= nil
    local scr = screen.new({
      cols = get_cols,
      rows = get_rows,
      sync = modern_console,
      paste = modern_console,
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
    return ui_ref
  end
  error("unknown terminal mode: " .. tostring(mode), 0)
end

return M
