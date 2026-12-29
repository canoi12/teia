-- Bot widget CRUD, "Ask bot" action prompt builder, and deterministic command runs for `teia ui`.
local plugins = require("teia.service.plugins")
local blocks_mod = require("teia.service.blocks")
local bot_assets = require("teia.service.bot_assets")
local bots = require("teia.bots")
local core = require("teia.core")
local exec = require("teia.exec")
local files_api = require("teia.service.files_api")
local future = require("teia.future")
local pdf_api = require("teia.service.pdf_api")
local policy = require("teia.policy")
local prefs = require("teia.prefs")
local store = require("teia.store")
local Turn = require("teia.turn")
local util = require("teia.util")
local webchat_assets = require("teia.service.webchat_assets")

local M = {}

local MAX_FINISHED_RUNS = 32
local MAX_TOTAL_RUNS = 64
local runs, run_order = {}, {}

local function prune_runs()
  local finished = 0
  for i = #run_order, 1, -1 do
    local job = runs[run_order[i]]
    if not job then
      table.remove(run_order, i)
    elseif job.status == "done" then
      finished = finished + 1
      if finished > MAX_FINISHED_RUNS or #run_order > MAX_TOTAL_RUNS then
        runs[job.id] = nil
        table.remove(run_order, i)
      end
    end
  end
end

local function escape_html(s)
  return tostring(s or ""):gsub("[&<>\"']", {
    ["&"] = "&amp;", ["<"] = "&lt;", [">"] = "&gt;", ['"'] = "&quot;", ["'"] = "&#39;",
  })
end

