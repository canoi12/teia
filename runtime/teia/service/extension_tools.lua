-- Chat tools for reading and saving canvas extension instances visible to this conversation.
local core = require("teia.core")
local extensions = require("teia.service.extensions")
local policy = require("teia.policy")
local store = require("teia.store")
local tools = require("teia.tools")
local util = require("teia.util")

tools.register_group({
  name = "extensions",
  tools = { "read_extension", "save_extension" },
  makes = { "save_extension", "extension" },
})

local function call(fn, ...)
  local ok, res = pcall(fn, ...)
  if not ok then error(type(res) == "table" and res.message or tostring(res), 0) end
  return res
end

local function resolve_scope(ctx)
  local bot_id = type(ctx.bot) == "table" and ctx.bot.id or nil
  local chat_id = type(ctx.chat) == "number" and ctx.chat or nil
  local workspace_id = type(ctx.bot) == "table" and ctx.bot.workspace or nil
  if not workspace_id and chat_id then
    local c = store.chat(chat_id)
    workspace_id = c and c.workspace or nil
  end
  if not workspace_id or not store.workspace(workspace_id) then
    error("this conversation has no workspace; extensions belong to a workspace on the canvas", 0)
  end
  return { workspace_id = workspace_id, bot_id = bot_id, chat_id = chat_id }
end

local function is_visible(scope, workspace_id, pk)
  if workspace_id ~= scope.workspace_id then return false end
  if pk == "all:" .. scope.workspace_id then return true end
  if scope.bot_id and pk == "bot:" .. scope.bot_id then return true end
  if scope.chat_id and pk == "chat:" .. scope.chat_id then return true end
  return false
end

