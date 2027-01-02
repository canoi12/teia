-- Command line.
local core = require("teia.core")
local future = require("teia.future")
local store = require("teia.store")
local worker = require("teia.worker")
local teia = require("teia")
local config = require("teia.config")
local util = require("teia.util")

local USAGE = [[
usage: teia chat [-c] [--session id] [-m provider/model] [--effort level] [--code-mode] [--fullscreen]
                                   conversation (-c resumes the last one here; --session opens by id)
       teia ask [-m provider/model] [--effort level] [--edit | --commands | --read-only] [--code-mode] [--groups <g1,g2,...>] "..."
                                   one question; --edit approves edits, --commands also approves commands, --read-only forbids both, --code-mode uses run_lua only
       teia providers              configured providers
       teia models <provider>      models the provider offers
       teia models --agent <agent> [provider]  models an agent offers
       teia agents                 configured agents
       teia usage [5h|24h|7d|all]  quotas and local usage stats
       teia tools [show|remove <name>]  tools teia wrote for itself
       teia script.lua [args...]   run an orchestration script
       teia -e 'code' [args...]    run code from the command line
       teia ui [port]              web page: chat, agents and tasks (default port 7878)
       teia mcp [--cwd <dir>] [--bot <id>] [--groups <g1,g2,...>] [--allow-edits]
                                   MCP JSON-RPC 2.0 stdio server
       teia daemon install [port]  keep that page running in the background (systemd)
       teia daemon uninstall       stop doing it
       teia open [--safe] [--link] [dir]
                                   open the page of the daemon in this project; --safe ignores your
                                   changes to the interface, --link only prints the address
       teia reload [--now]         the daemon starts again with what is installed now, once nobody is
                                   working; --now stops who is
       teia dev install [dir] [--prefix dir] [--no-reload] [--now]
                                   build a teia checkout, install it and restart the daemon with it
       teia phone [lan]            connect a phone to the daemon, through Tailscale or the local network
       teia tasks [n]              list the latest tasks
       teia show <id>              show a task and its answer
       teia events <id>            show a task's raw output
       teia --version
]]

local commands = {}

function commands.tasks(args)
  local rows = store.query("SELECT * FROM tasks ORDER BY id DESC LIMIT ?", tonumber(args[2]) or 20)
  print(("%5s  %-12s %-10s %-24s %8s %10s  %s"):format("id", "status", "agent", "model", "time", "cost", "prompt"))
  for _, t in ipairs(rows) do
    local time = t.started_at and ("%.1fs"):format(((t.ended_at or core.now()) - t.started_at) / 1000) or "-"
    local model = t.model and t.model ~= "" and util.oneline(t.model, 21) or "-"
    print(("%5d  %-12s %-10s %-24s %8s %10s  %s"):format(t.id, t.status, t.agent, model, time,
      util.fmt_cost(t.cost_usd, t.cost_estimated), util.oneline(t.prompt, 60)))
  end
end

local function task_arg(args)
  local id = tonumber(args[2])
  local t = id and store.query("SELECT * FROM tasks WHERE id = ?", id)[1]
  if not t then error("task not found: " .. tostring(args[2]), 0) end
  return t
end

function commands.show(args)
  local t = task_arg(args)
  for _, k in ipairs({ "id", "run_id", "agent", "model", "effort", "mode", "status", "cwd", "session_id",
    "exit_code", "cost_usd", "cost_estimated", "tokens_in", "tokens_out", "tokens_cached",
    "context_used", "context_size", "requests", "waited_ms", "error" }) do
    if t[k] ~= nil and t[k] ~= "" then print(("%-14s %s"):format(k, tostring(t[k]))) end
  end
  print("\n--- prompt\n" .. t.prompt)
  if t.text then print("\n--- answer\n" .. t.text) end
end

function commands.events(args)
  for _, e in ipairs(store.query("SELECT stream, line FROM events WHERE task_id = ? ORDER BY id", task_arg(args).id)) do
    print(e.stream .. "\t" .. e.line)
  end
end

local function load_agents()
  for name, conf in pairs(config.agents()) do worker.configure(name, conf) end
end

