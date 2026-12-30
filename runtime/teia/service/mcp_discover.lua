-- Read-only discovery of MCP servers configured in other local AI coding agents.
-- Never reads, stores, logs, or returns env, headers, tokens, or other secrets.
local core = require("teia.core")
local util = require("teia.util")

local M = {}

local MAX_CONFIG_BYTES = 256 * 1024
local MAX_ID = 40

local function trim(s)
  return (s:gsub("^%s*(.-)%s*$", "%1"))
end

local function sanitize_id(raw_name)
  local s = tostring(raw_name or ""):lower():gsub("[^a-z0-9_-]", "-")
  if not s:match("^[a-z]") then
    s = "mcp-" .. s
  end
  if s == "mcp-" then
    s = "mcp-server"
  end
  return s:sub(1, MAX_ID)
end

local function has_secret_field(v)
  return v ~= nil and v ~= core.null
end

local function collect_args(raw)
  local out = {}
  if type(raw) ~= "table" then return out end
  for _, v in ipairs(raw) do
    if type(v) == "string" then
      out[#out + 1] = util.utf8(v)
    end
  end
  return out
end

local function build_entry(source, raw_name, path, spec)
  if type(raw_name) ~= "string" or raw_name == "" or type(spec) ~= "table" then return nil end

  local url = type(spec.url) == "string" and spec.url ~= "" and util.utf8(spec.url) or nil
  local command = type(spec.command) == "string" and spec.command ~= "" and util.utf8(spec.command) or nil
  local args = spec.args or {}

  local transport
  if url and url:match("^https?://") then
    transport = "http"
    command = nil
    args = {}
  elseif command then
    transport = "stdio"
    url = nil
  else
    return nil
  end

  return {
    source = source,
    name = util.utf8(raw_name),
    id = sanitize_id(raw_name),
    transport = transport,
    command = command,
    args = core.json_array(args),
    url = url,
    path = util.utf8(path),
    has_env = spec.has_env == true,
  }
end

local function read_json(path)
  local raw = util.read_file(path, MAX_CONFIG_BYTES)
  if not raw or not raw:match("%S") then return nil end
  local ok, data = pcall(core.json_decode, raw)
  if not ok or type(data) ~= "table" then return nil end
  return data
end

local function scan_mcp_servers_json(source, path, add)
  local data = read_json(path)
  if not data or type(data.mcpServers) ~= "table" then return end
  for raw_name, entry in pairs(data.mcpServers) do
    if type(entry) == "table" then
      local url = type(entry.url) == "string" and entry.url
        or (type(entry.httpUrl) == "string" and entry.httpUrl or nil)
      add(build_entry(source, raw_name, path, {
        command = type(entry.command) == "string" and entry.command or nil,
        args = collect_args(entry.args),
        url = url,
        has_env = has_secret_field(entry.env) or has_secret_field(entry.headers),
      }))
    end
  end
end

local function scan_opencode_json(path, add)
  local data = read_json(path)
  if not data or type(data.mcp) ~= "table" then return end
  for raw_name, entry in pairs(data.mcp) do
    if type(entry) == "table" then
      local command, args
      if type(entry.command) == "table" then
        if type(entry.command[1]) == "string" and entry.command[1] ~= "" then
          command = entry.command[1]
          args = {}
          for i = 2, #entry.command do
            if type(entry.command[i]) == "string" then
              args[#args + 1] = util.utf8(entry.command[i])
            end
          end
        end
      elseif type(entry.command) == "string" then
        command = entry.command
        args = collect_args(entry.args)
      end

      add(build_entry("opencode", raw_name, path, {
        command = command,
        args = args or {},
        url = type(entry.url) == "string" and entry.url or nil,
        has_env = has_secret_field(entry.env)
          or has_secret_field(entry.headers)
          or has_secret_field(entry.environment),
      }))
    end
  end
end

local function strip_toml_comment(line)
  local in_dq, in_sq, esc = false, false, false
  for i = 1, #line do
    local c = line:sub(i, i)
    if in_dq then
      if esc then
        esc = false
      elseif c == "\\" then
        esc = true
      elseif c == '"' then
        in_dq = false
      end
    elseif in_sq then
      if c == "'" then
        in_sq = false
      end
    else
      if c == '"' then
        in_dq = true
      elseif c == "'" then
        in_sq = true
      elseif c == "#" then
        return line:sub(1, i - 1)
      end
    end
  end
  return line
end

local function unescape_dq(s)
  return (s:gsub("\\(.)", function(c)
    if c == "n" then return "\n"
    elseif c == "r" then return "\r"
    elseif c == "t" then return "\t"
    elseif c == '"' then return '"'
    elseif c == "\\" then return "\\"
    end
    return "\\" .. c
  end))
end

local function parse_toml_string(val)
  local s = trim(val)
  if #s >= 2 and s:sub(1, 1) == '"' and s:sub(-1) == '"' then
    return unescape_dq(s:sub(2, -2))
  end
  if #s >= 2 and s:sub(1, 1) == "'" and s:sub(-1) == "'" then
    return s:sub(2, -2)
  end
  return nil
end

local function parse_toml_array(text)
  local s = trim(text)
  if s:sub(1, 1) ~= "[" then return nil, false end
  local items = {}
  local i, n = 2, #s
  while i <= n do
    local c = s:sub(i, i)
    if c == "]" then
      return items, true
    elseif c == '"' then
      local j, esc = i + 1, false
      while j <= n do
        local cj = s:sub(j, j)
        if esc then
          esc = false
        elseif cj == "\\" then
          esc = true
        elseif cj == '"' then
          items[#items + 1] = util.utf8(unescape_dq(s:sub(i + 1, j - 1)))
          i = j
          break
        end
        j = j + 1
      end
      if j > n then return nil, false end
    elseif c == "'" then
      local close = s:find("'", i + 1, true)
      if not close then return nil, false end
      items[#items + 1] = util.utf8(s:sub(i + 1, close - 1))
      i = close
    end
    i = i + 1
  end
  return nil, false
end

local function parse_mcp_section(hdr)
  if hdr:sub(1, 12) ~= "mcp_servers." then return nil end
  local rest = trim(hdr:sub(13))
  local name, after
  if rest:sub(1, 1) == '"' then
    local j, esc = 2, false
    while j <= #rest do
      local c = rest:sub(j, j)
      if esc then
        esc = false
      elseif c == "\\" then
        esc = true
      elseif c == '"' then
        name = unescape_dq(rest:sub(2, j - 1))
        after = trim(rest:sub(j + 1))
        break
      end
      j = j + 1
    end
  elseif rest:sub(1, 1) == "'" then
    local close = rest:find("'", 2, true)
    if close then
      name = rest:sub(2, close - 1)
      after = trim(rest:sub(close + 1))
    end
  else
    name, after = rest:match("^([A-Za-z0-9_-]+)(.*)$")
    if after then after = trim(after) end
  end
  if not name or name == "" then return nil end
  return name, after or ""
end

local function scan_codex_toml(path, add)
  local raw = util.read_file(path, MAX_CONFIG_BYTES)
  if not raw or not raw:match("%S") then return end

  local servers = {}
  local cur, in_subtable, pending_args = nil, false, nil

  for line in (raw .. "\n"):gmatch("([^\r\n]*)\r?\n") do
    local clean = trim(strip_toml_comment(line))
    if clean ~= "" then
      if pending_args then
        pending_args = pending_args .. "\n" .. clean
        local items, closed = parse_toml_array(pending_args)
        if closed then
          if cur then cur.args = items end
          pending_args = nil
        end
      elseif clean:sub(1, 1) == "[" and clean:sub(-1) == "]" and clean:sub(1, 2) ~= "[[" then
        local hdr = trim(clean:sub(2, -2))
        local name, after = parse_mcp_section(hdr)
        if name then
          servers[name] = servers[name] or { args = {}, has_env = false }
          cur = servers[name]
          if after == "" then
            in_subtable = false
          elseif after:sub(1, 1) == "." then
            in_subtable = true
            local sub = trim(after:sub(2)):lower()
            if sub == "env" or sub == "headers" or sub == "http_headers" or sub == "env_http_headers" then
              cur.has_env = true
            end
          else
            cur = nil
            in_subtable = false
          end
        else
          cur = nil
          in_subtable = false
        end
      elseif cur and not in_subtable then
        local key, val = clean:match("^([A-Za-z0-9_-]+)%s*=%s*(.+)$")
        if key and val then
          if key == "command" then
            local s = parse_toml_string(val)
            if s then cur.command = s end
          elseif key == "url" then
            local s = parse_toml_string(val)
            if s then cur.url = s end
          elseif key == "args" then
            local items, closed = parse_toml_array(val)
            if closed then
              cur.args = items
            elseif trim(val):sub(1, 1) == "[" then
              pending_args = val
            end
          elseif key == "env" or key == "headers" or key == "http_headers"
              or key == "env_http_headers" or key == "bearer_token_env_var" then
            cur.has_env = true
          end
        end
      end
    end
  end

  for raw_name, spec in pairs(servers) do
    add(build_entry("codex", raw_name, path, spec))
  end
end

function M.discover(home_override)
  local home = home_override or util.home()
  if type(home) ~= "string" or home == "" then
    return { servers = core.json_array() }
  end
  if #home > 1 then
    home = home:gsub("[/\\]+$", "")
  end

  local out, seen = {}, {}
  local function add(entry)
    if not entry then return end
    local key = entry.source .. ":" .. entry.id
    if seen[key] then return end
    seen[key] = true
    out[#out + 1] = entry
  end

  scan_mcp_servers_json("claude", home .. "/.claude.json", add)
  scan_mcp_servers_json("claude", home .. "/.claude/settings.json", add)
  scan_mcp_servers_json("gemini", home .. "/.gemini/settings.json", add)
  scan_opencode_json(home .. "/.config/opencode/opencode.json", add)
  scan_codex_toml(home .. "/.codex/config.toml", add)

  table.sort(out, function(a, b)
    if a.source ~= b.source then return a.source < b.source end
    return a.id < b.id
  end)

  return { servers = core.json_array(out) }
end

return M
