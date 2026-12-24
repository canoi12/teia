-- Chat Completions (OpenAI format) with streaming.
local core = require("mico.core")
local future = require("mico.future")
local util = require("mico.util")

local M = { retry_base = 1 }
local MAX_TRIES = 4

local function str(v) return type(v) == "string" and v or nil end
local function tbl(v) return type(v) == "table" and v or {} end

-- Joins the stream's deltas into one message.
local function collector(on_text)
  local c = { text = {}, reasoning = {}, calls = {}, by_index = {} }

  local function tool_delta(d)
    local call
    local index = type(d.index) == "number" and d.index or nil
    if index then
      call = c.by_index[index]
    elseif not str(d.id) then
      call = c.calls[#c.calls] -- servers that omit index are continuing the last call
    end
    if not call then
      call = { name = "", args = {} }
      c.calls[#c.calls + 1] = call
      if index then c.by_index[index] = call end
    end
    if str(d.id) and d.id ~= "" then call.id = d.id end
    local f = tbl(d["function"])
    if str(f.name) and call.name == "" then call.name = f.name end
    if str(f.arguments) then
      call.args[#call.args + 1] = f.arguments
    elseif type(f.arguments) == "table" then
      call.args[#call.args + 1] = core.json_encode(f.arguments)
    end
  end

  function c.event(ev)
    if ev.error ~= nil and ev.error ~= core.null then
      c.err = str(tbl(ev.error).message) or str(ev.error) or "provider error"
      return
    end
    if type(ev.usage) == "table" then
      local u = ev.usage
      local pd, cd = tbl(u.prompt_tokens_details), tbl(u.completion_tokens_details)
      c.usage = {
        input = tonumber(u.prompt_tokens),
        output = tonumber(u.completion_tokens),
        cache_hit = tonumber(u.prompt_cache_hit_tokens) or tonumber(pd.cached_tokens) or tonumber(u.cache_read_input_tokens),
        cache_miss = tonumber(u.prompt_cache_miss_tokens),
        reasoning = tonumber(cd.reasoning_tokens),
      }
    end
    local choice = tbl(tbl(ev.choices)[1])
    local d = tbl(choice.delta or choice.message) -- message: a server that ignored stream=true
    if str(d.content) and d.content ~= "" then
      c.text[#c.text + 1] = d.content
      on_text(d.content)
    end
    local r = str(d.reasoning_content)
    if r then c.reasoning[#c.reasoning + 1] = r end
    for _, t in ipairs(tbl(d.tool_calls)) do tool_delta(tbl(t)) end
    if str(choice.finish_reason) then c.finish = choice.finish_reason end
  end
  return c
end

local function http_error(status, body)
  local ev = tbl((core.json_decode(body)))
  local msg = str(tbl(ev.error).message) or str(ev.error) or str(ev.message) or util.cut(body, 300)
  return ("HTTP %d: %s"):format(status, msg)
end

-- One attempt. Returns collector, err or nil, { status, retry_after, started }.
local function attempt(provider, body, turn, on_text)
  local done, raw, pending, started = future.new(), {}, "", false
  local c = collector(function(s) started = true; on_text(s) end)

  local function line(l)
    l = l:gsub("\r$", "")
    local data = l:match("^data:%s?(.*)$")
    if not data then return end
    if data == "[DONE]" then c.finish = c.finish or "stop"; return end
    local ev = core.json_decode(data)
    if type(ev) == "table" then c.sse = true; c.event(ev) end
  end

  local headers = { "Content-Type: application/json", "Accept: text/event-stream", "Expect:" }
  if provider.api_key then headers[#headers + 1] = "Authorization: Bearer " .. provider.api_key end
  for k, v in pairs(provider.headers or {}) do headers[#headers + 1] = k .. ": " .. v end
  local req = core.http({
    url = provider.base_url .. "/chat/completions", method = "POST", headers = headers, body = body,
    idle_s = provider.idle_timeout or 300,
    on_data = function(s, status)
      if status ~= 200 or not c.sse then raw[#raw + 1] = s end
      if status ~= 200 then return end
      pending = pending .. s
      local from = 1
      while true do
        local nl = pending:find("\n", from, true)
        if not nl then break end
        line(pending:sub(from, nl - 1))
        from = nl + 1
      end
      pending = pending:sub(from)
    end,
    on_done = function(status, err, retry_after)
      done:resolve({ status = status, err = err, retry_after = retry_after })
    end,
  })
  local off = turn:on_cancel(function() req:cancel(); done:resolve({ cancelled = true }) end)
  done:wait_done()
  off()
  local r = done.value
  r.started = started
  if r.cancelled then return c, "cancelled", r end
  if r.err then return c, r.err, r end
  if r.status ~= 200 then return c, http_error(r.status, table.concat(raw)), r end
  if pending ~= "" then line(pending) end
  if not c.sse then
    local ev = core.json_decode(table.concat(raw))
    if type(ev) ~= "table" then return c, "unrecognized response: " .. util.oneline(table.concat(raw), 200), r end
    c.event(ev)
  end
  if c.err then return c, c.err, r end
  if not c.finish then return c, "the connection dropped mid-response", r end
  return c, nil, r
end

local function retryable(r)
  if r.started or r.cancelled then return false end -- never repeat text already shown
  return r.status == 0 or r.status == 408 or r.status == 429 or r.status >= 500
end

-- opts = { turn, on_text, on_retry }
-- Returns message (API format), info { usage, finish }  or  nil, err, partial_text.
function M.complete(provider, messages, tools, opts)
  local req = { model = provider.model, messages = messages, stream = true, stream_options = { include_usage = true } }
  if tools and #tools > 0 then req.tools = tools end
  for k, v in pairs(provider.extra or {}) do req[k] = v end
  local body, e = core.json_encode(req)
  if not body then return nil, "message has no JSON representation: " .. e, "" end

  local c, err, r
  for try = 1, MAX_TRIES do
    c, err, r = attempt(provider, body, opts.turn, opts.on_text)
    if not err or try == MAX_TRIES or not retryable(r) then break end
    local wait = r.retry_after and r.retry_after > 0 and math.min(r.retry_after, 60)
      or M.retry_base * 2 ^ (try - 1) * (0.75 + math.random() / 2)
    if opts.on_retry then opts.on_retry(err, wait) end
    local pause = future.new()
    core.timer(wait * 1000, function() pause:resolve(true) end)
    local off = opts.turn:on_cancel(function() pause:resolve(false) end)
    pause:wait_done()
    off()
    if not pause.value then return nil, "cancelled", "" end
  end
  local text = table.concat(c.text)
  if err then return nil, err, text end

  local msg = { role = "assistant", content = text }
  if #c.calls > 0 then
    if text == "" then msg.content = core.null end
    msg.tool_calls = {}
    for i, call in ipairs(c.calls) do
      msg.tool_calls[i] = {
        id = call.id or ("call_%d_%d"):format(core.now() % 1e9, i), type = "function",
        ["function"] = { name = call.name, arguments = table.concat(call.args) },
      }
    end
    -- Some models require their reasoning back for as long as the tool cycle lasts.
    if #c.reasoning > 0 then msg.reasoning_content = table.concat(c.reasoning) end
  end
  return msg, { usage = c.usage, finish = c.finish }
end

local function origin(url) return url:lower():match("^https?://[^/?#]+") end

-- Ids the provider lists in GET /models, or in models_url under the key models_list, for providers
-- whose /models is not the list to use. Returns a list or nil, err.
function M.models(provider, opts)
  local done, out, headers = future.new(), {}, {}
  local url = provider.models_url or provider.base_url .. "/models"
  if origin(url) == origin(provider.base_url) then -- the key and headers never go to another host
    if provider.api_key then headers[1] = "Authorization: Bearer " .. provider.api_key end
    for k, v in pairs(provider.headers or {}) do headers[#headers + 1] = k .. ": " .. v end
  end
  local req = core.http({
    url = url, headers = headers, idle_s = 20,
    on_data = function(s) out[#out + 1] = s end,
    on_done = function(status, err) done:resolve({ status = status, err = err }) end,
  })
  local off = opts and opts.turn and opts.turn:on_cancel(function() req:cancel(); done:resolve({ cancelled = true }) end)
  done:wait_done()
  if off then off() end
  if done.value.cancelled then return nil, "cancelled" end
  local body = table.concat(out)
  if done.value.err then return nil, done.value.err end
  if done.value.status ~= 200 then return nil, http_error(done.value.status, body) end
  local ids = {}
  for _, m in ipairs(tbl(tbl((core.json_decode(body)))[provider.models_list or "data"])) do
    if str(tbl(m).id) then ids[#ids + 1] = m.id end
  end
  if #ids == 0 then return nil, "the provider listed no models" end
  table.sort(ids)
  return ids
end

return M
