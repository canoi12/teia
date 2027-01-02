-- Chat Completions (OpenAI format) with streaming.
local context = require("teia.context")
local core = require("teia.core")
local effort = require("teia.effort")
local future = require("teia.future")
local images = require("teia.images")
local tuning = require("teia.tuning")
local store = require("teia.store")
local util = require("teia.util")

local M = { retry_base = 1 }
local MAX_TRIES = 4

local function str(v) return type(v) == "string" and v or nil end
local function tbl(v) return type(v) == "table" and v or {} end
local function valid_cost(v)
  return type(v) == "number" and v == v and math.abs(v) ~= math.huge and v >= 0 and v or nil
end

-- Some models require their reasoning back: it is stored in the field it arrived in.
local REASONING = { "reasoning_content", "reasoning", "reasoning_details" }
local PLACEHOLDER = "(reasoning not available)"
local healed = {} -- by provider, what a refused request taught: "fill" or "bare"

function M.has_reasoning(m)
  for _, k in ipairs(REASONING) do
    if m[k] ~= nil and m[k] ~= core.null then return true end
  end
  return false
end

function M.strip_reasoning(m)
  local out = {}
  for k, v in pairs(m) do out[k] = v end
  for _, k in ipairs(REASONING) do out[k] = nil end
  return out
end

local function key_of(provider) return tostring(provider.name) .. "\n" .. tostring(provider.base_url) end

-- A local server has a small context: it only gets the reasoning of tool calls, unless it asked for all.
-- Some providers (DeepSeek) only want reasoning from the current turn's tool-call loop.
function M.omits_reasoning(provider, m, mode, in_current_turn)
  if m.role ~= "assistant" then return false end
  if (mode or healed[key_of(provider)]) == "fill" then return false end
  if provider.reasoning_turn_only == true and in_current_turn == false then return true end
  if m.tool_calls then return false end
  return context.is_local(provider.base_url)
end

