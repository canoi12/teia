-- Direct CLI JSONL chat turns for `teia ui` (non-ACP agents such as claude, codex, pi).
local bots = require("teia.bots")
local core = require("teia.core")
local effort = require("teia.effort")
local files = require("teia.files")
local future = require("teia.future")
local policy = require("teia.policy")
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
  local make_ui = deps.make_ui
  local ensure_run = deps.ensure_run
  local refuse = deps.refuse
  local finish_direct_turn = deps.finish_direct_turn
  local MAX_ARGS = deps.MAX_ARGS
  local MAX_RESULT = deps.MAX_RESULT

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

  local function separates_shell(prof)
    return prof ~= nil and (prof.separates_shell == true or (prof.defaults and prof.defaults.separates_shell == true))
  end

  local function cli_input_path(q)
    local inp = type(q) == "table" and type(q.input) == "table" and q.input or nil
    if not inp then return nil end
    for _, k in ipairs({ "file_path", "path", "notebook_path" }) do
      if type(inp[k]) == "string" and inp[k] ~= "" then return inp[k] end
    end
    return nil
  end

  local function cli_policy_decision(pol, q, cwd)
    local kind = type(q) == "table" and q.kind or nil
    local path = cli_input_path(q)
    local outside = path ~= nil and not files.in_project(path, cwd)
    if kind == "edit" then
      local d = policy.decide(pol, "write_project")
      if d == "deny" then return "deny", "write_project" end
      if outside then
        local do_out = policy.decide(pol, "read_outside")
        if do_out == "deny" then return "deny", "read_outside" end
        if d == "ask" or do_out == "ask" then return "ask", "read_outside" end
        return "allow", "write_project"
      end
      return d, "write_project"
    elseif kind == "cmd" then
      return policy.decide(pol, "run_command"), "run_command"
    elseif kind == "read" then
      if outside then return policy.decide(pol, "read_outside"), "read_outside" end
      return policy.decide(pol, "read_project"), "read_project"
    end
    return "ask", "policy"
  end

  local function send_cli(id, c, b, engine, cwd, workspace_id, joins, text, ref, project_cwd, approval_mode, pol, sent_at, req_effort)
    if not M.supported(engine) then
      refuse(400, "agent " .. tostring(engine) .. " is not available for direct chat")
    end
    if b then
      local ok_s, serr = pcall(bots.ensure_default_skills, b)
      if not ok_s then
        if util.is_status_error(serr) then error(serr, 0) end
        refuse(409, tostring(serr))
      end
    end
    local prof = worker.profile(engine)
    local chosen_model = ref or (c and c.model) or (prof and prof.defaults and prof.defaults.model) or nil
    -- What the conversation has, unless this message changes it.
    local chat_effort = req_effort or (c and c.effort) or ""
    if chat_effort == "" then chat_effort = nil end
    local level, unavailable = effort.resolve(engine, prof, chosen_model, chat_effort)
    local sid = c and c.ext_session_id or nil
    local fresh_session = sid == nil
    local prompt_text = (b and fresh_session) and (bots.acp_context(b) .. "\n\n---\n\n" .. text) or text
    local function command(mode, ask)
      local ok_cmd, cmd = pcall(prof.command, {
        prompt = prompt_text,
        cwd = cwd,
        mode = mode,
        ask = ask,
        model = chosen_model,
        effort = level,
        session = sid,
        live = true,
      })
      if not ok_cmd then refuse(400, tostring(cmd)) end
      return cmd
    end
    local cmd
    local want_read = false
    if pol ~= nil then
      local d_write = policy.decide(pol, "write_project")
      local d_cmd = policy.decide(pol, "run_command")
      want_read = d_write == "deny" and d_cmd == "deny" and not (prof and prof.no_read_only)
      if type(prof.approvals) == "table" and not want_read then
        cmd = command("edit", d_write == "allow" and "edits" or "ask")
        if not cmd.approvals then
          if type(cmd.cleanup) == "function" then pcall(cmd.cleanup) end
          cmd = nil
        end
      end
      cmd = cmd or command(want_read and "read" or "edit")
    else
      local edits = approval_mode == "edits" or approval_mode == "commands" or approval_mode == "full"
      if type(prof.approvals) == "table" and (edits or approval_mode == "ask") then
        cmd = command("edit", edits and "edits" or "ask")
        -- A command replaced in the configuration may not know about questions.
        if not cmd.approvals then
          if type(cmd.cleanup) == "function" then pcall(cmd.cleanup) end
          cmd = nil
        end
      end
      -- Without questions, "ask" is read-only; so is anything unknown (fail safe).
      cmd = cmd or command(edits and "edit" or "read")
    end
    local asks = cmd.approvals == true
    local cant = {}
    if pol ~= nil and not want_read and not asks then
      if policy.decide(pol, "write_project") == "deny" then cant[#cant + 1] = "write_project" end
      if policy.decide(pol, "run_command") == "deny" and not separates_shell(prof) then cant[#cant + 1] = "run_command" end
    end
    local function cleanup_cmd()
      if cmd and type(cmd.cleanup) == "function" then
        local fn = cmd.cleanup
        cmd.cleanup = nil
        pcall(fn)
      end
    end

    local ok_start, start_err = pcall(function()
      ensure_run()
      if not id then
        id = store.create_chat(cwd, chosen_model, workspace_id, b and b.id or nil, engine, project_cwd)
      else
        if joins then store.set_chat_workspace(id, workspace_id) end
        if ref and ref ~= c.model then store.set_chat_model(id, ref) end
      end
      if req_effort then store.set_chat_effort(id, chat_effort) end
      local user_row = store.add_message(id, core.json_encode({ role = "user", content = util.utf8(text) }), sent_at)
      local turn = Turn.new()
      turn.policy = pol
      local t = {
        turn = turn,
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
        policy = pol,
      }
      turns[id] = t
      local ui = make_ui(t)
      if unavailable and chat_effort then
        ui.notify(("! %s has no effort %s: %s"):format(chosen_model or engine, unavailable, level and "using " .. level or "it has no levels"))
      end
      if #cant > 0 then
        ui.notify(("! policy warning: %s cannot enforce %s"):format(engine, table.concat(cant, ", ")))
      end

      future.go(function()
        local ok_run, r1, r2 = xpcall(function()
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

          local proc, perr
          local exited = false
          local open = {} -- questions of the agent without an answer yet, by its id

          local function withdraw(rid)
            local a = open[rid]
            if not a then return end
            open[rid], a.withdrawn = nil, true
            if a.future then a.future:resolve(false) end
          end

          local function on_request(q)
            if q.finished then return proc:close_stdin() end
            if q.withdrawn then return withdraw(q.withdrawn) end
            if q.refuse then return proc:write(prof.approvals.answer(q, false, q.refuse)) end
            local auto
            if pol ~= nil then
              local dec, cap = cli_policy_decision(pol, q, cwd)
              if dec == "deny" then
                return proc:write(prof.approvals.answer(q, false, "policy denies " .. cap))
              end
              auto = not t.turn.cancelled and dec == "allow"
            elseif type(prof.approvals.auto_approve) == "function" then
              auto = not t.turn.cancelled and prof.approvals.auto_approve(q, approval_mode, cwd)
            else
              -- What the agent still asks with its edits accepted is outside the project or protected: only
              -- "full" allows that without a question.
              auto = not t.turn.cancelled and (approval_mode == "full" or approval_mode == "commands" and q.kind == "cmd")
            end
            if auto then
              return proc:write(prof.approvals.answer(q, true))
            end
            local a = {}
            open[q.id] = a
            future.go(function()
              return ui.approve(("Allow %s to use %s?\n%s"):format(engine, util.oneline(q.name, 120), q.text), nil, a)
            end):on_done(function(f)
              if a.withdrawn then return end
              open[q.id] = nil
              if t.turn.cancelled then return end
              proc:write(prof.approvals.answer(q, f.value[1] and f.value[2] == true))
            end)
          end

          local on_out, flush_out = util.line_splitter(function(line)
            if parse_error then return end
            local ok, lerr = pcall(function()
              prof.on_line(line, result, emit)
              local held, size = result.context, result.context_size
              t.context = (held or size) and { input = held and held.input, output = held and held.output,
                cache_hit = held and held.cache_hit, size = size } or nil
              local q = asks and prof.approvals.read(line)
              if q then on_request(q) end
            end)
            if not ok then
              parse_error = "cannot parse the output: " .. tostring(lerr)
              if asks then proc:kill() end -- it would wait for input forever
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

          proc, perr = core.process({
            argv = util.resolve_argv(cmd.argv),
            stdin = asks or cmd.stdin,
            env = cmd.env,
            cwd = cwd,
            on_stdout = on_out,
            on_stderr = on_err,
            on_exit = function(code, signal, reason)
              exited = true
              flush_out()
              flush_err()
              done:resolve({ code = code, signal = signal, reason = reason })
            end,
          })
          if not proc then return nil, perr end
          if asks and not proc:write(cmd.stdin) then
            parse_error = "cannot send the message to the agent"
            proc:kill()
          end
          local function stop_proc()
            if exited then return end
            if asks and type(prof.approvals.cancel) == "function" then
              prof.approvals.cancel(proc, function() return exited end)
            else
              proc:kill()
            end
          end
          local off = t.turn:on_cancel(stop_proc)
          done:wait_done()
          off()
          while next(open) do withdraw((next(open))) end

          local ex = done.value
          if parse_error and not t.turn.cancelled then
            result.error = parse_error
          elseif ex.reason then
            result.error = ex.reason == "cancelled" and "cancelled" or ("stopped by teia: " .. tostring(ex.reason))
          elseif t.turn.cancelled then
            result.error = "cancelled"
          elseif ex.signal ~= 0 then
            result.error = "process killed by signal " .. tostring(ex.signal)
          elseif not result.error and ex.code ~= 0 then
            result.error = errtail ~= "" and util.oneline(errtail, 200) or ("exited with code " .. tostring(ex.code))
          elseif not result.error and result.text == nil and #t.live_tools == 0 then
            result.error = "the agent finished without a final answer"
          end
          if result.error then return result, result.error end
          return result
        end, debug.traceback)
        cleanup_cmd()
        if not ok_run then error(r1, 0) end
        return r1, r2
      end):on_done(function(f)
        finish_direct_turn(id, t, f, {
          call_prefix = "cli_",
          user_row = user_row,
          text = text,
        })
      end)
    end)
    if not ok_start then
      cleanup_cmd()
      error(start_err, 0)
    end

    return { id = id }
  end

  return { send = send_cli }
end

return M
