-- Project-wide symbol index and compact repository map built from outline.extract.
local core = require("teia.core")
local files = require("teia.files")
local future = require("teia.future")
local outline = require("teia.outline")
local util = require("teia.util")

local M = {}

local TTL_MS = 30000
local MAX_CACHED_ROOTS = 8
local MAX_FILES = 1200
local MAX_BYTES = 8 * 1024 * 1024
local MAX_FILE_BYTES = 256 * 1024
local DEFAULT_LIMIT = 8
local MAX_LIMIT = 20
local MAX_MAP_SYMBOLS = 6
local DEFAULT_BUDGET = 4000

M.LIMITS = {
  files = MAX_FILES,
  bytes = MAX_BYTES,
  file_bytes = MAX_FILE_BYTES,
}

local SKIP_DIRS = {}
for _, d in ipairs({
  ".git", "node_modules", "build", "build-asan", "target",
  "dist", ".next", ".cache", "__pycache__", ".venv", "venv", "third_party",
}) do SKIP_DIRS[d] = true end

local cache = {}
local building = {}
local inside = util.inside

local function sorted_dir(dir)
  local list = core.scandir(dir)
  if not list then return nil end
  table.sort(list, function(a, b) return a.name < b.name end)
  return list
end

local function cache_count()
  local n = 0
  for _ in pairs(cache) do n = n + 1 end
  return n
end

local function evict_oldest()
  local oldest_k, oldest_at
  for k, v in pairs(cache) do
    if not building[k] and (not oldest_at or v.at < oldest_at) then
      oldest_k, oldest_at = k, v.at
    end
  end
  if oldest_k then cache[oldest_k] = nil end
end

function M.clear_cache()
  for k in pairs(cache) do
    if not building[k] then cache[k] = nil end
  end
end

