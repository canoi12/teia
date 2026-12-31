-- Codex direct-chat turns for `teia ui` via `codex app-server --stdio`.
local bots = require("teia.bots")
local codex_profile = require("teia.agents.codex")
local core = require("teia.core")
local effort = require("teia.effort")
local files = require("teia.files")
local future = require("teia.future")
local images = require("teia.images")
local policy = require("teia.policy")
local store = require("teia.store")
local Turn = require("teia.turn")
local util = require("teia.util")
local worker = require("teia.worker")

local STDERR_TAIL = 4096
local MAX_QUESTION = 8000

local POLICIES = {
  ask = { approvalPolicy = "untrusted", sandbox = "workspace-write", sandboxType = "workspaceWrite" },
  edits = { approvalPolicy = "untrusted", sandbox = "workspace-write", sandboxType = "workspaceWrite" },
  commands = { approvalPolicy = "on-request", sandbox = "workspace-write", sandboxType = "workspaceWrite" },
  full = { approvalPolicy = "never", sandbox = "danger-full-access", sandboxType = "dangerFullAccess" },
}

local M = {}

function M.supported(engine)
  local p = type(engine) == "string" and worker.profile(engine) or nil
  if not p or type(p.approvals) ~= "table" or p.approvals.protocol ~= "app-server" then
    return false
  end
  if p.bin and not util.which(p.bin) then return false end
  return true
end

function M.policy(approval_mode)
  local p = POLICIES[approval_mode] or POLICIES.ask
  return {
    approvalPolicy = p.approvalPolicy,
    sandbox = p.sandbox,
    sandboxPolicy = { type = p.sandboxType },
  }
end

local function separates_shell(prof)
  return prof ~= nil and (prof.separates_shell == true or (prof.defaults and prof.defaults.separates_shell == true))
end

local function policy_for_rules(pol)
  local d_write = policy.decide(pol, "write_project")
  local d_cmd = policy.decide(pol, "run_command")
  local d_out = policy.decide(pol, "read_outside")
  if d_write == "deny" and d_cmd == "deny" then
    return { approvalPolicy = "untrusted", sandbox = "read-only", sandboxPolicy = { type = "readOnly" } }
  elseif d_write == "allow" and d_cmd == "allow" and d_out == "allow" then
    return { approvalPolicy = "never", sandbox = "danger-full-access", sandboxPolicy = { type = "dangerFullAccess" } }
  elseif d_write == "allow" and d_cmd == "allow" then
    return { approvalPolicy = "on-request", sandbox = "workspace-write", sandboxPolicy = { type = "workspaceWrite" } }
  end
  return { approvalPolicy = "untrusted", sandbox = "workspace-write", sandboxPolicy = { type = "workspaceWrite" } }
end

local function non_empty(v)
  return type(v) == "string" and v ~= "" and v or nil
end

local function cap_text(text)
  return util.cap_question(text, MAX_QUESTION)
end

local function encode_args(v, max_args)
  if v == nil or v == core.null then return nil end
  local s = type(v) == "string" and v or core.json_encode(v)
  if not s then return nil end
  return util.utf8(util.cut(s, max_args))
end

local function encode_result(v, status, max_result)
  local text
  if v ~= nil and v ~= core.null then
    local s = type(v) == "string" and v or core.json_encode(v)
    if s then text = util.utf8(util.cut(s, max_result)) end
  end
  local failed = status == "error" or status == "failed" or status == "declined" or status == "interrupted"
  if text then
    if failed and not text:match("^error:") then text = "error: " .. text end
    return text
  end
  if failed then return "error: " .. tostring(status) end
  if status == "done" or status == "completed" then return "" end
  return nil
end

local function item_status(st)
  if st == "failed" or st == "declined" or st == "interrupted" then return "error" end
  if st == "completed" then return "done" end
  return "running"
end

