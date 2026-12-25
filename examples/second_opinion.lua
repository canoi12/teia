-- Asks two agents the same question in parallel, then has one merge the answers.
-- usage: teia examples/second_opinion.lua "question" [directory] [opencode model]
local question = assert(arg[1], 'usage: teia second_opinion.lua "question" [directory] [opencode model]')
local cwd = arg[2]

local answers = teia.wait_all({
  teia.spawn("claude", { prompt = question, cwd = cwd, model = "sonnet", timeout = 300 }),
  teia.spawn("opencode", { prompt = question, cwd = cwd, model = arg[3], timeout = 300, idle_timeout = 90 }),
})

local parts = {}
for _, r in ipairs(answers) do
  print(("[%s] %s in %.1fs%s"):format(r.agent, r.status, r.duration, r.error and " - " .. r.error or ""))
  if r.ok then parts[#parts + 1] = ("## Answer from %s\n%s"):format(r.agent, r.text) end
end
if #parts == 0 then error("no agent answered", 0) end
if #parts == 1 then print("\n" .. parts[1]); return end

local final = teia.spawn("claude", {
  cwd = cwd, model = "sonnet", timeout = 300,
  prompt = "Question: " .. question .. "\n\n" .. table.concat(parts, "\n\n")
    .. "\n\nMerge these into a single answer and point out where the two disagree.",
}):wait()
print("\n" .. (final.text or final.error))
return final.ok and 0 or 1
