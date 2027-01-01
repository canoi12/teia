-- Interactive terminal REPL for `teia chat`.
local agent = require("teia.agent")
local chat = require("teia.chat")
local config = require("teia.config")
local context = require("teia.context")
local core = require("teia.core")
local effort = require("teia.effort")
local store = require("teia.store")
local input = require("teia.term.input")
local term = require("teia.term.init")
local tools_user = require("teia.tools_user")

local M = {}

local HELP = [[
/clear                    start a new conversation
/compact [focus]          summarize the conversation to free context
/model [provider/model]   show or change the model
/effort [level]           show or change the reasoning effort ("default" undoes it)
/usage                    show token and cache usage
/quit                     exit (or Ctrl-D)
Ctrl-C interrupts the turn; outside a turn, it exits.]]

function M.main(args)
  local resume, ref, level, code_mode, plain_mode = false, nil, nil, false, false
  local i = 2
  while args[i] do
    if args[i] == "-c" or args[i] == "--continue" then resume = true
    elseif args[i] == "--code-mode" then code_mode = true
    elseif args[i] == "--plain" then plain_mode = true
    elseif args[i] == "-m" then i = i + 1; ref = args[i] or error("-m needs provider/model", 0)
    elseif args[i] == "--effort" then i = i + 1; level = chat.checked_effort(args[i])
    else error("unknown option: " .. args[i], 0) end
    i = i + 1
  end
  local cwd = core.cwd()
  local tty = core.isatty(0)
  local ui = term.ui({ interactive = tty, plain = plain_mode, turn = chat.current })
  local prev, used
  if resume then prev, used = store.last_chat(cwd) end
  -- A resumed conversation stays on its model, if that still exists.
  local provider
  local base = os.getenv("TEIA_BASE_URL") or os.getenv("MICO_BASE_URL")
  if used and not ref and (not base or base == "") then
    local ok, p = pcall(config.model, used)
    if ok then provider = p else ui.info("! " .. tostring(p) .. "; using the default model") end
  end
  provider = provider or config.model(ref)
  provider.effort = level
  if resume and not prev then ui.info("no previous conversation in this directory; starting a new one") end
  tools_user.load_all(function(s) ui.info("! " .. s) end)
  local session = agent.new({ provider = provider, cwd = cwd, resume = prev,
    tool_groups = code_mode and { "lua" } or nil })
  chat.interrupts()
  ui.info(("teia %s - %s - %s%s"):format(core.version, provider.ref, cwd,
    prev and (" - resuming (%d messages)"):format(#session.messages) or ""))
  if tty then ui.info("/help lists the commands") end
  while true do
    if tty then io.stdout:write("\n> "); io.stdout:flush() end
    local line = input.read()
    if not line then break end
    local cmd, rest = line:match("^/(%S*)%s*(.-)%s*$")
    if not cmd then
      if line:match("%S") then chat.run_turn(session, line, ui) end
    elseif cmd == "quit" or cmd == "exit" then break
    elseif cmd == "clear" then
      session = agent.new({ provider = provider, cwd = cwd,
        tool_groups = code_mode and { "lua" } or nil })
      ui.info("new conversation")
    elseif cmd == "compact" then
      chat.compact(session, ui, rest ~= "" and rest or nil)
    elseif cmd == "usage" then
      local u, t = session.usage, session.totals
      local window = context.cached(provider)
      if window then ui.info(("context window: %d tokens"):format(window)) end
      local groups = session.used_groups or session.tool_groups
      if groups and groups[1] ~= "all" then ui.info("tools: " .. table.concat(groups, ", ")) end
      if not u or not u.input then
        ui.info("no usage data yet")
      else
        local parts = { ("context: %d input"):format(u.input) }
        if u.output then parts[#parts + 1] = ("%d output"):format(u.output) end
        if u.cache_hit then
          local pct = u.input > 0 and math.floor(u.cache_hit * 100 / u.input + 0.5) or 0
          parts[#parts + 1] = ("cache hit: %d (%d%%)"):format(u.cache_hit, pct)
          local miss = u.cache_miss or math.max(0, u.input - u.cache_hit)
          parts[#parts + 1] = ("cache miss: %d"):format(miss)
        elseif u.cache_miss then
          parts[#parts + 1] = ("cache miss: %d"):format(u.cache_miss)
        end
        if u.reasoning and u.reasoning > 0 then
          parts[#parts + 1] = ("reasoning: %d"):format(u.reasoning)
        end
        ui.info(table.concat(parts, " | "))
        if t and t.input > 0 then
          local tp = { ("session total: %d input"):format(t.input), ("%d output"):format(t.output) }
          if t.cache_hit > 0 then
            local pct = math.floor(t.cache_hit * 100 / t.input + 0.5)
            tp[#tp + 1] = ("cache hit: %d (%d%%)"):format(t.cache_hit, pct)
          end
          ui.info(table.concat(tp, " | "))
        end
      end
    elseif cmd == "model" then
      if rest ~= "" then
        local ok, p = pcall(config.model, rest)
        if ok then p.effort = provider.effort; provider = p; session:set_provider(p) else ui.info("error: " .. tostring(p)) end
      end
      ui.info("model: " .. provider.ref)
    elseif cmd == "effort" then
      if rest ~= "" then
        if rest == "default" then provider.effort = nil
        elseif effort.valid(rest) then provider.effort = rest
        else ui.info("error: invalid effort") end
      end
      local now = effort.resolve("aranha", require("teia.agents.aranha"), provider.ref, provider.effort)
      ui.info("effort: " .. (now or "default of the model"))
    else ui.info(HELP) end
  end
  if tty then io.stdout:write("\n") end
end

return M
