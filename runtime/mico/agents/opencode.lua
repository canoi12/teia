-- OpenCode: opencode run --format json
local core = require("mico.core")

return {
  bin = "opencode",
  description = "OpenCode; good at implementation and general coding tasks",
  command = function(o)
    if o.max_cost_usd then error("opencode has no cost limit (max_cost_usd)", 0) end
    local argv = { "opencode", "run", "--format", "json" }
    local function add(...) for _, a in ipairs({ ... }) do argv[#argv + 1] = a end end
    -- "plan" is opencode's read-only agent; --auto approves whatever is not denied.
    if o.mode == "read" then add("--agent", "plan") else add("--auto") end
    if o.model then add("--model", o.model) end
    if o.session then add("--session", o.session) end
    add("--", o.prompt)
    return { argv = argv }
  end,
  on_line = function(line, r)
    local ev = core.json_decode(line)
    if type(ev) ~= "table" then return end
    if type(ev.sessionID) == "string" then r.session_id = ev.sessionID end
    local part = type(ev.part) == "table" and ev.part or {}
    if ev.type == "step_start" then
      r.text = nil -- only the last step's text is the final answer
    elseif ev.type == "text" and type(part.text) == "string" then
      r.text = r.text and (r.text .. "\n" .. part.text) or part.text
    elseif ev.type == "step_finish" then
      r.cost_usd = (r.cost_usd or 0) + (tonumber(part.cost) or 0)
      local t = type(part.tokens) == "table" and part.tokens or {}
      local cache = type(t.cache) == "table" and t.cache or {}
      r.usage = r.usage or { input = 0, output = 0 }
      r.usage.input = r.usage.input + (t.input or 0) + (cache.read or 0) + (cache.write or 0)
      r.usage.output = r.usage.output + (t.output or 0) + (t.reasoning or 0)
    elseif ev.type == "error" then
      local e = type(ev.error) == "table" and ev.error or {}
      local data = type(e.data) == "table" and e.data or {}
      r.error = tostring(e.message or data.message or e.name or "opencode error")
    end
  end,
}
