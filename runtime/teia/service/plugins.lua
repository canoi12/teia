-- Local plugins in <config dir>/plugins/<id>/: manifest, view HTML, optional SKILL.md, optional
-- package tools under tools/, and explicit checksum-based approval stored in store.setting("plugins").
local bots = require("teia.bots")
local config = require("teia.config")
local core = require("teia.core")
local plugin_rules = require("teia.service.plugin_rules")
local runlua = require("teia.runlua")
local skills = require("teia.skills")
local store = require("teia.store")
local tools = require("teia.tools")
local tools_user = require("teia.tools_user")
local Turn = require("teia.turn")
local util = require("teia.util")

local M = {}

local MAX_PLUGINS = 32
local MAX_MANIFEST = 8 * 1024
-- A view this big still fits the page's frame (160 KB) beside its bridge, its meta tag and a document.
local MAX_VIEW = 100 * 1024
local MAX_SKILL = 64 * 1024
local MAX_TOOLS = 8
local MAX_TOOL_JSON, MAX_TOOL_LUA, MAX_TOOL_TEST = 4 * 1024, 16 * 1024, 16 * 1024
local TEST_TIMEOUT = 60
local RULE_TIMEOUT = 2 -- what a rule runs with at runtime too
local MAX_RULES = 4
local MAX_RULE_FILE = 16 * 1024
local MAX_RULE_TITLE = 120
local MAX_RULE_LABEL = 120
local MAX_RULE_TEXT = 500
local MAX_RULE_OPTIONS = 20

local ID_PAT = "^[a-z][a-z0-9_-]*$"
local TOOL_NAME_PAT = "^[a-z][a-z0-9_]*$"
local RULE_ID_PAT = "^[a-z][a-z0-9_]*$"
local RULE_FIELD_PAT = "^[a-z][a-z0-9_]*$"
local RULE_FIELD_TYPES = { text = true, boolean = true, number = true, select = true, list = true }
local RULE_EVENTS = { delegate = true, tool_call = true }
local TOOL_ACCESS = { read = true, write = true, orchestrate = true }
local ACCESS_CAPABILITY = { read = "read_project", write = "write_project", orchestrate = "run_command" }
-- What each permission lets the tools of a plugin call. `agents` and `models` stay unreachable.
-- `chat.ask` grants no sandbox method: it is what lets the view of the window call `teia.ask` and
-- `teia.action` through the bridge, nothing of a tool.
local PERMISSIONS = {
  ["project.read"] = { "read", "list", "find", "search" },
  delegate = { "spawn", "cancel" },
  ["delegate.rewrite"] = {},
  ["chat.ask"] = {},
}
-- Fixed order for the message the user reads, not the sorted order of the table above.
local PERMISSION_ORDER = { "project.read", "delegate", "delegate.rewrite", "chat.ask" }

local function supported_permissions()
  return table.concat(PERMISSION_ORDER, ", ")
end

local function root() return config.dir() .. "/plugins" end

local function valid_id(id)
  return type(id) == "string" and #id >= 1 and #id <= 40 and id:match(ID_PAT) ~= nil
end

local function valid_plain_file(name)
  if type(name) ~= "string" or name == "" or #name > 120 or name:find("%z") then return false end
  if name == "." or name == ".." or name:find("[/\\]") then return false end
  return true
end

local function valid_tool_name(name)
  return type(name) == "string" and #name <= 40 and name:match(TOOL_NAME_PAT) ~= nil
end

local function is_list(t)
  if type(t) ~= "table" then return false end
  local n = 0
  for _ in pairs(t) do n = n + 1 end
  return n == #t
end

-- The keys each parser reads. Anything else is an error: a plugin written for a newer teia must never be
-- approved by an older one and silently lose the contribution.
local MANIFEST_KEYS = { id = true, title = true, version = true, description = true, view = true,
  permissions = true, tools = true, skill = true, rules = true }
local RULE_KEYS = { id = true, title = true, on = true, run = true, settings = true }
local RULE_FIELD_KEYS = { key = true, type = true, label = true, default = true, options = true }
local TOOL_SPEC_KEYS = { description = true, parameters = true, required = true, access = true }

local function reject_unknown(tbl, allowed, where)
  for k in pairs(tbl) do
    if type(k) == "string" and not allowed[k] then
      return ('unknown key "%s" in %s'):format(k, where)
    end
  end
  return nil
end

