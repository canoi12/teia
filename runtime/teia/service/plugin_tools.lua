-- Bot-only editor tools for reading and saving documents of approved plugins.
local plugins = require("teia.service.plugins")
local bots = require("teia.bots")
local core = require("teia.core")
local policy = require("teia.policy")
local tools = require("teia.tools")
local util = require("teia.util")

local MAX_DOC = 64 * 1024

tools.register_group({
  name = "plugins",
  tools = { "list_plugins", "read_plugin", "save_plugin" },
  auto = false, -- the plugin module turns this on while at least one plugin is approved
})

local function call_or_error(fn, ...)
  local ok, res = pcall(fn, ...)
  if not ok then
    error(type(res) == "table" and res.message or tostring(res), 0)
  end
  return res
end

local function require_approved(id)
  if type(id) ~= "string" or id == "" then
    error("id is required", 0)
  end
  local item = call_or_error(plugins.get, id)
  if not item or item.state ~= "approved" then
    error("unknown or unapproved plugin: " .. tostring(id), 0)
  end
  return item
end

-- docs/plugins/<id>/<slug>.json is one level deeper than the folders bots.check_doc_links knows.
local function check_plugin_doc_links(bot, id, slug)
  bots.check_doc_links(bot, "plugins")
  bots.check_doc_links(bot, "plugins/" .. id, ".json", slug)
end

tools.register({
  name = "list_plugins", access = "read", bot = true, web = true,
  description = "Lists approved plugins (id, title, description, and whether they have a skill).",
  parameters = {},
  run = function(_, ctx)
    if not ctx.bot then error("list_plugins is only available to bots", 0) end
    local out = {}
    for _, a in ipairs(call_or_error(plugins.list)) do
      if a.state == "approved" then
        local desc = a.description ~= "" and (" — " .. util.oneline(a.description, 120)) or ""
        local skill = a.skill and ("skill: @skills/plugins/" .. a.id .. "/SKILL.md") or "no skill"
        out[#out + 1] = ("- %s: %s%s (%s)"):format(a.id, a.title, desc, skill)
      end
    end
    return #out > 0 and table.concat(out, "\n") or "(no approved plugins yet)"
  end,
})

tools.register({
  name = "read_plugin", access = "read", bot = true, web = true,
  description = "Reads a plugin document at @me/docs/plugins/<id>/<slug>.json.",
  parameters = {
    id = { type = "string", description = "Approved plugin id" },
    slug = { type = "string", description = "Document slug (letters, digits, _ or -)" },
  },
  required = { "id", "slug" },
  run = function(a, ctx)
    if not ctx.bot then error("read_plugin is only available to bots", 0) end
    local item = require_approved(a.id)
    call_or_error(bots.check_doc_slug, a.slug, "plugin")
    local rel = call_or_error(plugins.docPath, item.id, a.slug)
    check_plugin_doc_links(ctx.bot, item.id, a.slug)
    local full = bots.dir(ctx.bot) .. "/" .. rel
    local st = core.stat(full)
    if not st then
      if item.skill then
        return ("document @me/%s does not exist yet; read @skills/plugins/%s/SKILL.md to learn its schema before calling save_plugin"):format(rel, item.id)
      end
      return ("document @me/%s does not exist yet (this plugin has no SKILL.md)"):format(rel)
    end
    local text = util.read_file(full, MAX_DOC)
    if not text then
      error(("cannot read @me/%s (not a regular file, or larger than %d bytes)"):format(rel, MAX_DOC), 0)
    end
    return util.utf8(text)
  end,
})

tools.register({
  name = "save_plugin", access = "write", capability = "write_home", bot = true, web = true,
  description = "Saves JSON data for an approved plugin at @me/docs/plugins/<id>/<slug>.json.",
  parameters = {
    id = { type = "string", description = "Approved plugin id" },
    slug = { type = "string", description = "Document slug (letters, digits, _ or -)" },
    data = { type = "string", description = "JSON object or array string" },
  },
  required = { "id", "slug", "data" },
  run = function(a, ctx)
    if not ctx.bot then error("save_plugin is only available to bots", 0) end
    local decision = policy.decide_for(ctx, "write_home", "allow")
    if decision == "deny" then
      error("policy denies write_home: cannot save plugin document", 0)
    end
    local item = require_approved(a.id)
    call_or_error(bots.check_doc_slug, a.slug, "plugin")
    if type(a.data) ~= "string" then
      error("data must be a JSON string", 0)
    end
    if #a.data > MAX_DOC then
      error(("data exceeds %d bytes"):format(MAX_DOC), 0)
    end
    local decoded = core.json_decode(a.data)
    if type(decoded) ~= "table" then
      error("data must be valid JSON representing an object or array", 0)
    end
    local encoded, enc_err = core.json_encode(decoded)
    if not encoded then
      error("invalid JSON data: " .. tostring(enc_err), 0)
    end
    if #encoded > MAX_DOC then
      error(("encoded data exceeds %d bytes"):format(MAX_DOC), 0)
    end
    local rel = call_or_error(plugins.docPath, item.id, a.slug)
    check_plugin_doc_links(ctx.bot, item.id, a.slug)
    if decision == "ask" then
      if not ctx.approve(("Save plugin document @me/%s (%d bytes)?"):format(rel, #encoded), "write") then
        error("the user did not authorize saving plugin document; nothing was saved", 0)
      end
      if ctx.turn and ctx.turn.cancelled then error("cancelled", 0) end
    end
    assert(core.mkdir(bots.dir(ctx.bot)))
    call_or_error(bots.save_doc, ctx.bot, rel, encoded)
    return ("saved @me/%s (%d bytes)"):format(rel, #encoded)
  end,
})

return {}
