-- Interactive terminal REPL for `teia chat`.
local agent = require("teia.agent")
local chat = require("teia.chat")
local commands = require("teia.commands")
local config = require("teia.config")
local context = require("teia.context")
local core = require("teia.core")
local effort = require("teia.effort")
local events = require("teia.events")
local sessions = require("teia.term.sessions")
local store = require("teia.store")
local term = require("teia.term.init")
local tools = require("teia.tools")
local tools_user = require("teia.tools_user")
local util = require("teia.util")
local width = require("teia.term.width")

local M = {}

local MAX_HELP_CMDS = 20

local HELP_ROWS = {
  { "/clear", "start a new conversation" },
  { "/compact [focus]", "summarize the conversation to free context" },
  { "/model [provider/model]", "show or change the model" },
  { "/effort [level]", 'show or change the reasoning effort ("default" undoes it)' },
  { "/usage", "show token and cache usage" },
  { "/sessions [all|<id>]", "list and open earlier conversations" },
  { "/workers", "show the workers of this conversation" },
  { "/help", "show this help" },
  { "/quit", "exit (or Ctrl-D)" },
  { "Up / Down", "move within a multi-line draft, or browse history at edges" },
  { "Ctrl-Left / Right", "move by word (also Alt-Left / Right, Alt-B / F)" },
  { "Alt-Backspace", "delete the previous word" },
  { "Tab / Shift-Tab", "complete or cycle /commands, skills, and tools" },
  { "Ctrl-R", "expand or collapse reasoning" },
  { "Ctrl-L", "clear the screen" },
  { "PageUp / PageDown", "scroll the transcript (full-screen mode)" },
}

local INTERNAL_COMPLETIONS = {
  { name = "/clear", description = "start a new conversation" },
  { name = "/compact", description = "summarize the conversation to free context" },
  { name = "/model", description = "show or change the model" },
  { name = "/effort", description = "show or change the reasoning effort" },
  { name = "/usage", description = "show token and cache usage" },
  { name = "/sessions", description = "list and open earlier conversations" },
  { name = "/workers", description = "show the workers of this conversation" },
  { name = "/help", description = "show this help" },
  { name = "/quit", description = "exit (or Ctrl-D)" },
  { name = "/exit", description = "exit (or Ctrl-D)" },
}