-- A settings declaration of one rule: { key, type, label?, default? } (select adds options). Every field must
-- have a valid default, so a rule that was installed can always be turned on with settings that work.
local function parse_rule_settings(raw)
  if raw == nil or raw == core.null then return core.json_array() end
  if not is_list(raw) then return nil, "settings must be a list" end
  local out, seen = core.json_array(), {}
  for i, f in ipairs(raw) do
    if type(f) ~= "table" then return nil, "each settings field must be an object" end
    local key = f.key
    if type(key) ~= "string" or #key < 1 or #key > 40 or not key:match(RULE_FIELD_PAT) then
      return nil, "invalid settings field key"
    end
    local bad = reject_unknown(f, RULE_FIELD_KEYS, ("settings field %q"):format(key))
    if bad then return nil, bad end
    if seen[key] then return nil, "duplicate settings field: " .. key end
    seen[key] = true
    local ftype = f.type
    if type(ftype) ~= "string" or not RULE_FIELD_TYPES[ftype] then
      return nil, ("settings field %s: type must be one of: boolean, list, number, select, text"):format(key)
    end
    if f.options ~= nil and ftype ~= "select" then
      return nil, ("settings field %s: options is only allowed for a select field"):format(key)
    end
    local field = { key = key, type = ftype }
    local label = f.label
    if label ~= nil and label ~= core.null then
      if type(label) ~= "string" or #label > MAX_RULE_LABEL then
        return nil, ("settings field %s: label must be a string up to %d bytes"):format(key, MAX_RULE_LABEL)
      end
      field.label = util.utf8(label)
    end
    local default = f.default
    if ftype == "text" then
      if default == nil or default == core.null then default = "" end
      if type(default) ~= "string" or #default > MAX_RULE_TEXT then
        return nil, ("settings field %s: default must be a string up to %d bytes"):format(key, MAX_RULE_TEXT)
      end
      field.default = util.utf8(default)
    elseif ftype == "boolean" then
      if default == nil or default == core.null then default = false end
      if type(default) ~= "boolean" then
        return nil, ("settings field %s: default must be true or false"):format(key)
      end
      field.default = default
    elseif ftype == "number" then
      if default == nil or default == core.null then default = 0 end
      if type(default) ~= "number" or default ~= default then
        return nil, ("settings field %s: default must be a number"):format(key)
      end
      field.default = default
    elseif ftype == "select" then
      local options = f.options
      if not is_list(options) then
        return nil, ("settings field %s: select needs a list of options"):format(key)
      end
      if #options < 1 or #options > MAX_RULE_OPTIONS then
        return nil, ("settings field %s: options must have 1 to %d entries"):format(key, MAX_RULE_OPTIONS)
      end
      local opts = core.json_array()
      for j, o in ipairs(options) do
        if type(o) ~= "string" or #o > MAX_RULE_TEXT then
          return nil, ("settings field %s: each option must be a string up to %d bytes"):format(key, MAX_RULE_TEXT)
        end
        opts[j] = util.utf8(o)
      end
      if default == nil or default == core.null then default = opts[1] end
      local found = false
      for _, o in ipairs(opts) do if o == default then found = true end end
      if not found then return nil, ("settings field %s: default must be one of its options"):format(key) end
      field.options, field.default = opts, default
    else -- list
      if default == nil or default == core.null then default = core.json_array() end
      if not is_list(default) then return nil, ("settings field %s: default must be a list"):format(key) end
      local arr = core.json_array()
      for j, v in ipairs(default) do
        if type(v) ~= "string" or #v > MAX_RULE_TEXT then
          return nil, ("settings field %s: each item must be a string up to %d bytes"):format(key, MAX_RULE_TEXT)
        end
        arr[j] = util.utf8(v)
      end
      field.default = arr
    end
    out[i] = field
  end
  return out
end

local function parse_rules(raw)
  if raw == nil or raw == core.null then return core.json_array() end
  if not is_list(raw) then return nil, "rules must be a list" end
  if #raw > MAX_RULES then return nil, ("at most %d rules per plugin"):format(MAX_RULES) end
  local out, seen = core.json_array(), {}
  for i, r in ipairs(raw) do
    if type(r) ~= "table" then return nil, "each rule must be an object" end
    local id = r.id
    if type(id) ~= "string" or #id < 1 or #id > 40 or not id:match(RULE_ID_PAT) then
      return nil, "invalid rule id"
    end
    if seen[id] then return nil, "duplicate rule: " .. id end
    seen[id] = true
    local bad = reject_unknown(r, RULE_KEYS, ("rule %q in plugin.json"):format(id))
    if bad then return nil, bad end
    local title = r.title
    if type(title) ~= "string" or not title:match("%S") or #title > MAX_RULE_TITLE then
      return nil, ("rule %s: title must be a non-empty string up to %d bytes"):format(id, MAX_RULE_TITLE)
    end
    local on = r.on
    if type(on) ~= "string" or not RULE_EVENTS[on] then
      return nil, ("rule %s: on must be delegate or tool_call"):format(id)
    end
    if not valid_plain_file(r.run) then
      return nil, ("rule %s: run must be a plain file name inside rules/"):format(id)
    end
    local settings, serr = parse_rule_settings(r.settings)
    if not settings then return nil, ("rule %s: %s"):format(id, serr) end
    out[i] = { id = id, title = util.utf8(title), on = on, file = r.run, settings = settings }
  end
  return out
end

