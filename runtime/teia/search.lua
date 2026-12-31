-- Lightweight local BM25 search over project files and bot knowledge via SQLite FTS5.
local bots = require("teia.bots")
local config = require("teia.config")
local core = require("teia.core")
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

local SQL_SCHEMA = [[
  CREATE VIRTUAL TABLE chunks USING fts5(
    path UNINDEXED, start_line UNINDEXED, end_line UNINDEXED, content, label UNINDEXED,
    tokenize='porter unicode61'
  );
]]

local SQL_SEARCH = [[
  SELECT path, start_line, end_line, label, bm25(chunks) AS score,
         snippet(chunks, 3, '»', '«', '...', 24) AS snippet
  FROM chunks
  WHERE chunks MATCH ?
  ORDER BY score ASC
  LIMIT ?
]]

local cache = {}
local building = {}

local inside = util.inside

local function sorted_dir(dir)
  local list = core.scandir(dir)
  if not list then return nil end
  table.sort(list, function(a, b) return a.name < b.name end)
  return list
end

local function split_lines(s)
  local lines = {}
  if s == "" then return lines end
  local src = s:sub(-1) == "\n" and s or (s .. "\n")
  for line in src:gmatch("([^\n]*)\n") do
    lines[#lines + 1] = (line:gsub("\r$", ""))
  end
  return lines
end

local function emit_windows(out, lines, first, last, step, size, label)
  if first > last then return end
  for s = first, last, step do
    local e = math.min(s + size - 1, last)
    local text = table.concat(lines, "\n", s, e)
    if text:match("%S") then
      out[#out + 1] = { start_line = s, end_line = e, content = text, label = label }
    end
    if e == last then break end
  end
end

local function chunk_markdown(lines)
  local out, sec_start = {}, 1
  local fence_char, fence_len

  local function flush_section(sec_end)
    if sec_end < sec_start then return end
    if sec_end - sec_start + 1 > 80 then
      emit_windows(out, lines, sec_start, sec_end, 60, 60)
    else
      local text = table.concat(lines, "\n", sec_start, sec_end)
      if text:match("%S") then
        out[#out + 1] = { start_line = sec_start, end_line = sec_end, content = text }
      end
    end
  end

  for i = 1, #lines do
    local line = lines[i]
    local t = line:match("^%s*(.-)%s*$")
    local fence = t:match("^(`+)") or t:match("^(~+)")
    if fence and #fence >= 3 then
      if not fence_char then
        fence_char, fence_len = fence:sub(1, 1), #fence
      elseif fence:sub(1, 1) == fence_char and #fence >= fence_len and t:match("^" .. fence_char .. "+%s*$") then
        fence_char, fence_len = nil, nil
      end
    elseif not fence_char and line:match("^#+%s+") then
      if i > sec_start then flush_section(i - 1) end
      sec_start = i
    end
  end
  flush_section(#lines)
  return out
end

local function join_labels(names, max_len)
  if not names or #names == 0 then return nil end
  local s = table.concat(names, ", ")
  if #s <= max_len then return s end
  return s:sub(1, max_len - 3) .. "..."
end

local function chunk_file(rel_path, text)
  local lines = split_lines(text)
  if #lines == 0 then return {} end
  if rel_path:lower():match("%.md$") then return chunk_markdown(lines) end
  local ol = outline.extract(text, rel_path)
  local syms = ol.symbols
  if #syms == 0 then
    local out = {}
    emit_windows(out, lines, 1, #lines, 40, 50)
    return out
  end

  local out = {}
  -- Keep imports, constants, and top-level schemas searchable before the first symbol.
  if syms[1].line > 1 then
    local pre = table.concat(lines, "\n", 1, syms[1].line - 1)
    if pre:match("%S") then
      out[#out + 1] = { start_line = 1, end_line = syms[1].line - 1, content = pre }
    end
  end

  local grp_start, grp_end, grp_names
  local function flush_group()
    if not grp_start then return end
    local body = table.concat(lines, "\n", grp_start, grp_end)
    if body:match("%S") then
      out[#out + 1] = {
        start_line = grp_start,
        end_line = grp_end,
        content = body,
        label = join_labels(grp_names, 80),
      }
    end
    grp_start, grp_end, grp_names = nil, nil, nil
  end

  local tail_start
  for i = 1, #syms do
    local s_start = syms[i].line
    local s_end
    if i < #syms then
      s_end = syms[i + 1].line - 1
    elseif ol.truncated then
      -- Do not label the rest of the file with the last symbol when outline stopped at MAX_SYMBOLS.
      s_end = math.min(#lines, s_start + 59)
      if s_end < #lines then tail_start = s_end + 1 end
    else
      s_end = #lines
    end

    local s_name = syms[i].name
    if s_end - s_start + 1 > 60 then
      flush_group()
      local lbl = (s_name and s_name ~= "") and join_labels({ s_name }, 80) or nil
      emit_windows(out, lines, s_start, s_end, 50, 60, lbl)
    elseif grp_start and (s_end - grp_start + 1) <= 50 then
      grp_end = s_end
      if s_name and s_name ~= "" then grp_names[#grp_names + 1] = s_name end
    else
      flush_group()
      grp_start, grp_end = s_start, s_end
      grp_names = (s_name and s_name ~= "") and { s_name } or {}
    end
  end
  flush_group()

  if tail_start then
    emit_windows(out, lines, tail_start, #lines, 40, 50)
  end
  return out
end

local function build_index(real_root, bot_only, prev_entry)
  local max_files = M.LIMITS.files
  local max_bytes = M.LIMITS.bytes
  local max_file_bytes = M.LIMITS.file_bytes
  local reuse = prev_entry and prev_entry.db ~= nil
  local db = reuse and prev_entry.db or assert(core.db(":memory:"))
  local prev_meta = reuse and (prev_entry.meta or {}) or {}
  local in_tx = false

  local function ensure_tx()
    if not in_tx then
      db:exec("BEGIN")
      in_tx = true
    end
  end

  local ok, err = pcall(function()
    if not reuse then
      db:exec(SQL_SCHEMA)
    end
    local seen_dirs = { [real_root] = true }
    local seen, meta = {}, {}
    local files, total_bytes, chunks, visited = 0, 0, 0, 0
    local truncated, skipped_big = false, 0

    local function tick()
      visited = visited + 1
      if coroutine.running() ~= nil and visited % 64 == 0 then
        future.sleep(0)
      end
    end

    local function delete_chunks(rel_path)
      ensure_tx()
      db:query("DELETE FROM chunks WHERE path = ?", rel_path)
    end

    local function index_file(real_file, rel_path)
      tick()
      local st = core.stat(real_file)
      if not st or st.type ~= "file" or st.size == 0 then return end
      if st.size > max_file_bytes then
        skipped_big = skipped_big + 1
        return
      end
      if files >= max_files or total_bytes >= max_bytes or total_bytes + st.size > max_bytes then
        truncated = true
        return
      end

      seen[rel_path] = true
      local prev = prev_meta[rel_path]
      if prev and prev.size == st.size and prev.mtime == st.mtime then
        meta[rel_path] = prev
        if prev.indexed then
          files = files + 1
          total_bytes = total_bytes + st.size
          chunks = chunks + (prev.chunks or 0)
        end
        return
      end

      local raw = util.read_file(real_file, max_file_bytes)
      if not raw or #raw == 0 or raw:sub(1, 4096):find("%z") then
        if prev and prev.chunks and prev.chunks > 0 then
          delete_chunks(rel_path)
        end
        meta[rel_path] = { size = st.size, mtime = st.mtime, chunks = 0, indexed = false }
        return
      end

      if prev and prev.chunks and prev.chunks > 0 then
        delete_chunks(rel_path)
      end

      files = files + 1
      total_bytes = total_bytes + #raw
      local text = util.utf8(raw)
      local n = 0
      for _, c in ipairs(chunk_file(rel_path, text)) do
        ensure_tx()
        db:query("INSERT INTO chunks(path, start_line, end_line, content, label) VALUES (?, ?, ?, ?, ?)",
          rel_path, c.start_line, c.end_line, c.content, c.label)
        n = n + 1
      end
      chunks = chunks + n
      meta[rel_path] = { size = st.size, mtime = st.mtime, chunks = n, indexed = true }
    end

    local function walk_dir(dir, rel)
      for _, e in ipairs(sorted_dir(dir) or {}) do
        if truncated then return end
        if e.name:sub(1, 1) ~= "." then
          local full, rel_path = dir .. "/" .. e.name, rel .. e.name
          if e.type == "file" then
            index_file(full, rel_path)
          elseif e.type == "dir" or e.type == "link" then
            local target = core.realpath(full)
            if target and inside(target, real_root) then
              local st = core.stat(target)
              if st and st.type == "dir" and not SKIP_DIRS[e.name] and not seen_dirs[target] then
                tick()
                seen_dirs[target] = true
                walk_dir(target, rel_path .. "/")
              elseif st and st.type == "file" and e.type == "link" then
                index_file(target, rel_path)
              end
            end
          end
        end
      end
    end

    if bot_only then
      local mem = core.realpath(real_root .. "/memory.md")
      if mem and inside(mem, real_root) then index_file(mem, "memory.md") end
      for _, sub in ipairs({ "docs", "history", "skills" }) do
        local real_sub = core.realpath(real_root .. "/" .. sub)
        if real_sub and inside(real_sub, real_root) then
          local st = core.stat(real_sub)
          if st and st.type == "dir" and not seen_dirs[real_sub] then
            seen_dirs[real_sub] = true
            walk_dir(real_sub, sub .. "/")
          end
        end
      end
    else
      walk_dir(real_root, "")
    end

    if reuse then
      for old_path, old_m in pairs(prev_meta) do
        if not seen[old_path] and old_m.chunks and old_m.chunks > 0 then
          delete_chunks(old_path)
        end
      end
    end

    if in_tx then
      db:exec("COMMIT")
      in_tx = false
    end

    local entry = reuse and prev_entry or { db = db }
    entry.at = core.hrtime()
    entry.files = files
    entry.chunks = chunks
    entry.truncated = truncated
    entry.skipped_big = skipped_big
    entry.meta = meta
    return entry
  end)
  if not ok then
    if in_tx then pcall(db.exec, db, "ROLLBACK") end
    pcall(db.close, db)
    if prev_entry then prev_entry.db = nil end
    error(err, 0)
  end
  return err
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
  if oldest_k then
    pcall(cache[oldest_k].db.close, cache[oldest_k].db)
    cache[oldest_k] = nil
  end
end

function M.clear_cache()
  for k, v in pairs(cache) do
    if not building[k] then
      pcall(v.db.close, v.db)
      cache[k] = nil
    end
  end
end

local function get_index(real_root, opts)
  local bot_only = opts and opts.bot_only or false
  local key = bot_only and (real_root .. "\0bot") or real_root
  while building[key] and coroutine.running() ~= nil do
    building[key]:wait_done()
    local fresh = cache[key]
    if fresh and not (opts and opts.refresh) and (core.hrtime() - fresh.at) < TTL_MS then
      return fresh
    end
  end
  local entry = cache[key]
  if entry and not (opts and opts.refresh) and (core.hrtime() - entry.at) < TTL_MS then
    return entry
  end
  if not entry and cache_count() >= MAX_CACHED_ROOTS then
    evict_oldest()
  end
  local f = future.new()
  building[key] = f
  local ok, res = pcall(build_index, real_root, bot_only, entry)
  if building[key] == f then building[key] = nil end
  f:resolve(true)
  if not ok then
    cache[key] = nil
    error(res, 0)
  end
  cache[key] = res
  return res
end

-- Extracts safe quoted FTS5 terms; returns and_query, or_query (or nil when empty).
function M.build_fts_query(raw)
  if type(raw) ~= "string" then return nil end
  local terms, seen = {}, {}
  for w in raw:gmatch("[%w_]+") do
    if #w >= 2 then
      local low = w:lower()
      if not seen[low] then
        seen[low] = true
        terms[#terms + 1] = '"' .. w .. '"'
        if #terms >= 12 then break end
      end
    end
  end
  if #terms == 0 then return nil end
  return table.concat(terms, " AND "), #terms >= 2 and table.concat(terms, " OR ") or nil
end

local function clamp_limit(n)
  n = tonumber(n) or DEFAULT_LIMIT
  return math.min(MAX_LIMIT, math.max(1, math.floor(n)))
end

local function run_query(entry, and_q, or_q, limit, prefix, out, seen)
  local hits = 0
  local function add(rows, tier)
    for _, r in ipairs(rows) do
      local k = r.path .. ":" .. r.start_line
      if not seen[k] then
        seen[k] = true
        out[#out + 1] = {
          path = prefix .. r.path,
          start_line = r.start_line,
          end_line = r.end_line,
          label = r.label,
          score = r.score,
          snippet = r.snippet or "",
          _tier = tier,
        }
        hits = hits + 1
        if hits >= limit then return end
      end
    end
  end

  local ok1, rows1 = pcall(entry.db.query, entry.db, SQL_SEARCH, and_q, limit)
  if ok1 and rows1 then add(rows1, 1) end
  if hits < limit and or_q then
    local ok2, rows2 = pcall(entry.db.query, entry.db, SQL_SEARCH, or_q, limit * 2)
    if ok2 and rows2 then add(rows2, 2) end
  end
end

local function finalize(hits, limit)
  table.sort(hits, function(a, b)
    if a._tier ~= b._tier then return a._tier < b._tier end
    if a.score ~= b.score then return a.score < b.score end
    if a.path ~= b.path then return a.path < b.path end
    return a.start_line < b.start_line
  end)
  local out = {}
  for i = 1, math.min(#hits, limit) do
    local h = hits[i]
    out[i] = {
      path = h.path,
      start_line = h.start_line,
      end_line = h.end_line,
      label = h.label,
      score = h.score,
      snippet = h.snippet,
    }
  end
  return out
end

local function empty_stats()
  return { truncated = false, skipped_big = 0, files = 0, chunks = 0 }
end

function M.search_roots(roots, query, opts)
  local and_q, or_q = M.build_fts_query(query)
  if not and_q or type(roots) ~= "table" or #roots == 0 then return {}, empty_stats() end
  local limit = clamp_limit(opts and opts.limit)
  local hits, seen_roots = {}, {}
  local stats = empty_stats()
  for _, r in ipairs(roots) do
    local real = type(r.path) == "string" and core.realpath(r.path)
    if real and not seen_roots[real] then
      local st = core.stat(real)
      if st and st.type == "dir" then
        seen_roots[real] = true
        local prefix = r.prefix ~= nil and r.prefix or (#roots > 1 and ((r.name or "root") .. "/") or "")
        local entry = get_index(real, opts)
        if entry.truncated then stats.truncated = true end
        stats.skipped_big = stats.skipped_big + (entry.skipped_big or 0)
        stats.files = stats.files + (entry.files or 0)
        stats.chunks = stats.chunks + (entry.chunks or 0)
        run_query(entry, and_q, or_q, limit, prefix, hits, {})
      end
    end
  end
  return finalize(hits, limit), stats
end

function M.search_bot(bot, query, opts)
  if not bot then return {}, empty_stats() end
  local and_q, or_q = M.build_fts_query(query)
  if not and_q then return {}, empty_stats() end
  local bots_dir = core.realpath(config.dir() .. "/bots")
  local real = core.realpath(bots.dir(bot))
  if not bots_dir or not real or not inside(real, bots_dir) then return {}, empty_stats() end
  local st = core.stat(real)
  if not st or st.type ~= "dir" then return {}, empty_stats() end
  local limit = clamp_limit(opts and opts.limit)
  local entry = get_index(real, { refresh = opts and opts.refresh, bot_only = true })
  local hits = {}
  run_query(entry, and_q, or_q, limit, "@me/", hits, {})
  local stats = {
    truncated = entry.truncated == true,
    skipped_big = entry.skipped_big or 0,
    files = entry.files or 0,
    chunks = entry.chunks or 0,
  }
  return finalize(hits, limit), stats
end

function M.format(results, query, note)
  local body
  if not results or #results == 0 then
    body = ("no matches for %s"):format(tostring(query or ""))
  else
    local out = {}
    for i, r in ipairs(results) do
      local snip = util.utf8(util.printable(r.snippet or ""):gsub("%s+", " "):match("^%s*(.-)%s*$"))
      local tag = r.label and r.label ~= "" and (" (" .. util.utf8(util.printable(r.label)) .. ")") or ""
      out[i] = ("%d. %s:%d-%d%s\n   %s"):format(i, r.path, r.start_line, r.end_line, tag, snip)
    end
    body = table.concat(out, "\n")
  end
  if note and note ~= "" then
    return body .. "\n" .. note
  end
  return body
end

return M
