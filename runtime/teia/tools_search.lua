-- BM25 full-text search tool across project code/docs and bot knowledge.
local bots = require("teia.bots")
local search = require("teia.search")
local tools = require("teia.tools")

local VALID_SCOPES = { all = true, code = true, bot = true }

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

tools.register({
  name = "search_knowledge", access = "read",
  description = "Ranked full-text search in project code and docs and, for bots, their own @me/ files. Use it for concepts or several words, to find the sections and lines to read.",
  parameters = {
    query = { type = "string", description = "Keywords or identifiers" },
    scope = {
      type = "string",
      enum = { "all", "code", "bot" },
      description = "all (default), code (projects) or bot (only @me/)",
    },
    limit = { type = "integer", description = "Default 8, max 20" },
    refresh = { type = "boolean", description = "Index the files again" },
  },
  required = { "query" },
  run = function(a, ctx)
    if not a.query:match("%S") then error("query is empty", 0) end
    local scope = a.scope or "all"
    if not VALID_SCOPES[scope] then
      error("invalid scope: " .. tostring(scope) .. " (expected all, code, or bot)", 0)
    end
    local limit = math.min(20, math.max(1, math.floor(a.limit or 8)))
    local opts = { limit = limit, refresh = a.refresh == true }

    if not ctx.bot then
      if scope == "bot" then error("scope 'bot' is only available in bot conversations", 0) end
      if not ctx.cwd or ctx.cwd == "" then error("no project directory", 0) end
      local hits = search.search_roots({ { name = "project", path = ctx.cwd } }, a.query, opts)
      return search.format(hits, a.query)
    end

    local code_hits, bot_hits = {}, {}
    if scope == "all" or scope == "code" then
      local roots = bots.roots(ctx.bot)
      if #roots == 0 and scope == "code" then
        error("no project is connected to you; the user connects them on the canvas", 0)
      end
      if #roots > 0 then
        code_hits = search.search_roots(roots, a.query, opts)
      end
    end
    if scope == "all" or scope == "bot" then
      bot_hits = search.search_bot(ctx.bot, a.query, opts)
    end

    local hits = merge_hits(code_hits, bot_hits, limit)
    return search.format(hits, a.query)
  end,
})