function commands.providers()
  for _, p in ipairs(config.providers()) do
    print(("%-14s %-18s %s%s"):format(p.name, p.ready and "ready" or "missing key", p.base_url or "(no base_url)",
      p.ready and "" or "  <- set " .. p.key_env))
  end
end

function commands.agents()
  load_agents()
  local found = {}
  for _, a in ipairs(worker.available()) do found[a.name] = true end
  for _, name in ipairs(worker.names()) do
    local c = config.agents()[name]
    print(("%-14s %-16s %s%s"):format(name, found[name] and "installed" or "not found",
      c.description or "", c.model and "  [" .. c.model .. "]" or ""))
  end
end

local function setup()
  load_agents()
  if config.general().max_parallel then teia.set_parallel(config.general().max_parallel) end
end

local function load_tools()
  for _, name in ipairs({ "fs", "search", "pdf", "code", "agents", "models", "lua", "user" }) do require("teia.tools_" .. name) end
end

local function run_script(chunk, name, args)
  -- A direct run of a test script once wrote its fixtures into the user's real database.
  if type(name) == "string" and name:match("%.lua$") and (name:match("^tests[/\\]") or name:match("[/\\]tests[/\\]"))
      and (os.getenv("TEIA_DB") or "") == "" and (os.getenv("MICO_DB") or "") == "" then
    store.path = function() return ":memory:" end
  end
  local ok, err = pcall(setup)
  if not ok then io.stderr:write("teia: ", tostring(err), "\n"); return core.stop(2) end
  _G.teia, _G.arg = teia, args
  store.begin_run(name)
  future.go(chunk, unpack(args)):on_done(function(f)
    local ok, ret = f.value[1], f.value[2]
    if not ok then io.stderr:write("teia: ", tostring(ret), "\n") end
    -- Whatever is still running when the script ends is stopped: nothing is orphaned.
    worker.cancel_all("teia exited")
    if package.loaded["teia.service.mcp_servers"] then pcall(package.loaded["teia.service.mcp_servers"].shutdown) end
    store.end_run(ok and "finished" or "failed")
    core.stop(not ok and 1 or type(ret) == "number" and ret or 0)
  end)
end

