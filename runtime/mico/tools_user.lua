-- Tools mico writes for itself, in <config>/tools/<name>/{tool.json,run.lua,test.lua}.
-- The core only ever reads tool.json; run.lua and test.lua run inside the isolated process,
-- so an installed tool can do no more than a run_lua script.
local config = require("mico.config")
local core = require("mico.core")
local runlua = require("mico.runlua")
local tools = require("mico.tools")
local util = require("mico.util")

local M = {}
local MAX_TOOLS, MAX_CODE, MAX_DESCRIPTION, MAX_PARAMETERS = 50, 16000, 1000, 4000
local TEST_TIMEOUT = 60
local TYPES = { string = true, number = true, integer = true, boolean = true, array = true, object = true }

local function root() return config.dir() .. "/tools" end

local function valid_name(name) return type(name) == "string" and #name <= 40 and name:match("^[a-z][a-z0-9_]*$") ~= nil end

-- Checks everything that reaches the model or the core. Raises with a message for the model.
local function check(spec)
  if not valid_name(spec.name) then error("name must be lowercase letters, digits and _, starting with a letter, up to 40", 0) end
  local existing = tools.get(spec.name)
  if existing and not existing.user then error(spec.name .. " is a built-in tool; choose another name", 0) end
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

local function register(spec, code)
  tools.register({
    name = spec.name, description = spec.description, parameters = spec.parameters, required = spec.required,
    user = true,
    run = function(args, ctx) return runlua.text(runlua.run({ code = code, args = args }, ctx)) end,
  })
end

local function read(path)
  local st = core.stat(path)
  if not st or st.type ~= "file" or st.size > 64000 then return nil end
  local f = io.open(path, "rb")
  if not f then return nil end
  local s = f:read("*a")
  f:close()
  return s
end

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

local function write(path, s)
  local f = assert(io.open(path .. ".tmp", "wb"))
  assert(f:write(s))
  assert(f:close())
  assert(os.rename(path .. ".tmp", path))
end

-- History, so a tool can be compared or restored. Optional: works without git installed.
local function commit(message)
  if not util.which("git") then return false end
  local function git(...)
    return require("mico").exec({ "git", "-C", root(), "-c", "user.name=mico", "-c", "user.email=mico@localhost",
      "-c", "commit.gpgsign=false", "-c", "core.hooksPath=/dev/null", ... }, {
      timeout = 20, env = { GIT_DIR = false, GIT_WORK_TREE = false, GIT_INDEX_FILE = false } })
  end
  if not core.stat(root() .. "/.git") and not git("init", "-q").ok then return false end
  return git("add", "-A").ok and git("commit", "-q", "-m", message).ok
end

local function install(spec, code, test)
  local dir = root() .. "/" .. spec.name
  assert(core.mkdir(dir))
  write(dir .. "/run.lua", code)
  write(dir .. "/test.lua", test)
  write(dir .. "/tool.json", core.json_encode({
    description = spec.description, parameters = spec.parameters, required = core.json_array(spec.required),
  }, true) .. "\n")
end

local function show(spec, code)
  return ("%s: %s\nparameters: %s\nrequired: %s\n\n%s"):format(spec.name, spec.description,
    core.json_encode(spec.parameters), table.concat(spec.required, ", "), code)
end

tools.register({
  name = "save_tool",
  description = [[Creates or replaces a tool of your own, kept for future conversations. Runs the test, then asks the user to approve; the tool can be used right after.
code is the body of a Lua function: it gets the arguments in `args`, returns the result, and has the same isolated environment and mico.* functions as run_lua.
test is a Lua script that calls tool(args) and checks results with assert. It reads the current project like any script but cannot start agents: replace mico.spawn with a stub if the tool delegates.
Example: name "count_matches", parameters {"text":{"type":"string","description":"Text to look for"}}, required ["text"],
  code: return #mico.search(args.text)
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
      error("the test failed; nothing was saved\n" .. (r.output ~= "" and r.output .. "\n" or "") .. r.error, 0)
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

-- `mico tools`, `mico tools show <name>`, `mico tools remove <name>`
function M.command(args)
  local action, name = args[2], args[3]
  if not action then
    local list = installed()
    for _, t in ipairs(list) do print(("%-24s %s"):format(t.name, util.oneline(t.error and "! " .. t.error or t.spec.description, 100))) end
    if #list == 0 then print("no tools yet; they are kept in " .. root()) end
    return
  end
  if (action ~= "show" and action ~= "remove") or not name then error("usage: mico tools [show|remove <name>]", 0) end
  local dir = root() .. "/" .. name
  if not valid_name(name) or not core.stat(dir) then error("tool not found: " .. name, 0) end
  if action == "show" then
    print(util.printable(show(load(name))))
    print("\n--- test\n" .. util.printable(read(dir .. "/test.lua") or "(none)"))
    return
  end
  commit("Before removing " .. name) -- keeps edits made by hand
  for _, f in ipairs({ "tool.json", "run.lua", "test.lua" }) do os.remove(dir .. "/" .. f) end
  local gone = os.remove(dir)
  print("removed " .. name .. (commit("Remove " .. name) and "; it is still in the git history of " .. root() or ""))
  if not gone then print("other files were left in " .. dir) end
end

return M
