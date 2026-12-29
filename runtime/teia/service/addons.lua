-- Local add-ons in <config dir>/addons/<id>/: manifest, view HTML, optional SKILL.md,
-- and explicit checksum-based approval stored in store.setting("addons").
local config = require("teia.config")
local core = require("teia.core")
local skills = require("teia.skills")
local store = require("teia.store")
local util = require("teia.util")

local M = {}

local MAX_ADDONS = 32
local MAX_MANIFEST = 8 * 1024
-- A view this big still fits the page's frame (160 KB) beside its bridge, its meta tag and a document.
local MAX_VIEW = 100 * 1024
local MAX_SKILL = 64 * 1024

local ID_PAT = "^[a-z][a-z0-9_-]*$"

local function root() return config.dir() .. "/addons" end

local function valid_id(id)
  return type(id) == "string" and #id >= 1 and #id <= 40 and id:match(ID_PAT) ~= nil
end

local function valid_plain_file(name)
  if type(name) ~= "string" or name == "" or #name > 120 or name:find("%z") then return false end
  if name == "." or name == ".." or name:find("[/\\]") then return false end
  return true
end

-- The files that make up an add-on, in a fixed order: manifest, view, skill when present. Each one is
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
  if util.is_link(conf, "addons") then return nil, "addons directory is a link" end
  local dir = root()
  local base_real = core.realpath(dir)
  if not base_real then return nil, nil end
  local conf_real = core.realpath(conf)
  if not conf_real or not util.same_path(base_real, conf_real .. "/addons") then
    return nil, "addons path escapes config directory"
  end
  local st = core.stat(base_real)
  if not st or st.type ~= "dir" then return nil, "addons path is not a directory" end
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
    return nil, fname .. " escapes addon directory"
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

local function load_approvals()
  local raw = store.setting("addons")
  if type(raw) ~= "string" or raw == "" then return {} end
  local dec = core.json_decode(raw)
  return type(dec) == "table" and dec or {}
end

local function save_approvals(map)
  store.set_setting("addons", core.json_encode(map))
end

