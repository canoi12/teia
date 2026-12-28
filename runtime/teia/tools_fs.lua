-- teia's own tools, all read-only.
local core = require("teia.core")
local files = require("teia.files")
local outline = require("teia.outline")
local skills = require("teia.skills")
local tools = require("teia.tools")
local util = require("teia.util")

local MAX_BYTES = 24000 -- a result of these tools, unless the model's context asks for less
local MAX_OUTLINE_BYTES = 512 * 1024
local MAX_CONTEXT = 8
local MORE = "[search stopped at the limit; narrow it down]"

local function is_skills_path(p)
  return type(p) == "string" and (p == "@skills" or p:sub(1, 8) == "@skills/")
end

-- Drops the lines that go over max bytes. True if any went.
local function fit(lines, max)
  local size, dropped = 0, false
  for i = 1, #lines do
    size = size + #lines[i] + 1
    if dropped or size > max and i > 1 then lines[i], dropped = nil, true end
  end
  return dropped
end

tools.register({
  name = "read_file", access = "read",
  description = "Reads a text file and returns numbered lines.",
  parameters = {
    path = { type = "string", description = "Path, absolute or relative to the project (or @skills/...)" },
    offset = { type = "integer", description = "First line (default 1)" },
    limit = { type = "integer", description = "Number of lines (default 400)" },
  },
  required = { "path" },
  run = function(a, ctx)
    local s
    if is_skills_path(a.path) then
      s = skills.read(a.path)
    else
      local full = files.resolve(a.path, ctx)
      local st = core.stat(full)
      if st and st.type == "dir" then error(full .. ": not a regular file (it is a directory; use list_dir)", 0) end
      s = files.read(full)
    end
    return files.numbered(s, a.offset, a.limit or 400, ctx.max_output or MAX_BYTES, 2000)
  end,
})

