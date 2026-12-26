-- Direct CLI JSONL chat turns for `teia ui` (non-ACP agents such as claude, codex, pi).
local bots = require("teia.bots")
local core = require("teia.core")
local future = require("teia.future")
local store = require("teia.store")
local Turn = require("teia.turn")
local util = require("teia.util")
local worker = require("teia.worker")

local STDERR_TAIL = 4096

local M = {}

function M.supported(engine)
  local p = type(engine) == "string" and worker.profile(engine) or nil
  if not p or type(p.command) ~= "function" or type(p.on_line) ~= "function" then
    return false
  end
  if p.bin and not util.which(p.bin) then return false end
  return true
end

function M.new(deps)
  local turns = deps.turns
  local ensure_run = deps.ensure_run
  local refuse = deps.refuse
  local on_turn_done = deps.on_turn_done
  local MAX_ARGS = deps.MAX_ARGS
  local MAX_RESULT = deps.MAX_RESULT
  local MAX_TEXT = deps.MAX_TEXT

  local function cli_args(input, detail)
    local s
    if input ~= nil and input ~= core.null then
      s = type(input) == "string" and input or core.json_encode(input)
    elseif type(detail) == "string" and detail ~= "" then
      s = detail
    end
    if not s then return nil end
    return util.utf8(util.cut(s, MAX_ARGS))
  end

  local function cli_result(output, status)
    if output ~= nil and output ~= core.null then
      local text = type(output) == "string" and output or core.json_encode(output)
      if text then
        text = util.utf8(util.cut(text, MAX_RESULT))
        if (status == "failed" or status == "error") and not text:match("^error:") then
          text = "error: " .. text
        end
        return text
      end
    end
    if status == "failed" or status == "error" then return "error: failed" end
    if status == "done" or status == "completed" then return "" end
    return nil
  end

  local function send_cli(id, c, b, engine, cwd, workspace_id, joins, text, ref, project_cwd, approval_mode)
    if not M.supported(engine) then
      refuse(400, "agent " .. tostring(engine) .. " is not available for direct chat")
    end
    if b then
      local ok_s, serr = pcall(bots.ensure_default_skills, b)
      if not ok_s then refuse(409, tostring(serr)) end
    end
    local prof = worker.profile(engine)
    local chosen_model = ref or (c and c.model) or (prof and prof.defaults and prof.defaults.model) or nil
    local sid = c and c.ext_session_id or nil
    local fresh_session = sid == nil
    local prompt_text = (b and fresh_session) and (bots.acp_context(b) .. "\n\n---\n\n" .. text) or text
    local mode = approval_mode == "read" and "read" or "edit"
    local ok_cmd, cmd = pcall(prof.command, {
      prompt = prompt_text,
      cwd = cwd,
      mode = mode,
      model = chosen_model,
      session = sid,
    })
    if not ok_cmd then refuse(400, tostring(cmd)) end

    ensure_run()
    if not id then
      id = store.create_chat(cwd, chosen_model, workspace_id, b and b.id or nil, engine, project_cwd)
    else
      if joins then store.set_chat_workspace(id, workspace_id) end
      if ref and ref ~= c.model then store.set_chat_model(id, ref) end
    end
    local user_row = store.add_message(id, core.json_encode({ role = "user", content = util.utf8(text) }))
    local t = {
      turn = Turn.new(),
      cli = true,
      cwd = cwd,
      busy = true,
      text = {},
      log = {},
      live_tools = {},
      live_tools_by_id = {},
      live_subagents = {},
      live_subagents_by_id = {},
      at = 0,
      approval_mode = approval_mode,
    }
    turns[id] = t

    future.go(function()
      local done = future.new()
      local result, errtail = {}, ""
      local parse_error
      local seen_sid, seen_model = sid, chosen_model
      local seen_child_tools = {}

      local function subagent_status(st)
        if st == "error" or st == "failed" then return "error" end
        if st == "done" or st == "completed" then return "done" end
        return "running"
      end

      local function ensure_live_subagent(sid_key)
        local sa = t.live_subagents_by_id[sid_key]
        if not sa then
          sa = {
            id = sid_key,
            role = "Subagent",
            status = "running",
            steps = 0,
            tokens_in = 0,
            tokens_out = 0,
            actions = core.json_array(),
          }
          t.live_subagents[#t.live_subagents + 1] = sa
          t.live_subagents_by_id[sid_key] = sa
        end
        return sa
      end

      local function append_subagent_action(sa, act_name, act_detail)
        sa.steps = (sa.steps or 0) + 1
        local name_s = util.utf8(util.oneline(tostring(act_name), 60))
        local detail_s = type(act_detail) == "string" and util.utf8(util.oneline(act_detail, 120)) or ""
        sa.actions[#sa.actions + 1] = { name = name_s, detail = detail_s, step = sa.steps }
        if #sa.actions > 40 then table.remove(sa.actions, 1) end
        sa.last_action = detail_s ~= "" and (name_s .. " " .. detail_s) or name_s
      end

      local function clean_subagent_summary(output)
        if type(output) ~= "string" or output == "" then return nil end
        local inner = output:match("<task_result>(.-)</task_result>")
        if not inner then
          inner = output:gsub("</?task_result>", "")
          inner = inner:gsub("task_id:%s*ses_[%w_-]+[^\r\n]*", "")
        end
        return util.truncate_summary(inner)
      end

      local function emit(ev)
        if type(ev) ~= "table" then return end
        if ev.parent_id ~= nil and ev.parent_id ~= "" then
          local pid = tostring(ev.parent_id)
          local sa = ensure_live_subagent(pid)
          if type(ev.model) == "string" and ev.model ~= "" then sa.model = ev.model end
          if tonumber(ev.tokens_in) then sa.tokens_in = tonumber(ev.tokens_in) end
          if tonumber(ev.tokens_out) then sa.tokens_out = (sa.tokens_out or 0) + tonumber(ev.tokens_out) end
          if ev.kind == "text" then
            local chunk = type(ev.input) == "string" and ev.input
              or (type(ev.detail) == "string" and ev.detail or nil)
            local sum = util.truncate_summary(chunk)
            if sum then
              sa.summary = sum
              sa.steps = (sa.steps or 0) + 1
            end
          elseif ev.title then
            local child_key = ev.id ~= nil and (pid .. "\0" .. tostring(ev.id)) or nil
            if not child_key or not seen_child_tools[child_key] then
              if child_key then seen_child_tools[child_key] = true end
              append_subagent_action(sa, ev.title, ev.detail)
            end
          end
          return
        end
        if ev.kind == "text" then
          local chunk = type(ev.input) == "string" and ev.input
            or (type(ev.detail) == "string" and ev.detail or nil)
          if chunk and chunk ~= "" then
            local clean = util.printable(chunk)
            if ev.append then
              t.text[#t.text + 1] = clean
            else
              t.text = { clean }
            end
          end
          return
        end
        local now = core.now()
        local ev_id = ev.id ~= nil and tostring(ev.id) or nil
        if ev.subagent_update == true then
          local sa = ev_id and t.live_subagents_by_id[ev_id]
          if not sa and ev_id then
            for _, cand in ipairs(t.live_subagents) do
              if cand.subagent_id == ev_id then
                sa = cand
                break
              end
            end
          end
          if sa then
            if ev.status ~= nil then sa.status = subagent_status(ev.status) end
            if type(ev.summary) == "string" and ev.summary ~= "" then
              local sum = util.truncate_summary(ev.summary)
              if sum then sa.summary = sum end
            end
            if type(ev.subagent_id) == "string" and ev.subagent_id ~= "" then sa.subagent_id = ev.subagent_id end
            if type(ev.log_path) == "string" and ev.log_path ~= "" then sa.log_path = ev.log_path end
            if type(ev.model) == "string" and ev.model ~= "" then sa.model = ev.model end
          end
          local tl_id = (sa and sa.id) or ev_id
          local tl = tl_id and t.live_tools_by_id[tl_id]
          if tl and ev.status ~= nil then
            tl.status = ev.status
            tl.at = now
          end
          return
        end
        local tl = ev_id and t.live_tools_by_id[ev_id]
        if not tl then
          tl = {
            id = ev_id,
            kind = type(ev.kind) == "string" and ev.kind or nil,
            name = util.utf8(ev.title or ev.kind or "tool"),
            args = cli_args(ev.input, ev.detail),
            status = ev.status,
            started_at = now,
            at = now,
          }
          t.live_tools[#t.live_tools + 1] = tl
          if ev_id then t.live_tools_by_id[ev_id] = tl end
        else
          if type(ev.kind) == "string" then tl.kind = ev.kind end
          if ev.title or ev.kind then tl.name = util.utf8(ev.title or ev.kind) end
          if ev.input ~= nil and ev.input ~= core.null then
            tl.args = cli_args(ev.input, ev.detail)
          end
          if ev.status ~= nil then tl.status = ev.status end
          tl.at = now
        end
        local res_str = cli_result(ev.output, ev.status)
        if res_str ~= nil and (res_str ~= "" or tl.result == nil) then
          tl.result = res_str
        end
        if ev.kind == "subagent" then
          local sa_id = ev_id or ("sa_" .. (#t.live_subagents + 1))
          local sa = ensure_live_subagent(sa_id)
          local role = ev.role or ev.detail or ev.title
          if type(role) == "string" and role ~= "" and (sa.role == "Subagent" or type(ev.role) == "string") then
            sa.role = util.utf8(util.oneline(role, 120))
          end
          if type(ev.model) == "string" and ev.model ~= "" and not sa.model then
            sa.model = ev.model
          end
          if ev.status ~= nil then sa.status = subagent_status(ev.status) end
          if type(ev.subagent_id) == "string" and ev.subagent_id ~= "" then sa.subagent_id = ev.subagent_id end
          if type(ev.log_path) == "string" and ev.log_path ~= "" then sa.log_path = ev.log_path end
          if type(ev.actions) == "table" and #ev.actions > 0 then
            sa.actions = core.json_array()
            sa.steps = 0
            local first_idx = math.max(1, #ev.actions - 40 + 1)
            for i = first_idx, #ev.actions do
              local a = ev.actions[i]
              if type(a) == "table" and a.name then
                append_subagent_action(sa, a.name, a.detail)
              end
            end
            sa.steps = #ev.actions
          end
          if not sa.summary and ev.subagent_async ~= true then
            local sum = clean_subagent_summary(ev.output)
            if sum then sa.summary = sum end
          end
        elseif ev_id and t.live_subagents_by_id[ev_id] then
          local sa = t.live_subagents_by_id[ev_id]
          if ev.subagent_async == true then
            sa.status = "running"
          else
            sa.status = subagent_status(ev.status)
            if not sa.summary then
              local sum = clean_subagent_summary(ev.output)
              if sum then sa.summary = sum end
            end
          end
          if type(ev.model) == "string" and ev.model ~= "" then sa.model = ev.model end
          if type(ev.subagent_id) == "string" and ev.subagent_id ~= "" then sa.subagent_id = ev.subagent_id end
          if type(ev.log_path) == "string" and ev.log_path ~= "" then sa.log_path = ev.log_path end
        end
      end

      local on_out, flush_out = util.line_splitter(function(line)
        if parse_error then return end
        local ok, perr = pcall(prof.on_line, line, result, emit)
        if not ok then
          parse_error = "cannot parse the output: " .. tostring(perr)
          return
        end
        if type(result.session_id) == "string" and result.session_id ~= "" and result.session_id ~= seen_sid then
          seen_sid = result.session_id
          store.set_chat_ext_session(id, seen_sid)
        end
        if type(result.model) == "string" and result.model ~= "" and result.model ~= seen_model then
          seen_model = result.model
          store.set_chat_model(id, seen_model)
        end
      end)
      local on_err, flush_err = util.line_splitter(function(line)
        errtail = (errtail .. line .. "\n"):sub(-STDERR_TAIL)
      end)

      local proc, perr = core.process({
        argv = util.resolve_argv(cmd.argv),
        stdin = cmd.stdin,
        env = cmd.env,
        cwd = cwd,
        on_stdout = on_out,
        on_stderr = on_err,
        on_exit = function(code, signal, reason)
          flush_out()
          flush_err()
          done:resolve({ code = code, signal = signal, reason = reason })
        end,
      })
      if not proc then return nil, perr end
      local off = t.turn:on_cancel(function() proc:kill() end)
      if t.turn.cancelled then proc:kill() end
      done:wait_done()
      off()

      local ex = done.value
      if ex.reason then
        result.error = ex.reason == "cancelled" and "cancelled" or ("stopped by teia: " .. tostring(ex.reason))
      elseif t.turn.cancelled then
        result.error = "cancelled"
      elseif ex.signal ~= 0 then
        result.error = "process killed by signal " .. tostring(ex.signal)
      elseif parse_error then
        result.error = parse_error
      elseif not result.error and ex.code ~= 0 then
        result.error = errtail ~= "" and util.oneline(errtail, 200) or ("exited with code " .. tostring(ex.code))
      elseif not result.error and result.text == nil and #t.live_tools == 0 then
        result.error = "the agent finished without a final answer"
      end
      if result.error then return result, result.error end
      return result
    end):on_done(function(f)
      local ok, res, err = f.value[1], f.value[2], f.value[3]
      if not ok then res, err = nil, res end
      local is_cancel = t.turn.cancelled or err == "cancelled"
      local answer = res and res.text or table.concat(t.text)
      if MAX_TEXT and #answer > MAX_TEXT then answer = util.cut(answer, MAX_TEXT) end
      local has_tools = #t.live_tools > 0
      if is_cancel then
        t.error = "interrupted"
      elseif err then
        t.error = util.utf8(util.printable(err))
      end
      if has_tools then
        local calls = {}
        for i, tl in ipairs(t.live_tools) do
          local call_id = tl.id or ("cli_" .. i)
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
          local r = tl.result
          if r == nil and not err and not is_cancel then r = "" end
          if r ~= nil then
            store.add_message(id, core.json_encode({
              role = "tool",
              tool_call_id = calls[i].id,
              content = util.utf8(r),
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
        local tin, tout = tonumber(u.input), tonumber(u.output)
        if tin or tout then
          store.set_chat_usage(id, tin, tout, nil)
        end
      end
      t.busy, t.approval, t.live_tools, t.live_tools_by_id, t.live_subagents, t.live_subagents_by_id, t.text, t.thought = false, nil, nil, nil, nil, nil, nil, nil
      if on_turn_done then on_turn_done(id, t) end
    end)

    return { id = id }
  end

  return { send = send_cli }
end

return M
