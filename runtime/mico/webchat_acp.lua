-- ACP direct-chat turns for `mico ui`.
local acp = require("mico.acp")
local bots = require("mico.bots")
local core = require("mico.core")
local future = require("mico.future")
local store = require("mico.store")
local Turn = require("mico.turn")
local util = require("mico.util")
local worker = require("mico.worker")

return function(deps)
  local turns = deps.turns
  local make_ui = deps.make_ui
  local ensure_run = deps.ensure_run
  local refuse = deps.refuse
  local MAX_ARGS = deps.MAX_ARGS
  local MAX_RESULT = deps.MAX_RESULT

  local function acp_tool_args(input)
    if input == nil or input == core.null then return nil end
    local s = type(input) == "string" and input or core.json_encode(input)
    if not s then return nil end
    return util.utf8(util.cut(s, MAX_ARGS))
  end

  local function acp_tool_result(output, content, status)
    local text
    if output ~= nil and output ~= core.null then
      text = type(output) == "string" and output or core.json_encode(output)
    elseif type(content) == "table" and #content > 0 then
      local parts = {}
      for _, block in ipairs(content) do
        if type(block) == "table" then
          if block.type == "content" and type(block.content) == "table" and type(block.content.text) == "string" then
            parts[#parts + 1] = block.content.text
          elseif block.type == "text" and type(block.text) == "string" then
            parts[#parts + 1] = block.text
          elseif block.type == "diff" and type(block.path) == "string" then
            parts[#parts + 1] = "diff: " .. block.path
          end
        end
      end
      text = #parts > 0 and table.concat(parts, "\n") or core.json_encode(content)
    end
    if text then
      text = util.utf8(util.cut(text, MAX_RESULT))
      if (status == "failed" or status == "error") and not text:match("^error:") then
        text = "error: " .. text
      end
      return text
    end
    if status == "failed" or status == "error" then return "error: failed" end
    if status == "completed" then return "" end
    return nil
  end

  local function acp_permission_question(engine, params)
    local tc = type(params.toolCall) == "table" and params.toolCall or params
    local what = util.oneline(tc.title or tc.kind or "tool", 120)
    local q = ("Allow %s to run %s?"):format(engine, what)
    local details = acp_tool_args(tc.rawInput or tc.input or params.rawInput)
    if details and details ~= "" and details ~= "{}" then
      q = q .. "\n" .. util.cut(details, 500)
    end
    return q
  end

  local ACP_EDITS_KINDS = { read = true, search = true, fetch = true, think = true, edit = true }

  local function should_auto_approve_acp(mode, params)
    if mode == "full" then return true end
    local raw_kind = type(params) == "table" and ((type(params.toolCall) == "table" and params.toolCall.kind) or params.kind) or ""
    local tc_kind = type(raw_kind) == "string" and raw_kind:lower() or ""
    if mode == "commands" then return tc_kind ~= "delete" end
    if mode == "edits" then return ACP_EDITS_KINDS[tc_kind] == true end
    return false
  end

  local function send_acp(id, c, b, engine, cwd, workspace_id, joins, text, ref, project_cwd, approval_mode)
    if not acp.supported(engine) then
      refuse(400, "agent " .. engine .. " does not support direct ACP chat")
    end
    if b then
      local ok_s, serr = pcall(bots.ensure_default_skills, b)
      if not ok_s then refuse(409, tostring(serr)) end
    end
    local prof = worker.profile(engine)
    local chosen_model = ref or (c and c.model) or (prof and prof.defaults and prof.defaults.model) or nil
    ensure_run()
    if not id then
      id = store.create_chat(cwd, chosen_model, workspace_id, b and b.id or nil, engine, project_cwd)
    else
      if joins then store.set_chat_workspace(id, workspace_id) end
      if ref and ref ~= c.model then store.set_chat_model(id, ref) end
    end
    local user_row = store.add_message(id, core.json_encode({ role = "user", content = util.utf8(text) }))
    local t = { turn = Turn.new(), acp = true, cwd = cwd, busy = true, text = {}, thought = {}, log = {},
      live_tools = {}, live_tools_by_id = {}, at = 0, approval_mode = approval_mode }
    turns[id] = t
    local ui = make_ui(t)
    future.go(function()
      local client, err = acp.acquire(engine, cwd)
      if not client then return nil, err end
      local sid = c and c.ext_session_id
      local fresh_session = false
      client.loaded_sessions = client.loaded_sessions or {}
      client.session_models = client.session_models or {}
      if sid and not client.loaded_sessions[sid] then
        if client.capabilities and client.capabilities.loadSession then
          local ok_load = client:load_session(sid, cwd)
          if ok_load then
            client.loaded_sessions[sid] = true
          else
            sid = nil
          end
        else
          sid = nil
        end
      end
      if not sid then
        local nerr
        sid, nerr = client:new_session(cwd)
        if not sid then return nil, nerr end
        client.loaded_sessions[sid] = true
        store.set_chat_ext_session(id, sid)
        fresh_session = true
      end
      if chosen_model and client.session_models[sid] ~= chosen_model then
        local ok_m, merr = client:set_model(sid, chosen_model)
        if ok_m or (merr and merr:lower():find("method not found", 1, true)) then
          client.session_models[sid] = chosen_model
        else
          ui.notify("! model: " .. tostring(merr))
        end
      end
      local prompt_text = (b and fresh_session) and (bots.acp_context(b) .. "\n\n---\n\n" .. text) or text
      local res, perr = client:prompt(sid, prompt_text, {
        turn = t.turn,
        on_text = function(s) t.text[#t.text + 1] = util.printable(s) end,
        on_thought = function(s) t.thought[#t.thought + 1] = util.printable(s) end,
        on_tool = function(ev)
          local now = core.now()
          local tl = ev.id and t.live_tools_by_id[ev.id]
          if not tl then
            tl = {
              id = ev.id,
              kind = type(ev.kind) == "string" and ev.kind or nil,
              name = util.utf8(ev.title or ev.kind or "tool"),
              args = acp_tool_args(ev.input),
              status = ev.status,
              started_at = now,
              at = now,
            }
            t.live_tools[#t.live_tools + 1] = tl
            if ev.id then t.live_tools_by_id[ev.id] = tl end
          else
            if type(ev.kind) == "string" then tl.kind = ev.kind end
            if ev.title or ev.kind then tl.name = util.utf8(ev.title or ev.kind) end
            if ev.input ~= nil and ev.input ~= core.null then tl.args = acp_tool_args(ev.input) end
            if ev.status ~= nil then tl.status = ev.status end
            tl.at = now
          end
          local res_str = acp_tool_result(ev.output, ev.content, ev.status)
          if res_str ~= nil and (res_str ~= "" or tl.result == nil) then
            tl.result = res_str
          end
        end,
        on_permission = function(params)
          if should_auto_approve_acp(t.approval_mode, params) then
            if t.turn.cancelled then return false end
            ui.notify("auto-approved (" .. engine .. "): " .. util.oneline(acp_permission_question(engine, params), 100))
            return true
          end
          local perm_options = {}
          if type(params.options) == "table" then
            for _, o in ipairs(params.options) do
              if type(o) == "table" and type(o.optionId) == "string" and o.optionId ~= "" then
                perm_options[#perm_options + 1] = {
                  id = util.utf8(o.optionId),
                  label = util.utf8(util.oneline(o.name or o.kind or o.optionId, 60)),
                  kind = type(o.kind) == "string" and o.kind or nil,
                }
              end
            end
          end
          return ui.approve(acp_permission_question(engine, params), #perm_options > 0 and perm_options or nil)
        end,
      })
      if not res then return nil, perr end
      return res
    end):on_done(function(f)
      local ok, res, err = f.value[1], f.value[2], f.value[3]
      if not ok then res, err = nil, res end
      local is_cancel = t.turn.cancelled or err == "cancelled" or (res and res.stop_reason == "cancelled")
      local answer = res and res.text or table.concat(t.text)
      local has_tools = #t.live_tools > 0
      if is_cancel then
        t.error = "interrupted"
      elseif err then
        t.error = util.utf8(util.printable(err))
      end
      if has_tools then
        local calls = {}
        for i, tl in ipairs(t.live_tools) do
          local call_id = tl.id or ("acp_" .. i)
          calls[i] = {
            id = call_id,
            type = "function",
            ["function"] = {
              name = util.utf8(tl.name or "tool"),
              arguments = tl.args or "{}",
            },
          }
        end
        store.add_message(id, core.json_encode({ role = "assistant", tool_calls = calls }))
        for i, tl in ipairs(t.live_tools) do
          local result = tl.result
          if result == nil and not err and not is_cancel then result = "" end
          if result ~= nil then
            store.add_message(id, core.json_encode({
              role = "tool",
              tool_call_id = calls[i].id,
              content = util.utf8(result),
            }))
          end
        end
      end
      if is_cancel then
        store.add_message(id, core.json_encode({ role = "assistant", content = util.utf8(answer .. "[interrupted by the user]") }))
      elseif answer ~= "" then
        store.add_message(id, core.json_encode({ role = "assistant", content = util.utf8(answer) }))
      elseif err and not has_tools then
        store.delete_message(user_row)
        t.lost = util.utf8(text)
      end
      if res and type(res.usage) == "table" then
        local u = res.usage
        local tin = tonumber(u.inputTokens or u.input_tokens or u.prompt_tokens or u.input)
        local tout = tonumber(u.outputTokens or u.output_tokens or u.completion_tokens or u.output)
        local tcached = tonumber(u.cachedReadTokens or u.cacheReadTokens or u.cached_tokens or u.cache_hit or u.prompt_cache_hit_tokens)
        if tin or tout or tcached then
          store.set_chat_usage(id, tin, tout, tcached)
        end
      end
      t.busy, t.approval, t.live_tools, t.live_tools_by_id, t.text, t.thought = false, nil, nil, nil, nil, nil
    end)
    return { id = id }
  end

  return { send = send_acp }
end
