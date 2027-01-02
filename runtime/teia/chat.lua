-- Headless `teia ask` and shared turn plumbing.
local agent = require("teia.agent")
local config = require("teia.config")
local core = require("teia.core")
local effort = require("teia.effort")
local future = require("teia.future")
local policy = require("teia.policy")
local Turn = require("teia.turn")
local tools = require("teia.tools")
local tools_user = require("teia.tools_user")
local util = require("teia.util")

local M = {}

local current -- turn in progress

function M.current()
  return current
end

function M.run_turn(session, input, ui, turn_policy)
  current = Turn.new()
  current.policy = turn_policy
  -- No input means a turn that only delivers finished background workers.
  if input == nil then current.event = true end
  local turn = current
  local ok, text, err = pcall(session.run, session, input or "", turn, ui)
  current = nil
  ui.finish()
  if not ok then error(text, 0) end
  if err then ui.info(err == "cancelled" and "(interrupted)" or "error: " .. err) end
  return text
end

function M.compact(session, ui, focus)
  current = Turn.new()
  local turn = current
  local ok, _, err, before = pcall(session.compact, session, turn, ui, focus)
  current = nil
  ui.finish()
  if not ok then error(_, 0) end
  if err then ui.info(err == "cancelled" and "(interrupted)" or "error: " .. err)
  else ui.info(("compacted %d messages into a summary"):format(before)) end
end

function M.interrupts(on_idle)
  core.on_interrupt(function()
    if not current or current.cancelled then
      return on_idle and on_idle() == true or false -- no turn, or second Ctrl-C: exit unless idle UI handled it
    end
    current:cancel()
    return true
  end)
end

function M.checked_effort(level)
  if not level then error("--effort needs a level", 0) end
  if not effort.valid(level) then error("invalid effort: " .. util.oneline(level, 40), 0) end
  return level
end

local function headless_ui(opts)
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
  function ui.approve(question, kind)
    return (kind == "edit" and opts.approve_edits == true) or (kind == "cmd" and opts.approve_commands == true)
  end
  return ui
end

local function make_json_ui(opts)
  local function emit(ev)
    io.stdout:write(assert(core.json_encode(ev)), "\n")
    io.stdout:flush()
  end
  local ui = {
    emit = emit,
    info = function() end,
    notify = function() end,
    text = function() end,
    finish = function() end,
  }
  function ui.retry(err, s)
    local wait = tonumber(s)
    if not wait or wait ~= wait or math.abs(wait) == math.huge or wait < 0 then wait = 0 end
    emit({ type = "retry", error = util.utf8(util.oneline(err, 200)), wait = wait })
  end
  function ui.tool(name, args)
    emit({ type = "tool", name = util.utf8(tostring(name or "")), args = util.utf8(tostring(args or "")) })
  end
  function ui.tool_error(name, msg)
    emit({ type = "tool_error", name = util.utf8(tostring(name or "")), error = util.utf8(tostring(msg or "")) })
  end
  function ui.used(totals, context) emit({ type = "usage", usage = totals, context = context }) end
  function ui.approve(question, kind, info)
    if (kind == "edit" and opts.approve_edits) or (kind == "cmd" and opts.approve_commands) then return true end
    return opts.ask ~= nil and opts.ask(question, kind, info) or false
  end
  return ui
end

-- `teia ask --json --approvals`: whoever started it answers the questions. Standard input has one JSON
-- object for each line: { prompt } first, then { id, allow, unlimited }. At its end nobody answers.
local function start_approvals()
  local prompt, open, seq, closed = future.new(), {}, 0, false
  local function receive(line)
    local msg = core.json_decode(line)
    if type(msg) ~= "table" then return end
    if type(msg.prompt) == "string" then return prompt:resolve(msg.prompt) end
    local f = open[msg.id]
    if f then f:resolve(msg.allow == true and (msg.unlimited == true and "unlimited" or true)) end
  end
  local feed = util.line_splitter(receive)
  core.stdin(function(s)
    if s then return feed(s) end
    closed = true
    prompt:resolve("")
    for _, f in pairs(open) do f:resolve(false) end
  end)
  local function ask(question, kind, info)
    if closed then return false end
    seq = seq + 1
    local id, f = seq, future.new()
    open[id] = f
    io.stdout:write(assert(core.json_encode({ type = "approval", id = id, kind = kind, question = util.utf8(question),
      limit = info and info.limit or nil })), "\n")
    io.stdout:flush()
    local off = current and current:on_cancel(function() f:resolve(false) end)
    f:wait_done()
    if off then off() end
    open[id] = nil
    return f.value
  end
  prompt:wait_done()
  return prompt.value, ask