local function allowed_targets_text(scope)
  local list = {}
  if scope.bot_id then list[#list + 1] = "bot:" .. scope.bot_id end
  if scope.chat_id then list[#list + 1] = "chat:" .. scope.chat_id end
  list[#list + 1] = "all:" .. scope.workspace_id
  if #list == 1 then return list[1] end
  local last = table.remove(list)
  return table.concat(list, ", ") .. " and " .. last
end

local function target_label(pk, wide_all)
  local kind = type(pk) == "string" and pk:match("^(%a+):%d+$")
  if kind == "bot" then return pk .. " (this bot)" end
  if kind == "chat" then return pk .. " (this conversation)" end
  if kind == "all" then
    return wide_all and (pk .. " (the whole workspace — every conversation of it)") or (pk .. " (the whole workspace)")
  end
  return tostring(pk)
end

local function can_write_prompt_state(ctx)
  return policy.decide_for(ctx, "write_prompt_state", "ask") ~= "deny"
end

local function writable_types()
  local out = {}
  for _, item in ipairs(extensions.types()) do
    local spec = extensions.spec(item.name)
    if spec and spec.tool_write then out[#out + 1] = item.name end
  end
  return out
end

local function read_meta_safe(r)
  if type(r.meta) ~= "string" then return nil end
  local ok, meta = pcall(core.json_decode, r.meta)
  if not ok or type(meta) ~= "table" or type(meta.type) ~= "string" or meta.type == "" or type(meta.settings) ~= "table" then
    return nil
  end
  return meta
end

local function clean_title(raw)
  local t = util.oneline(util.utf8(raw), #raw + 3):match("^%s*(.-)%s*$")
  if t == "" then error("title cannot be empty", 0) end
  if #t > 160 then error("title can have up to 160 bytes", 0) end
  return t
end

local function same_value(a, b)
  if a == b then return true end
  if type(a) ~= "table" or type(b) ~= "table" then return false end
  for k, v in pairs(a) do
    if not same_value(v, b[k]) then return false end
  end
  for k in pairs(b) do
    if a[k] == nil then return false end
  end
  return true
end

local function describe_instance(spec, settings, body)
  if spec and type(spec.describe) == "function" then
    local out = spec.describe(settings, body)
    return type(out) == "string" and out ~= "" and util.utf8(out) or "(no details)"
  end
  if spec and type(spec.tool_hint) == "string" and spec.tool_hint ~= "" then
    return util.utf8(spec.tool_hint)
  end
  return "this extension type cannot be shown here; open its block on the canvas"
end

local function check_write_target(scope, pk, ext_type, id, off)
  if pk == nil or pk == core.null then
    error(("parent_key is required (%s); to create an off extension or turn one off, use its form on the canvas"):format(
      allowed_targets_text(scope)), 0)
  end
  if pk == "" then
    error("empty parent_key means turned off; to turn it off, disconnect it in its form on the canvas", 0)
  end
  local kind, n_str = tostring(pk):match("^(%a+):(%d+)$")
  local n = tonumber(n_str)
  if kind == "workspace" then
    error(("%s means turned off; to turn it off, disconnect it in its form on the canvas"):format(pk), 0)
  elseif kind == "bot" then
    if not scope.bot_id then
      error(("%s is a bot, and this is a project conversation; in this conversation you can save %s; to change a bot's extension, use a conversation with that bot or its form on the canvas"):format(
        pk, allowed_targets_text(scope)), 0)
    elseif n ~= scope.bot_id then
      error(("%s belongs to another bot; in this conversation you can save %s; to change another bot's extension, the user does it in its form on the canvas"):format(
        pk, allowed_targets_text(scope)), 0)
    end
  elseif kind == "chat" then
    if not scope.chat_id or n ~= scope.chat_id then
      error(("%s belongs to another conversation; in this conversation you can save %s; to change another conversation's extension, open that conversation or use its form on the canvas"):format(
        pk, allowed_targets_text(scope)), 0)
    end
  elseif kind == "all" then
    if n ~= scope.workspace_id then
      error(("%s belongs to another workspace; in this conversation you can save %s; switch to that workspace to change its extensions"):format(
        pk, allowed_targets_text(scope)), 0)
    end
  else
    error(('"%s" cannot hold an extension here; use one of: %s'):format(
      util.oneline(tostring(pk), 60), allowed_targets_text(scope)), 0)
  end
  return call(extensions.check_target, scope.workspace_id, pk, ext_type, id, off)
end

local function load_visible(id, scope, verb_msg)
  if math.floor(id) ~= id then error("id must be an integer", 0) end
  local raw = store.block(id)
  if not raw or raw.kind ~= "extension" then
    error(("extension #%d not found; read_extension without id lists the ones here"):format(id), 0)
  end
  if not is_visible(scope, raw.workspace_id, raw.parent_key) then
    error(verb_msg(id, scope), 0)
  end
  return call(extensions.get_any, id)
end

tools.register({
  name = "read_extension", access = "read", web = true,
  description = "Lists or shows canvas extensions visible here.",
  parameters = {
    id = { type = "integer" },
    type = { type = "string" },
  },
  run = function(a, ctx)
    local scope = resolve_scope(ctx)
    local can_write = can_write_prompt_state(ctx)
    local filter_type = type(a.type) == "string" and a.type ~= "" and a.type or nil
    if a.id ~= nil then
      local b = load_visible(a.id, scope, function(id, sc)
        return ("extension #%d belongs to another bot, to another conversation or to a turned-off one; here you can read only %s; the canvas shows the rest"):format(
          id, allowed_targets_text(sc))
      end)
      if filter_type and b.type ~= filter_type then
        error(("extension #%d is of type %q, not %q"):format(b.id, util.utf8(b.type), util.oneline(util.utf8(filter_type), 60)), 0)
      end
      local spec = extensions.spec(b.type)
      local writable = spec and spec.tool_write and can_write and "yes" or "no"
      local header = ("#%d [%s] %q\ntarget: %s%s\nwritable here: %s"):format(
        b.id, util.utf8(b.type), util.oneline(util.utf8(b.title), 160), target_label(b.parent_key),
        b.off and "\nturned off by the user: it does nothing until they turn it on in its block" or "", writable)
      return header .. "\n\n" .. describe_instance(spec, b.settings, b.body)
    end

    local lines = {}
    for _, r in ipairs(store.blocks(scope.workspace_id)) do
      if r.kind == "extension" and is_visible(scope, r.workspace_id, r.parent_key) then
        local title = util.oneline(util.utf8(r.title), 160)
        local target = target_label(r.parent_key)
        local meta = read_meta_safe(r)
        if not meta then
          lines[#lines + 1] = ("- #%d [unreadable] %q -> %s"):format(r.id, title, target)
        elseif not filter_type or meta.type == filter_type then
          local spec = extensions.spec(meta.type)
          local perm = (spec and spec.tool_write and can_write) and "read/write" or "read-only"
          lines[#lines + 1] = ("- #%d [%s] %q -> %s [%s]%s"):format(
            r.id, util.oneline(util.utf8(meta.type), 60), title, target, perm, meta.off == true and " (off)" or "")
        end
      end
    end
    if #lines == 0 then lines[1] = "(no extensions here)" end
    local writable = can_write and writable_types() or {}
    lines[#lines + 1] = #writable > 0
      and ("Writable here with save_extension: " .. table.concat(writable, ", "))
      or "Nothing here can be written from chat."
    return table.concat(lines, "\n")
  end,
})

tools.register({
  name = "save_extension", access = "write", capability = "write_prompt_state", web = true,
  description = "Creates or replaces a canvas extension here. Read @skills/extensions/SKILL.md first. User approves every write.",
  parameters = {
    id = { type = "integer", description = "Omit to create" },
    type = { type = "string" },
    parent_key = { type = "string", description = "bot:<id>, chat:<id>, or all:<workspace>" },
    title = { type = "string" },
    settings = { type = "object", description = "Replaces all settings" },
  },
  run = function(a, ctx)
    if not can_write_prompt_state(ctx) then
      error("policy denies write_prompt_state: cannot save extension", 0)
    end
    local scope = resolve_scope(ctx)
    local title = a.title ~= nil and clean_title(a.title) or nil
    local old = a.id ~= nil and load_visible(a.id, scope, function(id, sc)
      return ("extension #%d belongs to another bot, to another conversation or to a turned-off one; in this conversation you can save %s; to change another one, the user does it in its form on the canvas"):format(
        id, allowed_targets_text(sc))
    end) or nil

    local ext_type
    if old then
      if a.type ~= nil and a.type ~= old.type then
        error(("cannot change extension #%d from %q to %q; create a new extension with save_extension instead"):format(
          old.id, util.utf8(old.type), util.oneline(util.utf8(tostring(a.type)), 60)), 0)
      end
      ext_type = old.type
    else
      if type(a.type) ~= "string" or a.type == "" then
        local writable = writable_types()
        local hint = #writable > 0 and ("writable types: " .. table.concat(writable, ", ")) or "no extension types can be written from chat"
        error("type is required when creating an extension; " .. hint, 0)
      end
      ext_type = a.type
    end

    local spec = extensions.spec(ext_type)
    if not spec then
      local writable = writable_types()
      local hint = #writable > 0 and ("writable types here: " .. table.concat(writable, ", ")) or "no extension types can be written from chat"
      error(('unknown extension type "%s"; %s'):format(util.oneline(util.utf8(tostring(ext_type)), 60), hint), 0)
    end
    if not spec.tool_write then
      if spec.tool_hint then
        error(("%s cannot be saved with save_extension: %s"):format(ext_type, util.utf8(spec.tool_hint)), 0)
      end
      error(("%s cannot be saved from chat; the user changes it in its form on the canvas"):format(ext_type), 0)
    end

    local target
    if old then
      target = a.parent_key ~= nil and check_write_target(scope, a.parent_key, ext_type, old.id, old.off) or old.parent_key
    else
      target = check_write_target(scope, a.parent_key, ext_type, nil)
    end

    local new_settings
    if not old or a.settings ~= nil then
      new_settings = call(extensions.checked, ext_type, nil, a.settings).settings
      if type(spec.tool_write) == "table" and type(spec.tool_write.check) == "function" then
        new_settings = call(spec.tool_write.check, new_settings, old and old.settings or nil)
      end
    else
      new_settings = old.settings
    end

    local new_title = title or (old and util.oneline(util.utf8(old.title), 160)) or spec.title
    if old then
      local old_title = util.oneline(util.utf8(old.title), 160)
      if target == old.parent_key and new_title == old_title and (a.settings == nil or same_value(old.settings, new_settings)) then
        error(("nothing would change on extension #%d; pass a new title, parent_key or settings"):format(old.id), 0)
      end
    end

    local question
    if old then
      local old_title = util.oneline(util.utf8(old.title), 160)
      local title_part = new_title ~= old_title and ("%q -> %q"):format(old_title, new_title) or ("%q"):format(new_title)
      local where_part = target ~= old.parent_key
        and (": %s -> %s"):format(target_label(old.parent_key, true), target_label(target, true))
        or (" on %s"):format(target_label(target, true))
      local q = { ("Replace %s #%d %s%s."):format(ext_type, old.id, title_part, where_part) }
      if old.off then q[#q + 1] = "It is off and stays off." end
      if a.settings ~= nil and type(spec.change_note) == "function" then
        local note = spec.change_note(old.settings, new_settings)
        if type(note) == "string" and note ~= "" then q[#q + 1] = util.utf8(note) end
      end
      q[#q + 1] = "Before:\n" .. describe_instance(spec, old.settings, old.body)
      q[#q + 1] = "After:\n" .. describe_instance(spec, new_settings, old.body)
      question = table.concat(q, "\n")
    else
      question = ("Save a new %s %q on %s.\nThe user approves; nothing is saved without it.\n%s"):format(
        ext_type, new_title, target_label(target, true), describe_instance(spec, new_settings, nil))
    end

    local answer = ctx.approve and ctx.approve(question, {
      { id = "save", label = old and "Replace" or "Save", kind = "allow_once" },
      { id = "no", label = "Deny", kind = "reject_once" },
    })
    if answer ~= "save" then error("the user did not authorize saving the extension; nothing was saved", 0) end
    if ctx.turn and ctx.turn.cancelled then error("cancelled", 0) end

    if old then
      local cur_raw = store.block(old.id)
      if not cur_raw or cur_raw.kind ~= "extension" or not is_visible(scope, cur_raw.workspace_id, cur_raw.parent_key) then
        error(("extension #%d was removed or moved out of reach while waiting for approval; nothing was saved"):format(old.id), 0)
      end
      local cur = call(extensions.get_any, old.id)
      if cur.type ~= old.type or cur.parent_key ~= old.parent_key then
        error(("extension #%d changed while waiting for approval; inspect it with read_extension and try again"):format(old.id), 0)
      end
      local out = call(extensions.update, old.id, {
        title = title,
        parent_key = target ~= old.parent_key and target or nil,
        settings = a.settings ~= nil and new_settings or nil,
      }, old)
      return ("extension #%d (%s) updated on %s%s"):format(out.id, ext_type, out.parent_key,
        old.off and "; it is off, and only the user turns it on" or "")
    end

    local out = call(extensions.create, scope.workspace_id, {
      type = ext_type,
      parent_key = target,
      title = title,
      settings = new_settings,
    })
    return ("extension #%d (%s) saved on %s"):format(out.id, ext_type, out.parent_key)
  end,
})