local function build_index(real_root, prev_entry)
  local max_files = M.LIMITS.files
  local max_bytes = M.LIMITS.bytes
  local max_file_bytes = M.LIMITS.file_bytes
  local prev_meta = prev_entry and prev_entry.meta or {}

  local seen_dirs = { [real_root] = true }
  local files_list, meta = {}, {}
  local file_count, total_bytes, visited = 0, 0, 0
  local truncated, skipped_big = false, 0

  local function tick()
    visited = visited + 1
    if coroutine.running() ~= nil and visited % 64 == 0 then
      future.sleep(0)
    end
  end

  local function index_file(real_file, full_path, rel_path)
    if files.secret(full_path) or (real_file ~= full_path and files.secret(real_file)) then return end
    -- Headings in markdown would drown code symbols in both search and map.
    if rel_path:lower():match("%.md$") then return end

    local st = core.stat(real_file)
    if not st or st.type ~= "file" or st.size == 0 then return end
    if st.size > max_file_bytes then
      skipped_big = skipped_big + 1
      return
    end
    if file_count >= max_files or total_bytes >= max_bytes or total_bytes + st.size > max_bytes then
      truncated = true
      return
    end

    file_count = file_count + 1
    total_bytes = total_bytes + st.size

    local cached = prev_meta[rel_path]
    if cached and cached.size == st.size and cached.mtime == st.mtime then
      meta[rel_path] = cached
      if cached.rec then files_list[#files_list + 1] = cached.rec end
      return
    end

    local raw = util.read_file(real_file, max_file_bytes)
    if not raw or #raw == 0 or raw:sub(1, 4096):find("%z") then
      meta[rel_path] = { size = st.size, mtime = st.mtime, rec = false }
      return
    end

    local text = util.utf8(raw)
    local ol = outline.extract(text, rel_path)
    local rec = false
    if ol and ol.symbols and #ol.symbols > 0 then
      rec = {
        path = rel_path,
        lines = ol.total_lines,
        symbols = ol.symbols,
      }
      files_list[#files_list + 1] = rec
    end
    meta[rel_path] = { size = st.size, mtime = st.mtime, rec = rec }
  end

  local function walk_dir(dir, rel)
    for _, e in ipairs(sorted_dir(dir) or {}) do
      if truncated then return end
      if e.name:sub(1, 1) ~= "." then
        tick()
        local full, rel_path = dir .. "/" .. e.name, rel .. e.name
        if e.type == "file" then
          index_file(full, full, rel_path)
        elseif e.type == "dir" or e.type == "link" then
          local target = core.realpath(full)
          if target and inside(target, real_root) then
            local st = core.stat(target)
            if st and st.type == "dir" and not SKIP_DIRS[e.name] and not seen_dirs[target] then
              seen_dirs[target] = true
              walk_dir(target, rel_path .. "/")
            elseif st and st.type == "file" and e.type == "link" then
              index_file(target, full, rel_path)
            end
          end
        end
      end
    end
  end

  walk_dir(real_root, "")
  table.sort(files_list, function(a, b) return a.path < b.path end)

  return {
    root = real_root,
    at = core.hrtime(),
    files = files_list,
    meta = meta,
    truncated = truncated,
    skipped_big = skipped_big,
  }
end

function M.index(root, opts)
  local real_root = type(root) == "string" and core.realpath(root)
  if not real_root then return nil end
  local st = core.stat(real_root)
  if not st or st.type ~= "dir" then return nil end

  while building[real_root] and coroutine.running() ~= nil do
    building[real_root]:wait_done()
    local fresh = cache[real_root]
    if fresh and not (opts and opts.refresh) and (core.hrtime() - fresh.at) < TTL_MS then
      return fresh
    end
  end

  local entry = cache[real_root]
  if entry and not (opts and opts.refresh) and (core.hrtime() - entry.at) < TTL_MS then
    return entry
  end
  if not entry and cache_count() >= MAX_CACHED_ROOTS then
    evict_oldest()
  end

  local f = future.new()
  building[real_root] = f
  local ok, res = pcall(build_index, real_root, entry)
  if building[real_root] == f then building[real_root] = nil end
  f:resolve(true)
  if not ok then
    error(res, 0)
  end
  cache[real_root] = res
  return res
end

local function clamp_limit(n)
  n = tonumber(n) or DEFAULT_LIMIT
  return math.min(MAX_LIMIT, math.max(1, math.floor(n)))
end

local function collect_roots(roots, opts)
  local out, seen_roots = {}, {}
  if type(roots) ~= "table" then return out end
  for _, r in ipairs(roots) do
    local real = type(r.path) == "string" and core.realpath(r.path)
    if real and not seen_roots[real] then
      local st = core.stat(real)
      if st and st.type == "dir" then
        seen_roots[real] = true
        local prefix = r.prefix ~= nil and r.prefix or (#roots > 1 and ((r.name or "root") .. "/") or "")
        local entry = M.index(real, opts)
        if entry then
          out[#out + 1] = { entry = entry, prefix = prefix }
        end
      end
    end
  end
  return out
end

-- The second value says what the index left out, shaped like that of search.search_roots:
-- files counts those with symbols and chunks counts the symbols themselves.
function M.search(roots, query, opts)
  if type(query) ~= "string" then return {} end
  local q = query:match("^%s*(.-)%s*$"):lower()
  if q == "" then return {} end

  local limit = clamp_limit(opts and opts.limit)
  local hits = {}
  local stats = { truncated = false, skipped_big = 0, files = 0, chunks = 0 }

  for _, item in ipairs(collect_roots(roots, opts)) do
    local prefix = item.prefix
    stats.truncated = stats.truncated or item.entry.truncated
    stats.skipped_big = stats.skipped_big + item.entry.skipped_big
    stats.files = stats.files + #item.entry.files
    for _, f in ipairs(item.entry.files) do
      local path = prefix .. f.path
      stats.chunks = stats.chunks + #f.symbols
      for _, s in ipairs(f.symbols) do
        local name_low = (s.name or ""):lower()
        local sig_low = (s.sig or ""):lower()
        local rank
        if name_low ~= "" and name_low == q then
          rank = 1
        elseif name_low ~= "" and name_low:sub(1, #q) == q then
          rank = 2
        elseif name_low ~= "" and name_low:find(q, 1, true) then
          rank = 3
        elseif sig_low ~= "" and sig_low:find(q, 1, true) then
          rank = 4
        end
        if rank then
          hits[#hits + 1] = {
            path = path,
            line = s.line,
            kind = s.kind,
            sig = s.sig,
            name = s.name,
            _rank = rank,
          }
        end
      end
    end
  end

  table.sort(hits, function(a, b)
    if a._rank ~= b._rank then return a._rank < b._rank end
    if a.path ~= b.path then return a.path < b.path end
    return a.line < b.line
  end)

  local out = {}
  for i = 1, math.min(#hits, limit) do
    local h = hits[i]
    out[i] = {
      path = h.path,
      line = h.line,
      kind = h.kind,
      sig = h.sig,
      name = h.name,
    }
  end
  return out, stats
end

local function with_note(body, note)
  if note and note ~= "" then
    return body .. "\n" .. note
  end
  return body
end

function M.format(hits, query, note)
  if not hits or #hits == 0 then
    return with_note(("no symbols matching %s"):format(tostring(query or "")), note)
  end
  local out = {}
  for i, h in ipairs(hits) do
    local name = h.name and h.name ~= "" and util.utf8(util.printable(h.name)) or nil
    local sig = h.sig and h.sig ~= "" and util.utf8(util.printable(h.sig)) or nil
    if name and sig and sig ~= name then
      out[i] = ("%d. %s:%d (%s) %s — %s"):format(i, h.path, h.line, h.kind, name, sig)
    elseif name then
      out[i] = ("%d. %s:%d (%s) %s"):format(i, h.path, h.line, h.kind, name)
    else
      out[i] = ("%d. %s:%d (%s) %s"):format(i, h.path, h.line, h.kind, sig or "")
    end
  end
  return with_note(table.concat(out, "\n"), note)
end

local function normalize_prefix(p)
  if type(p) ~= "string" then return nil end
  p = p:gsub("\\", "/"):gsub("^%./+", ""):gsub("^/+", ""):gsub("/+$", "")
  if p == "" or p == "." then return nil end
  return p
end

local function format_map_line(path, f)
  local parts = {}
  local count = math.min(#f.symbols, MAX_MAP_SYMBOLS)
  for i = 1, count do
    local s = f.symbols[i]
    local raw_name = (s.name and s.name ~= "") and s.name or (s.sig or "")
    local label = util.oneline(util.utf8(raw_name), 28)
    parts[i] = ("%s:%d"):format(label, s.line)
  end
  if #f.symbols > MAX_MAP_SYMBOLS then
    parts[#parts + 1] = ("(+%d)"):format(#f.symbols - MAX_MAP_SYMBOLS)
  end
  return ("%s (%d lines): %s"):format(path, f.lines, table.concat(parts, ", "))
end

-- What an index left out, one line per reason, or nil. The code index of search.lua words it the same.
function M.note(stats, limits)
  if not stats then return nil end
  local notes = {}
  if stats.truncated then
    local mb = math.floor(limits.bytes / (1024 * 1024))
    local bytes_str = mb >= 1 and (mb .. " MB") or (limits.bytes .. " bytes")
    notes[#notes + 1] = ("[the index stopped at %d files / %s; some files were not indexed — search_text scans the whole tree]")
      :format(limits.files, bytes_str)
  end
  if (stats.skipped_big or 0) > 0 then
    local kb = math.floor(limits.file_bytes / 1024)
    notes[#notes + 1] = ("[%d %s over %d KB were not indexed]")
      :format(stats.skipped_big, stats.skipped_big == 1 and "file" or "files", kb)
  end
  if #notes == 0 then return nil end
  return table.concat(notes, "\n")
end

function M.map(roots, budget, opts)
  budget = math.max(1, math.floor(tonumber(budget) or DEFAULT_BUDGET))
  local filter_prefix = normalize_prefix(opts and opts.path)
  local entries = {}
  local stats = { truncated = false, skipped_big = 0 }

  for _, item in ipairs(collect_roots(roots, opts)) do
    local prefix = item.prefix
    stats.truncated = stats.truncated or item.entry.truncated
    stats.skipped_big = stats.skipped_big + item.entry.skipped_big
    for _, f in ipairs(item.entry.files) do
      local full_rel = prefix .. f.path
      if not filter_prefix or full_rel == filter_prefix or full_rel:sub(1, #filter_prefix + 1) == filter_prefix .. "/" then
        local top = prefix .. (f.path:match("^([^/]+)/") or "")
        entries[#entries + 1] = {
          path = full_rel,
          top = top,
          line = format_map_line(full_rel, f),
        }
      end
    end
  end

  local index_note = M.note(stats, M.LIMITS)
  if #entries == 0 then
    -- What was asked for may be among the files never read.
    if not index_note then return nil end
    local under = filter_prefix and (" under " .. filter_prefix) or ""
    return util.cut(with_note("no symbols found" .. under, index_note), budget)
  end
  -- Room for the note is set aside first, so the map never pushes it out of the budget.
  local given = budget
  if index_note then budget = math.max(0, budget - #index_note - 1) end
  table.sort(entries, function(a, b) return a.path < b.path end)

  local total_files = #entries
  local total_bytes = 0
  for i, e in ipairs(entries) do
    total_bytes = total_bytes + #e.line + (i > 1 and 1 or 0)
  end

  if total_bytes <= budget then
    local lines = {}
    for i, e in ipairs(entries) do lines[i] = e.line end
    return with_note(table.concat(lines, "\n"), index_note)
  end

  -- Group by top directory and water-fill the budget so large folders cannot starve smaller ones.
  local groups, group_keys = {}, {}
  for _, e in ipairs(entries) do
    local g = groups[e.top]
    if not g then
      g = { key = e.top, lines = {}, bytes = 0 }
      groups[e.top] = g
      group_keys[#group_keys + 1] = e.top
    end
    g.lines[#g.lines + 1] = e.line
    g.bytes = g.bytes + #e.line + (#g.lines > 1 and 1 or 0)
  end
  table.sort(group_keys)

  local reserve = #("\n[map cut: " .. total_files .. " of " .. total_files .. " files; use list_dir or outline_file for the rest]")
  local usable = math.max(0, budget - reserve)

  local sorted_groups = {}
  for _, k in ipairs(group_keys) do sorted_groups[#sorted_groups + 1] = groups[k] end
  table.sort(sorted_groups, function(a, b)
    if a.bytes ~= b.bytes then return a.bytes < b.bytes end
    return a.key < b.key
  end)

  local alloc = {}
  local left_budget, left_count = usable, #sorted_groups
  for _, g in ipairs(sorted_groups) do
    local share = math.floor(left_budget / left_count)
    if g.bytes <= share then
      alloc[g.key] = g.bytes
      left_budget = left_budget - g.bytes
    else
      alloc[g.key] = share
      left_budget = left_budget - share
    end
    left_count = left_count - 1
  end

  local out, used_bytes, emitted = {}, 0, 0
  for _, k in ipairs(group_keys) do
    local g = groups[k]
    local g_used, g_cap = 0, alloc[k]
    for _, line in ipairs(g.lines) do
      local sep = #out > 0 and 1 or 0
      local g_sep = g_used > 0 and 1 or 0
      if g_used + g_sep + #line <= g_cap and used_bytes + sep + #line <= usable then
        out[#out + 1] = line
        used_bytes = used_bytes + sep + #line
        g_used = g_used + g_sep + #line
        emitted = emitted + 1
      else
        break
      end
    end
  end

  local note = ("[map cut: %d of %d files; use list_dir or outline_file for the rest]"):format(emitted, total_files)
  if #out == 0 then
    return (util.cut(with_note(util.cut(note, budget), index_note), given))
  end
  return with_note(table.concat(out, "\n") .. "\n" .. note, index_note)
end

return M
