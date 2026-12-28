-- Local add-ons in <config dir>/addons/<id>/: manifest, view HTML, optional SKILL.md,
-- and explicit checksum-based approval stored in store.setting("addons").
local bit = require("bit")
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

-- Two seeded FNV-1a passes so any change on disk invalidates approval. 16777619 = 403 + 2^24:
-- the product is split so it stays exact in a double (a whole one loses its low bits).
local function fnv(h, b)
  h = bit.bxor(h, b)
  return (h * 403 + bit.band(h, 255) * 16777216) % 4294967296
end

local function hash_text(s)
  local h1, h2 = 0x811c9dc5, 0x9e3779b9
  for i = 1, #s do
    local b = s:byte(i)
    h1 = fnv(h1, b)
    h2 = fnv(h2, b)
  end
  return ("%08x%08x"):format(h1, h2)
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

  entry.skill = skill_raw ~= nil
  entry.view_html = util.utf8(view_raw)
  entry.skill_text = skill_raw and util.utf8(skill_raw) or nil
  entry.checksum = hash_text(m_raw .. "\0" .. view_raw .. "\0" .. (skill_raw or ""))

  local rec = approvals[id]
  if type(rec) == "table" and rec.checksum == entry.checksum then
    entry.state = "approved"
  else
    entry.state = "pending"
  end
  return entry
end

local function sync_skills(entries)
  local active = {}
  for _, e in ipairs(entries) do
    local rel = "addons/" .. e.id .. "/SKILL.md"
    if e.state == "approved" and e.skill_text then
      skills.register(rel, e.skill_text)
      active[rel] = true
    else
      skills.register(rel, nil)
    end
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

function M.scan()
  local base_real, err = confine_root()
  if err then util.raise(403, err) end
  if not base_real then
    sync_skills({})
    return {}
  end
  local dirs = {}
  for _, e in ipairs(core.scandir(base_real) or {}) do
    if e.name:sub(1, 1) ~= "." and (e.type == "dir" or e.type == "link") then
      dirs[#dirs + 1] = e
    end
  end
  table.sort(dirs, function(a, b) return a.name < b.name end)
  local approvals = load_approvals()
  local entries = {}
  for i = 1, math.min(#dirs, MAX_ADDONS) do
    entries[#entries + 1] = scan_one(base_real, dirs[i], approvals)
  end
  sync_skills(entries)
  return entries
end

function M.list()
  local out = core.json_array()
  for _, e in ipairs(M.scan()) do
    out[#out + 1] = public_entry(e)
  end
  return out
end

local function find_entry(id)
  if not valid_id(id) then return nil end
  for _, e in ipairs(M.scan()) do
    if e.id == id then return e end
  end
  return nil
end

function M.get(id)
  local e = find_entry(id)
  return e and public_entry(e) or nil
end

function M.approve(id)
  local e = find_entry(id) or util.raise(404, "add-on not found: " .. tostring(id))
  if e.problem then
    util.raise(400, "cannot approve add-on with problem: " .. e.problem)
  end
  local approvals = load_approvals()
  approvals[id] = { checksum = e.checksum, at = core.now() }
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
