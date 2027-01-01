#!/usr/bin/env python3
"""The parts of teia stay apart: the agent, the terminal front-end, the service of the editor, and the web server.
Each part only requires the parts it is allowed to use. Usage: layers.py <teia>"""
import os
import re
import subprocess
import sys
import tempfile

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
LUA = os.path.join(ROOT, "runtime", "teia")
ALLOWED = {
    "agent": {"agent"},
    "service": {"agent", "service"},
    "term": {"agent", "term"},
    "web": {"agent", "service", "web"},
}
# The command line starts everything, so it is the only one that may look up.
COMMAND_LINE = "boot.lua"
REQUIRE = re.compile(r"""\brequire\s*\(?\s*["']teia\.(?:(service|web|term)\.)?[\w.]+["']""")
TOOL = re.compile(r"""tools\.register\(\{\s*name = "([\w-]+)\"""")


def sources():
    for base, _, names in os.walk(LUA):
        rel = os.path.relpath(base, LUA)
        if rel.split(os.sep)[0] == "ui":
            continue
        for name in names:
            if name.endswith(".lua"):
                path = os.path.normpath(os.path.join(rel, name))
                part = path.split(os.sep)[0] if os.sep in path else "agent"
                if part not in ALLOWED:  # agents/ and providers/ belong to the agent
                    part = "agent"
                with open(os.path.join(LUA, path), encoding="utf-8") as f:
                    yield path, part, f.read()


def requires():
    wrong, seen = [], set()
    for path, part, text in sources():
        seen.add(part)
        for m in REQUIRE.finditer(text):
            target = m.group(1) or "agent"
            if target not in ALLOWED[part] and path != COMMAND_LINE:
                wrong.append(f"{path}: {m.group(0)}")
    assert seen == set(ALLOWED), f"a part has no files: {seen}"
    assert not wrong, "a part depends on one it may not use:\n  " + "\n  ".join(wrong)


def no_term_in_agent():
    """The agent does not name the terminal front-end, even in comments or strings."""
    wrong = [path for path, part, text in sources()
             if part == "agent" and path != COMMAND_LINE and "teia.term" in text]
    assert not wrong, "the agent names teia.term:\n  " + "\n  ".join(wrong)


def names():
    """The agent does not name the tools that the editor adds to it."""
    agent, added = {}, set()
    for path, part, text in sources():
        if part in ("service", "web"):
            added.update(TOOL.findall(text))
        elif part == "agent":
            agent[path] = text
    assert "save_widget" in added and "save_block" in added, added
    wrong = [f"{path}: {name}" for path, text in agent.items() for name in sorted(added)
             if re.search(rf"\b{name}\b", text)]
    assert not wrong, "the agent names a tool of the editor:\n  " + "\n  ".join(wrong)


def loaded(teia):
    """What the headless agent, scripts and MCP server use loads nothing of the editor or terminal UI."""
    script = """
for _, name in ipairs({ "chat", "agent", "mcp", "tools_fs", "tools_code", "tools_agents", "tools_lua", "runlua", "bots" }) do
  require("teia." .. name)
end
for name in pairs(package.loaded) do
  if name:find("^teia%.service") or name:find("^teia%.web") or name:find("^teia%.term") then print(name) end
end
"""
    with tempfile.TemporaryDirectory() as tmp:
        path = os.path.join(tmp, "loaded.lua")
        with open(path, "w", encoding="utf-8") as f:
            f.write(script)
        env = dict(os.environ, TEIA_DB=":memory:", TEIA_CONFIG_DIR=tmp)
        r = subprocess.run([teia, path], env=env, capture_output=True, text=True, timeout=30)
    assert r.returncode == 0, r.stderr
    assert r.stdout == "", "loaded without the editor or terminal:\n" + r.stdout


requires()
no_term_in_agent()
names()
loaded(sys.argv[1])
print("layers ok")