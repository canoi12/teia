-- Tools teia writes for itself, in <config>/tools/<name>/{tool.json,run.lua,test.lua}.
-- The core only ever reads tool.json; run.lua and test.lua run inside the isolated process,
-- so an installed tool can do no more than a run_lua script.
local config = require("teia.config")
local core = require("teia.core")
local runlua = require("teia.runlua")
local tools = require("teia.tools")
local util = require("teia.util")

local M = {}
local MAX_TOOLS, MAX_CODE, MAX_DESCRIPTION, MAX_PARAMETERS = 50, 16000, 1000, 4000
local MAX_SOURCE = 64 * 1024
local TEST_TIMEOUT = 60
local TYPES = { string = true, number = true, integer = true, boolean = true, array = true, object = true }

local function root() return config.dir() .. "/tools" end

local function valid_name(name) return type(name) == "string" and #name <= 40 and name:match("^[a-z][a-z0-9_]*$") ~= nil end

local function check_tool_name(name)
  if type(name) ~= "string" or name == "" or #name > 60 or name:find("%z") or not name:match("^[%w_-]+$") then
    error("invalid tool name", 0)
  end
  return name
end

local function confine_tools_root()
  local conf = config.dir()
  if util.is_link(conf, "tools") then return nil, "tools directory is a link" end
  local base_real = core.realpath(root())
  if not base_real then return nil, nil end
  local conf_real = core.realpath(conf)
  if not conf_real or not util.same_path(base_real, conf_real .. "/tools") then return nil, "tool path escapes tools directory" end
  local st = core.stat(base_real)
  if not st or st.type ~= "dir" then return nil, nil end
  return base_real, nil
end

local function confine_tool_dir(name)
  local base_real, err = confine_tools_root()
  if err then error(err, 0) end
  if not base_real then error("tool not found: " .. name, 0) end
  if util.is_link(base_real, name) then error("tool path is a link", 0) end
  local dir = base_real .. "/" .. name
  local st = core.stat(dir)
  if not st then error("tool not found: " .. name, 0) end
  local dir_real = core.realpath(dir)
  if not dir_real or not util.same_path(dir_real, dir) or st.type ~= "dir" then error("tool path escapes tools directory", 0) end
  return dir_real
end

local function read_plain(dir_real, fname)
  if util.is_link(dir_real, fname) then error("tool file is a link: " .. fname, 0) end
  local full = dir_real .. "/" .. fname
  local st = core.stat(full)
  if not st then return nil end
  local real = core.realpath(full)
  if not real or not util.same_path(real, full) or st.type ~= "file" then error("tool path escapes tools directory", 0) end
  local f, err = io.open(real, "rb")
  if not f then error(err, 0) end
  local s = f:read(MAX_SOURCE) or ""
  f:close()
  return util.utf8(s)
end

-- Checks everything that reaches the model or the core. Raises with a message for the model.
-- `taken`, when given, also refuses a name a built-in already uses; plugin tools pass none, since
-- they are registered with a prefix and can never collide.
function M.check_spec(spec, taken)
  if not valid_name(spec.name) then error("name must be lowercase letters, digits and _, starting with a letter, up to 40", 0) end
  if taken then
    local existing = taken.get(spec.name)
    if existing and not existing.user then error(spec.name .. " is a built-in tool; choose another name", 0) end
  end
  if type(spec.description) ~= "string" or not spec.description:match("%S") then error("description is required", 0) end
  if #spec.description > MAX_DESCRIPTION then error(("description is longer than %d bytes"):format(MAX_DESCRIPTION), 0) end
  if type(spec.parameters) ~= "table" then error("parameters must be an object", 0) end
  for k, p in pairs(spec.parameters) do
    if type(k) ~= "string" or not k:match("^[%a_][%w_]*$") then error("invalid parameter name: " .. tostring(k), 0) end
    if type(p) ~= "table" or not TYPES[p.type] then error(("parameter %s needs a type: string, number, integer, boolean, array or object"):format(k), 0) end
  end
  if next(spec.parameters) == nil then spec.parameters = {} end -- an empty JSON list would stay a list
  local json, err = core.json_encode(spec.parameters)
  if not json then error("parameters: " .. err, 0) end
  if #json > MAX_PARAMETERS then error(("parameters are longer than %d bytes"):format(MAX_PARAMETERS), 0) end
  if type(spec.required) ~= "table" then error("required must be a list", 0) end
  local n = 0
  for _ in pairs(spec.required) do n = n + 1 end
  if n ~= #spec.required then error("required must be a list", 0) end
  for _, k in ipairs(spec.required) do
    if type(k) ~= "string" or not spec.parameters[k] then error("required names an unknown parameter: " .. tostring(k), 0) end
  end
