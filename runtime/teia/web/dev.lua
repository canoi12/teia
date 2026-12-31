-- `teia dev install`: build a teia checkout, install it, and let the daemon run the new code.
-- Linux only, because the daemon (`teia daemon install`) only exists there. One job at a time; the
-- page watches it through /api/dev. The steps run as children of the daemon, like a reload does.
local core = require("teia.core")
local daemon = require("teia.web.daemon")
local future = require("teia.future")
local prefs = require("teia.prefs")
local reload = require("teia.web.reload")
local teia = require("teia")
local util = require("teia.util")

local M = {}
local LOG_BYTES, LOG_LINES = 64 * 1024, 200
local STEP_OUTPUT = 32 * 1024 * 1024 -- what a step may print; C caps at TEIA_MAX_OUTPUT (64 MB)
local job

-- One reload job lives in reload.lua, which must not require us (that would be a cycle). It asks us
-- through this hook: while we build, a reload waits for us; once we are the ones waiting for it, it
-- must not, or the two would wait for each other forever.
local function busy_label()
  if not job or job.state ~= "running" or job.step == "reload" then return nil end
  return "a dev build/install"
end
reload.register_busy(busy_label)

local function is_linux() return not util.is_macos and not util.is_windows end

local function regular_file(path)
  local st = core.stat(path)
  return st ~= nil and st.type == "file"
end

local function absolute(path)
  return type(path) == "string" and (path:sub(1, 1) == "/" or (util.is_windows and path:match("^%a:[/\\]")))
end

-- The filesystem root: "/" on POSIX, a drive like "C:\\" on Windows. Never a place to build in.
local function is_root(path)
  if util.is_windows then return path:match("^%a:[/\\]?$") ~= nil end
  return path == "/"
end

-- A teia checkout: an absolute existing directory with the files of the build, and nothing that would
-- let cmake write outside it. `/` and the home directory are never built in.
function M.repo(dir)
  if type(dir) ~= "string" or dir == "" then error("a repository directory is needed", 0) end
  if not absolute(dir) then error("the repository must be an absolute path: " .. dir, 0) end
  local real, err = core.realpath(dir)
  if not real then error(err or ("no such directory: " .. dir), 0) end
  local st = core.stat(real)
  if not st or st.type ~= "dir" then error("not a directory: " .. dir, 0) end
  local home = util.home()
  if is_root(real) or (home and home ~= "" and util.same_path(real, home)) then
    error("refusing to build in " .. real, 0)
  end
  if util.is_link(real, "build") then error("refusing: " .. real .. "/build is a link", 0) end
  if not regular_file(real .. "/CMakeLists.txt") or not regular_file(real .. "/runtime/teia/boot.lua") then
    error("not a teia checkout (no CMakeLists.txt and runtime/teia/boot.lua): " .. real, 0)
  end
  return real
end

-- The prefix the running binary was installed to, when it is <prefix>/bin/teia, else ~/.local.
function M.derive_prefix(exe)
  exe = exe or core.exepath()
  local real = exe and (core.realpath(exe) or exe)
  if real then
    local dir = real:match("^(.*)[/\\]bin[/\\]teia$") or real:match("^(.*)[/\\]bin[/\\]teia%.exe$")
    if dir and dir ~= "" then return dir end
  end
  local home = util.home()
  return (home and home ~= "" and (home .. "/.local")) or "/usr/local"
end

local function check_prefix(path)
  if type(path) ~= "string" or path == "" then error("an install prefix is needed", 0) end
  if not absolute(path) then error("the install prefix must be an absolute path: " .. path, 0) end
  if path:find("%c") then error("invalid install prefix", 0) end
  if path == "/" then error("refusing to install into /", 0) end
  return path
end

-- The saved prefix wins over the one derived from the running binary.
function M.prefix(exe)
  local saved = prefs.get("dev").prefix
  if saved and saved ~= "" then return check_prefix(prefs.expand_home(saved)) end
  return check_prefix(M.derive_prefix(exe))
end

-- Linux can build and install. Only the daemon (lasting) may also restart itself with the result.
function M.available(lasting)
  if not is_linux() then return false, false end
  return true, lasting == true and core.restart ~= nil
end

function M.info(lasting)
  local available, can_reload = M.available(lasting)
  local out = { available = available, can_reload = can_reload, exepath = core.exepath(), repo = prefs.get("dev").repo or "" }
  if available then
    -- A saved prefix the user broke must not make the tab itself fail.
    local ok, prefix = pcall(M.prefix)
    out.prefix = ok and prefix or M.derive_prefix()
  end
  return out
end

-- The saved repository and prefix, from the tab of the page.
function M.save(patch)
  if type(patch) ~= "table" then util.raise(400, "dev settings must be an object") end
  local clean = {}
  for _, k in ipairs({ "repo", "prefix" }) do
    if patch[k] ~= nil then clean[k] = patch[k] end
  end
  if next(clean) == nil then util.raise(400, "repo or prefix must be provided") end
  local ok, err = pcall(prefs.save, { dev = clean })
  if not ok then util.raise(400, tostring(err)) end
  return M.info()
