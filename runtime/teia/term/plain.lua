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
  function ui.panel(_title, lines)
    for _, line in ipairs(type(lines) == "table" and lines or {}) do info(line) end
  end
  function ui.banner(data)
    data = data or {}
    local parts = { "teia", tostring(data.version or "") }
    if data.model then parts[#parts + 1] = tostring(data.model) end
    if data.effort and data.effort ~= "" then parts[#parts + 1] = tostring(data.effort) end
    if data.cwd then parts[#parts + 1] = tostring(data.cwd) end
    if data.id then
      parts[#parts + 1] = data.resumed and ("resumed #" .. data.id .. " · " .. data.resumed .. " messages") or ("#" .. data.id)
    end
    info(table.concat(parts, " - "))
    if opts.interactive then info("Enter send · Alt+Enter newline · Tab complete · /help") end
  end
  function ui.history(messages)
    if type(messages) ~= "table" or #messages == 0 then return end
    local entries, omitted = require("teia.term.history").build(messages)
    if omitted > 0 then info("... " .. omitted .. " earlier messages") end
    for _, entry in ipairs(entries) do
      if entry.role == "tool" then
        info("tool: " .. (entry.name or "tool") .. (entry.args ~= "" and (" " .. entry.args) or "") .. (entry.text and (" — " .. entry.text) or ""))
      else
        info(entry.role .. ": " .. (entry.text or ""))
      end
    end
  end
  function ui.reset() end
  function ui.text(s)
    s = util.printable(s)
    if s == "" then return end
    io.stdout:write(s)
    io.stdout:flush()
    fresh = s:sub(-1) == "\n"
  end
  function ui.finish() if not fresh then io.stdout:write("\n"); io.stdout:flush(); fresh = true end end
  -- No-op in plain mode since there is no live status bar.
  function ui.reset_usage() end
  function ui.tool(name, args) if name ~= "delegate" then info(("* %s %s"):format(name, util.oneline(args, 100))) end end
  function ui.tool_error(name, msg) info(("! %s: %s"):format(name, util.oneline(msg, 200))) end
  function ui.retry(err, s) info(("! %s; retrying in %.0fs"):format(util.oneline(err, 200), s)) end

  -- Tools run in parallel; questions are asked one at a time.
  local last = future.new()
  last:resolve(true)
  function ui.approve(question, kind, meta)
    if not opts.interactive then return (kind == "edit" and opts.approve_edits == true) or (kind == "cmd" and opts.approve_commands == true) end
    local turn, mine, before = opts.turn(), future.new(), last
    last = mine
    before:wait_done()
    local result = false
    if not turn.cancelled then
      if type(kind) == "table" and kind.form ~= nil then
        info("(answer this in the page)")
        mine:resolve(true)
        return false
      end
      info("")
      if type(kind) == "table" and #kind > 0 then
        io.stderr:write("? ", util.printable(question), "\n")
        for idx, opt in ipairs(kind) do
          io.stderr:write(("  %d. %s\n"):format(idx, util.printable(opt.label or opt.id or "")))
        end
        io.stderr:write(("? [1-%d / n] "):format(#kind))
        local answer = input.read(turn)
        local tok = (answer or ""):lower():match("^%s*(%S*)")
        local n = tonumber(tok)
        if n and n >= 1 and n <= #kind and n == math.floor(n) then
          result = kind[n].id
        end
      else
        local prompt = (meta and meta.limit) and " [y/N/u(nlimited)] " or " [y/N] "
        io.stderr:write("? ", util.printable(question), prompt)
        local answer = input.read(turn)
        local tok = (answer or ""):lower():match("^%s*(%S*)")
        if meta and meta.limit and (tok == "u" or tok == "unlimited") then
          result = "unlimited"
        elseif tok == "y" or tok == "yes" then
          result = true
        end
      end
    end
    mine:resolve(true)
    return result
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
