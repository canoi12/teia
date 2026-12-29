-- Pure delegation rule. It always answers one of the two documented shapes: a rule that cannot answer
-- fails the whole delegation closed, so there is no branch that returns nothing.
local settings = args.settings or {}
local worker = args.worker or {}

if settings.block_edits and worker.mode == "edit" then
  return {
    decision = "deny",
    reason = "the Kanban guard blocks workers that edit files; turn the rule off on the canvas to allow this one",
  }
end

return { decision = "allow" }