local function format_aligned(rows, col_w)
  local out = {}
  for _, row in ipairs(rows) do
    local pad = string.rep(" ", math.max(2, col_w - width.width(row[1]) + 2))
    out[#out + 1] = row[1] .. pad .. row[2]
  end
  return out
end

local function render_help(ctx)
  local cmds = commands.list(ctx)
  local show = math.min(#cmds, MAX_HELP_CMDS)
  local col_w = 0
  for _, row in ipairs(HELP_ROWS) do
    local w = width.width(row[1])
    if w > col_w then col_w = w end
  end
  local cmd_rows = {}
  for i = 1, show do
    local name = "/" .. cmds[i].name
    local w = width.width(name)
    if w > col_w then col_w = w end
    cmd_rows[#cmd_rows + 1] = { name, util.oneline(cmds[i].description or "", 60) }
  end
  local lines = format_aligned(HELP_ROWS, col_w)
  lines[#lines + 1] = "Ctrl-C interrupts the turn or clears a draft; a second press exits."
  if #cmd_rows > 0 then
    lines[#lines + 1] = ""
    lines[#lines + 1] = "Skills & tools:"
    for _, l in ipairs(format_aligned(cmd_rows, col_w)) do
      lines[#lines + 1] = l
    end
    if #cmds > show then
      lines[#lines + 1] = "..."
    end
  end
  return table.concat(lines, "\n")
end

local function model_items(providers, current_ref)
  local out, seen = {}, {}
  for _, p in ipairs(providers or {}) do
    if type(p.model) == "string" and p.model ~= "" then
      local ref = p.name .. "/" .. p.model
      if not seen[ref] then
        seen[ref] = true
        out[#out + 1] = {
          ref = ref,
          description = type(p.description) == "string" and p.description or nil,
          current = ref == current_ref,
        }
      end
    end
  end
  if current_ref and current_ref ~= "" and not seen[current_ref] then
    out[#out + 1] = { ref = current_ref, current = true }
  end
  return out
end

local STANDARD_EFFORTS = { "none", "minimal", "low", "medium", "high", "xhigh", "max" }

local function effort_items(current_effort)
  local list = {}
  for _, l in ipairs(STANDARD_EFFORTS) do list[#list + 1] = l end
  if current_effort and current_effort ~= "" then list[#list + 1] = current_effort end
  local out = { { level = "default", current = (current_effort == nil or current_effort == "") } }
  for _, l in ipairs(effort.levels(list)) do
    out[#out + 1] = { level = l, current = (l == current_effort) }
  end
  return out
end

M._model_items = model_items
M._effort_items = effort_items

local function load_session(id)
  local saved = store.chat(id)
  if not saved then return nil, ("no conversation #%d"):format(id) end
  if saved.bot then return nil, ("#%d is a conversation of a bot"):format(id) end
  if saved.engine and saved.engine ~= "" then
    return nil, ("#%d is a direct conversation of another agent"):format(id)
  end
  if not core.stat(saved.cwd) then
    return nil, ("the directory of #%d does not exist: %s"):format(id, saved.cwd)
  end
  return saved
end

function M.main(args)
  local resume, session_arg, ref, level, code_mode, plain_mode, fullscreen = false, nil, nil, nil, false, false, false
  local i = 2
  while args[i] do
    if args[i] == "-c" or args[i] == "--continue" then resume = true
    elseif args[i] == "--session" or args[i] == "-s" then
      i = i + 1
      session_arg = sessions.validate(args[i]) or error("--session needs a conversation id", 0)
    elseif args[i] == "--code-mode" then code_mode = true
    elseif args[i] == "--plain" then plain_mode = true
    elseif args[i] == "--fullscreen" then fullscreen = true
    elseif args[i] == "-m" then i = i + 1; ref = args[i] or error("-m needs provider/model", 0)
    elseif args[i] == "--effort" then i = i + 1; level = chat.checked_effort(args[i])
    else error("unknown option: " .. args[i], 0) end
    i = i + 1
  end
  local cwd = core.cwd()
  local prev, used
  -- --session wins over -c; validate before opening raw terminal mode.
  if session_arg then
    local saved, err = load_session(session_arg)
    if not saved then error(err, 0) end
    prev, used, cwd = saved.id, saved.model, saved.cwd
  elseif resume then
    prev, used = store.last_chat(cwd)
  end
  local tty = core.isatty(0)
  local session, provider
  local ui = term.ui({
    interactive = tty,
    plain = plain_mode,
    fullscreen = fullscreen,
    turn = chat.current,
    session = function() return session end,
    provider = function() return provider end,
  })
  -- A resumed conversation stays on its model, if that still exists.
  local base = os.getenv("TEIA_BASE_URL") or os.getenv("MICO_BASE_URL")
  if used and not ref and (not base or base == "") then
    local ok, p = pcall(config.model, used)
    if ok then provider = p else ui.info("! " .. tostring(p) .. "; using the default model") end
  end
  provider = provider or config.model(ref)
  provider.effort = level
  if resume and not session_arg and not prev then ui.info("no previous conversation in this directory; starting a new one") end
  tools_user.load_all(function(s) ui.info("! " .. s) end)
  session = agent.new({ provider = provider, cwd = cwd, resume = prev,
    tool_groups = code_mode and { "lua" } or nil })
  local unwatch
  local function watch_session()
    if unwatch then unwatch(); unwatch = nil end
    if not ui.wake_event or not session or not session.chat_id then return end
    unwatch = events.watch(session.chat_id, function(ev)
      if ev.kind == "task" or ev.kind == "notice" then
        ui.notify(ev.text)
      end
      if ev.kind == "task" then
        ui.wake_event()
      end
    end)
  end
  watch_session()
  local function slash_ctx()
    local groups = session and (session.used_groups or session.tool_groups)
    local allowed = groups and tools.choose(groups) or nil
    return { bot = session and session.bot or nil, allowed_tools = allowed, policy = nil }
  end
  local comp_cache_key, comp_cache_list
  local function all_completions()
    local groups = session and (session.used_groups or session.tool_groups)
    local key = (provider and provider.ref or "") .. "|" .. (groups and table.concat(groups, ",") or "all")
    if comp_cache_key == key and comp_cache_list then return comp_cache_list end
    local out, seen = {}, {}
    for _, item in ipairs(INTERNAL_COMPLETIONS) do
      seen[item.name] = true
      out[#out + 1] = item
    end
    for _, item in ipairs(commands.list(slash_ctx())) do
      local name = "/" .. item.name
      if not seen[name] then
        seen[name] = true
        out[#out + 1] = { name = name, description = item.description or "" }
      end
    end
    comp_cache_key, comp_cache_list = key, out
    return out
  end
  if ui.set_completions then
    ui.set_completions(function(prefix)
      local out = {}
      for _, item in ipairs(all_completions()) do
        if item.name:sub(1, #prefix) == prefix then
          out[#out + 1] = item
        end
      end
      return out
    end)
  end
  chat.interrupts(function()
    if ui.close_modal and ui.close_modal() then return true end
    return ui.clear_draft and ui.clear_draft() or false
  end)
  local function show_banner(resumed)
    local info = { version = core.version, model = provider.ref, effort = provider.effort,
      cwd = cwd, id = session.chat_id, resumed = resumed }
    if ui.banner then
      ui.banner(info)
    else
      ui.info(("teia %s - %s - %s%s"):format(core.version, provider.ref, cwd,
        resumed and (" - resuming (%d messages)"):format(resumed) or ""))
      if tty then ui.info("/help lists the commands") end
    end
  end
  show_banner(prev and #session.messages or nil)
  if prev and #session.messages > 0 and ui.history then ui.history(session.messages) end
  local function switch_session(id)
    local saved, err = load_session(id)
    if not saved then ui.info(err); return end
    cwd = saved.cwd
    if saved.model and saved.model ~= "" and (not base or base == "") then
      local ok_m, p = pcall(config.model, saved.model)
      if ok_m then
        p.effort = provider.effort
        provider = p
      else
        ui.info("! " .. tostring(p) .. "; keeping " .. provider.ref)
      end
    end
    session = agent.new({ provider = provider, cwd = cwd, resume = id,
      tool_groups = code_mode and { "lua" } or nil })
    watch_session()
    if ui.reset then ui.reset() end
    if ui.reset_usage then ui.reset_usage() end
    comp_cache_key = nil
    if ui.refresh_git then ui.refresh_git() end
    show_banner(nil)
    if ui.history then ui.history(session.messages) end
  end
  local function handle_line(line)
    local cmd, rest = line:match("^/(%S*)%s*(.-)%s*$")
    if not cmd then
      if line:match("%S") then chat.run_turn(session, line, ui) end
    elseif cmd == "quit" or cmd == "exit" then return "quit"
    elseif cmd == "clear" then
      session = agent.new({ provider = provider, cwd = cwd,
        tool_groups = code_mode and { "lua" } or nil })
      watch_session()
      if ui.reset then ui.reset() end
      if ui.reset_usage then ui.reset_usage() end
      comp_cache_key = nil
      show_banner(nil)
    elseif cmd == "compact" then
      chat.compact(session, ui, rest ~= "" and rest or nil)
      if ui.reset_usage then ui.reset_usage() end
    elseif cmd == "usage" then
      local u, t = session.usage, session.totals
      local lines = {}
      local window = context.cached(provider)
      if window then lines[#lines + 1] = ("context window: %d tokens"):format(window) end
      local groups = session.used_groups or session.tool_groups
      if groups and groups[1] ~= "all" then lines[#lines + 1] = "tools: " .. table.concat(groups, ", ") end
      if not u or not u.input then
        lines[#lines + 1] = "no usage data yet"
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
        lines[#lines + 1] = table.concat(parts, " | ")
        if t and t.input > 0 then
          local tp = { ("session total: %d input"):format(t.input), ("%d output"):format(t.output) }
          if t.cache_hit > 0 then
            local pct = math.floor(t.cache_hit * 100 / t.input + 0.5)
            tp[#tp + 1] = ("cache hit: %d (%d%%)"):format(t.cache_hit, pct)
          end
          lines[#lines + 1] = table.concat(tp, " | ")
        end
      end
      if ui.panel then
        ui.panel("Usage", lines)
      else
        for _, l in ipairs(lines) do ui.info(l) end
      end
    elseif cmd == "model" then
      if rest ~= "" then
        local ok_m, p = pcall(config.model, rest)
        if ok_m then p.effort = provider.effort; provider = p; session:set_provider(p); comp_cache_key = nil else ui.info("error: " .. tostring(p)) end
        ui.info("model: " .. provider.ref)
      else
        local items = model_items(config.providers(), provider.ref)
        local chosen, ok_modal
        if ui.select then
          chosen, ok_modal = ui.select("Model", items, function(list, sel, th, is_utf)
            local out = {}
            for idx, item in ipairs(list) do
              local cur = item.current and "* " or "  "
              local label = cur .. item.ref
              if item.description and item.description ~= "" then
                label = label .. "  " .. util.oneline(item.description, 40)
              end
              if idx == sel then
                local mark = is_utf and "❯ " or "> "
                out[#out + 1] = th.paint("key", mark .. label)
              else
                out[#out + 1] = "  " .. label
              end
            end
            return out
          end)
        end
        if not ok_modal then
          for _, item in ipairs(items) do
            ui.info((item.current and "* " or "  ") .. item.ref)
          end
          ui.info("use /model <provider/model>")
        elseif chosen then
          local ok_m, p = pcall(config.model, chosen.ref)
          if ok_m then
            p.effort = provider.effort
            provider = p
            session:set_provider(p)
            comp_cache_key = nil
          else
            ui.info("error: " .. tostring(p))
          end
        end
      end
    elseif cmd == "effort" then
      if rest ~= "" then
        if rest == "default" then provider.effort = nil
        elseif effort.valid(rest) then provider.effort = rest
        else ui.info("error: invalid effort") end
        local now = effort.resolve("aranha", require("teia.agents.aranha"), provider.ref, provider.effort)
        ui.info("effort: " .. (now or "default of the model"))
      else
        local items = effort_items(provider.effort)
        local chosen, ok_modal
        if ui.select then
          chosen, ok_modal = ui.select("Effort", items, function(list, sel, th, is_utf)
            local out = {}
            for idx, item in ipairs(list) do
              local cur = item.current and "* " or "  "
              local label = cur .. item.level
              if idx == sel then
                local mark = is_utf and "❯ " or "> "
                out[#out + 1] = th.paint("key", mark .. label)
              else
                out[#out + 1] = "  " .. label
              end
            end
            return out
          end)
        end
        if not ok_modal then
          local now = effort.resolve("aranha", require("teia.agents.aranha"), provider.ref, provider.effort)
          ui.info("effort: " .. (now or "default of the model"))
        elseif chosen then
          if chosen.level == "default" then provider.effort = nil
          elseif effort.valid(chosen.level) then provider.effort = chosen.level end
        end
      end
    elseif cmd == "sessions" then
      if rest == "" or rest == "all" then
        local filter_cwd = (rest == "all") and nil or cwd
        local rows = sessions.rows(filter_cwd, 50)
        if #rows == 0 then
          ui.info(filter_cwd and "no conversations here" or "no conversations yet")
        else
          local chosen, ok_modal
          if ui.select then
            chosen, ok_modal = ui.select("Conversations", rows, function(items, sel, th, is_utf)
              local out = {}
              for idx, row in ipairs(items) do
                local line = sessions.line(row, is_utf)
                if idx == sel then
                  local mark = is_utf and "❯ " or "> "
                  out[#out + 1] = th.paint("key", mark .. line)
                else
                  out[#out + 1] = "  " .. line
                end
              end
              return out
            end)
          end
          if not ok_modal then
            for _, row in ipairs(rows) do
              ui.info(sessions.line(row))
            end
            ui.info("use /sessions <id> to open one")
          elseif chosen then
            switch_session(chosen.id)
          end
        end
      else
        local id = sessions.validate(rest)
        if not id then
          ui.info("error: /sessions takes all or a conversation id")
        else
          switch_session(id)
        end
      end
    elseif cmd == "workers" then
      if ui.workers then
        ui.workers()
      else
        local workers = require("teia.term.workers")
        local rows = workers.recent(20, { chat_id = session.chat_id, cwd = cwd })
        if #rows == 0 then
          ui.info("no workers")
        else
          for _, row in ipairs(rows) do
            ui.info(workers.line(row, false))
          end
        end
      end
    elseif cmd == "help" then
      if ui.help then ui.help(render_help(slash_ctx())) else ui.info(render_help(slash_ctx())) end
    else
      local is_command = false
      if cmd ~= "" then
        for _, item in ipairs(commands.list(slash_ctx())) do
          if item.name == cmd then is_command = true; break end
        end
      end
      if is_command then
        chat.run_turn(session, line, ui)
      else
        if cmd ~= "" then ui.info("unknown command /" .. cmd) end
        if ui.help then ui.help(render_help(slash_ctx())) else ui.info(render_help(slash_ctx())) end
      end
    end
  end
  local ok, err = xpcall(function()
    while true do
      local line, wake = ui.read_line()
      if wake == "event" then
        chat.run_turn(session, nil, ui)
      else
        if not line then break end
        if handle_line(line) == "quit" then break end
      end
    end
  end, function(e) return e end)
  if unwatch then unwatch(); unwatch = nil end
  ui.close()
  if not ok then error(err, 0) end
end

return M
