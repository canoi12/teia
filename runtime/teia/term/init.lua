local core = require("teia.core")
local plain = require("teia.term.plain")

local M = {}

function M.mode(opts)
  opts = opts or {}
  if opts.plain or os.getenv("TEIA_TERM") == "plain" or os.getenv("TERM") == "dumb"
      or not core.isatty(0) or not core.isatty(1) then
    return "plain"
  end
  -- "tui" will be selected here once core.tty_raw is available.
  return "plain"
end

function M.ui(opts)
  -- A future "tui" mode picks its own ui here.
  local mode = M.mode(opts)
  if mode == "plain" then return plain.ui(opts) end
  error("unknown terminal mode: " .. tostring(mode), 0)
end

return M
