-- Pi: pi --mode json
local core = require("mico.core")
local exec = require("mico.exec")
local util = require("mico.util")

local function add_usage(r, u)
  if type(u) ~= "table" then return end
  r.usage = r.usage or { input = 0, output = 0 }
  r.usage.input = r.usage.input + (tonumber(u.input) or 0) + (tonumber(u.cacheRead) or 0) + (tonumber(u.cacheWrite) or 0)
  r.usage.output = r.usage.output + (tonumber(u.output) or 0) -- reasoning is already included in output
  local cost = type(u.cost) == "table" and tonumber(u.cost.total) or nil
  if cost then r.cost_usd = (r.cost_usd or 0) + cost end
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

local function models(opts)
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
  description = "Pi; good at implementation, investigation and general coding tasks",
  parse_models = parse_models,
  models = models,
  command = function(o)
    if o.max_cost_usd then error("pi has no cost limit (max_cost_usd)", 0) end
    local argv = { "pi", "--mode", "json" }
    local function add(...) for _, a in ipairs({ ... }) do argv[#argv + 1] = a end end
    if o.mode == "read" then
      -- Only read-only built-in tools; disable MCP too, since --tools alone leaves MCP tools registered.
      add("--tools", "read,grep,find,ls", "--no-mcp", "--exclude-tools", "mcp__*")
    elseif o.session then
      -- Resuming a read-mode session restores its read-only tool loadout unless edit tools are re-added.
      add("--tools", "+read,+bash,+edit,+write")
    end
    if o.model then add("--model", o.model) end
    if o.session then add("--session", o.session) end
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

return { argv = argv, stdin = o.prompt }
  end,
  on_line = function(line, r, emit)
    local ev = core.json_decode(line)
    if type(ev) ~= "table" then return end
    if ev.type == "session" and type(ev.id) == "string" then
      r.session_id = ev.id
    elseif ev.type == "tool_execution_start" then
      if emit then
        local name = type(ev.toolName) == "string" and ev.toolName or "tool"
        local low = name:lower()
        local kind = (low == "edit" or low == "write") and "edit"
          or (low == "bash" or low == "powershell") and "cmd" or "read"
        local args = type(ev.args) == "table" and ev.args or {}
        local detail = args.path or args.command or args.pattern
        emit({ id = ev.toolCallId, kind = kind, title = name, detail = detail, input = ev.args, status = "running" })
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
    elseif ev.type == "auto_retry_end" and ev.success == false then
      local err = type(ev.finalError) == "string" and ev.finalError ~= "" and ev.finalError
      r.error = err or r.error or "pi retry failed"
    elseif ev.type == "agent_settled" and ev.aborted == true then
      r.error = r.error or "pi aborted"
    end
  end,
}