end

local function check(spec) return M.check_spec(spec, tools) end

local function register(spec, code)
  tools.register({
    name = spec.name, description = spec.description, parameters = spec.parameters, required = spec.required,
    user = true,
    run = function(args, ctx) return runlua.text(runlua.run({ code = code, args = args }, ctx), ctx.max_output) end,
  })
end

local function read(path) return util.read_file(path, 64000) end

local function load(name)
  local dir = root() .. "/" .. name
  local spec, code = read(dir .. "/tool.json"), read(dir .. "/run.lua")
  spec = spec and core.json_decode(spec)
  if type(spec) ~= "table" or not code then error("tool.json or run.lua is missing or invalid", 0) end
  spec.name = name
  check(spec)
  return spec, code
end

-- Returns { { name, spec?, code?, error? } }, sorted.
local function installed()
  local out = {}
  for _, e in ipairs(core.scandir(root()) or {}) do
    if e.type == "dir" and valid_name(e.name) then
      local ok, spec, code = pcall(load, e.name)
      out[#out + 1] = ok and { name = e.name, spec = spec, code = code } or { name = e.name, error = tostring(spec) }
    end
  end
  table.sort(out, function(a, b) return a.name < b.name end)
  return out
end

function M.load_all(warn)
  for i, t in ipairs(installed()) do
    if i > MAX_TOOLS then warn(("only the first %d tools were loaded"):format(MAX_TOOLS)); break end
    if t.error then warn(("tool %s was not loaded: %s"):format(t.name, t.error)) else register(t.spec, t.code) end
  end
end

-- History, so a tool can be compared or restored. Optional: works without git installed.
local function commit(message)
  if not util.which("git") then return false end
  local function git(...)
    return require("teia").exec({ "git", "-C", root(), "-c", "user.name=teia", "-c", "user.email=teia@localhost",
      "-c", "commit.gpgsign=false", "-c", "core.hooksPath=/dev/null", ... }, {
      timeout = 20, env = { GIT_DIR = false, GIT_WORK_TREE = false, GIT_INDEX_FILE = false } })
  end
  if not core.stat(root() .. "/.git") and not git("init", "-q").ok then return false end
  return git("add", "-A").ok and git("commit", "-q", "-m", message).ok
end

local function install(spec, code, test)
  local dir = root() .. "/" .. spec.name
  assert(core.mkdir(dir))
  util.write_file(dir .. "/run.lua", code)
  util.write_file(dir .. "/test.lua", test)
  util.write_file(dir .. "/tool.json", core.json_encode({
    description = spec.description, parameters = spec.parameters, required = core.json_array(spec.required),
  }, true) .. "\n")
end

local function show(spec, code)
  return ("%s: %s\nparameters: %s\nrequired: %s\n\n%s"):format(spec.name, spec.description,
    core.json_encode(spec.parameters), table.concat(spec.required, ", "), code)
end

tools.register({
  name = "save_tool", access = "write", capability = "write_prompt_state",
  description = [[Creates or replaces a tool of your own, kept for future conversations. Runs the test, then asks the user to approve; the tool can be used right after.
code is the body of a Lua function: it gets the arguments in `args`, returns the result, and has the same isolated environment and teia.* functions as run_lua.
test is a Lua script that calls tool(args) and checks results with assert. It reads the current project like any script but cannot start agents: replace teia.spawn with a stub if the tool delegates.
Example: name "count_matches", parameters {"text":{"type":"string","description":"Text to look for"}}, required ["text"],
  code: return #teia.search(args.text)
  test: assert(tool({ text = "text that does not exist " .. os.time() }) == 0)]],
  parameters = {
    name = { type = "string", description = "Lowercase letters, digits and _" },
    description = { type = "string", description = "What it does and when to use it; you will read this in future conversations" },
    parameters = { type = "object", description = "One entry per argument: {name: {type, description}}" },
    required = { type = "array", items = { type = "string" }, description = "Names of the required arguments" },
    code = { type = "string", description = "Lua code of the tool" },
    test = { type = "string", description = "Lua code of the test" },
  },
  required = { "name", "description", "code", "test" },
  run = function(a, ctx)
    local spec = { name = a.name, description = util.utf8(a.description), parameters = a.parameters or {}, required = a.required or {} }
    check(spec)
    local code, test = util.utf8(a.code), util.utf8(a.test)
    if #code > MAX_CODE or #test > MAX_CODE then error(("code and test can have up to %d bytes each"):format(MAX_CODE), 0) end
    local replaces = tools.get(spec.name) ~= nil
    if not replaces and #installed() >= MAX_TOOLS then error(("there are already %d tools; the user must remove one"):format(MAX_TOOLS), 0) end

    local r = runlua.run({ code = code, test = test, timeout = TEST_TIMEOUT },
      setmetatable({ approve = function() return false end }, { __index = ctx }))
    if not r.ok then
      local hint = r.syntax and "\nHint: read @skills/lua/SKILL.md for Lua 5.1 / LuaJIT syntax and sandbox specifics." or ""
      error("the test failed; nothing was saved\n" .. (r.output ~= "" and r.output .. "\n" or "") .. r.error .. hint, 0)
    end
    if not ctx.approve(("%s this tool? Its test passed.\n\n%s\n"):format(replaces and "Replace" or "Install", show(spec, code)), "tool") then
      error("the user did not authorize the tool; nothing was saved", 0)
    end
    if ctx.turn.cancelled then error("cancelled", 0) end
    install(spec, code, test)
    register(spec, code)
    local saved = commit((replaces and "Update " or "Add ") .. spec.name)
    return ("%s is installed and ready to use%s"):format(spec.name, saved and "" or " (without git history)")
  end,
})

function M.list_ui()
  local base_real = confine_tools_root()
  if not base_real then return {} end
  local out = {}
  for _, e in ipairs(core.scandir(base_real) or {}) do
    if e.type == "dir" and #e.name <= 60 and e.name:match("^[%w_-]+$") then
      local dir = base_real .. "/" .. e.name
      if util.same_path(core.realpath(dir), dir) then
        local ok, raw = pcall(read_plain, dir, "tool.json")
        local spec = ok and raw and core.json_decode(raw)
        if type(spec) == "table" then
          out[#out + 1] = {
            name = e.name,
            description = type(spec.description) == "string" and util.utf8(spec.description) or "",
            parameters = type(spec.parameters) == "table" and spec.parameters or {},
          }
        end
      end
    end
  end
  table.sort(out, function(a, b) return a.name < b.name end)
  while #out > MAX_TOOLS do out[#out] = nil end
  return out
end

function M.read_source(name)
  check_tool_name(name)
  local dir_real = confine_tool_dir(name)
  local tj = read_plain(dir_real, "tool.json")
  local rl = read_plain(dir_real, "run.lua")
  local tl = read_plain(dir_real, "test.lua")
  if not tj and not rl and not tl then error("tool not found: " .. name, 0) end
  return { name = name, tool_json = tj or "", run_lua = rl or "", test_lua = tl or "" }
end

function M.remove(name)
  check_tool_name(name)
  local dir_real = confine_tool_dir(name)
  for _, f in ipairs({ "tool.json", "run.lua", "test.lua" }) do
    if util.is_link(dir_real, f) then error("tool file is a link: " .. f, 0) end
    local full = dir_real .. "/" .. f
    if core.stat(full) then
      local real = core.realpath(full)
      if not real or not util.same_path(real, full) then error("tool path escapes tools directory", 0) end
    end
  end
  for _, f in ipairs({ "tool.json", "run.lua", "test.lua" }) do os.remove(dir_real .. "/" .. f) end
  local gone = util.rmdir(dir_real)
  local cur = tools.get(name)
  if cur and cur.user then tools.unregister(name) end
  return { ok = true, name = name, left_files = not gone }
end

-- `teia tools`, `teia tools show <name>`, `teia tools remove <name>`
function M.command(args)
  local action, name = args[2], args[3]
  if not action then
    local list = installed()
    for _, t in ipairs(list) do print(("%-24s %s"):format(t.name, util.oneline(t.error and "! " .. t.error or t.spec.description, 100))) end
    if #list == 0 then print("no tools yet; they are kept in " .. root()) end
    return
  end
  if (action ~= "show" and action ~= "remove") or not name then error("usage: teia tools [show|remove <name>]", 0) end
  local dir = root() .. "/" .. name
  if not valid_name(name) or not core.stat(dir) then error("tool not found: " .. name, 0) end
  if action == "show" then
    print(util.printable(show(load(name))))
    print("\n--- test\n" .. util.printable(read(dir .. "/test.lua") or "(none)"))
    return
  end
  commit("Before removing " .. name) -- keeps edits made by hand
  local res = M.remove(name)
  print("removed " .. name .. (commit("Remove " .. name) and "; it is still in the git history of " .. root() or ""))
  if res.left_files then print("other files were left in " .. dir) end
end

return M
