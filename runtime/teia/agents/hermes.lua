-- Hermes Agent: hermes chat --query-file - --oneshot --format stream-json --yolo
local core = require("teia.core")
local effort = require("teia.effort")

local EDIT_TOOLS = {
  write_file = true,
  patch = true,
  edit = true,
  write = true,
}

local CMD_TOOLS = {
  terminal = true,
  bash = true,
  shell = true,
  exec = true,
}

local LEVELS = { "none", "minimal", "low", "medium", "high", "xhigh", "max", "ultra" }

return {
  bin = "hermes",
  efforts = function() return { ["*"] = { levels = LEVELS } } end, -- the same for all the models
  acp = { "hermes", "acp" },
  modes = { ask = "default", edits = "accept_edits", commands = "dont_ask", full = "dont_ask" }, -- its own ACP mode ids
  -- In "default" it asks before edits and not before terminal commands, and teia can only refuse
  -- what the agent asks about, so denying edits does not stop a shell write.
  no_read_only = true,
  description = "Hermes Agent; good at general coding, automation and tool-using tasks (edit mode only)",
  command = function(o)
    if o.max_cost_usd then error("hermes has no cost limit (max_cost_usd)", 0) end
    -- Hermes' "file" toolset bundles write_file and patch with read_file, so read-only cannot be enforced.
    if o.mode == "read" then
      error('hermes has no read-only file mode (its "file" toolset includes write_file and patch); use mode = "edit"', 0)
    end
    local argv = { "hermes", "chat", "--query-file", "-", "--oneshot", "--format", "stream-json", "--yolo" }
    local function add(...) for _, a in ipairs({ ... }) do argv[#argv + 1] = a end end
    if o.model then add("-m", o.model) end
    if o.effort then
      if not effort.valid(o.effort) then error("invalid effort", 0) end
      add("--reasoning", o.effort)
    end
    if o.session then add("--resume", o.session, "--no-restore-cwd") end
    return { argv = argv, stdin = o.prompt }
  end,
  on_line = function(line, r, emit)
    local ev = core.json_decode(line)
    if type(ev) ~= "table" then return end
    if type(ev.session_id) == "string" and ev.session_id ~= "" then
      r.session_id = ev.session_id
    end
    if ev.type == "system" and ev.subtype == "init" and type(ev.model) == "string" and ev.model ~= "" then
      r.model = ev.model
    elseif ev.type == "text" and type(ev.text) == "string" then
      r.text = ev.text
      if emit and ev.text ~= "" then
        emit({ kind = "text", title = "response", detail = ev.text, input = ev.text, status = "done" })
      end
    elseif ev.type == "tool_start" or ev.type == "tool_call" or ev.type == "tool_use" then
      if emit then
        local name = (type(ev.tool) == "string" and ev.tool ~= "" and ev.tool)
          or (type(ev.name) == "string" and ev.name ~= "" and ev.name)
          or "tool"
        local args = type(ev.args) == "table" and ev.args
          or (type(ev.input) == "table" and ev.input)
          or {}
        local low = name:lower()
        local kind = EDIT_TOOLS[low] and "edit" or CMD_TOOLS[low] and "cmd" or "read"
        local detail = args.path or args.file_path or args.command or args.cmd or args.query or args.pattern or ""
        if type(detail) ~= "string" then detail = "" end
        emit({ id = ev.id or ev.call_id, kind = kind, title = name, detail = detail, input = args, status = "running" })
      end
    elseif ev.type == "tool_end" or ev.type == "tool_result" then
      if emit then
        local name = (type(ev.tool) == "string" and ev.tool ~= "" and ev.tool)
          or (type(ev.name) == "string" and ev.name ~= "" and ev.name)
          or "tool"
        local out = (ev.output ~= nil and ev.output ~= core.null and ev.output)
          or (ev.result ~= nil and ev.result ~= core.null and ev.result)
          or ev.error
        emit({ id = ev.id or ev.call_id, title = name, output = out, status = (ev.is_error or ev.error) and "error" or "done" })
      end
    elseif ev.type == "error" then
      r.error = tostring(ev.message or ev.error or "hermes error")
    elseif ev.type == "result" then
      if type(ev.text) == "string" then r.text = ev.text end
      if type(ev.tokens) == "table" then
        local t = ev.tokens
        r.usage = {
          input = (tonumber(t.input) or 0) + (tonumber(t.cache_read) or 0) + (tonumber(t.cache_write) or 0),
          output = tonumber(t.output) or 0,
          cache_hit = tonumber(t.cache_read),
        }
      end
      local code = tonumber(ev.exit_code)
      if code and code ~= 0 then
        r.error = (type(ev.error) == "string" and ev.error ~= "" and ev.error)
          or r.error
          or ("exited with code " .. tostring(ev.exit_code))
      end
    end
  end,
}