-- The files that make up a plugin, in a fixed order: manifest, view, skill when present. Each one is
-- fed as its name, its byte length in decimal and its bytes, NUL-separated: a NUL inside a file cannot
-- shift a boundary, and the bytes hashed are the bytes read and shown.
local function checksum_of(parts)
  local buf = {}
  for _, f in ipairs(parts) do
    buf[#buf + 1] = f.name
    buf[#buf + 1] = "\0"
    buf[#buf + 1] = tostring(#f.data)
    buf[#buf + 1] = "\0"
    buf[#buf + 1] = f.data
  end
  return core.sha256(table.concat(buf))
end

local function confine_root()
  local conf = config.dir()
  if util.is_link(conf, "plugins") then return nil, "plugins directory is a link" end
  local dir = root()
  local base_real = core.realpath(dir)
  if not base_real then return nil, nil end
  local conf_real = core.realpath(conf)
  if not conf_real or not util.same_path(base_real, conf_real .. "/plugins") then
    return nil, "plugins path escapes config directory"
  end
  local st = core.stat(base_real)
  if not st or st.type ~= "dir" then return nil, "plugins path is not a directory" end
  return base_real, nil
end

local function read_confined(dir_real, fname, max_bytes, required)
  if not valid_plain_file(fname) then
    return nil, "invalid file name: " .. tostring(fname)
  end
  if util.is_link(dir_real, fname) then
    return nil, fname .. " is a link"
  end
  local full = dir_real .. "/" .. fname
  local st = core.stat(full)
  if not st then
    if required then return nil, "missing file: " .. fname end
    return nil, nil
  end
  local real = core.realpath(full)
  if not real or not util.same_path(real, full) or not util.inside(real, dir_real) then
    return nil, fname .. " escapes plugin directory"
  end
  if st.type ~= "file" then
    return nil, fname .. " is not a regular file"
  end
  if st.size > max_bytes then
    return nil, ("%s exceeds the limit of %d bytes"):format(fname, max_bytes)
  end
  local f, err = io.open(real, "rb")
  if not f then return nil, err end
  local s = f:read(max_bytes + 1) or ""
  f:close()
  if #s > max_bytes then
    return nil, ("%s exceeds the limit of %d bytes"):format(fname, max_bytes)
  end
  return s, nil
end

-- The `tools/` folder of a plugin, confined like the plugin folder itself.
local function tools_dir(dir_real)
  if util.is_link(dir_real, "tools") then return nil, "tools directory is a link" end
  local full = dir_real .. "/tools"
  local st = core.stat(full)
  if not st then return nil, nil end
  local real = core.realpath(full)
  if not real or not util.same_path(real, full) or not util.inside(real, dir_real) or st.type ~= "dir" then
    return nil, "tools path escapes plugin directory"
  end
  return real, nil
end

-- Tools of an approved plugin are registered as `<plugin>__<name>`, so a plugin can never collide with
-- a built-in. A self-made tool keeps its own name, and a plugin must not take it.
local function tool_of(id, name) return id .. "__" .. name end

-- Reads and validates the tools a plugin declares, in manifest order.
local function scan_tools(dir_real, names, id)
  local list = {}
  if #names == 0 then return list end
  local tdir, err = tools_dir(dir_real)
  if err then return nil, err end
  if not tdir then return nil, "missing tools directory" end
  for _, name in ipairs(names) do
    local registered = tool_of(id, name)
    local existing = tools.get(registered)
    if existing and existing.user then
      return nil, ('tool "%s" is already a tool of the user; rename the plugin or the tool'):format(registered)
    end
    local item = { name = name, raw = {} }
    local files = {
      { kind = "json", fname = name .. ".json", max = MAX_TOOL_JSON },
      { kind = "lua", fname = name .. ".lua", max = MAX_TOOL_LUA },
      { kind = "test", fname = name .. ".test.lua", max = MAX_TOOL_TEST },
    }
    for _, f in ipairs(files) do
      local data, e = read_confined(tdir, f.fname, f.max, true)
      if not data then return nil, e or ("missing tool file: " .. f.fname) end
      item.raw[f.kind] = data
    end
    local spec = core.json_decode(item.raw.json)
    if type(spec) ~= "table" then return nil, ("tools/%s.json must be a JSON object"):format(name) end
    local bad = reject_unknown(spec, TOOL_SPEC_KEYS, ("tools/%s.json"):format(name))
    if bad then return nil, bad end
    spec.name = name
    if spec.parameters == nil or spec.parameters == core.null then spec.parameters = {} end
    if spec.required == nil or spec.required == core.null then spec.required = {} end
    local access = spec.access
    if access == nil or access == core.null then access = "write" end
    if type(access) ~= "string" or not TOOL_ACCESS[access] then
      return nil, ("tools/%s.json: access must be one of: read, write, orchestrate"):format(name)
    end
    local ok, e = pcall(tools_user.check_spec, spec)
    if not ok then return nil, ("tools/%s.json: %s"):format(name, tostring(e)) end
    item.spec, item.access = spec, access
    item.code, item.test = util.utf8(item.raw.lua), util.utf8(item.raw.test)
    list[#list + 1] = item
  end
  return list
end

-- The `rules/` folder of a plugin, confined like the plugin folder itself.
local function rules_dir(dir_real)
  if util.is_link(dir_real, "rules") then return nil, "rules directory is a link" end
  local full = dir_real .. "/rules"
  local st = core.stat(full)
  if not st then return nil, nil end
  local real = core.realpath(full)
  if not real or not util.same_path(real, full) or not util.inside(real, dir_real) or st.type ~= "dir" then
    return nil, "rules path escapes plugin directory"
  end
  return real, nil
end

-- Reads the rule files a plugin declares, in manifest order. The code stays as bytes for the checksum and
-- is sanitized for the sandbox.
local function scan_rules(dir_real, specs)
  local list = {}
  if #specs == 0 then return list end
  local rdir, err = rules_dir(dir_real)
  if err then return nil, err end
  if not rdir then return nil, "missing rules directory" end
  for _, spec in ipairs(specs) do
    local data, e = read_confined(rdir, spec.file, MAX_RULE_FILE, true)
    if not data then return nil, e or ("missing rule file: " .. spec.file) end
    list[#list + 1] = { id = spec.id, title = spec.title, on = spec.on, file = spec.file,
      settings = spec.settings, raw = data, code = util.utf8(data) }
  end
  return list
end

local function load_approvals()
  local raw = store.setting("plugins")
  if type(raw) ~= "string" or raw == "" then return {} end
  local dec = core.json_decode(raw)
  return type(dec) == "table" and dec or {}
end

local function save_approvals(map)
  store.set_setting("plugins", core.json_encode(map))
end

local function parse_manifest(folder, raw)
  local m = core.json_decode(raw)
  if type(m) ~= "table" then return nil, "plugin.json must be a JSON object" end
  local bad = reject_unknown(m, MANIFEST_KEYS, "plugin.json")
  if bad then return nil, bad end
  if m.id ~= folder then
    return nil, "manifest id must match folder name"
  end
  if type(m.title) ~= "string" or not m.title:match("%S") or #m.title > 120 then
    return nil, "title must be a non-empty string up to 120 bytes"
  end
  local version = ""
  if m.version ~= nil and m.version ~= core.null then
    if type(m.version) ~= "string" or #m.version > 20 then
      return nil, "version must be a string up to 20 bytes"
    end
    version = util.utf8(m.version)
  end
  local description = ""
  if m.description ~= nil and m.description ~= core.null then
    if type(m.description) ~= "string" or #m.description > 500 then
      return nil, "description must be a string up to 500 bytes"
    end
    description = util.utf8(m.description)
  end
  local view_file, view_explicit = "view.html", false
  if m.view ~= nil and m.view ~= core.null then
    if not valid_plain_file(m.view) then
      return nil, "view must be a plain file name"
    end
    view_file, view_explicit = m.view, true
  end
  local permissions = {}
  if m.permissions ~= nil and m.permissions ~= core.null then
    if type(m.permissions) ~= "table" then
      return nil, "permissions must be a list"
    end
    local n = 0
    for _ in pairs(m.permissions) do n = n + 1 end
    if n ~= #m.permissions then return nil, "permissions must be a list" end
    local seen = {}
    for i, p in ipairs(m.permissions) do
      if not PERMISSIONS[p] then
        return nil, ("unknown permission: %s (supported: %s)"):format(tostring(p), supported_permissions())
      end
      if seen[p] then return nil, "duplicate permission: " .. p end
      seen[p] = true
      permissions[i] = p
    end
  end
  local tool_names = {}
  if m.tools ~= nil and m.tools ~= core.null then
    if type(m.tools) ~= "table" then return nil, "tools must be a list" end
    local n = 0
    for _ in pairs(m.tools) do n = n + 1 end
    if n ~= #m.tools then return nil, "tools must be a list" end
    if n > MAX_TOOLS then return nil, ("at most %d tools per plugin"):format(MAX_TOOLS) end
    local seen = {}
    for i, t in ipairs(m.tools) do
      if not valid_tool_name(t) then return nil, "invalid tool name: " .. tostring(t) end
      if seen[t] then return nil, "duplicate tool: " .. t end
      seen[t] = true
      tool_names[i] = t
    end
  end
  local skill_file, skill_explicit = "SKILL.md", false
  if m.skill ~= nil and m.skill ~= core.null then
    if not valid_plain_file(m.skill) then
      return nil, "skill must be a plain file name"
    end
    skill_file, skill_explicit = m.skill, true
  end
  local rule_specs, r_err = parse_rules(m.rules)
  if not rule_specs then return nil, r_err end
  return {
    id = folder,
    title = util.utf8(m.title),
    version = version,
    description = description,
    view_file = view_file,
    view_explicit = view_explicit,
    permissions = permissions,
    tools = tool_names,
    skill_file = skill_file,
    skill_explicit = skill_explicit,
    rules = rule_specs,
  }, nil
end

local function scan_one(base_real, e, approvals)
  local name = e.name
  -- A folder name can hold bytes that JSON refuses; the path keeps them, what is shown does not.
  local id = util.utf8(name)
  local entry = {
    id = id,
    title = id,
    version = "",
    description = "",
    permissions = core.json_array(),
    skill = false,
    state = "problem",
    problem = nil,
  }
  local function fail(msg)
    entry.problem = util.utf8(msg)
    return entry
  end
  if not valid_id(id) then return fail("invalid plugin folder name") end
  if e.type == "link" or util.is_link(base_real, name) then
    return fail("plugin directory is a link")
  end
  local dir = base_real .. "/" .. name
  local dir_real = core.realpath(dir)
  if not dir_real or not util.same_path(dir_real, dir) or not util.inside(dir_real, base_real) then
    return fail("plugin path escapes plugins directory")
  end
  local dst = core.stat(dir_real)
  if not dst or dst.type ~= "dir" then return fail("plugin path is not a directory") end

  local m_raw, m_err = read_confined(dir_real, "plugin.json", MAX_MANIFEST, true)
  if not m_raw then return fail(m_err) end
  local meta, p_err = parse_manifest(id, m_raw)
  if not meta then return fail(p_err) end
  entry.title = meta.title
  entry.version = meta.version
  entry.description = meta.description

  local view_required = meta.view_explicit or (#meta.tools == 0 and #meta.rules == 0)
  local view_raw, v_err = read_confined(dir_real, meta.view_file, MAX_VIEW, view_required)
  if v_err then return fail(v_err) end

  local skill_raw, s_err = read_confined(dir_real, meta.skill_file, MAX_SKILL, meta.skill_explicit)
  if s_err then return fail(s_err) end

  local tool_list, t_err = scan_tools(dir_real, meta.tools, id)
  if not tool_list then return fail(t_err) end
  local rule_list, r_err = scan_rules(dir_real, meta.rules)
  if not rule_list then return fail(r_err) end
  entry.permissions = core.json_array(meta.permissions)
  entry.dir = dir_real
  entry.tool_list = tool_list
  entry.tool_review = core.json_array()
  for _, t in ipairs(tool_list) do
    entry.tool_review[#entry.tool_review + 1] = {
      name = t.name, access = t.access,
      json = util.utf8(t.raw.json), code = t.code, test = t.test,
    }
  end
  entry.rule_list = rule_list
  entry.rule_review = core.json_array()
  for _, r in ipairs(rule_list) do
    entry.rule_review[#entry.rule_review + 1] = {
      id = r.id, title = r.title, on = r.on, file = "rules/" .. r.file,
      settings = r.settings, code = r.code,
    }
  end

  local parts = {
    { name = "plugin.json", data = m_raw },
  }
  if view_raw then parts[#parts + 1] = { name = meta.view_file, data = view_raw } end
  if skill_raw then parts[#parts + 1] = { name = meta.skill_file, data = skill_raw } end
  for _, t in ipairs(tool_list) do
    parts[#parts + 1] = { name = "tools/" .. t.name .. ".json", data = t.raw.json }
    parts[#parts + 1] = { name = "tools/" .. t.name .. ".lua", data = t.raw.lua }
    parts[#parts + 1] = { name = "tools/" .. t.name .. ".test.lua", data = t.raw.test }
  end
  for _, r in ipairs(rule_list) do
    parts[#parts + 1] = { name = "rules/" .. r.file, data = r.raw }
  end
  entry.checksum = checksum_of(parts)
  entry.file_list = core.json_array()
  entry.files = {}
  for _, f in ipairs(parts) do
    local h = core.sha256(f.data)
    entry.file_list[#entry.file_list + 1] = { name = f.name, size = #f.data, sha256 = h }
    entry.files[f.name] = h
  end

  entry.skill = skill_raw ~= nil
  entry.has_view = view_raw ~= nil
  entry.manifest_text = util.utf8(m_raw)
  entry.view_html = view_raw and util.utf8(view_raw) or nil
  entry.skill_text = skill_raw and util.utf8(skill_raw) or nil

  local rec = approvals[id]
  -- An old record (no per-file map, or a checksum of the old kind) simply no longer matches.
  if type(rec) == "table" and type(rec.files) == "table" and rec.checksum == entry.checksum then
    entry.state = "approved"
  else
    entry.state = "pending"
  end
  return entry
end

-- The tools of a plugin are grouped one group per plugin, to give a bot.
local registered_groups = {}

-- The approved plugins as the page needs them, { id, title, description, checksum }, kept by the scans
-- and syncs of this module. /api/home is polled every two seconds and must never hash the files of every
-- plugin for it.
local approved = {}

-- The editor group that carries the plugin documents is automatic only while a plugin is approved: with
-- none there is nothing for a bot to read or save, and its schema tokens would be paid for nothing.
local function update_auto()
  local g = tools.ADDED["plugins"]
  if g then g.auto = next(approved) ~= nil end
end

local function cache_approved(e)
  if e.state == "approved" and e.has_view and not e.problem and e.checksum then
    approved[e.id] = { id = e.id, title = e.title, description = e.description, checksum = e.checksum }
  else
    approved[e.id] = nil
  end
  update_auto()
end

local function group_of(id) return "plugins_" .. id end

-- The methods a tool of a plugin may call, from the permissions the user approved.
function M.allow_for(permissions)
  local names = {}
  for _, p in ipairs(permissions or {}) do
    for _, m in ipairs(PERMISSIONS[p] or {}) do names[#names + 1] = m end
  end
  return names
end

local function unregister_tools(id)
  local group = registered_groups[id]
  if not group then return end
  local names = tools.GROUPS[group]
  if names then
    for _, name in ipairs(names) do tools.unregister(name) end
  end
  tools.unregister_group(group)
  registered_groups[id] = nil
end

local function register_tools(e)
  unregister_tools(e.id)
  if e.problem or e.state ~= "approved" or not e.tool_list or #e.tool_list == 0 then return end
  local allow = M.allow_for(e.permissions)
  local id, checksum = e.id, e.checksum
  local names = {}
  for _, t in ipairs(e.tool_list) do
    local spec = t.spec
    tools.register({
      name = tool_of(id, t.name), description = spec.description, parameters = spec.parameters, required = spec.required,
      access = t.access, capability = ACCESS_CAPABILITY[t.access], bot = true, web = true,
      run = function(args, ctx)
        -- A tool must never run code a change on disk has already invalidated: re-read the plugin on every
        -- call, exactly as a delegation rule does, and drop everything it registered when it no longer matches.
        -- Reading it can itself fail (the plugins directory is a link or became unusable): that is the same
        -- refusal, never a raw error that would leave the stale tool registered.
        local ok, st = pcall(M.status, id)
        if not ok or not st or st.state ~= "approved" or st.problem or st.checksum ~= checksum then
          pcall(M.sync)
          if not ok then
            local why = type(st) == "table" and st.message or tostring(st)
            error(("plugin %s cannot be checked on disk (%s); review it under Settings > Plugins"):format(id, why), 0)
          end
          error(("plugin %s changed on disk and is no longer approved; review it again under Settings > Plugins"):format(id), 0)
        end
        return runlua.text(runlua.run({ code = t.code, args = args, allow = allow }, ctx), ctx.max_output)
      end,
    })
    names[#names + 1] = tool_of(id, t.name)
  end
  tools.register_group({ name = group_of(id), tools = names, auto = true, plugin = id })
  registered_groups[id] = group_of(id)
end

-- The skill path each plugin registered itself, kept here because skills.list() truncates plugin skills
-- to its own budget and would hide the ones past it from the cleanup below.
local registered_skills = {}

local function sync_one(e)
  cache_approved(e)
  local rel = "plugins/" .. e.id .. "/SKILL.md"
  if e.state == "approved" and e.skill_text then
    -- The skill is only in conversations that carry the plugin documents or that plugin's own tools.
    local groups = { "plugins" }
    if e.tool_list and #e.tool_list > 0 then groups[#groups + 1] = group_of(e.id) end
    skills.register(rel, e.skill_text, { groups = groups })
    registered_skills[e.id] = rel
  else
    skills.register(rel, nil)
    registered_skills[e.id] = nil
  end
  register_tools(e)
  plugin_rules.sync_one(e)
end

-- Everything one plugin registered, dropped together: its skill, its tools and group, its rule types.
local function forget_plugin(id)
  approved[id] = nil
  update_auto()
  local rel = registered_skills[id]
  if rel then skills.register(rel, nil) end
  registered_skills[id] = nil
  unregister_tools(id)
  plugin_rules.sync_one({ id = id })
end

local function sync_entries(entries)
  local present = {}
  for _, e in ipairs(entries) do
    sync_one(e)
    present[e.id] = true
  end
  -- The cache holds one entry per id seen, not only those that registered a skill, tool or rule: drop the
  -- ones no longer present, so an approved plugin with none of them leaves home too.
  for id in pairs(approved) do
    if not present[id] then approved[id] = nil end
  end
  -- Drop skills, tools, groups and rule types of plugins that were removed from disk. The skill is named
  -- by the plugin's own registry, so one past MAX_PLUGIN_SKILLS is dropped too.
  for id in pairs(registered_skills) do
    if not present[id] then forget_plugin(id) end
  end
  for id in pairs(registered_groups) do
    if not present[id] then forget_plugin(id) end
  end
  -- A plugin may contribute only rule types: drop those that are gone too.
  plugin_rules.prune(entries)
  update_auto()
end

local function public_entry(e)
  local out = {
    id = e.id,
    title = e.title,
    version = e.version,
    description = e.description,
    permissions = e.permissions,
    skill = e.skill,
    rules = e.rule_list and #e.rule_list or 0,
    state = e.state,
  }
  if e.problem then out.problem = e.problem end
  return out
end

local function dirs_of(base_real)
  local dirs = {}
  for _, e in ipairs(core.scandir(base_real) or {}) do
    if e.name:sub(1, 1) ~= "." and (e.type == "dir" or e.type == "link") then
      dirs[#dirs + 1] = e
    end
  end
  table.sort(dirs, function(a, b) return a.name < b.name end)
  return dirs
end

-- The plugins beyond the cap are listed, but as a problem: the 33rd is not silently dropped.
local function too_many_entry(e)
  local id = util.utf8(e.name)
  return {
    id = id, title = id, version = "", description = "",
    permissions = core.json_array(), skill = false,
    state = "problem",
    problem = ("too many plugins: at most %d are loaded"):format(MAX_PLUGINS),
  }
end

-- The approved plugins the page reads from /api/home: { id, title, checksum } each, in a stable order.
-- Filled by the scans and syncs above; it reads no file itself.
function M.approved()
  local ids = {}
  for id in pairs(approved) do ids[#ids + 1] = id end
  table.sort(ids)
  local out = core.json_array()
  for _, id in ipairs(ids) do out[#out + 1] = approved[id] end
  return out
end

function M.scan()
  local base_real, err = confine_root()
  if err then util.raise(403, err) end
  local dirs = base_real and dirs_of(base_real) or {}
  local approvals = load_approvals()
  -- An approval only counts while the folder it names is there: drop the records that are not, so a
  -- folder dropped back later is pending and must be reviewed again. With no plugins directory at all,
  -- every record goes; a link is an error and prunes nothing.
  local present = {}
  for _, e in ipairs(dirs) do present[util.utf8(e.name)] = true end
  local changed = false
  for id in pairs(approvals) do
    if not present[id] then approvals[id] = nil; changed = true end
  end
  if changed then save_approvals(approvals) end
  local entries = {}
  if base_real then
    for i = 1, #dirs do
      if i <= MAX_PLUGINS then
        entries[#entries + 1] = scan_one(base_real, dirs[i], approvals)
      else
        entries[#entries + 1] = too_many_entry(dirs[i])
      end
    end
  end
  sync_entries(entries)
  return entries
end

-- The editor calls this at startup, so an approved skill is there before anything scans. A broken
-- plugins directory still drops every plugin skill: it must not keep a stale one alive.
function M.sync()
  local ok, err = pcall(M.scan)
  if not ok then
    sync_entries({})
    return nil, err
  end
  return true
end

function M.list()
  local out = core.json_array()
  for _, e in ipairs(M.scan()) do
    out[#out + 1] = public_entry(e)
  end
  return out
end

-- Reads only the named plugin: it does not hash every folder to answer for one.
local function scan_named(base_real, id, approvals)
  local dirs = dirs_of(base_real)
  for i, e in ipairs(dirs) do
    if e.name == id then
      if i > MAX_PLUGINS then return too_many_entry(e) end
      return scan_one(base_real, e, approvals)
    end
  end
  return nil
end

local function find_entry(id)
  if not valid_id(id) then return nil end
  local base_real, err = confine_root()
  if err then util.raise(403, err) end
  if not base_real then forget_plugin(id); return nil end
  local e = scan_named(base_real, id, load_approvals())
  -- Reading one plugin keeps its own skill in step, so a change on disk drops it here too. A plugin that
  -- vanished drops everything it had registered even without a full scan.
  if e then sync_one(e) else forget_plugin(id) end
  return e
end

function M.get(id)
  local e = find_entry(id)
  return e and public_entry(e) or nil
end

-- The approval record on file for one plugin, defensively: an old record may lack a permission list, and
-- the page only marks what was approved before when it can compare the two.
local function previous_approval(id)
  local rec = load_approvals()[id]
  if type(rec) ~= "table" or type(rec.permissions) ~= "table" then return nil end
  return { checksum = rec.checksum, version = rec.version, permissions = rec.permissions, at = rec.at }
end

function M.review(id)
  local e = find_entry(id) or util.raise(404, "plugin not found: " .. tostring(id))
  return {
    id = e.id,
    title = e.title,
    version = e.version,
    description = e.description,
    permissions = e.permissions,
    state = e.state,
    checksum = e.checksum,
    files = e.file_list or core.json_array(),
    tools = e.tool_review or core.json_array(),
    rules = e.rule_review or core.json_array(),
    manifest = e.manifest_text,
    view = e.view_html,
    skill = e.skill_text,
    problem = e.problem,
    previous = previous_approval(e.id),
  }
end

-- The approval state alone, read from disk and never synced. A package tool calls this before running its
-- code, so a plugin changed behind the user's back refuses instead of running one it never approved.
function M.status(id)
  if not valid_id(id) then return nil end
  local base_real, err = confine_root()
  if err then util.raise(403, err) end
  if not base_real then return nil end
  local e = scan_named(base_real, id, load_approvals())
  if not e then return nil end
  return { state = e.state, checksum = e.checksum, problem = e.problem }
end

-- What a delegation check needs of one plugin: its approval state, the checksum it is compared against,
-- and the rule code to run. It scans but does not sync, so a check never changes what is registered.
function M.rules(id)
  if not valid_id(id) then return nil end
  local base_real, err = confine_root()
  if err then util.raise(403, err) end
  if not base_real then return nil end
  local e = scan_named(base_real, id, load_approvals())
  if not e then return nil end
  local rules = {}
  for _, r in ipairs(e.rule_list or {}) do
    rules[#rules + 1] = { id = r.id, title = r.title, on = r.on, settings = r.settings, code = r.code }
  end
  return { state = e.state, checksum = e.checksum, problem = e.problem, permissions = e.permissions, rules = rules }
end

local function is_checksum(s)
  return type(s) == "string" and #s == 64 and s:match("^%x+$") ~= nil
end

-- The tools' tests run in the sandbox, in the plugin's own folder: the test needs no project of
-- the user, and nothing there can start a worker (runlua refuses it for tests).
local function test_context(e)
  return { cwd = e.dir or core.cwd(), turn = Turn.new(), notify = function() end, approve = function() return false end }
end

-- The settings of a rule start from the defaults the manifest declares, one fresh copy each time. The
-- same shape plugin_rules.lua computes for the runtime instance.
local function rule_defaults(fields)
  local out = {}
  for _, f in ipairs(fields) do
    if f.type == "list" then
      local arr = core.json_array()
      for i, v in ipairs(f.default) do arr[i] = v end
      out[f.key] = arr
    else
      out[f.key] = f.default
    end
  end
  return out
end

-- A synthetic event payload that satisfies the documented contract, so a rule is checked with valid input.
local function rule_test_args(e, rule)
  if rule.on == "tool_call" then
    return {
      api = 1,
      event = "tool_call",
      settings = rule_defaults(rule.settings),
      tool = { name = "read_file", args = { path = "README.md" } },
      context = { workspace = 1, by_user = false },
    }
  end
  return {
    api = 1,
    event = "delegate",
    settings = rule_defaults(rule.settings),
    worker = {
      agent = "aranha", model = "test", effort = "medium",
      mode = "read", cwd = e.dir or core.cwd(), prompt = "approval check",
    },
    context = { workspace = 1, by_user = false },
  }
end

local function has_perm(e, perm)
  for _, p in ipairs(e and e.permissions or {}) do
    if p == perm then return true end
  end
  return false
end

local function valid_worker_patch(w)
  if type(w) ~= "table" then return false, "worker must be an object" end
  local any = false
  for k, v in pairs(w) do
    if k ~= "agent" and k ~= "model" and k ~= "effort" then
      return false, ("unknown worker key %q"):format(tostring(k))
    end
    if type(v) ~= "string" then
      return false, ("worker.%s must be a string"):format(k)
    end
    any = true
  end
  if not any then return false, "worker must set at least one of agent, model, effort" end
  return true
end

local function valid_ask_answer(decoded)
  local q = decoded.question
  if type(q) ~= "string" or not q:match("%S") or #q > 400 then
    return false, "question must be a non-empty string up to 400 bytes"
  end
  local opts = decoded.options
  if not is_list(opts) or #opts < 1 or #opts > 12 then
    return false, "options must be a list of 1 to 12 entries"
  end
  for i, opt in ipairs(opts) do
    if type(opt) ~= "table" then return false, ("option %d must be an object"):format(i) end
    if type(opt.label) ~= "string" or not opt.label:match("%S") or #opt.label > 120 then
      return false, ("option %d: label must be a non-empty string up to 120 bytes"):format(i)
    end
    for k, v in pairs(opt) do
      if k ~= "label" and k ~= "agent" and k ~= "model" and k ~= "effort" then
        return false, ("option %d: unknown key %q"):format(i, tostring(k))
      end
      if k ~= "label" and type(v) ~= "string" then
        return false, ("option %d: %s must be a string"):format(i, k)
      end
    end
  end
  local def = decoded.default
  if def ~= nil then
    if type(def) ~= "number" or def < 1 or def > #opts or def ~= math.floor(def) then
      return false, ("default must be an integer between 1 and %d"):format(#opts)
    end
  end
  return true
end

-- The same judgement plugin_rules.judge applies at runtime, as a yes/no: allow, or deny with a reason
-- (plus rewrite/ask when the plugin holds delegate.rewrite on a delegate rule).
local function rule_answer_ok(r, allow_rewrite)
  if not r.ok then return false, r.error or "unknown error" end
  local decoded = type(r.value) == "string" and core.json_decode(r.value) or nil
  if type(decoded) ~= "table" then
    return false, 'expected { decision = "allow" } or { decision = "deny", reason = "..." }'
  end
  if decoded.decision == "allow" then return true end
  if decoded.decision == "deny" then
    local reason = decoded.reason
    if type(reason) == "string" and reason:match("%S") then return true end
    return false, "a deny needs a non-empty reason"
  end
  if decoded.decision == "rewrite" then
    if not allow_rewrite then return false, 'decision "rewrite" requires permission "delegate.rewrite"' end
    local ok, why = valid_worker_patch(decoded.worker)
    if not ok then return false, why end
    if decoded.note ~= nil and (type(decoded.note) ~= "string" or #decoded.note > 200) then
      return false, "note must be a string up to 200 bytes"
    end
    return true
  end
  if decoded.decision == "ask" then
    if not allow_rewrite then return false, 'decision "ask" requires permission "delegate.rewrite"' end
    return valid_ask_answer(decoded)
  end
  return false, ('answered "%s"; expected { decision = "allow" } or { decision = "deny", reason = "..." }'):format(
    tostring(decoded.decision))
end

-- A rule that cannot answer the synthetic delegation is refused now, never approved only to fail closed on
-- every real one. On a platform with no sandbox there is no way to check it, so the plugin is refused.
local function approve_rules(e)
  if not e.rule_list or #e.rule_list == 0 then return end
  if util.is_macos or util.is_windows then
    util.raise(400, "cannot approve a plugin with rules: no sandbox is available on this platform")
  end
  local can_rewrite = has_perm(e, "delegate.rewrite")
  for _, r in ipairs(e.rule_list) do
    local result = runlua.run({
      code = r.code, args = rule_test_args(e, r), allow = {}, timeout = RULE_TIMEOUT,
    }, test_context(e))
    local ok, why = rule_answer_ok(result, r.on == "delegate" and can_rewrite)
    if not ok then
      if type(result.error) == "string" and result.error:find("isolation unavailable", 1, true) then
        util.raise(400, "cannot approve a plugin with rules: no sandbox is available on this platform (" .. result.error .. ")")
      end
      util.raise(400, ("rule %s/%s gave no usable answer; nothing was approved\n%s%s"):format(
        e.id, r.id, result.output ~= "" and result.output .. "\n" or "", why))
    end
  end
end

function M.approve(id, seen_checksum)
  if not is_checksum(seen_checksum) then
    util.raise(400, "a 64-character hex checksum of the reviewed plugin is required")
  end
  local e = find_entry(id) or util.raise(404, "plugin not found: " .. tostring(id))
  if e.problem then
    util.raise(400, "cannot approve plugin with problem: " .. e.problem)
  end
  if e.checksum ~= seen_checksum then
    util.raise(409, "the plugin changed on disk since it was shown; review it again")
  end
  if e.tool_list and #e.tool_list > 0 then
    if util.is_macos or util.is_windows then
      util.raise(400, "cannot approve a plugin with tools: no sandbox is available on this platform")
    end
    local allow = M.allow_for(e.permissions)
    for _, t in ipairs(e.tool_list) do
      local r = runlua.run({ code = t.code, test = t.test, allow = allow, timeout = TEST_TIMEOUT }, test_context(e))
      if not r.ok then
        if type(r.error) == "string" and r.error:find("isolation unavailable", 1, true) then
          util.raise(400, "cannot approve a plugin with tools: no sandbox is available on this platform (" .. r.error .. ")")
        end
        util.raise(400, ("tool %s failed its test; nothing was approved\n%s%s"):format(
          t.name, r.output ~= "" and r.output .. "\n" or "", r.error))
      end
    end
  end
  approve_rules(e)
  local approvals = load_approvals()
  approvals[id] = { checksum = e.checksum, version = e.version, permissions = e.permissions,
    files = e.files, at = core.now() }
  save_approvals(approvals)
  e.state = "approved"
  sync_one(e)
  return public_entry(e)
end

function M.revoke(id)
  local e = find_entry(id) or util.raise(404, "plugin not found: " .. tostring(id))
  local approvals = load_approvals()
  if approvals[id] ~= nil then
    approvals[id] = nil
    save_approvals(approvals)
  end
  e.state = e.problem and "problem" or "pending"
  sync_one(e)
  return public_entry(e)
end

-- The whole answer the page's frame needs, from one scan: the plugin could change or vanish between a
-- separate view read and a get, serving the new permissions with the old approved HTML.
function M.view(id)
  local e = find_entry(id) or util.raise(404, "plugin not found: " .. tostring(id))
  if e.state ~= "approved" then
    util.raise(403, "plugin is not approved: " .. id)
  end
  if not e.has_view then
    util.raise(404, "plugin has no view: " .. tostring(id))
  end
  return { id = e.id, title = e.title, html = e.view_html, permissions = e.permissions }
end

function M.docPath(id, slug)
  if not valid_id(id) then util.raise(400, "invalid plugin id") end
  if type(slug) ~= "string" or #slug < 1 or #slug > 60 or not slug:match("^[%w_-]+$") then
    util.raise(400, "invalid plugin slug")
  end
  return "docs/plugins/" .. id .. "/" .. slug .. ".json"
end

-- The documents of the bots under @me/docs/plugins/<id>/<slug>.json. A plugin owns the schema of its own
-- document, so a title is only read when the document carries one.
local DOC_PAT = "^docs/plugins/([%w_-]+)/([%w_-]+)%.json$"

local function doc_title(doc, slug)
  if type(doc) == "table" and type(doc.title) == "string" then
    local t = util.oneline(doc.title, 120):match("^%s*(.-)%s*$")
    if t ~= "" then return t end
  end
  local fb = tostring(slug or "plugin"):gsub("[-_]", " "):match("^%s*(.-)%s*$")
  return fb ~= "" and fb or "plugin"
end

function M.bot_docs(bot, files_list, cache)
  return bots.scan_docs(bot, files_list, DOC_PAT, function(full, f, _, st)
    local ptype, slug = f.path:match(DOC_PAT)
    local raw = util.read_file(full, bots.max_file)
    local ok, doc = pcall(core.json_decode, raw or "")
    doc = ok and type(doc) == "table" and doc or nil
    return {
      type = ptype,
      slug = slug,
      path = f.path,
      title = doc_title(doc, slug),
      size = (st and st.size) or f.size or 0,
      mtime = (st and st.mtime) or 0,
    }
  end, cache)
end

-- A new document starts empty ({}): the view of the window fills it, or the bot with save_plugin. Only an
-- approved plugin can have one, checked here and again by the tools that read and save it.
function M.create_bot_doc(bot, id, title)
  if not valid_id(id) then util.raise(400, "invalid plugin id") end
  local item = M.get(id)
  if not item then util.raise(404, "plugin not found: " .. id) end
  if item.state ~= "approved" then util.raise(403, "plugin is not approved: " .. id) end
  if title ~= nil and type(title) ~= "string" then util.raise(400, "title must be a string") end
  local slug = bots.unique_doc_slug(bot, "plugins/" .. id, ".json", id, title or "")
  bots.check_doc_links(bot, "plugins")
  bots.check_doc_links(bot, "plugins/" .. id, ".json", slug)
  assert(core.mkdir(bots.dir(bot)))
  local rel = "docs/plugins/" .. id .. "/" .. slug .. ".json"
  bots.save_doc(bot, rel, "{}\n")
  return { type = id, slug = slug, path = rel, title = doc_title(nil, slug) }
end

function M.remove_bot_doc(bot, id, slug)
  if not valid_id(id) then util.raise(400, "invalid plugin id") end
  bots.check_doc_slug(slug, "plugin")
  bots.check_doc_links(bot, "plugins")
  bots.check_doc_links(bot, "plugins/" .. id, ".json", slug)
  local full = bots.file(bot, "docs/plugins/" .. id .. "/" .. slug .. ".json")
  assert(os.remove(full))
  return true
end

return M