local function parse_manifest(folder, raw)
  local m = core.json_decode(raw)
  if type(m) ~= "table" then return nil, "addon.json must be a JSON object" end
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
  local view_file = "view.html"
  if m.view ~= nil and m.view ~= core.null then
    if not valid_plain_file(m.view) then
      return nil, "view must be a plain file name"
    end
    view_file = m.view
  end
  if m.permissions ~= nil and m.permissions ~= core.null then
    if type(m.permissions) ~= "table" then
      return nil, "permissions must be a list"
    end
    local n = 0
    for _ in pairs(m.permissions) do n = n + 1 end
    if n ~= #m.permissions then return nil, "permissions must be a list" end
    if n > 0 then
      return nil, "no permission exists yet; permissions must be empty"
    end
  end
  local skill_file, skill_explicit = "SKILL.md", false
  if m.skill ~= nil and m.skill ~= core.null then
    if not valid_plain_file(m.skill) then
      return nil, "skill must be a plain file name"
    end
    skill_file, skill_explicit = m.skill, true
  end
  return {
    id = folder,
    title = util.utf8(m.title),
    version = version,
    description = description,
    view_file = view_file,
    skill_file = skill_file,
    skill_explicit = skill_explicit,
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
  if not valid_id(id) then return fail("invalid addon folder name") end
  if e.type == "link" or util.is_link(base_real, name) then
    return fail("addon directory is a link")
  end
  local dir = base_real .. "/" .. name
  local dir_real = core.realpath(dir)
  if not dir_real or not util.same_path(dir_real, dir) or not util.inside(dir_real, base_real) then
    return fail("addon path escapes addons directory")
  end
  local dst = core.stat(dir_real)
  if not dst or dst.type ~= "dir" then return fail("addon path is not a directory") end

  local m_raw, m_err = read_confined(dir_real, "addon.json", MAX_MANIFEST, true)
  if not m_raw then return fail(m_err) end
  local meta, p_err = parse_manifest(id, m_raw)
  if not meta then return fail(p_err) end
  entry.title = meta.title
  entry.version = meta.version
  entry.description = meta.description

  local view_raw, v_err = read_confined(dir_real, meta.view_file, MAX_VIEW, true)
  if not view_raw then return fail(v_err) end

  local skill_raw, s_err = read_confined(dir_real, meta.skill_file, MAX_SKILL, meta.skill_explicit)
  if s_err then return fail(s_err) end

  local parts = {
    { name = "addon.json", data = m_raw },
    { name = meta.view_file, data = view_raw },
  }
  if skill_raw then parts[#parts + 1] = { name = meta.skill_file, data = skill_raw } end
  entry.checksum = checksum_of(parts)
  entry.file_list = core.json_array()
  entry.files = {}
  for _, f in ipairs(parts) do
    local h = core.sha256(f.data)
    entry.file_list[#entry.file_list + 1] = { name = f.name, size = #f.data, sha256 = h }
    entry.files[f.name] = h
  end

  entry.skill = skill_raw ~= nil
  entry.manifest_text = util.utf8(m_raw)
  entry.view_html = util.utf8(view_raw)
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

local function sync_one(e)
  local rel = "addons/" .. e.id .. "/SKILL.md"
  if e.state == "approved" and e.skill_text then
    skills.register(rel, e.skill_text)
  else
    skills.register(rel, nil)
  end
end

local function sync_skills(entries)
  local active = {}
  for _, e in ipairs(entries) do
    sync_one(e)
    active["addons/" .. e.id .. "/SKILL.md"] = true
  end
  -- Drop skills for add-ons that were removed from disk.
  for _, s in ipairs(skills.list()) do
    if s.builtin and s.path:match("^addons/.+/SKILL%.md$") and not active[s.path] then
      skills.register(s.path, nil)
    end
  end
end

local function public_entry(e)
  local out = {
    id = e.id,
    title = e.title,
    version = e.version,
    description = e.description,
    permissions = e.permissions,
    skill = e.skill,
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

-- The add-ons beyond the cap are listed, but as a problem: the 33rd is not silently dropped.
local function too_many_entry(e)
  local id = util.utf8(e.name)
  return {
    id = id, title = id, version = "", description = "",
    permissions = core.json_array(), skill = false,
    state = "problem",
    problem = ("too many add-ons: at most %d are loaded"):format(MAX_ADDONS),
  }
end

function M.scan()
  local base_real, err = confine_root()
  if err then util.raise(403, err) end
  if not base_real then
    sync_skills({})
    return {}
  end
  local dirs = dirs_of(base_real)
  local approvals = load_approvals()
  local entries = {}
  for i = 1, #dirs do
    if i <= MAX_ADDONS then
      entries[#entries + 1] = scan_one(base_real, dirs[i], approvals)
    else
      entries[#entries + 1] = too_many_entry(dirs[i])
    end
  end
  sync_skills(entries)
  return entries
end

-- The editor calls this at startup, so an approved skill is there before anything scans. A broken
-- addons directory still drops every add-on skill: it must not keep a stale one alive.
function M.sync()
  local ok, err = pcall(M.scan)
  if not ok then
    sync_skills({})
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

-- Reads only the named add-on: it does not hash every folder to answer for one.
local function scan_named(base_real, id, approvals)
  local dirs = dirs_of(base_real)
  for i, e in ipairs(dirs) do
    if e.name == id then
      if i > MAX_ADDONS then return too_many_entry(e) end
      return scan_one(base_real, e, approvals)
    end
  end
  return nil
end

local function find_entry(id)
  if not valid_id(id) then return nil end
  local base_real, err = confine_root()
  if err then util.raise(403, err) end
  if not base_real then return nil end
  local e = scan_named(base_real, id, load_approvals())
  -- Reading one add-on keeps its own skill in step, so a change on disk drops it here too.
  if e then sync_one(e) end
  return e
end

function M.get(id)
  local e = find_entry(id)
  return e and public_entry(e) or nil
end

function M.review(id)
  local e = find_entry(id) or util.raise(404, "add-on not found: " .. tostring(id))
  return {
    id = e.id,
    title = e.title,
    version = e.version,
    description = e.description,
    permissions = e.permissions,
    state = e.state,
    checksum = e.checksum,
    files = e.file_list or core.json_array(),
    manifest = e.manifest_text,
    view = e.view_html,
    skill = e.skill_text,
    problem = e.problem,
  }
end

local function is_checksum(s)
  return type(s) == "string" and #s == 64 and s:match("^%x+$") ~= nil
end

function M.approve(id, seen_checksum)
  if not is_checksum(seen_checksum) then
    util.raise(400, "a 64-character hex checksum of the reviewed add-on is required")
  end
  local e = find_entry(id) or util.raise(404, "add-on not found: " .. tostring(id))
  if e.problem then
    util.raise(400, "cannot approve add-on with problem: " .. e.problem)
  end
  if e.checksum ~= seen_checksum then
    util.raise(409, "the add-on changed on disk since it was shown; review it again")
  end
  local approvals = load_approvals()
  approvals[id] = { checksum = e.checksum, version = e.version, permissions = e.permissions,
    files = e.files, at = core.now() }
  save_approvals(approvals)
  e.state = "approved"
  if e.skill_text then
    skills.register("addons/" .. id .. "/SKILL.md", e.skill_text)
  end
  return public_entry(e)
end

function M.revoke(id)
  local e = find_entry(id) or util.raise(404, "add-on not found: " .. tostring(id))
  local approvals = load_approvals()
  if approvals[id] ~= nil then
    approvals[id] = nil
    save_approvals(approvals)
  end
  skills.register("addons/" .. id .. "/SKILL.md", nil)
  e.state = e.problem and "problem" or "pending"
  return public_entry(e)
end

function M.view(id)
  local e = find_entry(id) or util.raise(404, "add-on not found: " .. tostring(id))
  if e.state ~= "approved" then
    util.raise(403, "add-on is not approved: " .. id)
  end
  return e.view_html
end

function M.docPath(id, slug)
  if not valid_id(id) then util.raise(400, "invalid add-on id") end
  if type(slug) ~= "string" or #slug < 1 or #slug > 60 or not slug:match("^[%w_-]+$") then
    util.raise(400, "invalid addon slug")
  end
  return "docs/addons/" .. id .. "/" .. slug .. ".json"
end

return M