tools.register({
  name = "list_dir", access = "read",
  description = "Lists a directory. Directories end in /.",
  parameters = { path = { type = "string", description = "Directory (default: project root)" } },
  run = function(a, ctx)
    if is_skills_path(a.path) then error("@skills/ cannot be listed; check the system prompt for available skills", 0) end
    local full = files.resolve(a.path, ctx)
    local st = core.stat(full)
    if st and st.type == "file" then error(full .. ": not a directory (it is a file; use read_file)", 0) end
    local list, out, size, max = files.list(full), {}, 0, ctx.max_output or MAX_BYTES
    for i, e in ipairs(list) do
      local name = e.name .. (e.type == "dir" and "/" or e.type == "link" and "@" or "")
      size = size + #name + 1
      if i > 500 or size > max then out[#out + 1] = ("[%d more items]"):format(#list - i + 1); break end
      out[i] = name
    end
    return #out > 0 and table.concat(out, "\n") or "(empty)"
  end,
})

tools.register({
  name = "find_files", access = "read",
  description = "Finds files whose path contains the given text (case-insensitive). Skips .git, node_modules, build and the like.",
  parameters = {
    name = { type = "string", description = "Part of the name or path, e.g. parser or .lua" },
    path = { type = "string", description = "Where to look (default: project root)" },
  },
  required = { "name" },
  run = function(a, ctx)
    local out, partial = files.find(a.name, files.resolve(a.path, ctx), ctx, 200)
    partial = fit(out, ctx.max_output or MAX_BYTES) or partial
    if #out == 0 then out[1] = "no files found (name is matched against the path, ignoring case; try a shorter part, or list_dir)" end
    if partial then out[#out + 1] = MORE end
    return table.concat(out, "\n")
  end,
})

tools.register({
  name = "search_text", access = "read",
  description = "Searches file contents for literal text. Returns file:line: content; lines of context come as file-line- content. To look for several things, put them all in queries and search their directory once, not one term or one file at a time.",
  parameters = {
    query = { type = "string", description = "Literal text (not a regex); pass query or queries, not both" },
    queries = { type = "array", items = { type = "string" }, description = "Up to 16 literal texts, any of which matches; pass query or queries, not both" },
    path = { type = "string", description = "Directory or file (default: project root)" },
    name = { type = "string", description = "Only files whose path contains this, e.g. .lua" },
    ignore_case = { type = "boolean", description = "Case-insensitive" },
    context = { type = "integer", description = ("Lines of context before and after each match (max %d); not with count"):format(MAX_CONTEXT) },
    count = { type = "boolean", description = "Only how many lines match in each file (file: N); not with context" },
  },
  run = function(a, ctx)
    if a.query ~= nil and a.queries ~= nil then error("pass either query or queries, not both", 0) end
    if a.query == nil and a.queries == nil then error("query or queries is required", 0) end
    if a.query ~= nil and a.query == "" then error("query must not be empty", 0) end
    if a.queries ~= nil then
      if type(a.queries) ~= "table" or #a.queries == 0 then error("queries must be a non-empty array of strings", 0) end
      if #a.queries > 16 then error("queries supports at most 16 terms", 0) end
      local n, kcount = #a.queries, 0
      for k, v in pairs(a.queries) do
        kcount = kcount + 1
        if type(k) ~= "number" or k < 1 or k > n or k ~= math.floor(k) then
          error("queries must be an array of non-empty strings", 0)
        end
        if type(v) ~= "string" or v == "" then
          error("queries must contain only non-empty strings", 0)
        end
      end
      if kcount ~= n then error("queries must be an array of non-empty strings", 0) end
    end
    local context = a.context or 0
    if type(context) ~= "number" or context ~= math.floor(context) or context < 0 then
      error(("context must be an integer from 0 to %d"):format(MAX_CONTEXT), 0)
    end
    -- Refusing more would cost the model another call for what it gets here anyway.
    local too_much = context > MAX_CONTEXT
    if too_much then context = MAX_CONTEXT end
    if a.count and context > 0 then error("count and context cannot be used together", 0) end

    local found, partial, skipped = files.search(a.query, {
      root = files.resolve(a.path, ctx), name = a.name, ignore_case = a.ignore_case, limit = 200,
      max_bytes = ctx.max_output or MAX_BYTES, queries = a.queries, context = context, count = a.count,
    }, ctx)
    local out = {}
    if a.count then
      for i, m in ipairs(found) do out[i] = ("%s: %d"):format(m.file, m.count) end
    elseif context > 0 then
      local prev
      for _, m in ipairs(found) do
        if prev and prev.file == m.file and m.line > prev.line + 1 then out[#out + 1] = "--" end
        out[#out + 1] = (m.context and "%s-%d- %s" or "%s:%d: %s"):format(m.file, m.line, m.text)
        prev = m
      end
    else
      for i, m in ipairs(found) do out[i] = ("%s:%d: %s"):format(m.file, m.line, m.text) end
    end
    partial = fit(out, ctx.max_output or MAX_BYTES) or partial
    if partial then out[#out + 1] = MORE end
    if too_much then out[#out + 1] = ("[context cut to %d lines, the most there is]"):format(MAX_CONTEXT) end
    if skipped > 0 then out[#out + 1] = ("[%d files that look secret were skipped]"):format(skipped) end
    if #found == 0 then
      table.insert(out, 1, "nothing found (literal text" .. (a.ignore_case and "" or ", case-sensitive unless ignore_case")
        .. "; try a shorter query" .. (a.name and " or drop name" or "") .. ")")
    end
    return table.concat(out, "\n")
  end,
})

tools.register({
  name = "outline_file", access = "read",
  description = "Lists the functions, classes, types or headings of a file with their lines. Use it before read_file on large files.",
  parameters = {
    path = { type = "string" },
  },
  required = { "path" },
  run = function(a, ctx)
    if is_skills_path(a.path) then error("@skills/ files are short; read them with read_file", 0) end
    local full = files.resolve(a.path, ctx, "Outline")
    local st, err = core.stat(full)
    if not st then error(err, 0) end
    if st.type ~= "file" then
      error(full .. ": not a regular file" .. (st.type == "dir" and " (it is a directory; use list_dir)" or ""), 0)
    end
    if st.size > MAX_OUTLINE_BYTES then
      error(("%s: file too large (%d bytes; max %d)"):format(full, st.size, MAX_OUTLINE_BYTES), 0)
    end
    local raw = util.read_file(full, MAX_OUTLINE_BYTES)
    if not raw then error(full .. ": cannot read file", 0) end
    if raw:sub(1, 8000):find("%z") then error(full .. ": binary file", 0) end
    return outline.format(outline.extract(raw, full))
  end,
})
