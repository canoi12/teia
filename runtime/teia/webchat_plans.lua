-- Bot plans and active plan execution tracking for `teia ui`.
local bots = require("teia.bots")
local core = require("teia.core")
local store = require("teia.store")
local util = require("teia.util")

return function(deps)
  local turns = deps.turns
  local bot = deps.bot
  local refuse = deps.refuse
  local send = deps.send

  local plan_runs = {} -- "bot_id:slug" -> { bot, slug, title, section, chat_id, started_at }
  local P = {}

  local function plan_call(fn, ...)
    local ok, res = pcall(fn, ...)
    if ok then return res end
    local msg = tostring(res)
    if msg:find("invalid", 1, true) or msg:find("up to", 1, true) or msg:find("must be", 1, true) then
      refuse(400, msg)
    elseif msg:find("no such file", 1, true) then
      refuse(404, msg)
    else
      refuse(409, msg)
    end
  end

  local function plan_target(bot_row, slug, engine)
    local is_acp = type(engine) == "string" and engine ~= "" and engine ~= "teia" and engine ~= "mico" and engine ~= "aranha"
    local bot_dir = core.realpath(bots.dir(bot_row)) or bots.dir(bot_row)
    local target = is_acp
      and (bot_dir .. "/docs/plans/" .. slug .. ".md")
      or (("@me/docs/plans/%s.md by calling `save_plan(slug=%q, content=...)`"):format(slug, slug))
    return target, is_acp
  end

  local function fence_for(s)
    local max_run = 2
    for ticks in tostring(s or ""):gmatch("(`+)") do
      if #ticks > max_run then max_run = #ticks end
    end
    return string.rep("`", max_run + 1)
  end

  function P.list_plans(bot_id)
    return { plans = core.json_array(bots.plans(bot(bot_id))) }
  end

  function P.get_plan(bot_id, slug)
    return plan_call(bots.read_plan, bot(bot_id), slug)
  end

  function P.create_plan(bot_id, b)
    local bot_row = bot(bot_id)
    if type(b.content) == "string" then
      if b.slug ~= nil and type(b.slug) ~= "string" then refuse(400, "slug must be a string") end
      if b.title ~= nil and type(b.title) ~= "string" then refuse(400, "title must be a string") end
      local slug = (b.slug and b.slug ~= "") and bots.slugify(b.slug)
        or bots.unique_plan_slug(bot_row, b.title or b.content:match("[^\n]+") or "plan")
      return plan_call(bots.save_plan, bot_row, slug, b.content)
    end
    if type(b.goal) == "string" and b.goal:match("%S") then
      if b.title ~= nil and type(b.title) ~= "string" then refuse(400, "title must be a string") end
      if b.model ~= nil and type(b.model) ~= "string" then refuse(400, "model must be a string") end
      if b.engine ~= nil and type(b.engine) ~= "string" then refuse(400, "engine must be a string") end
      local slug = bots.unique_plan_slug(bot_row, b.title or b.goal)
      local target, is_acp = plan_target(bot_row, slug, b.engine)
      local ref = (b.model ~= nil and b.model ~= "") and b.model or (not is_acp and bot_row.model or nil)
      local prompt = table.concat({
        "Create a clear, structured Markdown implementation plan for the following goal:",
        "",
        b.goal,
        "",
        "Inspect the connected projects as needed to ground the plan in the actual codebase, then save the plan to " .. target .. ".",
        "Start with a `# <Title>` heading and organize the plan into clear `##` sections (such as `## Goal`, `## Approach`, `## Steps`, and `## Verification`).",
        "After saving the plan file, reply with a short summary.",
      }, "\n")
      local res = send(nil, { bot = bot_id }, prompt, ref, { engine = b.engine })
      return {
        slug = slug,
        path = "docs/plans/" .. slug .. ".md",
        title = util.oneline(b.title or b.goal, 80),
        chat_id = res.id,
      }
    end
    refuse(400, "provide a goal or content for the plan")
  end

  function P.revise_plan(bot_id, slug, b)
    local bot_row = bot(bot_id)
    if type(b.instruction) ~= "string" or not b.instruction:match("%S") then
      refuse(400, "provide a revision instruction")
    end
    if b.section ~= nil and type(b.section) ~= "string" then refuse(400, "section must be a string") end
    if b.selection ~= nil and type(b.selection) ~= "string" then refuse(400, "selection must be a string") end
    if b.model ~= nil and type(b.model) ~= "string" then refuse(400, "model must be a string") end
    if b.engine ~= nil and type(b.engine) ~= "string" then refuse(400, "engine must be a string") end
    local plan = plan_call(bots.read_plan, bot_row, slug)
    if not plan.exists then refuse(404, "plan not found") end
    local target, is_acp = plan_target(bot_row, slug, b.engine)
    local parts = {
      ("Revise the existing Markdown plan `@me/docs/plans/%s.md` (%s)."):format(slug, plan.title),
      "",
    }
    if b.section and b.section:match("%S") then
      parts[#parts + 1] = "Target section heading: " .. b.section
    end
    if b.selection and b.selection:match("%S") then
      local sf = fence_for(b.selection)
      parts[#parts + 1] = "Selected excerpt to revise:"
      parts[#parts + 1] = sf .. "markdown"
      parts[#parts + 1] = b.selection
      parts[#parts + 1] = sf
    end
    parts[#parts + 1] = "Revision instruction:"
    parts[#parts + 1] = b.instruction
    parts[#parts + 1] = ""
    parts[#parts + 1] = "Rules:"
    parts[#parts + 1] = "- Revise ONLY the requested section/excerpt while preserving all other sections, headings, and details intact."
    parts[#parts + 1] = "- Save the complete updated Markdown plan to " .. target .. "."
    parts[#parts + 1] = "- Reply with a brief summary of what changed."
    parts[#parts + 1] = ""
    local pf = fence_for(plan.text)
    parts[#parts + 1] = "Current full plan Markdown:"
    parts[#parts + 1] = pf .. "markdown"
    parts[#parts + 1] = plan.text
    parts[#parts + 1] = pf
    local prompt = table.concat(parts, "\n")
    local ref = (b.model ~= nil and b.model ~= "") and b.model or (not is_acp and bot_row.model or nil)
    local res = send(nil, { bot = bot_id }, prompt, ref, { engine = b.engine })
    return { slug = slug, chat_id = res.id }
  end

  function P.execute_plan(bot_id, slug, b)
    b = type(b) == "table" and b or {}
    local bot_row = bot(bot_id)
    local p = plan_call(bots.read_plan, bot_row, slug)
    if not p.exists then refuse(404, "plan not found") end
    if b.notes ~= nil and type(b.notes) ~= "string" then refuse(400, "notes must be a string") end
    if b.section ~= nil and type(b.section) ~= "string" then refuse(400, "section must be a string") end
    if b.model ~= nil and type(b.model) ~= "string" then refuse(400, "model must be a string") end
    if b.engine ~= nil and type(b.engine) ~= "string" then refuse(400, "engine must be a string") end
    local section = b.section and b.section:match("^%s*(.-)%s*$") or nil
    if section == "" then section = nil end
    local target = plan_target(bot_row, slug, b.engine)
    local parts
    if section then
      parts = {
        ("Execute ONLY section %q of the following implementation plan (`@me/docs/plans/%s.md`, %s)."):format(section, slug, p.title),
        "",
        "Instructions:",
        ("- Execute only section %q across the connected projects/worktrees; leave other sections untouched unless strictly required."):format(section),
        "- Use `delegate` for parallel or larger tasks, or `edit_file`, `write_file`, and `run_command` for direct changes.",
        ("- As steps in section %q finish, update completed `- [ ]` checkboxes to `- [x]` in %s (`save_plan`)."):format(section, target),
        "- Verify all relevant tests and checks pass for your changes before reporting completion.",
        "",
      }
    else
      parts = {
        ("Execute the following implementation plan (`@me/docs/plans/%s.md`, %s)."):format(slug, p.title),
        "",
        "Instructions:",
        "- Execute the plan step-by-step across the connected projects/worktrees.",
        "- Use `delegate` for parallel or larger tasks, or `edit_file`, `write_file`, and `run_command` for direct changes.",
        ("- Check off completed `- [ ]` checkboxes to `- [x]` in %s (`save_plan`) as steps finish."):format(target),
        "- Verify all relevant tests and checks pass before reporting completion.",
        "",
      }
    end
    if b.notes and b.notes:match("%S") then
      parts[#parts + 1] = "User execution notes:"
      parts[#parts + 1] = b.notes
      parts[#parts + 1] = ""
    end
    local pf = fence_for(p.text)
    parts[#parts + 1] = "Plan Markdown:"
    parts[#parts + 1] = pf .. "markdown"
    parts[#parts + 1] = p.text
    parts[#parts + 1] = pf
    local prompt = table.concat(parts, "\n")
    local is_acp = type(b.engine) == "string" and b.engine ~= "" and b.engine ~= "teia" and b.engine ~= "mico" and b.engine ~= "aranha"
    local ref = (b.model ~= nil and b.model ~= "") and b.model or (not is_acp and bot_row.model or nil)
    local res = send(nil, { bot = bot_id }, prompt, ref, { engine = b.engine })
    plan_runs[bot_id .. ":" .. slug] = {
      bot = bot_id,
      slug = slug,
      title = p.title,
      section = section,
      chat_id = res.id,
      started_at = core.now(),
    }
    return { slug = slug, chat_id = res.id, title = p.title, section = section }
  end

  function P.update_plan(bot_id, slug, text)
    local bot_row = bot(bot_id)
    if type(text) ~= "string" then refuse(400, "text must be a string") end
    return plan_call(bots.save_plan, bot_row, slug, text)
  end

  function P.remove_plan(bot_id, slug)
    plan_call(bots.remove_plan, bot(bot_id), slug)
    plan_runs[bot_id .. ":" .. slug] = nil
    return { ok = true }
  end

  function P.home_plan_runs(bot_rows)
    local runs = core.json_array()
    for _, r in pairs(plan_runs) do
      local bot_row = bot_rows and bot_rows[r.bot] or store.bot(r.bot)
      if bot_row then
        local ok_p, p = pcall(bots.read_plan, bot_row, r.slug)
        local progress = ok_p and p and p.exists and bots.plan_progress(p.text) or nil
        runs[#runs + 1] = {
          bot = r.bot,
          slug = r.slug,
          title = r.title,
          section = r.section,
          chat_id = r.chat_id,
          busy = (turns[r.chat_id] ~= nil and turns[r.chat_id].busy) or false,
          started_at = r.started_at,
          progress = progress,
        }
      end
    end
    table.sort(runs, function(x, y)
      if x.started_at ~= y.started_at then return x.started_at > y.started_at end
      return x.chat_id > y.chat_id
    end)
    return runs
  end

  function P.clear_bot_runs(bot_id)
    local prefix = bot_id .. ":"
    for k in pairs(plan_runs) do
      if k:sub(1, #prefix) == prefix then plan_runs[k] = nil end
    end
  end

  return P
end
