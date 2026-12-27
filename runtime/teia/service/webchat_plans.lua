-- Bot plans and active plan execution tracking for `teia ui`.
local bots = require("teia.bots")
local core = require("teia.core")
local policy = require("teia.policy")
local store = require("teia.store")
local util = require("teia.util")
local webchat_assets = require("teia.service.webchat_assets")

return function(deps)
  local turns = deps.turns
  local bot = deps.bot

  local plan_runs = {} -- "bot_id:slug" -> { bot, slug, title, section, chat_id, started_at }
  local P = {}

  local base = webchat_assets.crud(deps, {
    list_key = "plans",
    not_found = "plan not found",
    fallback = "plan",
    list = bots.plans,
    read = bots.read_plan,
    remove = bots.remove_plan,
    unique_slug = bots.unique_plan_slug,
    on_remove = function(bot_id, slug)
      plan_runs[bot_id .. ":" .. slug] = nil
    end,
  })

  local function plan_target(bot_row, slug, engine)
    local is_acp = webchat_assets.is_external_engine(engine)
    local bot_dir = core.realpath(bots.dir(bot_row)) or bots.dir(bot_row)
    return is_acp
      and (bot_dir .. "/docs/plans/" .. slug .. ".md")
      or (("@me/docs/plans/%s.md by calling `save_plan(slug=%q, content=...)`"):format(slug, slug))
  end

  P.list_plans = base.list
  P.get_plan = base.get
  P.remove_plan = base.remove

  function P.create_plan(bot_id, b)
    b = type(b) == "table" and b or {}
    local bot_row = bot(bot_id)
    if type(b.content) == "string" then
      webchat_assets.check_strings(b, { "slug", "title" })
      local slug = base.resolve_slug(bot_row, b.slug, b.title or b.content:match("[^\n]+") or "plan")
      return bots.save_plan(bot_row, slug, b.content)
    end
    if type(b.goal) == "string" and b.goal:match("%S") then
      webchat_assets.check_strings(b, { "title", "model", "engine" })
      local slug = bots.unique_plan_slug(bot_row, b.title or b.goal)
      local target = plan_target(bot_row, slug, b.engine)
      local prompt = table.concat({
        "Create a clear, structured Markdown implementation plan for the following goal:",
        "",
        b.goal,
        "",
        "Inspect the connected projects as needed to ground the plan in the actual codebase, then save the plan to " .. target .. ".",
        "Start with a `# <Title>` heading and organize the plan into clear `##` sections (such as `## Goal`, `## Approach`, `## Steps`, and `## Verification`).",
        "After saving the plan file, reply with a short summary.",
      }, "\n")
      local res = webchat_assets.send_prompt(deps, bot_id, bot_row, b, prompt)
      return {
        slug = slug,
        path = "docs/plans/" .. slug .. ".md",
        title = util.oneline(b.title or b.goal, 80),
        chat_id = res.id,
      }
    end
    util.raise(400, "provide a goal or content for the plan")
  end

  function P.revise_plan(bot_id, slug, b)
    b = type(b) == "table" and b or {}
    webchat_assets.require_nonempty_string(b.instruction, "provide a revision instruction")
    webchat_assets.check_strings(b, { "section", "selection", "model", "engine" })
    local bot_row, plan = base.read_existing(bot_id, slug)
    local target = plan_target(bot_row, slug, b.engine)
    local parts = {
      ("Revise the existing Markdown plan `@me/docs/plans/%s.md` (%s)."):format(slug, plan.title),
      "",
    }
    if b.section and b.section:match("%S") then
      parts[#parts + 1] = "Target section heading: " .. b.section
    end
    if b.selection and b.selection:match("%S") then
      local sf = util.fence_for(b.selection)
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
    local pf = util.fence_for(plan.text)
    parts[#parts + 1] = "Current full plan Markdown:"
    parts[#parts + 1] = pf .. "markdown"
    parts[#parts + 1] = plan.text
    parts[#parts + 1] = pf
    local res = webchat_assets.send_prompt(deps, bot_id, bot_row, b, table.concat(parts, "\n"))
    return { slug = slug, chat_id = res.id }
  end

  local function execution_tools_line(pol)
    local can_write = not pol or policy.decide(pol, "write_project") ~= "deny"
    local can_cmd = not pol or policy.decide(pol, "run_command") ~= "deny"
    if can_write and can_cmd then
      return "- Use `delegate` for parallel or larger tasks, or `edit_file`, `write_file`, and `run_command` for direct changes."
    elseif can_write then
      return "- Use `delegate` for parallel or larger tasks, or `edit_file` and `write_file` for direct changes."
    elseif can_cmd then
      return "- Use `delegate` for parallel or larger tasks, or `run_command` for direct changes."
    end
    return "- Use `delegate` for parallel or larger tasks."
  end

  function P.execute_plan(bot_id, slug, b)
    b = type(b) == "table" and b or {}
    local bot_row, p = base.read_existing(bot_id, slug)
    webchat_assets.check_strings(b, { "notes", "section", "model", "engine" })
    local ok_pol, pol = pcall(policy.resolve, {
      bot = (not webchat_assets.is_external_engine(b.engine)) and bot_row.policy or nil,
      bot_name = bot_row.name,
    })
    if not ok_pol then util.raise(400, tostring(pol)) end
    local section = b.section and b.section:match("^%s*(.-)%s*$") or nil
    if section == "" then section = nil end
    local target = plan_target(bot_row, slug, b.engine)
    local tools_line = execution_tools_line(pol)
    local parts
    if section then
      parts = {
        ("Execute ONLY section %q of the following implementation plan (`@me/docs/plans/%s.md`, %s)."):format(section, slug, p.title),
        "",
        "Instructions:",
        ("- Execute only section %q across the connected projects/worktrees; leave other sections untouched unless strictly required."):format(section),
        tools_line,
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
        tools_line,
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
    local pf = util.fence_for(p.text)
    parts[#parts + 1] = "Plan Markdown:"
    parts[#parts + 1] = pf .. "markdown"
    parts[#parts + 1] = p.text
    parts[#parts + 1] = pf
    local res = webchat_assets.send_prompt(deps, bot_id, bot_row, b, table.concat(parts, "\n"))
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
    if type(text) ~= "string" then util.raise(400, "text must be a string") end
    return bots.save_plan(bot_row, slug, text)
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
