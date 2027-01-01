local core = require("teia.core")
local future = require("teia.future")
local input = require("teia.term.input")
local util = require("teia.util")

local M = {}

function M.ui(opts)
  opts = opts or {}
  local color = core.isatty(2) and not os.getenv("NO_COLOR")
  local fresh = true -- is the cursor at the start of a line?
  local function info(s)
    if not fresh then io.stdout:write("\n"); fresh = true end
    io.stdout:flush()
    s = util.printable(s)
    io.stderr:write(color and "\27[2m" or "", s, color and "\27[0m" or "", "\n")
  end
  local ui = { info = info, notify = info }
  function ui.text(s)
    s = util.printable(s)
    if s == "" then return end
    io.stdout:write(s)
    io.stdout:flush()
    fresh = s:sub(-1) == "\n"
  end
  function ui.finish() if not fresh then io.stdout:write("\n"); io.stdout:flush(); fresh = true end end
  function ui.tool(name, args) if name ~= "delegate" then info(("* %s %s"):format(name, util.oneline(args, 100))) end end
  function ui.tool_error(name, msg) info(("! %s: %s"):format(name, util.oneline(msg, 200))) end
  function ui.retry(err, s) info(("! %s; retrying in %.0fs"):format(util.oneline(err, 200), s)) end

  -- Tools run in parallel; questions are asked one at a time.
  local last = future.new()
  last:resolve(true)
  function ui.approve(question, kind)
    if not opts.interactive then return (kind == "edit" and opts.approve_edits == true) or (kind == "cmd" and opts.approve_commands == true) end
    local turn, mine, before = opts.turn(), future.new(), last
    last = mine
    before:wait_done()
    local answer
    if not turn.cancelled then
      info("")
      io.stderr:write("? ", util.printable(question), " [y/N] ")
      answer = input.read(turn)
    end
    mine:resolve(true)
    answer = (answer or ""):lower():match("^%s*(%S*)")
    return answer == "y" or answer == "yes"
  end

  function ui.read_line()
    if opts.interactive then io.stdout:write("\n> "); io.stdout:flush() end
    return input.read()
  end

  function ui.close()
    if opts.interactive then io.stdout:write("\n"); io.stdout:flush() end
  end

  return ui
end

return M
