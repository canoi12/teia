-- ACP direct-chat turns for `teia ui`.
local acp = require("teia.acp")
local bots = require("teia.bots")
local core = require("teia.core")
local files = require("teia.files")
local effort = require("teia.effort")
local future = require("teia.future")
local policy = require("teia.policy")
local store = require("teia.store")
local subagent_watch = require("teia.subagent_watch")
local Turn = require("teia.turn")
local util = require("teia.util")
local worker = require("teia.worker")

return function(deps)
  local turns = deps.turns
  local make_ui = deps.make_ui
  local ensure_run = deps.ensure_run
  local refuse = deps.refuse
  local finish_direct_turn = deps.finish_direct_turn
  local MAX_ARGS = deps.MAX_ARGS
  local MAX_QUESTION = 8000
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
    local title = tostring(tc.title or tc.kind or "tool")
    local q = ("Allow %s to run %s?"):format(engine, util.oneline(title, 120))
    if #title > 120 then q = q .. "\n" .. title end
    local input = tc.rawInput or tc.input or params.rawInput
    local details = input ~= nil and input ~= core.null and (type(input) == "string" and input or core.json_encode(input))
    if details and details ~= "" and details ~= "{}" then q = q .. "\n" .. details end
    return util.cap_question(q, MAX_QUESTION)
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

  local function separates_shell(prof)
    return prof ~= nil and (prof.separates_shell == true or (prof.defaults and prof.defaults.separates_shell == true))
  end

  local function acp_mode_level(pol, prof)
    local d_write = policy.decide(pol, "write_project")
    local d_cmd = policy.decide(pol, "run_command")
    local d_out = policy.decide(pol, "read_outside")
    if d_write == "deny" and d_cmd == "deny" and not (prof and prof.no_read_only) then
      return "read"
    end
    if d_write == "allow" and d_cmd == "allow" then
      return d_out == "allow" and "full" or "commands"
    end
    if d_write == "allow" then return "edits" end
    return "ask"
  end

  local function acp_unenforced(pol, prof, mode_level)
    local cant = {}
    local d_write = policy.decide(pol, "write_project")
    local d_cmd = policy.decide(pol, "run_command")
    local is_read = mode_level == "read" and worker.mode_id(prof, "read") ~= nil and not (prof and prof.no_read_only)
    if not is_read then
      if d_write == "deny" then cant[#cant + 1] = "write_project" end
      if d_cmd == "deny" and not separates_shell(prof) then cant[#cant + 1] = "run_command" end
    end
    return cant
  end

  local function acp_param_path(params)
    local tc = type(params) == "table" and type(params.toolCall) == "table" and params.toolCall or params
    if type(tc) ~= "table" then return nil end
    if type(tc.locations) == "table" then
      for _, loc in ipairs(tc.locations) do
        if type(loc) == "table" and type(loc.path) == "string" and loc.path ~= "" then return loc.path end
      end
    end
    local inp = type(tc.rawInput) == "table" and tc.rawInput or (type(tc.input) == "table" and tc.input or nil)
    if inp then
      for _, k in ipairs({ "path", "file_path", "filePath", "target_file" }) do
        if type(inp[k]) == "string" and inp[k] ~= "" then return inp[k] end
      end
    end
    return nil
  end

  local ACP_KINDS = { edit = "edit", delete = "edit", move = "edit", execute = "cmd", cmd = "cmd",
    read = "read", search = "read", fetch = "read", think = "read" }

  local function acp_policy_decision(pol, params, cwd)
    local raw_kind = type(params) == "table" and ((type(params.toolCall) == "table" and params.toolCall.kind) or params.kind) or ""
    local path = acp_param_path(params)
    return (policy.decide_question(pol, type(raw_kind) == "string" and ACP_KINDS[raw_kind:lower()] or nil,
      path ~= nil and not files.in_project(path, cwd)))
  end

  -- Silence watchdog of one turn. core.timer has no handle, so a single timer rearms itself until
  -- `done`. An open approval question suspends both limits: a slow human is not a stuck agent.
  local function watch_silence(defaults)
    local quiet, idle = defaults.quiet, defaults.idle_timeout
    if quiet == nil then quiet = worker.QUIET end
    if idle == nil then idle = 600 end
    local w = { asking = 0, done = false, ended = false, idle = idle, quiet = quiet }
    local quiet_ms, idle_ms = quiet and quiet * 1000, idle and idle * 1000

    function w.heard() w.at = core.hrtime() end

    function w.start(turn, on_quiet, on_idle)
      if not (quiet_ms or idle_ms) then return end
      local warned = false
      local function arm()
        if w.done or turn.cancelled or core.stopping() then return end
        local silent = w.asking == 0 and core.hrtime() - w.at or 0
        if idle_ms and silent >= idle_ms then
          w.ended = true
          return on_idle()
        end
        if quiet_ms and not warned and silent >= quiet_ms then
          warned = true
          on_quiet(silent / 1000)
        end
        local limit = idle_ms
        if not warned and quiet_ms then limit = math.min(quiet_ms, idle_ms or quiet_ms) end
        if limit then core.timer(math.max(1, limit - silent), arm) end
      end
      w.heard()
      arm()
    end

    return w
  end

  local function send_acp(id, c, b, engine, cwd, workspace_id, joins, text, ref, project_cwd, approval_mode, pol, sent_at, req_effort, pictures, image_ids)
    if not acp.supported(engine) then
      refuse(400, "agent " .. engine .. " does not support direct ACP chat")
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
    local effort_fixed = chosen_model and prof and prof.effort_in_model and prof.effort_in_model(chosen_model)
    local level = not effort_fixed and effort.wanted(engine, prof, chosen_model, chat_effort) or nil
    local back = not effort_fixed and req_effort == "" and c and c.effort -- the choice was undone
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
    turn.policy = pol
    local t = { turn = turn, acp = true, cwd = cwd, busy = true, text = {}, thought = {}, log = {},
      live_tools = {}, live_tools_by_id = {}, at = 0, approval_mode = approval_mode, policy = pol }
    turns[id] = t
    local ui = make_ui(t)
    local mode_level = pol and acp_mode_level(pol, prof) or t.approval_mode
    local cant = pol and acp_unenforced(pol, prof, mode_level) or {}
    if #cant > 0 then
      ui.notify(("! policy warning: %s cannot enforce %s"):format(engine, table.concat(cant, ", ")))
    end
    local watch
    local subwatch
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
      local function on_context(seen)
        if turns[id] ~= t then return end -- the conversation moved on (cleared): not our count anymore
        local used = seen.used ~= 0 and seen.used or nil -- 0: a session without calls yet
        t.context = { input = used, size = seen.size }
        if not t.busy and used then store.set_chat_usage(id, used, nil, nil, seen.size) end
      end
      client.on_context[sid] = on_context
      -- What came with a new session. A loaded one may have an older count: the next call tells.
      local first = fresh_session and client.session_context[sid]
      if first then on_context(first) end
      -- On every turn, as the level may differ from the last one; before the model, so that the
      -- user's choice wins over one the mode brings.
      local mode_id = worker.mode_id(prof, mode_level)
      if mode_id then
        local ok_mode, moerr = client:set_mode(sid, mode_id)
        local offered = client.session_modes[sid]
        if ok_mode then
          client.session_models[sid] = nil
        elseif offered and #offered.ids > 0 then
          ui.notify(("! agent mode %s not applied: %s"):format(mode_id, util.oneline(tostring(moerr), 300)))
        end
      end
      if chosen_model and client.session_models[sid] ~= chosen_model then
        local before = t.context
        local ok_m, merr = client:set_model(sid, chosen_model)
        if ok_m then
          client.session_models[sid] = chosen_model
          -- The size of the model before this one, unless the agent has already told the new one.
          if t.context and t.context == before then t.context = nil end
        else
          ui.notify("! model: " .. tostring(merr))
        end
      end
      if level or back or client.effort_set[sid] and not effort_fixed then
        local got, eerr = client:set_effort(sid, level)
        if not got and (chat_effort or back) then
          ui.notify("! effort: " .. util.oneline(tostring(eerr), 300))
        elseif chat_effort and got ~= chat_effort then
          ui.notify(("! %s has no effort %s: using %s"):format(chosen_model or engine, chat_effort, got))
        end
      elseif effort_fixed then
        client.effort_set[sid] = nil
        if chat_effort then ui.notify(("! effort %s not used: the name of the model sets it"):format(chat_effort)) end
      end
      local prompt_text = (b and fresh_session) and bots.first_prompt(b, text) or text
      local defaults = prof and prof.defaults or {}
      watch = watch_silence(defaults)
      local function decide(params)
        -- The turn is being ended: a question asked now would outlive it.
        if watch.ended then return false end
        if pol ~= nil then
          local dec = acp_policy_decision(pol, params, cwd)
          if dec == "deny" then return false end
          if dec == "allow" then
            if t.turn.cancelled then return false end
            return true
          end
        elseif should_auto_approve_acp(t.approval_mode, params) then
          if t.turn.cancelled then return false end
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
      end
      watch.start(t.turn, function(seconds)
        local ending = watch.idle and ("; stops by itself after %s seconds without output"):format(tostring(watch.idle))
        ui.notify(("! no output from %s for %.0fs, it may be stuck%s"):format(engine, seconds, ending or ""))
      end, function()
        client:abort(sid, "idle_timeout")
      end)
      if prof and type(prof.probe_subagent) == "function" then
        subwatch = subagent_watch.new({
          profile = prof,
          quiet_ms = watch.quiet and watch.quiet * 1000 or nil,
          idle_ms = watch.idle and watch.idle * 1000 or nil,
          cap = defaults.subagent_idle_cap,
          session = function() return sid end,
          heard = watch.heard,
          stop = function() return watch.done or watch.ended or t.turn.cancelled end,
          entries = function()
            local out = {}
            if type(prof.parse_subagent_call) == "function" then
              for _, tl in ipairs(t.live_tools) do
                out[#out + 1] = prof.parse_subagent_call(tl.name, tl.args, tl.result, tl.id, tl.status)
              end
            end
            return out
          end,
        })
      end
      if pictures and prof and prof.images_in_commands == false then
        local name = text:match("^/(%S+)")
        for _, command in ipairs(name and client.commands or {}) do
          if command.name == name then
            watch.done = true
            return nil, ("%s leaves images out of its commands: send the image without /%s"):format(engine, name)
          end
        end
      end
      local res, perr = client:prompt(sid, prompt_text, {
        images = pictures,
        turn = t.turn,
        cancel_grace = defaults.cancel_grace,
        on_any_update = function()
          watch.heard()
          if subwatch then subwatch:parent() end
        end,
        -- What the session runs now, so that the next turn puts the user's model back.
        -- chats.model is the user's choice and stays.
        on_config = function(config)
          client.session_models[sid] = config.model
        end,
        on_text = function(s)
          t.text[#t.text + 1] = util.printable(s)
        end,
        on_thought = function(s)
          t.thought[#t.thought + 1] = util.printable(s)
        end,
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
          watch.asking = watch.asking + 1
          local ok, decision = pcall(decide, params)
          watch.asking = watch.asking - 1
          watch.heard()
          if subwatch then subwatch:parent() end
          if not ok then error(decision, 0) end
          return decision
        end,
      })
      -- An agent that obeys our session/cancel answers "cancelled": that is still the idle end,
      -- and must not be recorded as the user's interrupt. A real answer in time is kept.
      if watch.ended and (not res or res.stop_reason == "cancelled") then
        return nil, ("stopped after %s seconds without output"):format(tostring(watch.idle))
      end
      if not res then return nil, perr end
      return res
    end):on_done(function(f)
      if watch then watch.done = true end
      if subwatch then subwatch:stop() end
      finish_direct_turn(id, t, f, {
        call_prefix = "acp_",
        user_row = user_row,
        text = text,
        images = image_ids,
      })
    end)
    return { id = id }
  end

  return { send = send_acp }
end