return function(args)
  local first = args[1]
  if not first or first == "--help" or first == "-h" then
    io.stdout:write(USAGE)
    return core.stop(first and 0 or 2)
  end
  if first == "chat" or first == "ask" then
    load_tools()
    if core.stat(config.dir() .. "/mcp.json") then require("teia.service.mcp_servers") end
    local fn = first == "chat" and require("teia.term.chat").main or require("teia.chat").ask
    return run_script(function() return fn(args) end, first, args)
  end
  if first == "models" then -- may use the network or run an agent CLI
    future.go(function()
      local models = require("teia.models")
      local ids, err
      if args[2] == "--agent" or args[2] == "-a" then
        local agent = args[3] or error("usage: teia models --agent <agent> [provider]", 0)
        load_agents()
        ids, err = models.of_agent(agent, { refresh = true })
        if not ids then error(err, 0) end
        local filtered, info = models.filter(ids, args[4])
        if info.provider_missing then
          local names = {}
          for i, s in ipairs(info.subproviders) do names[i] = ("%s (%d)"):format(s.name, s.count) end
          error(('no models in agent %s for provider "%s" (available: %s)'):format(agent, args[4], table.concat(names, ", ")), 0)
        end
        ids = filtered
      else
        local prov = args[2] or error("usage: teia models <provider> | teia models --agent <agent> [provider]", 0)
        ids, err = models.of_provider(prov, { refresh = true })
        if not ids then error(err, 0) end
      end
      for _, id in ipairs(ids) do print(id) end
    end):on_done(function(f)
      if not f.value[1] then io.stderr:write("teia: ", tostring(f.value[2]), "\n") end
      core.stop(f.value[1] and 0 or 1)
    end)
    return
  end
  if first == "usage" then
    future.go(function()
      local usage = require("teia.usage")
      local window = args[2] or "24h"
      if not usage.WINDOWS[window] or args[3] then error("usage: teia usage [5h|24h|7d|all]", 0) end
      load_agents()
      local q = usage.quotas_sync()
      local loc = usage.local_stats(window)
      usage.print_report(q, loc)
    end):on_done(function(f)
      if not f.value[1] then io.stderr:write("teia: ", tostring(f.value[2]), "\n") end
      core.stop(f.value[1] and 0 or 1)
    end)
    return
  end
  if first == "tools" then
    return run_script(function() return require("teia.tools_user").command(args) end, first, args)
  end
  if first == "--check" then -- what a reload asks of the new version: everything loads, nothing is changed
    local ok, err = pcall(function()
      local function compile(dir)
        for _, e in ipairs(assert(core.scandir(dir))) do
          if e.type == "dir" then compile(dir .. "/" .. e.name)
          elseif e.name:match("%.lua$") then assert(loadfile(dir .. "/" .. e.name)) end
        end
      end
      compile(core.runtime .. "/teia")
      setup()
      load_tools()
      require("teia.web.ui").check()
      store.check()
    end)
    if not ok then io.stderr:write(tostring(err), "\n") end
    return core.stop(ok and 0 or 1)
  end
  if first == "open" or first == "phone" or first == "reload" or first == "dev"
      or first == "daemon" and (args[2] == "install" or args[2] == "uninstall") then
    future.go(function()
      local daemon = require("teia.web.daemon")
      if first == "dev" then return require("teia.web.dev").command(args) end
      if first == "open" then
        local options, dir = {}, nil
        for i = 2, #args do
          if args[i] == "--safe" or args[i] == "--link" then options[args[i]:sub(3)] = true
          elseif dir or args[i]:sub(1, 1) == "-" then error("usage: teia open [--safe] [--link] [dir]", 0)
          else dir = args[i] end
        end
        return daemon.open(dir, options)
      end
      if first == "reload" then
        if args[3] or args[2] and args[2] ~= "--now" then error("usage: teia reload [--now]", 0) end
        return daemon.reload(args[2] == "--now")
      end
      if first == "phone" then return daemon.phone(args[2]) end
      return daemon.command({ args[2], args[3] })
    end):on_done(function(f)
      if not f.value[1] then io.stderr:write("teia: ", tostring(f.value[2]), "\n") end
      core.stop(f.value[1] and 0 or 1)
    end)
    return
  end
  if first == "ui" or first == "daemon" then -- stays up until it gets a signal
    local ok, err = pcall(function()
      setup()
      load_tools()
      require("teia.tools_user").load_all(function(s) io.stderr:write("! ", util.printable(s), "\n") end)
      require("teia.web.ui").start(args[2], first == "daemon")
    end)
    if not ok then io.stderr:write("teia: ", tostring(err), "\n"); core.stop(1) end
    return
  end
  if first == "mcp" then
    local ok, err = pcall(function()
      setup()
      load_tools()
      require("teia.tools_user").load_all(function(s) io.stderr:write("teia mcp: ", util.printable(s), "\n") end)
      local mcp = require("teia.mcp")
      local opts = mcp.parse_args(args)
      if opts.help then
        io.stdout:write(USAGE)
        return core.stop(0)
      end
      store.begin_run("mcp")
      mcp.serve(opts)
    end)
    if not ok then io.stderr:write("teia: ", tostring(err), "\n"); return core.stop(2) end
    return
  end
  if commands[first] then
    local ok, err = pcall(commands[first], args)
    if not ok then io.stderr:write("teia: ", tostring(err), "\n") end
    return core.stop(ok and 0 or 1)
  end

  local chunk, err, name
  local skip = 1
  if first == "-e" then
    skip, name = 2, "-e"
    chunk, err = loadstring(args[2] or "", "=-e")
  else
    name = first
    local dir = first:match("^(.*)[/\\][^/\\]*$") or "."
    -- Project modules come from beside the script, never from the current directory.
    package.path = dir .. "/?.lua;" .. dir .. "/?/init.lua"
    package.cpath = ""
    chunk, err = loadfile(first)
  end
  if not chunk then io.stderr:write("teia: ", err, "\n"); return core.stop(2) end
  local rest = {}
  for i = skip + 1, #args do rest[#rest + 1] = args[i] end
  run_script(chunk, name, rest)
end
