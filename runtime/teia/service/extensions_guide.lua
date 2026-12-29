-- The extensions guide, written once in docs/EXTENSIONS.md and shipped as the skill any project can read.
local skills = require("teia.skills")
local util = require("teia.util")

skills.register("extensions/SKILL.md",
  "---\nname: extensions\ndescription: Model filters and workflows: read and edit them from chat\n---\n\n"
    .. util.runtime_file("extensions.md"), { groups = { "extensions", "workflows" } })