-- Joins the stream's deltas into one message.
local function collector(on_text, on_reason)
  local c = { text = {}, reasoning = {}, details = {}, detail_at = {}, calls = {}, by_index = {} }
  local reason_source -- the source that tells on_reason, fixed on the first piece so one answer is not doubled

  -- Streamed pieces of one entry are joined, so that the array is what a whole answer would hold.
  local function detail_delta(d)
    local key = type(d.index) == "number" and d.index .. ":" .. tostring(d.type)
    local into = key and c.detail_at[key]
    if not into then
      into = { fields = {}, parts = {} }
      c.details[#c.details + 1] = into
      if key then c.detail_at[key] = into end
    end
    for k, v in pairs(d) do
      if (k == "text" or k == "summary" or k == "data") and type(v) == "string" then
        into.parts[k] = into.parts[k] or {}
        into.parts[k][#into.parts[k] + 1] = v
      elseif v ~= core.null or into.fields[k] == nil then
        into.fields[k] = v
      end
    end
  end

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
      local cost = valid_cost(u.cost)
      c.usage = {
        input = tonumber(u.prompt_tokens),
        output = tonumber(u.completion_tokens),
        cache_hit = tonumber(u.prompt_cache_hit_tokens) or tonumber(pd.cached_tokens) or tonumber(u.cache_read_input_tokens),
        cache_write = tonumber(u.cache_creation_input_tokens),
        cache_miss = tonumber(u.prompt_cache_miss_tokens),
        reasoning = tonumber(cd.reasoning_tokens), -- already part of the output
        cost = cost,
        cost_untold = cost == nil or nil,
      }
      -- The cached part is in the input, but for servers that count it apart.
      local hit = c.usage.cache_hit
      if hit and c.usage.input and hit > c.usage.input then c.usage.input = c.usage.input + hit end
    end
    local choice = tbl(tbl(ev.choices)[1])
    local d = tbl(choice.delta or choice.message) -- message: a server that ignored stream=true
    if str(d.content) and d.content ~= "" then
      c.text[#c.text + 1] = d.content
      on_text(d.content)
    end
    -- Never both: some servers repeat the same text in the two fields.
    local r, field = str(d.reasoning_content), "reasoning_content"
    local other = str(d.reasoning)
    if other and (not r or r == "" and other ~= "") then r, field = other, "reasoning" end
    local field_delta = r ~= nil and r ~= ""
    if r then
      if r ~= "" or not c.field then c.field = field end
      c.reasoning[#c.reasoning + 1] = r
      if field_delta and on_reason then
        if not reason_source then reason_source = "field" end
        if reason_source == "field" then on_reason(r) end
      end
    end
    for _, t in ipairs(tbl(d.reasoning_details)) do
      if type(t) == "table" then
        detail_delta(t)
        -- A server that sends both would repeat the same reasoning; only the other one speaks.
        local encrypted = t.encrypted == true or (str(t.type) or ""):find("encrypted", 1, true) ~= nil
        local piece = not field_delta and not encrypted and (str(t.text) or str(t.summary)) or nil
        if piece and piece ~= "" and on_reason then
          if not reason_source then reason_source = "details" end
          if reason_source == "details" then on_reason(piece) end
        end
      end
    end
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
local function attempt(provider, body, turn, on_text, on_reason)
  local done, raw, pending, started = future.new(), {}, "", false
  -- Reasoning is not text already shown: it does not stop a new attempt.
  local c = collector(function(s) started = true; on_text(s) end, on_reason)

  local function line(l)
    l = l:gsub("\r$", "")
    local data = l:match("^data:%s?(.*)$")
    if not data then return end
    if data == "[DONE]" then c.finish = c.finish or "stop"; return end
    local ev = core.json_decode(data)
    if type(ev) == "table" then c.sse = true; c.event(ev) end
  end

  local headers = { "Content-Type: application/json", "Accept: text/event-stream",
    util.expect_header(body) }
  if provider.api_key then headers[#headers + 1] = "Authorization: Bearer " .. provider.api_key end
  for k, v in pairs(provider.headers or {}) do headers[#headers + 1] = k .. ": " .. v end
  if provider.session_header and provider.session_id then
    headers[#headers + 1] = provider.session_header .. ": " .. provider.session_id
  end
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
  -- The size we sent tells a request cut on the way from a refusal by the provider.
  if r.status ~= 200 then return c, http_error(r.status, table.concat(raw)) .. (" (sent %d bytes)"):format(#body), r end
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

local MAX_IMAGES = 20 -- in one request, the newest

-- Images are in the messages as ids (m.images) and become content here. Returns those of the messages after the last
-- answer, and of the ones before it.
local function count_images(messages)
  local new, old, answered = 0, 0, false
  for i = #messages, 1, -1 do
    local n = messages[i].images and #messages[i].images or 0
    answered = answered or messages[i].role == "assistant"
    if answered then old = old + n else new = new + n end
  end
  return new, old
end

local function with_images(m, room)
  local copy, parts, missing = {}, { { type = "text", text = m.content } }, 0
  for k, v in pairs(m) do copy[k] = v end
  for _, id in ipairs(m.images) do
    local image = #parts <= room and store.image(id)
    if image then parts[#parts + 1] = { type = "image_url", image_url = { url = images.url(image) } } else missing = missing + 1 end
  end
  if missing > 0 then parts[1].text = ("%s\n\n[%d image%s of this message not shown to you]"):format(m.content, missing, missing > 1 and "s" or "") end
  copy.images, copy.content = nil, #parts > 1 and parts or parts[1].text
  return copy, #parts - 1
end

local function uses_prompt_cache(provider)
  if provider.prompt_cache == "anthropic" then return true end
  return provider.prompt_cache == "anthropic_models"
    and type(provider.model) == "string" and provider.model:sub(1, 10) == "anthropic/"
end

local function mark_cached(m)
  if type(m.content) == "string" then
    if m.content == "" then return m end
    local copy = {}
    for k, v in pairs(m) do copy[k] = v end
    copy.content = { { type = "text", text = m.content, cache_control = { type = "ephemeral" } } }
    return copy
  elseif type(m.content) == "table" and #m.content > 0 then
    local copy, parts = {}, {}
    for k, v in pairs(m) do copy[k] = v end
    for i, block in ipairs(m.content) do parts[i] = block end
    local last = {}
    for k, v in pairs(parts[#parts]) do last[k] = v end
    last.cache_control = { type = "ephemeral" }
    parts[#parts] = last
    copy.content = parts
    return copy
  end
  return m
end

local function cacheable_msg(m) return m and (m.role == "user" or m.role == "tool") end

local function apply_prompt_cache(history)
  if #history == 0 then return history end
  local marks = {}
  if history[1] and history[1].role == "system" then marks[1] = true end
  if #history > 1 then
    if cacheable_msg(history[#history]) then marks[#history] = true end
    for i = #history - 1, 2, -1 do
      if cacheable_msg(history[i]) then
        marks[i] = true
        break
      end
    end
  end
  for i in pairs(marks) do history[i] = mark_cached(history[i]) end
  return history
end

-- The history as this request sends it, and whether it holds any reasoning. mode: see healed.
local function prepare(provider, messages, tools, mode, blind, cache_on)
  local out, sent = {}, false
  local room, shown = blind and 0 or MAX_IMAGES, {}
  local last_user = 0
  for i = #messages, 1, -1 do
    if last_user == 0 and messages[i].role == "user" then last_user = i end
    if messages[i].images then
      local n
      shown[i], n = with_images(messages[i], room)
      room = room - n
    end
  end
  for i, m in ipairs(messages) do
    m = shown[i] or m
    if m.role == "assistant" then
      local has = M.has_reasoning(m)
      -- Without tools nobody asks for it back.
      if has and (mode == "bare" or not tools or M.omits_reasoning(provider, m, mode, i > last_user)) then
        m, has = M.strip_reasoning(m), false
      end
      if not has and mode == "fill" and tools then
        m = M.strip_reasoning(m)
        m.reasoning_content, has = PLACEHOLDER, true
      end
      sent = sent or has
    end
    out[i] = m
  end
  if cache_on then apply_prompt_cache(out) end
  return out, sent
end

-- How to repeat a request that was refused over reasoning, or nil.
local function heal(err, r, mode, tools, sent)
  if r.status ~= 400 or r.started then return end
  local s = err:lower()
  if not s:find("reasoning", 1, true) or s:find("context", 1, true) then return end
  for _, p in ipairs({ "passed back", "pass back", "required", "missing" }) do
    if s:find(p, 1, true) then return mode ~= "fill" and tools and "fill" or nil end
  end
  return sent and "bare" or nil
end

local refused = {} -- by provider and model: the effort it does not take, not sent again
local refused_temperature = {} -- likewise
local refused_images = {} -- likewise: true
local refused_cache = {} -- likewise: true

local function model_key(provider) return key_of(provider) .. "\n" .. tostring(provider.model) end

-- The level for this request: provider.effort is the one chosen now, before what is saved.
local function effort_of(provider)
  local level = effort.resolve("aranha", require("teia.agents.aranha"), tuning.ref(provider), provider.effort)
  return refused[model_key(provider)] ~= level and level or nil
end

local function set_effort(req, level)
  if type(req.reasoning) == "table" then -- from `extra`, the format of OpenRouter: never both
    local r = {}
    for k, v in pairs(req.reasoning) do r[k] = v end
    r.effort, r.max_tokens = level, nil
    req.reasoning = r
  else
    req.reasoning_effort = level
  end
end

local function refuses_effort(err, r)
  if r.status ~= 400 and r.status ~= 422 or r.started then return false end
  local s = err:lower()
  return not s:find("passed back", 1, true) and not s:find("pass back", 1, true) and not s:find("reasoning_content", 1, true)
    and (s:find("effort", 1, true) or s:find("reasoning", 1, true) or s:find("thinking", 1, true)) ~= nil
end

-- Some models only take their own temperature.
local function refuses_temperature(err, r)
  return (r.status == 400 or r.status == 422) and not r.started and err:lower():find("temperature", 1, true) ~= nil
end

local function refuses_images(err, r)
  if r.started or r.status < 400 or r.status == 401 or r.status == 429 then return false end
  local s = err:lower()
  return (s:find("image", 1, true) or s:find("multimodal", 1, true) or s:find("vision", 1, true) or s:find("mmproj", 1, true)) ~= nil
end

local function refuses_cache_control(err, r)
  return (r.status == 400 or r.status == 422) and not r.started and err:lower():find("cache_control", 1, true) ~= nil
end

-- opts = { turn, on_text, on_reason, on_retry, on_effort_refused(level, err), on_temperature_refused(err), on_images_refused(err),
--   session }
-- on_reason(s) gets the reasoning in deltas, and may be nil.
-- session: an id of this conversation, sent in provider.session_header by the providers that want one.
-- Returns message (API format), info { usage, finish }  or  nil, err, partial_text.
function M.complete(provider, messages, tools, opts)
  -- A copy: the provider table may be shared, and its session is this request's alone.
  if opts.session and provider.session_header and not provider.session_id then
    local copy = {}
    for k, v in pairs(provider) do copy[k] = v end
    copy.session_id = opts.session
    provider = copy
  end
  tools = tools and #tools > 0 and tools or nil
  local mode, again, level = healed[key_of(provider)], false, effort_of(provider)
  local temperature = tuning.of(provider).temperature
  if temperature and refused_temperature[model_key(provider)] == temperature then temperature = "refused" end
  local c, err, r
  -- A model that sees no images still goes on with a conversation that had some, but not with a new one.
  local new_images, old_images = count_images(messages)
  local blind = new_images == 0 and refused_images[model_key(provider)] == true
  local cache_on = uses_prompt_cache(provider) and not refused_cache[model_key(provider)]
  while true do
    local history, sent = prepare(provider, messages, tools, mode, blind, cache_on)
    local req = { model = provider.model, messages = history, tools = tools, stream = true,
      stream_options = { include_usage = true } }
    for k, v in pairs(provider.extra or {}) do req[k] = v end
    if level then set_effort(req, level) end
    -- One that was refused leaves with that of `extra`.
    if temperature then req.temperature = temperature ~= "refused" and temperature or nil end
    local body, e = core.json_encode(req)
    if not body then return nil, "message has no JSON representation: " .. e, "" end

    for try = 1, MAX_TRIES do
      c, err, r = attempt(provider, body, opts.turn, opts.on_text, opts.on_reason)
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
    if not err or opts.turn.cancelled then break end
    if temperature and temperature ~= "refused" and refuses_temperature(err, r) then
      refused_temperature[model_key(provider)] = temperature
      if opts.on_temperature_refused then opts.on_temperature_refused(err) end
      temperature = "refused"
    elseif level and refuses_effort(err, r) then
      refused[model_key(provider)] = level
      if opts.on_effort_refused then opts.on_effort_refused(level, err) end
      level = nil
    elseif cache_on and refuses_cache_control(err, r) then
      refused_cache[model_key(provider)] = true
      cache_on = false
    elseif not blind and new_images + old_images > 0 and refuses_images(err, r) then
      if new_images > 0 then
        err = ("%s did not take the image; choose a model that sees images, or send it without them (%s)"):format(tostring(provider.model), err)
        break
      end
      blind, refused_images[model_key(provider)] = true, true
      if opts.on_images_refused then opts.on_images_refused(err) end
    else
      local other = not again and heal(err, r, mode, tools, sent)
      if not other then break end
      mode, again = other, true
    end
  end
  if again and not err then healed[key_of(provider)] = mode end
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
  end
  local reasoning = c.field and table.concat(c.reasoning)
  if reasoning and (reasoning ~= "" or msg.tool_calls) then msg[c.field] = reasoning end
  if #c.details > 0 then
    msg.reasoning_details = {}
    for i, d in ipairs(c.details) do
      for k, parts in pairs(d.parts) do d.fields[k] = table.concat(parts) end
      msg.reasoning_details[i] = d.fields
    end
  end
  return msg, { usage = c.usage, finish = c.finish }
end

-- Ids the provider lists in GET /models, or in models_url under the key models_list, for providers
-- whose /models is not the list to use. A provider's models_filter(entry) says which entries are chat.
-- Returns a list or nil, err.
function M.models(provider, opts)
  local done, out, headers = future.new(), {}, {}
  local url = provider.models_url or provider.base_url .. "/models"
  if context.origin(url) == context.origin(provider.base_url) then -- the key and headers never go to another host
    if provider.api_key then headers[1] = "Authorization: Bearer " .. provider.api_key end
    for k, v in pairs(provider.headers or {}) do headers[#headers + 1] = k .. ": " .. v end
  end
  local req = core.http({
    url = url, headers = headers, idle_s = (opts and opts.idle_s) or 20,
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
  local filter = provider.models_filter
  for _, m in ipairs(tbl(tbl((core.json_decode(body)))[provider.models_list or "data"])) do
    if str(tbl(m).id) and (type(filter) ~= "function" or filter(m)) then ids[#ids + 1] = m.id end
  end
  if #ids == 0 then return nil, "the provider listed no models" end
  table.sort(ids)
  return ids
end

return M