end

local function append(j, s)
  j.log = j.log .. s
  if #j.log > LOG_BYTES then j.log = j.log:sub(-LOG_BYTES) end
end

-- The last n lines, so the page is not handed a 64 KB line.
local function tail_lines(s, n)
  local count, from = 0, 1
  for i = #s, 1, -1 do
    if s:byte(i) == 10 then
      count = count + 1
      if count >= n then from = i + 1; break end
    end
  end
  return s:sub(from)
end

function M.state()
  local j = job
  local out = { state = "idle", step = nil, log = "", error = nil, reload = nil }
  if not j then return out end
  out.state, out.step = j.state, j.step
  out.log = util.utf8(tail_lines(j.log or "", LOG_LINES))
  out.error = j.error and util.utf8(tostring(j.error)) or nil
  out.note = j.note and util.utf8(tostring(j.note)) or nil
  out.repo, out.prefix = j.repo, j.prefix
  out.reload = j.reload
  out.started_at, out.ended_at = j.started_at, j.ended_at
  return out
end

local function specs(repo, prefix)
  local build = repo .. "/build"
  return {
    { step = "configure", timeout = 300, argv = { "cmake", "-S", repo, "-B", build } },
    { step = "build", timeout = 900, argv = { "cmake", "--build", build, "--target", "teia", "-j" } },
    -- The new binary validates the new runtime, not a TEIA_RUNTIME left over from the parent.
    { step = "check", timeout = 120, max_output = 1024 * 1024, env = { TEIA_RUNTIME = false, MICO_RUNTIME = false },
      argv = { build .. "/teia", "--check" } },
    { step = "install", timeout = 300, argv = { "cmake", "--install", build, "--prefix", prefix } },
  }
end

