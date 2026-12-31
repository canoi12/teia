-- BM25 full-text search tool across project code/docs, bot knowledge, and code symbols.
local bots = require("teia.bots")
local search = require("teia.search")
local symbols = require("teia.symbols")
local tools = require("teia.tools")

local VALID_SCOPES = { all = true, code = true, bot = true, symbols = true, map = true }

local function project_roots(ctx)
  if not ctx.bot then
    if not ctx.cwd or ctx.cwd == "" then error("no project directory", 0) end
    return { { name = "project", path = ctx.cwd } }
  end
  local roots = bots.roots(ctx.bot)
  if #roots == 0 then
    error("no project is connected to you; the user connects them on the canvas", 0)
  end
  return roots
end

local function merge_hits(a, b, limit)
  local out = {}
  for _, h in ipairs(a) do out[#out + 1] = h end
  for _, h in ipairs(b) do out[#out + 1] = h end
  table.sort(out, function(x, y)
    if x.score ~= y.score then return x.score < y.score end
    if x.path ~= y.path then return x.path < y.path end
    return x.start_line < y.start_line
  end)
  while #out > limit do out[#out] = nil end
  return out
end

local function merge_stats(a, b)
  if not a then return b end
  if not b then return a end
  return {
    truncated = a.truncated or b.truncated,
    skipped_big = (a.skipped_big or 0) + (b.skipped_big or 0),
    files = (a.files or 0) + (b.files or 0),
    chunks = (a.chunks or 0) + (b.chunks or 0),
  }
end

tools.register({
  name = "search_knowledge", access = "read",
  description = "Search project code/docs, @me/ files, symbol definitions, or a repo symbol map (size-capped; use search_text for exhaustive scans).",
  parameters = {
    query = { type = "string", description = "Keywords or symbol name (optional for map)" },
    scope = {
      type = "string",
      enum = { "all", "code", "bot", "symbols", "map" },
      description = "all (default), code, bot (@me/), symbols, or map",
    },
    path = { type = "string", description = "Subdirectory prefix for map" },
    limit = { type = "integer", description = "Default 8, max 20" },
    refresh = { type = "boolean", description = "Index the files again" },
  },
  run = function(a, ctx)
    local scope = a.scope or "all"
    if not VALID_SCOPES[scope] then
      error("invalid scope: " .. tostring(scope) .. " (expected all, code, bot, symbols, or map)", 0)
    end
    if scope ~= "map" and (type(a.query) ~= "string" or not a.query:match("%S")) then
      error("query is empty", 0)
    end
    local limit = math.min(20, math.max(1, math.floor(a.limit or 8)))
    local opts = { limit = limit, refresh = a.refresh == true }

    if scope == "symbols" then
      local hits, stats = symbols.search(project_roots(ctx), a.query, opts)
      return symbols.format(hits, a.query, symbols.note(stats, symbols.LIMITS))
    end
    if scope == "map" then
      local budget = math.min(ctx.max_output or 4000, 4000)
      local mapped = symbols.map(project_roots(ctx), budget, { refresh = opts.refresh, path = a.path })
      return mapped or (a.path and ("no symbols found under " .. a.path) or "no symbols found")
    end

    if not ctx.bot then
      if scope == "bot" then error("scope 'bot' is only available in bot conversations", 0) end
      local hits, stats = search.search_roots(project_roots(ctx), a.query, opts)
      return search.format(hits, a.query, symbols.note(stats, search.LIMITS))
    end

    local code_hits, bot_hits = {}, {}
    local stats
    if scope == "all" or scope == "code" then
      local roots = bots.roots(ctx.bot)
      if #roots == 0 and scope == "code" then
        error("no project is connected to you; the user connects them on the canvas", 0)
      end
      if #roots > 0 then
        local s
        code_hits, s = search.search_roots(roots, a.query, opts)
        stats = merge_stats(stats, s)
      end
    end
    if scope == "all" or scope == "bot" then
      local s
      bot_hits, s = search.search_bot(ctx.bot, a.query, opts)
      stats = merge_stats(stats, s)
    end

    local hits = merge_hits(code_hits, bot_hits, limit)
    return search.format(hits, a.query, symbols.note(stats, search.LIMITS))
  end,
})