local function starter_html(title)
  local safe = escape_html(title)
  return ([[<!DOCTYPE html>
<html lang="en">
<head>
<meta charset="utf-8" />
<title>%s</title>
<style>
  :root { color-scheme: dark; }
  body { margin: 0; padding: 24px; font: 14px/1.5 system-ui, sans-serif; background: #0f1218; color: #e6e8eb; }
  .card { max-width: 520px; padding: 20px; border-radius: 12px; background: #171c26; border: 1px solid #2b3344; }
  h1 { margin: 0 0 8px; font-size: 18px; }
  p { margin: 0 0 16px; color: #9aa5b8; }
  .row { display: flex; flex-wrap: wrap; gap: 8px; }
  button { padding: 8px 14px; border-radius: 8px; border: 1px solid #35604e; background: #1b362b; color: #d5f5e5; cursor: pointer; font: inherit; }
  button:hover { background: #234738; }
  button.alt { border-color: #3b5784; background: #1b283d; color: #dceaff; }
  pre { margin: 14px 0 0; padding: 10px; border-radius: 8px; background: #0c0f14; color: #9adcb9; font-size: 12px; overflow: auto; }
</style>
</head>
<body>
  <div class="card">
    <h1>%s</h1>
    <p>Sandboxed interactive widget connected to your bot and projects via <code>window.teia</code> (<code>run</code>, <code>projects</code>, <code>ask</code>, <code>action</code>, <code>getState</code>, <code>saveState</code>).</p>
    <div class="row">
      <button id="ping">Send Action (ping)</button>
      <button id="pwd" class="alt">Run pwd (teia.run)</button>
      <button id="ask" class="alt">Ask Bot to Customize</button>
    </div>
    <pre id="out">Clicks saved locally: 0</pre>
  </div>
  <script>
    const out = document.getElementById("out");
    let state = teia.getState() || { pings: 0 };
    const projs = teia.projects();
    const render = (extra) => {
      const names = projs.length ? projs.map(p => p.name).join(", ") : "(none)";
      out.textContent = "Clicks saved locally: " + (state.pings || 0)
        + "\nConnected projects: " + names
        + (extra ? "\n\n" + extra : "");
    };
    render();
    document.getElementById("ping").onclick = () => {
      state = { ...state, pings: (state.pings || 0) + 1 };
      teia.saveState(state);
      render();
      teia.action("ping", { pings: state.pings, at: new Date().toISOString() });
    };
    document.getElementById("pwd").onclick = async () => {
      render("Running pwd...");
      const res = await teia.run("pwd");
      render(res.ok ? "cwd: " + (res.stdout || res.cwd).trim() : "error: " + (res.error || res.stderr));
    };
    document.getElementById("ask").onclick = () => {
      teia.ask("Customize this widget with a clean interactive layout and deterministic teia.run() controls.");
    };
  </script>
</body>
</html>
]]):format(safe, safe)
end

function M.new(deps)
  local bot = deps.bot
  local W = {}

  local base = webchat_assets.crud(deps, {
    list_key = "widgets",
    not_found = "widget not found",
    fallback = "widget",
    list = bot_assets.widgets,
    read = bot_assets.read_widget,
    remove = bot_assets.remove_widget,
    unique_slug = bot_assets.unique_widget_slug,
  })

  W.list_widgets = base.list
  W.get_widget = base.get
  W.remove_widget = base.remove

  function W.create_widget(bot_id, b)
    b = type(b) == "table" and b or {}
    local bot_row = bot(bot_id)
    webchat_assets.check_strings(b, { "slug", "title", "html" })
    local title = (b.title and b.title:match("%S"))
      and util.oneline(b.title, 117):match("^%s*(.-)%s*$") or "Untitled widget"
    local slug = base.resolve_slug(bot_row, b.slug, title)
    local html = (b.html and b.html ~= "") and b.html or starter_html(title)
    local saved = bot_assets.save_widget(bot_row, slug, html)
    local full = bot_assets.read_widget(bot_row, saved.slug)
    return { slug = saved.slug, path = saved.path, title = saved.title, html = full.html }
  end

  function W.update_widget(bot_id, slug, html)
    local bot_row = bot(bot_id)
    if type(html) ~= "string" then util.raise(400, "widget html must be a string") end
    return bot_assets.save_widget(bot_row, slug, html)
  end

  function W.ask_widget(bot_id, slug, b)
    b = type(b) == "table" and b or {}
    local bot_row = bot(bot_id)
    webchat_assets.require_nonempty_string(b.instruction, "provide an instruction")
    webchat_assets.check_strings(b, { "model", "engine" })
    if b.action ~= nil and (type(b.action) ~= "table" or type(b.action.name) ~= "string" or not b.action.name:match("%S")) then
      util.raise(400, "action must be an object with a non-empty name")
    end
    local _, w = base.read_existing(bot_id, slug)

    local bot_dir = core.realpath(bots.dir(bot_row)) or bots.dir(bot_row)
    local me_path = "@me/docs/widgets/" .. slug .. ".html"
    local real_path = bot_dir .. "/docs/widgets/" .. slug .. ".html"
    local fence = util.fence_for(w.html)
    local parts = {
      ("Widget `%s` (%s) at `%s` (file path: `%s`):"):format(w.title, slug, me_path, real_path),
      "",
      "Current HTML:",
      fence .. "html",
      w.html,
      fence,
      "",
    }
    if b.action then
      local payload_json = b.action.payload ~= nil and (core.json_encode(b.action.payload) or "null") or "null"
      parts[#parts + 1] = ("Widget action triggered: `%s`"):format(util.oneline(b.action.name, 120))
      parts[#parts + 1] = "Action payload: " .. payload_json
      parts[#parts + 1] = ""
    end
    parts[#parts + 1] = "User instruction:"
    parts[#parts + 1] = b.instruction
    parts[#parts + 1] = ""
    parts[#parts + 1] = ("To update the widget, use `edit_widget(slug=%q, old_text=..., new_text=...)` for a change, or save standalone HTML/CSS/JS via `save_widget(slug=%q, html=...)` for a rewrite, to `%s` (or write directly to `%s`). Keep all JS/CSS inline (sandboxed iframe, no external network requests). Available `window.teia` bridge API: `teia.projects()`, `teia.fs.tree(path?, opts?)` -> `{ path, entries, project }` (no approval), `teia.fs.read(path, opts?)` -> `{ path, text, size, binary }` (no approval), `teia.fs.write(path, text, opts?)` -> `{ ok, path, size }` (confirms in `ask` mode), `teia.openPdf(path | { path, project })` -> opens the file in the editor's native PDF window (display only, same read policy as `teia.fs.read`, 0 LLM tokens, the widget itself cannot read binary; the path may be in a connected project or in the bot's own `@me/` directory), `teia.tasks()` -> bot tasks array (no approval), `teia.blocks.list()`, `teia.blocks.create({ title, body?, kind?, meta? })`, `teia.blocks.update(id, patch)`, `teia.blocks.remove(id)`, `teia.blocks.clear()`, `teia.run(cmd, opts?)`, `teia.ask(prompt)`, `teia.action(name, payload?)`, `teia.getState()`, `teia.saveState(obj)`."):format(slug, slug, me_path, real_path)

    local res = webchat_assets.send_prompt(deps, bot_id, bot_row, b, table.concat(parts, "\n"), true)
    return { slug = slug, chat_id = res.id, id = res.id }
  end

  -- The document is not put in the prompt: the bot reads it with read_plugin, which checks it.
  function W.ask_plugin(bot_id, plugin_type, slug, b)
    b = type(b) == "table" and b or {}
    local bot_row = bot(bot_id)
    webchat_assets.require_nonempty_string(b.instruction, "provide an instruction")
    webchat_assets.check_strings(b, { "model", "engine" })
    if b.action ~= nil and (type(b.action) ~= "table" or type(b.action.name) ~= "string" or not b.action.name:match("%S")) then
      util.raise(400, "action must be an object with a non-empty name")
    end
    local item = plugins.get(plugin_type) or util.raise(404, "plugin not found")
    if item.state ~= "approved" then util.raise(403, "plugin is not approved: " .. item.id) end
    local rel = plugins.docPath(item.id, slug)

    local parts = {
      ("Plugin `%s` (%s), document `@me/%s`."):format(util.oneline(item.title, 120), item.id, rel),
      "",
    }
    if b.action then
      local payload_json = b.action.payload ~= nil and (core.json_encode(b.action.payload) or "null") or "null"
      parts[#parts + 1] = ("Plugin action triggered: `%s`"):format(util.oneline(b.action.name, 120))
      parts[#parts + 1] = "Action payload: " .. payload_json
      parts[#parts + 1] = ""
    end
    parts[#parts + 1] = "User instruction:"
    parts[#parts + 1] = b.instruction
    parts[#parts + 1] = ""
    parts[#parts + 1] = ("Read the document with `read_plugin(id=%q, slug=%q)` and save the whole new JSON with `save_plugin(id=%q, slug=%q, data=...)`; the open plugin window picks the change up.%s")
      :format(item.id, slug, item.id, slug,
        item.skill and (" Its schema is in `@skills/plugins/" .. item.id .. "/SKILL.md`; read it first.") or "")

    local res = webchat_assets.send_prompt(deps, bot_id, bot_row, b, table.concat(parts, "\n"), true)
    return { type = item.id, slug = slug, chat_id = res.id, id = res.id }
  end

  local function existing_widget(bot_id, slug)
    return (base.read_existing(bot_id, slug))
  end

  local function resolve_widget_policy(b, bot_row)
    local req_pol
    local raw = b and b.policy
    if raw ~= nil and raw ~= core.null then
      if type(raw) ~= "table" then util.raise(400, "policy must be an object") end
      req_pol = raw
    end
    local cid = b and b.chat_id ~= nil and b.chat_id ~= core.null and tonumber(b.chat_id) or nil
    local chat_row = cid and store.chat(cid) or nil
    local chat_pol = chat_row and chat_row.policy or nil
    local ok, pol = pcall(policy.resolve, {
      request = req_pol,
      chat = chat_pol,
      bot = bot_row and bot_row.policy or nil,
      bot_name = bot_row and bot_row.name,
    })
    if not ok then util.raise(400, tostring(pol)) end
    return pol
  end

  local function resolve_widget_project(bot_row, proj_sel)
    local bot_projs = store.bot_projects(bot_row.id)
    if #bot_projs == 0 then
      util.raise(403, "bot has no connected projects")
    end
    if proj_sel ~= nil and proj_sel ~= core.null and proj_sel ~= "" then
      if type(proj_sel) ~= "string" and type(proj_sel) ~= "number" then
        util.raise(400, "project must be a string or number")
      end
      local pid = tonumber(proj_sel)
      local ps = tostring(proj_sel)
      for _, p in ipairs(bot_projs) do
        local base_name = util.basename(p.path)
        if (pid and p.id == pid) or util.same_path(p.path, ps) or util.same_path(core.realpath(p.path), ps) or base_name == ps then
          return p
        end
      end
      util.raise(403, "project is not connected to this bot")
    end
    return bot_projs[1]
  end

  local function check_widget_read_policy(b, bot_row)
    local pol = resolve_widget_policy(b, bot_row)
    if pol ~= nil then
      local decision = policy.decide(pol, "read_project")
      if decision == "deny" then util.raise(403, "policy denies read_project") end
      if decision == "ask" and b.confirmed ~= true then util.raise(403, "confirmation required") end
    end
  end

  function W.widget_fs_tree(bot_id, slug, b)
    b = type(b) == "table" and b or {}
    local bot_row = existing_widget(bot_id, slug)
    local proj = resolve_widget_project(bot_row, b.project)
    local rel = (b.path ~= nil and b.path ~= core.null) and b.path or nil
    if rel ~= nil and type(rel) ~= "string" then util.raise(400, "path must be a string") end
    check_widget_read_policy(b, bot_row)
    local res = files_api.tree("project", proj.id, proj.path, rel)
    res.project = { id = proj.id, path = util.utf8(proj.path) }
    return res
  end

  function W.widget_fs_read(bot_id, slug, b)
    b = type(b) == "table" and b or {}
    local bot_row = existing_widget(bot_id, slug)
    local proj = resolve_widget_project(bot_row, b.project)
    if type(b.path) ~= "string" or b.path == "" then util.raise(400, "path is required") end
    check_widget_read_policy(b, bot_row)
    return files_api.read("project", proj.id, proj.path, b.path)
  end

  function W.widget_pdf(bot_id, slug, b)
    b = type(b) == "table" and b or {}
    local bot_row = existing_widget(bot_id, slug)
    -- "@me/" is the bot's own directory, the same place show_pdf reaches. The path is decided before the
    -- scope so a @me/ PDF needs no connected project; pdf_api validates it against the bot root.
    local own = type(b.path) == "string" and (b.path == "@me" or b.path:sub(1, 4) == "@me/")
    local scope, id, cwd, rel
    if own then
      local sel = b.project
      if sel ~= nil and sel ~= core.null and sel ~= "" then
        util.raise(400, "@me/ is the bot's own directory; a project cannot be given with it")
      end
      scope, id, cwd, rel = "bot", bot_row.id, nil, (b.path:gsub("^@me/?", ""))
    else
      local proj = resolve_widget_project(bot_row, b.project)
      scope, id, cwd, rel = "project", proj.id, proj.path, b.path
    end
    if type(b.path) ~= "string" or b.path == "" then util.raise(400, "path is required") end
    check_widget_read_policy(b, bot_row)
    local res = pdf_api.open(scope, id, cwd, rel)
    return {
      ok = true,
      scope = scope,
      id = id,
      cwd = cwd,
      path = res.path,
      name = res.name,
      size = res.size,
    }
  end

  function W.widget_fs_write(bot_id, slug, b)
    b = type(b) == "table" and b or {}
    local bot_row = existing_widget(bot_id, slug)
    local proj = resolve_widget_project(bot_row, b.project)
    if type(b.path) ~= "string" or b.path == "" then util.raise(400, "path is required") end
    if type(b.text) ~= "string" then util.raise(400, "text must be a string") end
    local pol = resolve_widget_policy(b, bot_row)
    if pol ~= nil then
      local decision = policy.decide(pol, "write_project")
      if decision == "deny" then util.raise(403, "policy denies write_project") end
      if decision == "ask" and b.confirmed ~= true then util.raise(403, "confirmation required") end
    else
      local mode = (prefs.get("permissions").approval_mode) or "ask"
      if mode ~= "edits" and mode ~= "commands" and mode ~= "full" and b.confirmed ~= true then
        util.raise(403, "confirmation required")
      end
    end
    return files_api.write("project", proj.id, proj.path, b.path, b.text)
  end

  function W.widget_tasks(bot_id, slug)
    local bot_row = existing_widget(bot_id, slug)
    local rows = store.query([[
      SELECT t.id, t.agent, t.model, t.mode, t.status, t.cwd, t.changes,
             t.created_at, t.started_at, t.ended_at, substr(t.prompt, 1, 200) AS prompt, t.chat_id
      FROM tasks t
      JOIN chats c ON c.id = t.chat_id
      WHERE c.bot_id = ?
      ORDER BY t.id DESC
      LIMIT 30
    ]], bot_row.id)
    for _, r in ipairs(rows) do
      if r.agent then r.agent = util.utf8(r.agent) end
      if r.model then r.model = util.utf8(r.model) end
      if r.mode then r.mode = util.utf8(r.mode) end
      if r.status then r.status = util.utf8(r.status) end
      if r.cwd then r.cwd = util.utf8(r.cwd) end
      if r.changes then r.changes = util.utf8(r.changes) end
      if r.prompt then r.prompt = util.utf8(r.prompt) end
    end
    return { tasks = core.json_array(rows) }
  end

  local function widget_block_owned(parent_key, id)
    local bid = tonumber(id)
    if not bid then util.raise(400, "block id is required") end
    local blk = store.block(bid) or util.raise(404, "block not found")
    if blk.parent_key ~= parent_key then util.raise(403, "block does not belong to this widget") end
    return bid
  end

  function W.widget_blocks(bot_id, slug, b)
    b = type(b) == "table" and b or {}
    local bot_row = existing_widget(bot_id, slug)
    local parent_key = "widget:" .. bot_id .. ":" .. slug
    local workspace_id = bot_row.workspace
    local action = b.action
    if action == "list" then
      local out = {}
      for _, blk in ipairs(blocks_mod.list(workspace_id).blocks) do
        if blk.parent_key == parent_key then out[#out + 1] = blk end
      end
      return { blocks = core.json_array(out) }
    elseif action == "create" then
      return blocks_mod.create(workspace_id, {
        parent_key = parent_key,
        kind = b.kind,
        title = b.title,
        body = b.body,
        meta = b.meta,
      })
    elseif action == "update" then
      local bid = widget_block_owned(parent_key, b.id)
      return blocks_mod.update(bid, b)
    elseif action == "remove" then
      local bid = widget_block_owned(parent_key, b.id)
      return blocks_mod.remove(bid)
    elseif action == "clear" then
      return blocks_mod.clear_parent(workspace_id, parent_key)
    end
    util.raise(400, "invalid action")
  end

  function W.run_widget_cmd(bot_id, slug, b)
    b = type(b) == "table" and b or {}
    local bot_row = existing_widget(bot_id, slug)

    if type(b.cmd) ~= "string" or not b.cmd:match("%S") or #b.cmd > 4000 or b.cmd:find("\0", 1, true) then
      util.raise(400, "cmd must be a non-empty string up to 4000 bytes")
    end

    local timeout = 30
    if b.timeout ~= nil and b.timeout ~= core.null then
      if type(b.timeout) ~= "number" or b.timeout ~= b.timeout or math.abs(b.timeout) == math.huge then
        util.raise(400, "timeout must be a number")
      end
      timeout = math.max(1, math.min(120, b.timeout))
    end

    -- Connected roots are read fresh from the store on every call; never run in the bot's @me home dir.
    local roots = bots.roots(bot_row)
    local bot_projs = store.bot_projects(bot_row.id)
    if #roots == 0 or #bot_projs == 0 then
      util.raise(403, "bot has no connected projects")
    end
    local bot_dir = core.realpath(bots.dir(bot_row))
    local real_roots = {}
    for _, r in ipairs(roots) do
      local rp = core.realpath(r.path) or r.path
      local st = rp and core.stat(rp)
      if st and st.type == "dir" then
        real_roots[#real_roots + 1] = rp
      end
    end
    if #real_roots == 0 then
      util.raise(403, "bot has no connected projects")
    end

    local function inside_roots(candidate)
      if type(candidate) ~= "string" or candidate == "" or candidate:find("\0", 1, true) then return nil end
      local real = core.realpath(candidate)
      if not real then return nil end
      local st = core.stat(real)
      if not st or st.type ~= "dir" then return nil end
      if bot_dir and util.inside(real, bot_dir) then
        return nil
      end
      for _, root in ipairs(real_roots) do
        if util.inside(real, root) then
          return real
        end
      end
      return nil
    end

    local has_cwd = b.cwd ~= nil and b.cwd ~= core.null and b.cwd ~= ""
    local has_proj = b.project ~= nil and b.project ~= core.null and b.project ~= ""
    local matched_proj = nil
    if has_proj then
      if type(b.project) ~= "string" and type(b.project) ~= "number" then
        util.raise(400, "project must be a string or number")
      end
      local pid = tonumber(b.project)
      local ps = tostring(b.project)
      for _, p in ipairs(bot_projs) do
        local preal = core.realpath(p.path) or p.path
        local base_name = util.basename(p.path)
        if base_name == "" then base_name = p.path end
        if (pid and p.id == pid) or util.same_path(p.path, ps) or util.same_path(preal, ps) or base_name == ps then
          matched_proj = p
          break
        end
      end
      if not matched_proj or not inside_roots(matched_proj.path) then
        util.raise(403, "project is not connected to this bot")
      end
    end

    local target_cwd
    if has_cwd then
      if type(b.cwd) ~= "string" or b.cwd:find("\0", 1, true) then
        util.raise(400, "invalid cwd")
      end
      local candidate = b.cwd
      if candidate:sub(1, 1) ~= "/" and not candidate:match("^[A-Za-z]:[/\\]") then
        local base_root = matched_proj and (core.realpath(matched_proj.path) or matched_proj.path) or real_roots[1]
        candidate = base_root .. "/" .. candidate
      end
      target_cwd = inside_roots(candidate)
      if not target_cwd then
        util.raise(403, "cwd is outside connected projects")
      end
    elseif matched_proj then
      target_cwd = inside_roots(matched_proj.path)
      if not target_cwd then
        util.raise(403, "project is not connected to this bot")
      end
    else
      target_cwd = inside_roots(real_roots[1])
      if not target_cwd then
        util.raise(403, "bot has no connected projects")
      end
    end

    local pol = resolve_widget_policy(b, bot_row)
    if pol ~= nil then
      local decision = policy.decide(pol, "run_command")
      if decision == "deny" then util.raise(403, "policy denies run_command") end
      if decision == "ask" and b.confirmed ~= true then util.raise(403, "confirmation required") end
    else
      local mode = (prefs.get("permissions").approval_mode) or "ask"
      if mode ~= "commands" and mode ~= "full" and b.confirmed ~= true then
        util.raise(403, "confirmation required")
      end
    end

    prune_runs()
    local cancel_handle = Turn.new()
    local job = {
      id = util.random_hex(),
      bot_id = bot_id,
      slug = slug,
      cmd = b.cmd,
      cwd = target_cwd,
      status = "running",
      started_at = core.hrtime(),
      cancel_handle = cancel_handle,
    }
    runs[job.id] = job
    run_order[#run_order + 1] = job.id

    future.go(function()
      local argv = util.is_windows and { "cmd.exe", "/C", b.cmd } or { "/bin/sh", "-c", b.cmd }
      local res = exec(argv, {
        cwd = target_cwd,
        timeout = timeout,
        max_output = 65536,
        turn = cancel_handle,
      })
      job.status = "done"
      job.ok = res.ok == true
      job.exit_code = res.code or -1
      job.stdout = util.utf8(res.stdout or "")
      job.stderr = util.utf8(res.stderr or "")
      local err = res.error or res.reason
      if not err and cancel_handle.cancelled and not job.ok then
        err = "cancelled"
      end
      job.error = err and util.utf8(err) or nil
      job.duration_ms = math.max(0, math.floor(core.hrtime() - job.started_at))
    end)

    return { run_id = job.id, status = "running", cwd = util.utf8(target_cwd) }
  end

  function W.get_widget_run(run_id)
    local job = type(run_id) == "string" and runs[run_id] or nil
    if not job then util.raise(404, "widget run not found") end
    return {
      id = job.id,
      status = job.status,
      ok = job.ok,
      exit_code = job.exit_code,
      stdout = job.stdout,
      stderr = job.stderr,
      cwd = util.utf8(job.cwd),
      duration_ms = job.duration_ms,
      error = job.error,
    }
  end

  function W.cancel_widget_run(run_id)
    local job = type(run_id) == "string" and runs[run_id] or nil
    if not job then util.raise(404, "widget run not found") end
    if job.status == "running" and job.cancel_handle then
      job.cancel_handle:cancel()
    end
    return { ok = true }
  end

  return W
end

return M