local function make_job(repo, prefix, opts)
  local j = { state = "running", log = "", repo = repo, prefix = prefix, started_at = core.now(),
    now = opts.now == true, lasting = opts.lasting == true, echo = opts.echo == true }
  j.specs = specs(repo, prefix)
  local head = { "repo: " .. repo, "prefix: " .. prefix }
  for _, sp in ipairs(j.specs) do head[#head + 1] = "$ " .. table.concat(sp.argv, " ") end
  append(j, table.concat(head, "\n") .. "\n")
  -- The daemon writes the plan to its log, so every build is auditable.
  if opts.header_stderr then io.stderr:write("teia dev: " .. table.concat(head, "\n  ") .. "\n") end
  return j
end

local function finish(j, state, note)
  j.state, j.ended_at, j.proc = state, core.now(), nil
  if state == "failed" then j.error = note else j.note = note or j.note end
end

-- Runs one step as a child; its output goes to the log (and to the terminal in CLI mode).
local function run_step(j, sp)
  j.step = sp.step
  local done = future.new()
  local proc, err = core.process({
    argv = sp.argv, env = sp.env, cwd = sp.cwd,
    timeout_ms = sp.timeout * 1000, max_output = sp.max_output or STEP_OUTPUT,
    on_stdout = function(s)
      append(j, s)
      if j.echo then io.stdout:write(s); io.stdout:flush() end
    end,
    on_stderr = function(s)
      append(j, s)
      if j.echo then io.stderr:write(s); io.stderr:flush() end
    end,
    on_exit = function(code, signal, reason) done:resolve({ code = code, signal = signal, reason = reason }) end,
  })
  if not proc then done:resolve({ error = err }) end
  j.proc = proc
  done:wait_done()
  local r = done.value
  j.proc = nil
  if j.cancel then return false, "cancelled" end
  if r.error then return false, r.error end
  if r.reason == "timeout" then return false, sp.step .. " took too long" end
  if r.reason == "output_limit" then return false, sp.step .. " printed too much" end
  if r.reason == "cancelled" then return false, "cancelled" end
  if r.reason then return false, ("%s was stopped: %s"):format(sp.step, tostring(r.reason)) end
  if r.code ~= 0 or r.signal ~= 0 then return false, ("%s failed with exit code %s"):format(sp.step, tostring(r.code)) end
  return true
end

local function run_steps(j)
  for _, sp in ipairs(j.specs) do
    if j.cancel then finish(j, "cancelled"); return false end
    local ok, err = run_step(j, sp)
    if not ok then
      finish(j, j.cancel and "cancelled" or "failed", err)
      return false
    end
  end
  return true
end

-- Whether <prefix>/bin/teia is what this process is running: only then would a restart pick it up.
local function installed_is_here(prefix)
  local installed = core.realpath(prefix .. "/bin/teia")
  local here = core.realpath(core.exepath() or "")
  return installed and here and util.same_path(installed, here)
end

-- A safety net only: a reload waiting for somebody who is working (a long worker, a running workflow)
-- legitimately waits for hours, so the wait itself is open-ended and ends when the reload ends or
-- fails, or when the user gives it up: with Cancel on the page, or `teia dev install` / `teia reload`.
local RELOAD_WAIT_LIMIT_MS = 6 * 60 * 60 * 1000

-- The page: the daemon (lasting) waits for the reload it asked for, and keeps the reload job alive
-- by asking again; a plain `teia ui` can only install. The wait for a reload is open-ended: Cancel
-- (dev.cancel) is what gives it up.
local function run_reload(j)
  j.step = "reload"
  if not j.lasting then
    finish(j, "done", "installed; a plain `teia ui` cannot restart itself")
    return
  end
  if not daemon.running(true) then
    finish(j, "done", "installed; the daemon is not running, start it with `teia daemon install`")
    return
  end
  if not installed_is_here(j.prefix) then
    finish(j, "done", ("the daemon runs %s, not what was installed; run `%s/bin/teia daemon install`")
      :format(tostring(core.exepath()), j.prefix))
    return
  end
  local ok, r = pcall(reload.request, { start = true, now = j.now })
  if not ok then finish(j, "failed", tostring(r)); return end
  local limit = core.hrtime() + RELOAD_WAIT_LIMIT_MS
  while not j.cancel do
    j.reload = { state = r.state, working = r.working }
    if r.state == "failed" then finish(j, "failed", r.error or "the new code does not start"); return end
    if core.hrtime() > limit then finish(j, "failed", "the reload did not finish"); return end
    teia.sleep(0.5)
    if j.cancel then break end
    local said, res = pcall(reload.request, {})
    if not said then break end -- teia is restarting: this process is about to be replaced
    r = res
  end
  if j.cancel then finish(j, "cancelled") end
end

-- Cancels a running step and gives up a reload wait. The device that sees the daemon restart is gone.
function M.cancel()
  local j = job
  if j then
    j.cancel = true
    if j.proc then j.proc:kill() end
  end
  return M.state()
end

-- Starts one job on the loop of the caller, so it survives the request that asked for it.
function M.start(o)
  o = o or {}
  if not is_linux() then util.raise(400, "the Developer tab is only for Linux: teia's daemon only exists there") end
  if job and job.state == "running" then util.raise(409, "a dev install is already running") end
  if reload.busy() then util.raise(409, "a reload is already in progress") end
  -- The reasons a repository or prefix is refused are for the user, not a bug of the server.
  local want = o.repo
  if want == "" then want = nil end
  local ok, repo = pcall(M.repo, want or core.cwd())
  if not ok then util.raise(400, tostring(repo)) end
  local pok, prefix
  if o.prefix and o.prefix ~= "" then pok, prefix = pcall(check_prefix, prefs.expand_home(o.prefix))
  else pok, prefix = pcall(M.prefix) end
  if not pok then util.raise(400, tostring(prefix)) end
  local j = make_job(repo, prefix, { now = o.now, lasting = o.lasting, header_stderr = o.lasting == true })
  job = j
  future.go(function()
    if run_steps(j) then run_reload(j) end
  end):on_done(function(f)
    if not f.value[1] and j.state == "running" then finish(j, "failed", tostring(f.value[2])) end
  end)
  return M.state()
end

-- `teia dev install [dir] [--prefix dir] [--no-reload] [--now]`.
local function default_repo()
  local cwd = core.cwd()
  if cwd and pcall(M.repo, cwd) then return cwd end
  local saved = prefs.get("dev").repo
  if saved and saved ~= "" then return prefs.expand_home(saved) end
  error("not in a teia checkout and no dev.repo saved; run from a checkout or pass a directory", 0)
end

function M.command(args)
  if args[2] ~= "install" then error("usage: teia dev install [dir] [--prefix dir] [--no-reload] [--now]", 0) end
  local dir, prefix, no_reload, now = nil, nil, false, false
  local i = 3
  while i <= #args do
    local a = args[i]
    if a == "--prefix" then
      i = i + 1
      prefix = args[i] or error("--prefix needs a directory", 0)
    elseif a == "--no-reload" then no_reload = true
    elseif a == "--now" then now = true
    elseif a:sub(1, 1) == "-" then error("unknown option: " .. a, 0)
    elseif dir then error("usage: teia dev install [dir] [--prefix dir] [--no-reload] [--now]", 0)
    else dir = a end
    i = i + 1
  end
  local repo = M.repo(dir or default_repo())
  local saved = prefs.get("dev")
  prefix = prefix and check_prefix(prefs.expand_home(prefix))
    or (saved.prefix and saved.prefix ~= "" and M.prefix() or M.derive_prefix())
  local j = make_job(repo, prefix, { now = now, echo = true })
  job = j
  if not run_steps(j) then error(j.error or "the build failed", 0) end
  if no_reload then
    print(("installed in %s"):format(prefix))
    return
  end
  if not daemon.running(true) then
    print(("installed in %s; the daemon is not running, start it with `%s/bin/teia daemon install`"):format(prefix, prefix))
    return
  end
  if not installed_is_here(prefix) then
    print(("installed in %s; the daemon runs %s, so run `%s/bin/teia daemon install` to switch it")
      :format(prefix, tostring(core.exepath()), prefix))
    return
  end
  daemon.reload(now)
end

return M
