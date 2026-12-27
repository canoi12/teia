-- Pi: pi --mode json (headless) and pi --mode rpc (interactive approvals in `teia ui`)
local core = require("teia.core")
local effort = require("teia.effort")
local exec = require("teia.exec")
local files = require("teia.files")
local util = require("teia.util")

local MAX_QUESTION = 8000
local EDIT_TOOLS = { edit = true, write = true }
local CMD_TOOLS = { bash = true, powershell = true }
local READ_TOOLS = { read = true, grep = true, find = true, ls = true }
local IGNORE_UI_METHODS = {
  notify = true,
  setStatus = true,
  setWidget = true,
  setTitle = true,
  set_editor_text = true,
}

local function non_empty(v)
  return type(v) == "string" and v ~= "" and v or nil
end

local function tool_kind(name)
  local low = (name or ""):lower()
  if EDIT_TOOLS[low] then return "edit" end
  if CMD_TOOLS[low] then return "cmd" end
  if READ_TOOLS[low] then return "read" end
  return "tool"
end

local function cap_text(text)
  return util.cap_question(text, MAX_QUESTION)
end

local function question_text(inp)
  local rest, out = {}, {}
  for k, v in pairs(inp) do rest[k] = v end
  local function take(k, before)
    local v = non_empty(inp[k])
    if not v then return end
    rest[k] = nil
    out[#out + 1] = (before or "") .. v
  end
  take("command"); take("path"); take("file_path"); take("url")
  take("oldText", "--- old\n"); take("newText", "+++ new\n")
  take("old_string", "--- old\n"); take("new_string", "+++ new\n")
  take("content")
  if next(rest) ~= nil then out[#out + 1] = core.json_encode(rest) end
  return cap_text(table.concat(out, "\n"))
end

local approvals = {}

function approvals.read(line)
  if not line:find('"extension_ui_request"', 1, true)
    and not line:find('"agent_settled"', 1, true)
    and not line:find('"response"', 1, true) then
    return nil
  end
  local ev = core.json_decode(line)
  if type(ev) ~= "table" then return nil end
  if ev.type == "agent_settled" then return { finished = true } end
  if ev.type == "response" and ev.command == "prompt"
    and (ev.success == false or (type(ev.data) == "table" and ev.data.disposition == "handled")) then
    return { finished = true }
  end
  if ev.type ~= "extension_ui_request" then return nil end
  if IGNORE_UI_METHODS[ev.method] then return nil end
  local id = non_empty(ev.id)
  if not id then return nil end
  if ev.method == "confirm" then
    local name = non_empty(ev.title) or "tool"
    local input_tbl, text = {}, ""
    if type(ev.message) == "string" and ev.message ~= "" then
      local decoded = ev.message:match("^%s*{") and core.json_decode(ev.message) or nil
      if type(decoded) == "table" then
        input_tbl = decoded
        text = question_text(input_tbl)
      else
        text = cap_text(util.utf8(ev.message))
      end
    end
    return {
      id = id,
      method = "confirm",
      name = name,
      kind = tool_kind(name),
      input = input_tbl,
      text = text,
    }
  elseif ev.method == "select" or ev.method == "input" or ev.method == "editor" then
    return {
      id = id,
      method = ev.method,
      unsupported = true,
      refuse = "not supported by teia",
    }
  end
  return nil
end

function approvals.answer(req, allow, _why)
  if req.unsupported then
    return core.json_encode({ type = "extension_ui_response", id = req.id, cancelled = true }) .. "\n"
  end
  return core.json_encode({ type = "extension_ui_response", id = req.id, confirmed = allow == true }) .. "\n"
end

function approvals.auto_approve(q, mode, cwd)
  if type(q) ~= "table" or q.refuse or q.unsupported then return false end
  if mode == "full" then return true end
  if mode ~= "ask" and mode ~= "edits" and mode ~= "commands" then return false end
  local name = type(q.name) == "string" and q.name:lower() or ""
  local inp = type(q.input) == "table" and q.input or {}
  if READ_TOOLS[name] then
    local p = inp.path
    if (p == nil or p == "") and (name == "grep" or name == "find" or name == "ls") then
      p = cwd
    end
    return files.in_project(p, cwd)
  end
  if EDIT_TOOLS[name] then
    return (mode == "edits" or mode == "commands") and files.in_project(inp.path, cwd)
  end
  if CMD_TOOLS[name] then
    return mode == "commands"
  end
  return false
end

function approvals.cancel(proc, is_done)
  pcall(function()
    proc:write(core.json_encode({ id = "teia-abort", type = "abort" }) .. "\n")
    proc:close_stdin()
  end)
  core.timer(500, function()
    if is_done and is_done() then return end
    if type(proc.pid) == "function" and not proc:pid() then return end
    pcall(function() proc:kill() end)
  end)
end

local function add_usage(r, u)
  if type(u) ~= "table" then return end
  r.usage = r.usage or { input = 0, output = 0, cache_hit = 0 }
  r.usage.cache_hit = r.usage.cache_hit + (tonumber(u.cacheRead) or 0)
  r.usage.input = r.usage.input + (tonumber(u.input) or 0) + (tonumber(u.cacheRead) or 0) + (tonumber(u.cacheWrite) or 0)
  r.usage.output = r.usage.output + (tonumber(u.output) or 0) -- reasoning is already included in output
  local cost = type(u.cost) == "table" and tonumber(u.cost.total) or nil
  if cost then r.cost_usd = (r.cost_usd or 0) + cost end
end

-- The last call: what it read, cached or not, and wrote is what the next one starts with.
local function set_context(r, msg)
  local u = msg.usage
  if type(u) ~= "table" or msg.stopReason == "error" or msg.stopReason == "aborted" then return end
  local cached = tonumber(u.cacheRead) or 0
  local input = (tonumber(u.input) or 0) + cached + (tonumber(u.cacheWrite) or 0)
  if input > 0 then r.context = { input = input, output = tonumber(u.output), cache_hit = cached > 0 and cached or nil } end
end

local function set_model(r, msg)
  if msg.role ~= "assistant" or type(msg.model) ~= "string" or msg.model == "" then return end
  local prov = msg.provider
  if type(prov) == "string" and prov ~= "" and msg.model:sub(1, #prov + 1) ~= prov .. "/" then
    r.model = prov .. "/" .. msg.model
  else
    r.model = msg.model
  end
end

local function parse_models(text)
  local clean = (text or ""):gsub("\27%[[%d;]*m", ""):gsub("\r", "")
  local header, seen, out = false, {}, {}
  for line in (clean .. "\n"):gmatch("([^\n]*)\n") do
    if not header then
      if line:match("^provider%s+model%s+") then header = true end
    elseif line ~= "" then
      local prov, id = line:match("^(%S+)%s+(%S+)")
      if prov and id then
        local full = prov .. "/" .. id
        if not seen[full] then
          seen[full] = true
          out[#out + 1] = full
        end
      end
    end
  end
  if not header or #out == 0 then
    local msg = util.oneline(clean, 200)
    return nil, msg ~= "" and msg or "pi listed no models"
  end
  return out
end

local LEVELS = { "off", "minimal", "low", "medium", "high" }
local EXTRA = { "xhigh", "max" }
local ALL = { "off", "minimal", "low", "medium", "high", "xhigh", "max" }

-- The levels as pi offers them: the map hides one with null, and the highest need a value in it.
local function parse_efforts(text)
  local out = {}
  for line in ((text or "") .. "\n"):gmatch("([^\n]*)\n") do
    local d = line:find('"get_available_models"', 1, true) and core.json_decode(line)
    for _, m in ipairs(type(d) == "table" and type(d.data) == "table" and type(d.data.models) == "table" and d.data.models or {}) do
      if type(m) == "table" and type(m.provider) == "string" and type(m.id) == "string" then
        local map, levels = type(m.thinkingLevelMap) == "table" and m.thinkingLevelMap or {}, {}
        if m.reasoning == true then
          for _, l in ipairs(LEVELS) do if map[l] ~= core.null then levels[#levels + 1] = l end end
          for _, l in ipairs(EXTRA) do if type(map[l]) == "string" then levels[#levels + 1] = l end end
        end
        out[m.provider .. "/" .. m.id] = { levels = effort.levels(levels) }
      end
    end
  end
  return next(out) and out or nil
end

local function learn_efforts(turn)
  local r = exec({ "pi", "--offline", "--mode", "rpc", "--no-session" },
    { timeout = 20, turn = turn, stdin = core.json_encode({ id = "teia-models", type = "get_available_models" }) .. "\n" })
  local known = parse_efforts(r.stdout)
  if known then effort.remember("pi", known) end
end

local function parse_commands(text)
  for line in ((text or "") .. "\n"):gmatch("([^\n]*)\n") do
    local d = line:find('"get_commands"', 1, true) and core.json_decode(line)
    if type(d) == "table" and type(d.data) == "table" and type(d.data.commands) == "table" then
      local out = {}
      for _, c in ipairs(d.data.commands) do
        -- The ones that come with pi open dialogs of its terminal.
        local shipped = type(c) == "table" and type(c.sourceInfo) == "table" and c.sourceInfo.source == "builtin"
        if type(c) == "table" and type(c.name) == "string" and not shipped then
          out[#out + 1] = { name = c.name, description = c.description }
        end
      end
      return out
    end
  end
end

local function commands(cwd)
  local r = exec({ "pi", "--offline", "--mode", "rpc", "--no-session" },
    { cwd = cwd, timeout = 20, stdin = core.json_encode({ id = "teia-commands", type = "get_commands" }) .. "\n" })
  local list = parse_commands(r.stdout)
  if list then return list end
  return nil, util.oneline(r.stderr ~= "" and r.stderr or r.error or "pi did not list its commands", 200)
end

-- What pi uses when nothing is asked for.
local function default_effort()
  local dir = os.getenv("PI_CODING_AGENT_DIR")
  if not dir or dir == "" then dir = (util.home() or "") .. "/.pi/agent" end
  local d = core.json_decode(util.read_file(dir .. "/settings.json", 1024 * 1024) or "")
  local level = type(d) == "table" and d.defaultThinkingLevel
  return effort.valid(level) and level or "medium"
end

-- pi goes up to the next level when the model does not have the one of its settings.
local function next_level(levels, level)
  local has, reached = {}, false
  for _, l in ipairs(levels) do has[l] = true end
  for _, l in ipairs(ALL) do
    reached = reached or l == level
    if reached and has[l] then return l end
  end
  return effort.fit(levels, level)
end

local function efforts()
  local usual = default_effort()
  local out = { ["*"] = { levels = ALL, default = usual } }
  for model, e in pairs(effort.remembered("pi")) do
    out[model] = { levels = e.levels, default = next_level(e.levels, usual) }
  end
  return out
end

local THINKING = { xhigh = true, max = true }
for _, l in ipairs(LEVELS) do THINKING[l] = true end
local function effort_in_model(model) -- "provider/model:high"
  local level = model:match(":(%l+)$")
  return level and THINKING[level] and level or nil
end

local function add_effort(argv, o)
  if o.effort and not effort.valid(o.effort) then error("invalid effort", 0) end
  local level = o.effort
  -- A session goes on with the level it had, also when that is no longer wanted.
  if not level and o.session and not (o.model and effort_in_model(o.model)) then level = default_effort() end
  if level then argv[#argv + 1] = "--thinking"; argv[#argv + 1] = level end
end

local function list_models(opts)
  local turn = opts and opts.turn
  if not (opts and opts.refresh) then
    local r = exec({ "pi", "--offline", "--list-models" }, { timeout = 20, turn = turn })
    if r.reason == "cancelled" then return nil, "cancelled" end
    if r.ok then
      local ids = parse_models(r.stdout)
      if ids and #ids > 0 then return ids end
    end
  end
  local r = exec({ "pi", "--list-models" }, { timeout = 20, turn = turn })
  if r.reason == "cancelled" then return nil, "cancelled" end
  if not r.ok then
    return nil, util.oneline(r.stderr ~= "" and r.stderr or r.error or ("exited with code " .. tostring(r.code)), 200)
  end
  return parse_models(r.stdout)
end

local function models(opts)
  local ids, err = list_models(opts)
  if ids then learn_efforts(opts and opts.turn) end
  return ids, err
end

local function extract_result(res)
  if type(res) == "string" then return res end
  if type(res) ~= "table" then return nil end
  if type(res.content) == "table" then
    local parts = {}
    for _, blk in ipairs(res.content) do
      if type(blk) == "table" and blk.type == "text" and type(blk.text) == "string" then
        parts[#parts + 1] = blk.text
      end
    end
    if #parts > 0 then return table.concat(parts, "\n") end
  end
  return res
end

return {
  bin = "pi",
  parse_commands = parse_commands,
  commands = commands,
  description = "Pi; good at implementation, investigation and general coding tasks",
  parse_models = parse_models,
  models = models,
  parse_efforts = parse_efforts,
  efforts = efforts,
  effort_in_model = effort_in_model,
  approvals = approvals,
  command = function(o)
    if o.max_cost_usd then error("pi has no cost limit (max_cost_usd)", 0) end
    local function add(argv, ...) for _, a in ipairs({ ... }) do argv[#argv + 1] = a end end
    local function temp_dir()
      for _ = 1, 5 do
        local dir = util.tmpdir():gsub("[/\\]+$", "") .. "/teia-pi-" .. util.random_hex()
        if not core.stat(dir) then
          assert(core.mkdir(dir))
          return dir
        end
      end
      error("failed to create a temp directory for pi", 0)
    end
    local pictures = o.images and o.images[1] and o.images
    if o.ask then
      local src = assert(util.read_file(core.runtime .. "/teia/agents/pi_approval.js", 1024 * 1024),
        "cannot read pi_approval.js in the runtime directory")
      local dir = temp_dir()
      local ext_path = dir .. "/pi_approval.js"
      local function cleanup()
        os.remove(ext_path)
        os.remove(ext_path .. ".tmp")
        util.rmdir(dir)
      end
      local ok, err = pcall(util.write_file, ext_path, src)
      if not ok then
        cleanup()
        error(err, 0)
      end
      local argv = { "pi", "--mode", "rpc", "-e", ext_path }
      if o.session then
        -- Resuming a read-mode session restores its read-only tool loadout unless edit tools are re-added.
        add(argv, "--tools", "+read,+bash,+edit,+write")
      end
      if o.model then add(argv, "--model", o.model) end
      add_effort(argv, o)
      if o.session then add(argv, "--session", o.session) end
      local given
      for i, image in ipairs(pictures or {}) do
        given = given or {}
        given[i] = { type = "image", mimeType = image.mime, data = image.data }
      end
      local stdin = core.json_encode({ id = "teia-state", type = "get_state" }) .. "\n"
        .. core.json_encode({ id = "teia-prompt", type = "prompt", message = util.utf8(o.prompt), images = given }) .. "\n"
      return { argv = argv, stdin = stdin, approvals = true, cleanup = cleanup, images = given and true or nil }
    end
    local argv = { "pi", "--mode", "json" }
    if o.mode == "read" then
      -- Only read-only built-in tools; disable MCP too, since --tools alone leaves MCP tools registered.
      add(argv, "--tools", "read,grep,find,ls", "--no-mcp", "--exclude-tools", "mcp__*")
    elseif o.session then
      -- Resuming a read-mode session restores its read-only tool loadout unless edit tools are re-added.
      add(argv, "--tools", "+read,+bash,+edit,+write")
    end
    if o.model then add(argv, "--model", o.model) end
    add_effort(argv, o)
    if o.session then add(argv, "--session", o.session) end
    if pictures then -- in this mode only as files, which it reads at the start
      local dir, files = temp_dir(), {}
      local function cleanup()
        for _, path in ipairs(files) do os.remove(path) end
        util.rmdir(dir)
      end
      local ok, err = pcall(function()
        for i, image in ipairs(pictures) do
          files[i] = ("%s/%d.%s"):format(dir, i, image.mime == "image/png" and "png" or "jpg")
          util.write_file(files[i], util.base64_decode(image.data))
          add(argv, "@" .. files[i])
        end
      end)
      if not ok then
        cleanup()
        error(err, 0)
      end
      return { argv = argv, stdin = o.prompt, cleanup = cleanup, images = true }
    end
    return { argv = argv, stdin = o.prompt }
  end,
  on_line = function(line, r, emit)
    local ev = core.json_decode(line)
    if type(ev) ~= "table" then return end
    if ev.type == "session" and type(ev.id) == "string" then
      r.session_id = ev.id
    elseif ev.type == "response" then
      if ev.command == "get_state" and ev.success == true and type(ev.data) == "table"
        and type(ev.data.sessionId) == "string" and ev.data.sessionId ~= "" then
        r.session_id = ev.data.sessionId
        r.context_size = type(ev.data.model) == "table" and tonumber(ev.data.model.contextWindow) or nil
      elseif ev.command == "prompt" and ev.success == false then
        local err = type(ev.error) == "string" and ev.error ~= "" and ev.error
          or (ev.error ~= nil and type(ev.error) ~= "string" and tostring(ev.error))
        r.error = err or "pi prompt failed"
      end
    elseif ev.type == "message_update" then
      if emit and type(ev.assistantMessageEvent) == "table"
        and ev.assistantMessageEvent.type == "text_delta"
        and type(ev.assistantMessageEvent.delta) == "string"
        and ev.assistantMessageEvent.delta ~= "" then
        local delta = ev.assistantMessageEvent.delta
        emit({ kind = "text", detail = delta, input = delta, append = true, status = "running" })
      end
    elseif ev.type == "tool_execution_start" then
      if emit then
        local name = type(ev.toolName) == "string" and ev.toolName or "tool"
        local args = type(ev.args) == "table" and ev.args or {}
        local detail = args.path or args.command or args.pattern
        emit({ id = ev.toolCallId, kind = tool_kind(name), title = name, detail = detail, input = ev.args, status = "running" })
      end
    elseif ev.type == "tool_execution_end" then
      if emit then
        emit({ id = ev.toolCallId, title = ev.toolName, output = extract_result(ev.result), status = ev.isError and "error" or "done" })
      end
    elseif ev.type == "message_start" and type(ev.message) == "table" then
      set_model(r, ev.message)
    elseif ev.type == "message_end" and type(ev.message) == "table" then
      local msg = ev.message
      if msg.role == "toolResult" then
        add_usage(r, msg.usage)
      elseif msg.role == "assistant" then
        set_model(r, msg)
        add_usage(r, msg.usage)
        set_context(r, msg)
        if msg.stopReason ~= "error" and msg.stopReason ~= "aborted" then r.requests = (r.requests or 0) + 1 end
        local parts = {}
        if type(msg.content) == "table" then
          for _, b in ipairs(msg.content) do
            if type(b) == "table" and b.type == "text" and type(b.text) == "string" then
              parts[#parts + 1] = b.text
            end
          end
        end
        local text = #parts > 0 and table.concat(parts, "\n") or nil
        if emit and text and text ~= "" and msg.stopReason ~= "error" then
          emit({ kind = "text", title = "response", detail = text, input = text, status = "done" })
        end
        if msg.stopReason == "error" or msg.stopReason == "aborted" then
          r.text = text
          local err = type(msg.errorMessage) == "string" and msg.errorMessage ~= "" and msg.errorMessage
          r.error = err or ("pi " .. msg.stopReason)
        elseif msg.stopReason == "length" then
          r.text = text
          r.error = "response truncated: output token limit reached"
        elseif msg.stopReason == "toolUse" then
          r.text = nil -- only the final non-tool assistant message is the answer
          r.error = nil -- earlier errors were recovered from
        else
          r.text = text
          r.error = nil -- earlier errors were recovered from
        end
      end
    elseif ev.type == "compaction_end" and type(ev.result) == "table" then
      add_usage(r, ev.result.usage)
      r.requests = (r.requests or 0) + 1 -- the summary is a call too
      r.context = nil -- unknown until the next call
    elseif ev.type == "auto_retry_end" and ev.success == false then
      local err = type(ev.finalError) == "string" and ev.finalError ~= "" and ev.finalError
      r.error = err or r.error or "pi retry failed"
    elseif ev.type == "agent_settled" and ev.aborted == true then
      r.error = r.error or "pi aborted"
    end
  end,
}