local function file_change_args(item, max_args)
  if type(item.changes) ~= "table" then return nil end
  local paths = {}
  for _, ch in ipairs(item.changes) do
    if type(ch) == "table" and non_empty(ch.path) then
      paths[#paths + 1] = ch.path
    end
  end
  if #paths > 0 then
    return encode_args({ path = table.concat(paths, ", "), changes = item.changes }, max_args)
  end
  return encode_args(item.changes, max_args)
end

local function mcp_result_text(item, status, max_result)
  if type(item.error) == "table" and non_empty(item.error.message) then
    return encode_result(item.error.message, "error", max_result)
  end
  if type(item.result) == "table" then
    local content = item.result.content
    if type(content) == "table" and #content > 0 then
      local parts = {}
      for _, block in ipairs(content) do
        if type(block) == "table" and type(block.text) == "string" then
          parts[#parts + 1] = block.text
        end
      end
      if #parts > 0 then
        return encode_result(table.concat(parts, "\n"), status, max_result)
      end
    end
    return encode_result(item.result, status, max_result)
  end
  return encode_result(nil, status, max_result)
end

local function item_tool_info(item, max_args)
  local t = item.type
  if t == "commandExecution" then
    local inp = { command = item.command }
    if non_empty(item.cwd) then inp.cwd = item.cwd end
    return { kind = "cmd", name = "bash", args = encode_args(inp, max_args) }
  elseif t == "fileChange" then
    return { kind = "edit", name = "file_change", args = file_change_args(item, max_args) }
  elseif t == "mcpToolCall" then
    local srv, tool = non_empty(item.server), non_empty(item.tool)
    local name = (srv and tool) and (srv .. ":" .. tool) or tool or srv or "mcp"
    return { kind = "read", name = name, args = encode_args(item.arguments, max_args) }
  elseif t == "collabAgentToolCall" then
    local inp = { tool = item.tool }
    if non_empty(item.model) then inp.model = item.model end
    if non_empty(item.prompt) then inp.prompt = item.prompt end
    return { kind = "subagent", name = non_empty(item.tool) or "collab", args = encode_args(inp, max_args) }
  end
  return nil
end

local function file_changes_in_project(changes, cwd)
  if type(changes) ~= "table" or #changes == 0 then return false end
  for _, ch in ipairs(changes) do
    if type(ch) ~= "table" or not non_empty(ch.path) or not files.in_project(ch.path, cwd) then
      return false
    end
    if type(ch.kind) == "table" and ch.kind.type == "update" and non_empty(ch.kind.move_path) then
      if not files.in_project(ch.kind.move_path, cwd) then return false end
    end
  end
  return true
end

local function format_cmd_question(engine, params)
  local parts = { ("Allow %s to run command?"):format(engine) }
  if non_empty(params.command) then parts[#parts + 1] = params.command end
  if non_empty(params.cwd) then parts[#parts + 1] = "cwd: " .. params.cwd end
  if non_empty(params.reason) then parts[#parts + 1] = "reason: " .. params.reason end
  local net = type(params.networkApprovalContext) == "table" and params.networkApprovalContext or nil
  if net and non_empty(net.host) then
    local proto = non_empty(net.protocol)
    parts[#parts + 1] = "network: " .. (proto and (proto .. "://") or "") .. net.host
  end
  if params.kind == "humanCommand" then
    parts[#parts + 1] = "(requires explicit human approval)"
  end
  return cap_text(table.concat(parts, "\n"))
end

local function format_file_question(engine, params, item)
  local parts = { ("Allow %s to change files?"):format(engine) }
  if non_empty(params.reason) then parts[#parts + 1] = "reason: " .. params.reason end
  if non_empty(params.grantRoot) then parts[#parts + 1] = "grantRoot: " .. params.grantRoot end
  local changes = type(item) == "table" and type(item.changes) == "table" and item.changes or nil
  if changes then
    for _, ch in ipairs(changes) do
      if type(ch) == "table" and non_empty(ch.path) then
        local kind = type(ch.kind) == "table" and ch.kind.type or (type(ch.kind) == "string" and ch.kind or "change")
        parts[#parts + 1] = kind .. ": " .. ch.path
        if non_empty(ch.diff) then parts[#parts + 1] = ch.diff end
      end
    end
  elseif non_empty(params.itemId) then
    parts[#parts + 1] = "item: " .. params.itemId
  end
  return cap_text(table.concat(parts, "\n"))
end

local function format_permissions_question(engine, params)
  local parts = { ("Allow %s to use extra permissions?"):format(engine) }
  if non_empty(params.reason) then parts[#parts + 1] = "reason: " .. params.reason end
  if non_empty(params.cwd) then parts[#parts + 1] = "cwd: " .. params.cwd end
  if type(params.permissions) == "table" and next(params.permissions) ~= nil then
    local encoded = core.json_encode(params.permissions)
    if encoded then parts[#parts + 1] = encoded end
  end
  return cap_text(table.concat(parts, "\n"))
end

function M.new(deps)
  local turns = deps.turns
  local make_ui = deps.make_ui
  local ensure_run = deps.ensure_run
  local refuse = deps.refuse
  local finish_direct_turn = deps.finish_direct_turn
  local MAX_ARGS = deps.MAX_ARGS
  local MAX_RESULT = deps.MAX_RESULT

  local function send_codex(id, c, b, engine, cwd, workspace_id, joins, text, ref, project_cwd, approval_mode, pol_rules, sent_at, req_effort, pictures, image_ids)
    if not M.supported(engine) then
      refuse(400, "agent " .. tostring(engine) .. " does not support Codex app-server")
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
    local pol = pol_rules and policy_for_rules(pol_rules) or M.policy(approval_mode)
    local cant = {}
    if pol_rules ~= nil and pol.sandbox ~= "read-only" and not separates_shell(prof) then
      if policy.decide(pol_rules, "write_project") == "deny" then cant[#cant + 1] = "write_project" end
      if policy.decide(pol_rules, "run_command") == "deny" then cant[#cant + 1] = "run_command" end
    end

    ensure_run()
    if not id then
      id = store.create_chat(cwd, chosen_model, workspace_id, b and b.id or nil, engine, project_cwd)
    else
      if joins then store.set_chat_workspace(id, workspace_id) end
      if ref and ref ~= c.model then store.set_chat_model(id, ref) end
      -- A conversation the page opened has not chosen its agent yet: the first message does, and where it runs.
      if not c.engine then
        store.set_chat_blank(id, engine, cwd ~= c.cwd and cwd or nil)
        if chosen_model ~= c.model then store.set_chat_model(id, chosen_model) end
      end
    end
    if req_effort then store.set_chat_effort(id, chat_effort) end
    local user_row = store.add_message(id, core.json_encode({ role = "user", content = util.utf8(text), teia_images = image_ids }), sent_at)
    local turn = Turn.new()
    turn.policy = pol_rules
    local t = {
      turn = turn,
      cli = true,
      cwd = cwd,
      busy = true,
      text = {},
      log = {},
      live_tools = {},
      live_tools_by_id = {},
      at = 0,
      approval_mode = approval_mode,
      policy = pol_rules,
    }
    turns[id] = t
    local ui = make_ui(t)
    if unavailable and chat_effort then
      ui.notify("! " .. effort.unavailable(chosen_model or engine, unavailable, level))
    end
    if #cant > 0 then
      ui.notify(("! policy warning: %s cannot enforce %s"):format(engine, table.concat(cant, ", ")))
    end

    future.go(function()
      local next_id, pending, open = 0, {}, {}
      local proc, exited, exit_info = nil, false, nil
      local parse_error, write_error, last_error = nil, nil, nil
      local thread_id, turn_id, seen_model = sid, nil, chosen_model
      local items_by_id, result, errtail = {}, {}, ""
      local turn_done = future.new()
      local exit_done = future.new()
      local cancel_armed = false

      local function withdraw(rid)
        local a = open[rid]
        if not a then return end
        open[rid], a.withdrawn = nil, true
        if a.future then a.future:resolve(false) end
      end

      local function fail_all(msg)
        local p = pending
        pending = {}
        for _, f in pairs(p) do
          f:resolve({ error = { message = msg } })
        end
        while next(open) do withdraw((next(open))) end
        turn_done:resolve(false)
      end

      local function send_msg(msg)
        if exited or not proc then return nil, "codex app-server is closed" end
        local line, jerr = core.json_encode(msg)
        if not line then return nil, "JSON encode error: " .. tostring(jerr) end
        if not proc:write(line .. "\n") then
          write_error = write_error or "failed to write to codex app-server"
          fail_all(write_error)
          if not exited then pcall(function() proc:kill() end) end
          return nil, write_error
        end
        return true
      end

      local function request(method, params)
        next_id = next_id + 1
        local rid = next_id
        local f = future.new()
        pending[rid] = f
        local ok, werr = send_msg({ id = rid, method = method, params = params })
        if not ok then
          pending[rid] = nil
          return nil, werr
        end
        f:wait_done()
        local resp = f.value or {}
        if resp.error ~= nil and resp.error ~= core.null then
          local e = resp.error
          local msg = type(e) == "table" and (non_empty(e.message) or core.json_encode(e)) or tostring(e)
          return nil, msg
        end
        return resp.result
      end

      local function notify(method, params)
        local msg = params ~= nil and { method = method, params = params } or { method = method }
        return send_msg(msg)
      end

      local function ensure_live_tool(item)
        local item_id = item.id ~= nil and tostring(item.id) or nil
        local info = item_tool_info(item, MAX_ARGS)
        if not info then return nil end
        local now = core.now()
        local tl = item_id and t.live_tools_by_id[item_id]
        if not tl then
          tl = {
            id = item_id,
            kind = info.kind,
            name = util.utf8(info.name),
            args = info.args,
            status = item_status(item.status),
            started_at = now,
            at = now,
          }
          t.live_tools[#t.live_tools + 1] = tl
          if item_id then t.live_tools_by_id[item_id] = tl end
        else
          tl.kind = info.kind
          tl.name = util.utf8(info.name)
          if info.args ~= nil then tl.args = info.args end
          if item.status ~= nil then tl.status = item_status(item.status) end
          tl.at = now
        end
        return tl
      end

      local function ask_approval(req_id, question)
        local key = tostring(req_id)
        local a = {}
        open[key] = a
        local ok_ap, answer = pcall(ui.approve, question, nil, a)
        if a.withdrawn then return nil, true end
        open[key] = nil
        if t.turn.cancelled or exited then return nil, true end
        return ok_ap and answer == true, false
      end

      local function handle_server_request(msg)
        local req_id = msg.id
        local method = msg.method
        local params = type(msg.params) == "table" and msg.params or {}
        -- Run inside a task so waiting on ui.approve never blocks reading stdout.
        future.go(function()
          if exited then return end
          if method == "item/commandExecution/requestApproval" then
            local is_human = params.kind == "humanCommand"
            local has_net = params.networkApprovalContext ~= nil and params.networkApprovalContext ~= core.null
            local allow, skip = false, false
            if pol_rules ~= nil then
              local dec = policy.decide(pol_rules, "run_command")
              if dec == "deny" then
                allow = false
              elseif dec == "allow" and not is_human and not has_net and not t.turn.cancelled then
                allow = true
              else
                allow, skip = ask_approval(req_id, format_cmd_question(engine, params))
              end
            else
              local auto = not t.turn.cancelled and (
                (approval_mode == "full" and not is_human)
                or (approval_mode == "commands" and not is_human and not has_net)
              )
              allow = auto
              if not auto then
                allow, skip = ask_approval(req_id, format_cmd_question(engine, params))
              end
            end
            if not skip and not exited then
              send_msg({ id = req_id, result = { decision = allow and "accept" or "decline" } })
            end
          elseif method == "item/fileChange/requestApproval" then
            local item = params.itemId ~= nil and items_by_id[params.itemId] or nil
            local changes = type(item) == "table" and type(item.changes) == "table" and item.changes or nil
            local has_grant = params.grantRoot ~= nil and params.grantRoot ~= core.null and params.grantRoot ~= ""
            local allow, skip = false, false
            if pol_rules ~= nil then
              local dec = policy.decide(pol_rules, "write_project")
              local in_proj = not has_grant and file_changes_in_project(changes, cwd)
              if dec == "deny" then
                allow = false
              elseif not in_proj then
                local d_out = policy.decide(pol_rules, "read_outside")
                if d_out == "deny" then
                  allow = false
                elseif dec == "allow" and d_out == "allow" and not t.turn.cancelled then
                  allow = true
                else
                  allow, skip = ask_approval(req_id, format_file_question(engine, params, item))
                end
              elseif dec == "allow" and not t.turn.cancelled then
                allow = true
              else
                allow, skip = ask_approval(req_id, format_file_question(engine, params, item))
              end
            else
              local auto = not t.turn.cancelled and (
                approval_mode == "full"
                or ((approval_mode == "edits" or approval_mode == "commands")
                  and not has_grant and file_changes_in_project(changes, cwd))
              )
              allow = auto
              if not auto then
                allow, skip = ask_approval(req_id, format_file_question(engine, params, item))
              end
            end
            if not skip and not exited then
              send_msg({ id = req_id, result = { decision = allow and "accept" or "decline" } })
            end
          elseif method == "item/permissions/requestApproval" then
            local allow, skip = false, false
            if pol_rules ~= nil then
              local d_out = policy.decide(pol_rules, "read_outside")
              if d_out == "deny" then
                allow = false
              elseif d_out == "allow" and not t.turn.cancelled then
                allow = true
              else
                allow, skip = ask_approval(req_id, format_permissions_question(engine, params))
              end
            else
              local auto = not t.turn.cancelled and approval_mode == "full"
              allow = auto
              if not auto then
                allow, skip = ask_approval(req_id, format_permissions_question(engine, params))
              end
            end
            if not skip and not exited then
              local granted = allow and (type(params.permissions) == "table" and params.permissions or {}) or {}
              send_msg({ id = req_id, result = { permissions = granted, scope = "turn" } })
            end
          elseif method == "item/tool/requestUserInput" then
            send_msg({ id = req_id, result = { answers = {} } })
          elseif method == "mcpServer/elicitation/request" then
            send_msg({ id = req_id, result = { action = "decline" } })
          else
            send_msg({ id = req_id, error = { code = -32601, message = "not supported by teia" } })
          end
        end)
      end

      local function handle_notification(method, params)
        if method == "item/started" then
          local item = type(params.item) == "table" and params.item or nil
          if not item then return end
          if item.id ~= nil then items_by_id[item.id] = item end
          ensure_live_tool(item)
        elseif method == "item/agentMessage/delta" then
          if type(params.delta) == "string" and params.delta ~= "" then
            t.text[#t.text + 1] = util.printable(params.delta)
          end
        elseif method == "item/commandExecution/outputDelta" then
          local item_id = params.itemId ~= nil and tostring(params.itemId) or nil
          local tl = item_id and t.live_tools_by_id[item_id]
          if tl and type(params.delta) == "string" and params.delta ~= "" then
            local combined = (tl.result or "") .. params.delta
            tl.result = util.utf8(util.cut(combined, MAX_RESULT))
            tl.at = core.now()
          end
        elseif method == "item/completed" then
          local item = type(params.item) == "table" and params.item or nil
          if not item then return end
          if item.id ~= nil then items_by_id[item.id] = item end
          if item.type == "agentMessage" then
            if type(item.text) == "string" then
              result.text = item.text
              t.text = { util.printable(item.text) }
            end
            return
          end
          local tl = ensure_live_tool(item)
          if not tl then return end
          local st = item_status(item.status)
          tl.status = st
          tl.at = core.now()
          if item.type == "commandExecution" then
            local out = non_empty(item.aggregatedOutput)
            if out == nil and item.exitCode ~= nil and item.exitCode ~= core.null then
              out = "exit code: " .. tostring(item.exitCode)
            end
            local res_str = encode_result(out ~= nil and out or tl.result, item.status or st, MAX_RESULT)
            if res_str ~= nil then tl.result = res_str end
          elseif item.type == "fileChange" then
            local res_str = encode_result(nil, item.status or st, MAX_RESULT)
            if res_str ~= nil then tl.result = res_str end
          elseif item.type == "mcpToolCall" then
            local res_str = mcp_result_text(item, item.status or st, MAX_RESULT)
            if res_str ~= nil then tl.result = res_str end
          elseif item.type == "collabAgentToolCall" then
            local res_str = encode_result(item.agentsStates, item.status or st, MAX_RESULT)
            if res_str ~= nil then tl.result = res_str end
          end
        elseif method == "thread/tokenUsage/updated" then
          local tu = type(params.tokenUsage) == "table" and type(params.tokenUsage.last) == "table" and params.tokenUsage.last
          if tu then -- last: the last call; total adds up all of them
            t.context = {
              input = tonumber(tu.inputTokens),
              output = tonumber(tu.outputTokens),
              cache_hit = tonumber(tu.cachedInputTokens),
              size = tonumber(params.tokenUsage.modelContextWindow),
            }
          end
        elseif method == "error" then
          local err_obj = type(params.error) == "table" and params.error or params
          local emsg = non_empty(err_obj.message) or "codex error"
          if params.willRetry == true then
            ui.notify("! " .. util.oneline(emsg, 200))
          else
            last_error = emsg
          end
        elseif method == "serverRequest/resolved" then
          if params.requestId ~= nil and params.requestId ~= core.null then
            withdraw(tostring(params.requestId))
          end
        elseif method == "turn/completed" then
          local turn = type(params.turn) == "table" and params.turn or {}
          local status = turn.status
          if turn_id and type(turn.id) == "string" and turn.id ~= turn_id then return end
          if result.text == nil and type(turn.items) == "table" then
            for i = #turn.items, 1, -1 do
              local it = turn.items[i]
              if type(it) == "table" and it.type == "agentMessage" and type(it.text) == "string" and it.text ~= "" then
                result.text = it.text
                t.text = { util.printable(it.text) }
                break
              end
            end
          end
          if status == "interrupted" then
            result.stop_reason = "cancelled"
          elseif status == "failed" then
            local err_obj = type(turn.error) == "table" and turn.error or nil
            result.error = (err_obj and non_empty(err_obj.message)) or last_error or "codex turn failed"
          elseif status == "completed" then
            last_error = nil
          end
          turn_done:resolve(true)
        end
      end

      local function handle_message(msg)
        local has_id = msg.id ~= nil and msg.id ~= core.null
        if has_id and not msg.method then
          local f = pending[msg.id]
          if f then
            pending[msg.id] = nil
            f:resolve({ result = msg.result, error = msg.error })
          end
          return
        end
        if msg.method ~= nil and not has_id then
          handle_notification(msg.method, type(msg.params) == "table" and msg.params or {})
          return
        end
        if msg.method ~= nil and has_id then
          handle_server_request(msg)
        end
      end

      local on_out, flush_out = util.line_splitter(function(line)
        if line == "" or parse_error then return end
        local msg, jerr = core.json_decode(line)
        if type(msg) ~= "table" then
          parse_error = "cannot parse codex app-server output: " .. tostring(jerr or "expected JSON object")
          fail_all(parse_error)
          if not exited and proc then pcall(function() proc:kill() end) end
          return
        end
        local ok_h, herr = pcall(handle_message, msg)
        if not ok_h then
          parse_error = "cannot handle codex app-server message: " .. tostring(herr)
          fail_all(parse_error)
          if not exited and proc then pcall(function() proc:kill() end) end
        end
      end)

      local on_err, flush_err = util.line_splitter(function(line)
        errtail = (errtail .. line .. "\n"):sub(-STDERR_TAIL)
      end)

      local perr
      proc, perr = core.process({
        argv = util.resolve_argv({ prof.bin or "codex", "app-server", "--stdio" }),
        stdin = true,
        cwd = cwd,
        on_stdout = on_out,
        on_stderr = on_err,
        on_exit = function(code, signal, reason)
          exited = true
          flush_out()
          flush_err()
          exit_info = { code = code, signal = signal, reason = reason }
          local msg = "codex app-server exited (code " .. tostring(code) .. ")"
          if errtail ~= "" then msg = msg .. ": " .. util.oneline(errtail, 200) end
          fail_all(msg)
          exit_done:resolve(true)
        end,
      })
      if not proc then return nil, perr end

      local function stop_proc()
        if exited then return end
        if thread_id and turn_id then
          if not cancel_armed then
            cancel_armed = true
            notify("turn/interrupt", { threadId = thread_id, turnId = turn_id })
            core.timer(1000, function()
              if not exited and proc then pcall(function() proc:kill() end) end
            end)
          end
        else
          pcall(function() proc:kill() end)
        end
      end

      local function shutdown_proc()
        if not exited and proc then
          pcall(function() proc:close_stdin() end)
          core.timer(1000, function()
            if not exited and proc then pcall(function() proc:kill() end) end
          end)
          exit_done:wait_done()
        end
      end

      local off = t.turn:on_cancel(stop_proc)

      local init_res, init_err = request("initialize", {
        clientInfo = { name = "teia", version = core.version },
      })
      if not init_res then
        off()
        shutdown_proc()
        return nil, t.turn.cancelled and "cancelled" or init_err
      end

      local ok_init, init_nerr = notify("initialized")
      if not ok_init then
        off()
        shutdown_proc()
        return nil, t.turn.cancelled and "cancelled" or init_nerr
      end

      local fresh_session = sid == nil
      local th_res, th_err
      if fresh_session then
        th_res, th_err = request("thread/start", {
          cwd = cwd,
          model = chosen_model,
          approvalPolicy = pol.approvalPolicy,
          approvalsReviewer = "user",
          sandbox = pol.sandbox,
        })
        if th_res and type(th_res.thread) == "table" and non_empty(th_res.thread.id) then
          thread_id = th_res.thread.id
          store.set_chat_ext_session(id, thread_id)
        elseif th_res then
          th_res, th_err = nil, "codex app-server did not return a thread id"
        end
      else
        th_res, th_err = request("thread/resume", {
          threadId = sid,
          cwd = cwd,
          model = chosen_model,
          approvalPolicy = pol.approvalPolicy,
          approvalsReviewer = "user",
          sandbox = pol.sandbox,
        })
        if th_res and type(th_res.thread) == "table" and non_empty(th_res.thread.id) then
          thread_id = th_res.thread.id
        end
      end
      if not th_res then
        off()
        shutdown_proc()
        return nil, t.turn.cancelled and "cancelled" or th_err
      end

      if non_empty(th_res.model) and th_res.model ~= seen_model then
        seen_model = th_res.model
        store.set_chat_model(id, seen_model)
      end

      -- Codex calls a skill by "$name" and its path; here it is "/name", as for the other agents.
      local message, skill = text, nil
      local name, rest = text:match("^/([%w_:.-]+)(.*)$")
      if name and (rest == "" or rest:match("^%s")) then
        for _, s in ipairs(codex_profile.parse_skills(request("skills/list", { cwds = { cwd } }))) do
          if s.name == name then
            message, skill = "$" .. name .. rest, { type = "skill", name = name, path = s.path }
            break
          end
        end
      end
      local prompt_text = (b and fresh_session) and bots.first_prompt(b, message) or message

      local input = { { type = "text", text = util.utf8(prompt_text) }, skill }
      for _, image in ipairs(pictures or {}) do input[#input + 1] = { type = "image", url = images.url(image) } end
      local ts_res, ts_err = request("turn/start", {
        threadId = thread_id,
        input = input,
        cwd = cwd,
        model = chosen_model,
        effort = level, -- stays in the thread, but resuming it with a model puts the default back
        approvalPolicy = pol.approvalPolicy,
        approvalsReviewer = "user",
        sandboxPolicy = pol.sandboxPolicy,
      })
      if not ts_res then
        off()
        shutdown_proc()
        return nil, t.turn.cancelled and "cancelled" or ts_err
      end
      turn_id = type(ts_res.turn) == "table" and non_empty(ts_res.turn.id) or nil
      if t.turn.cancelled then stop_proc() end

      turn_done:wait_done()
      off()
      while next(open) do withdraw((next(open))) end
      shutdown_proc()

      if parse_error and not t.turn.cancelled then
        result.error = parse_error
      elseif write_error and not t.turn.cancelled then
        result.error = write_error
      elseif t.turn.cancelled then
        result.error = "cancelled"
      elseif turn_done.value == false then
        if exit_info and exit_info.reason then
          result.error = exit_info.reason == "cancelled" and "cancelled" or ("stopped by teia: " .. tostring(exit_info.reason))
        elseif exit_info and exit_info.signal ~= 0 then
          result.error = "process killed by signal " .. tostring(exit_info.signal)
        elseif not result.error then
          result.error = last_error
            or (errtail ~= "" and util.oneline(errtail, 200))
            or ("codex app-server exited with code " .. tostring(exit_info and exit_info.code or "?"))
        end
      elseif not result.error and result.stop_reason ~= "cancelled" and result.text == nil and #t.live_tools == 0 then
        result.error = last_error or "the agent finished without a final answer"
      end

      if result.error then return result, result.error end
      return result
    end):on_done(function(f)
      finish_direct_turn(id, t, f, {
        call_prefix = "codex_",
        user_row = user_row,
        text = text,
        images = image_ids,
      })
    end)

    return { id = id }
  end

  return { send = send_codex }
end

return M
