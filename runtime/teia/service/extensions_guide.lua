-- The extensions guide, written once in docs/extensions.md and shipped as the skill any project can read.
local core = require("teia.core")
local skills = require("teia.skills")

skills.register("extensions/SKILL.md",
  "---\nname: extensions\ndescription: Model filters and workflows: read and edit them from chat\n---\n\n"
    .. assert(core.asset("extensions.md")))