end

-- Exits with 0 if there was an answer. With no terminal to ask on, edits require --edit or --commands.
function M.ask(args)
  local words, approve_edits, approve_commands, read_only, code_mode, ref, use_stdin, json_mode, resume_id = {}, false, false, false, false, nil, false, false, nil
  local level, approvals, max_steps, ask, explicit_groups
  local i = 2
  while args[i] do
    if args[i] == "--edit" then approve_edits = true
    elseif args[i] == "--commands" then approve_edits = true; approve_commands = true
    elseif args[i] == "--read-only" then read_only = true
    elseif args[i] == "--code-mode" then code_mode = true
    elseif args[i] == "--groups" then
      i = i + 1
      local raw = args[i] or error("--groups needs a comma-separated list of tool groups", 0)
      explicit_groups = tools.parse_groups(raw) or error("--groups needs a comma-separated list of tool groups", 0)
      tools.choose(explicit_groups)
    elseif args[i] == "--stdin" then use_stdin = true
    elseif args[i] == "--json" then json_mode = true
    elseif args[i] == "--approvals" then approvals = true
    elseif args[i] == "--max-steps" then
      i = i + 1
      max_steps = tonumber(args[i])
      if not max_steps or not (max_steps >= 0 and max_steps <= 1000) or max_steps % 1 ~= 0 then
        error("--max-steps needs an integer between 0 (no limit) and 1000", 0)
      end
    elseif args[i] == "--session" then
      i = i + 1
      local raw = args[i] or error("--session needs a conversation id", 0)
      resume_id = tonumber(raw)
      if not resume_id or resume_id < 1 or resume_id ~= math.floor(resume_id) then
        error("invalid --session id: " .. tostring(raw), 0)
      end
    elseif args[i] == "-m" then i = i + 1; ref = args[i] or error("-m needs provider/model", 0)
    elseif args[i] == "--effort" then i = i + 1; level = M.checked_effort(args[i])
    else words[#words + 1] = args[i] end
    i = i + 1
  end
  if read_only and approve_commands then error("--read-only and --commands cannot be used together", 0) end
  if read_only and approve_edits then error("--read-only and --edit cannot be used together", 0) end
  if approvals and not json_mode then error("--approvals needs --json", 0) end
  local prompt
  if approvals then prompt, ask = start_approvals()
  else prompt = use_stdin and (io.stdin:read("*a") or "") or table.concat(words, " ") end
  if approvals or use_stdin then prompt = prompt:match("^%s*(.-)%s*$") end
  if prompt == "" then error("usage: teia ask [-m provider/model] [--effort level] [--edit | --commands | --read-only] [--code-mode] [--groups <g1,g2,...>] [--stdin] [--session <id>] [--max-steps n] [--json [--approvals]] \"question\"", 0) end
  local ui = json_mode
    and make_json_ui({ approve_edits = approve_edits, approve_commands = approve_commands, ask = ask })
    or headless_ui({ approve_edits = approve_edits, approve_commands = approve_commands })
  if not read_only then tools_user.load_all(function(s) ui.info("! " .. s) end) end
  local provider = config.model(ref)
  provider.effort = level
  local tool_groups = explicit_groups
    or (code_mode and { "lua" })
    or (read_only and { "search" })
    or (approve_edits and { "search", "code" })
    or nil
  local session = agent.new({
    provider = provider,
    cwd = core.cwd(),
    resume = resume_id,
    max_steps = max_steps,
    tool_groups = tool_groups,
    persist_tool_groups = not read_only and (explicit_groups ~= nil or code_mode or not approve_edits),
  })
  local turn_policy = read_only and policy.READ_ONLY or nil
  M.interrupts()
  if json_mode then
    ui.emit({ type = "init", session_id = tostring(session.chat_id), model = provider.ref,
      effort = effort.resolve("aranha", require("teia.agents.aranha"), provider.ref, provider.effort) or "" })
    current = Turn.new()
    current.policy = turn_policy
    local turn = current
    local call_ok, text, err = pcall(session.run, session, prompt, turn, ui)
    current = nil
    local ok = call_ok and text ~= nil
    if not call_ok then err = tostring(text); text = nil end
    ui.emit({
      type = "result",
      ok = ok,
      text = util.utf8(text or ""),
      error = err ~= nil and util.utf8(tostring(err)) or nil,
      session_id = tostring(session.chat_id),
      model = session.provider and session.provider.ref or provider.ref,
      usage = session.totals or session.usage,
    })
    return ok and 0 or 1
  end
  return M.run_turn(session, prompt, ui, turn_policy) and 0 or 1
end

return M
