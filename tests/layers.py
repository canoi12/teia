#!/usr/bin/env python3
"""The three parts of teia stay apart: the agent, the service of the editor and the web server.
A part only knows those below it. Usage: layers.py <teia>"""
import os
import re
import subprocess
import sys
import tempfile

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
LUA = os.path.join(ROOT, "runtime", "teia")
LAYERS = {"agent": 0, "service": 1, "web": 2}
# The command line starts everything, so it is the only one that may look up.
COMMAND_LINE = "boot.lua"
REQUIRE = re.compile(r"""\brequire\s*\(?\s*["']teia\.(?:(service|web)\.)?[\w.]+["']""")
TOOL = re.compile(r"""tools\.register\(\{\s*name = "([\w-]+)\"""")


def sources():
    for base, _, names in os.walk(LUA):
        rel = os.path.relpath(base, LUA)
        if rel.split(os.sep)[0] == "ui":
            continue
        for name in names:
            if name.endswith(".lua"):
                path = os.path.normpath(os.path.join(rel, name))
                with open(os.path.join(LUA, path), encoding="utf-8") as f:
                    yield path, path.split(os.sep)[0] if os.sep in path else "agent", f.read()


def requires():
    wrong, seen = [], set()
    for path, part, text in sources():
        layer = LAYERS.get(part, 0)  # agents/ and providers/ belong to the agent
        seen.add(layer)
        for m in REQUIRE.finditer(text):
            if LAYERS[m.group(1) or "agent"] > layer and path != COMMAND_LINE:
                wrong.append(f"{path}: {m.group(0)}")
    assert seen == {0, 1, 2}, f"a part has no files: {seen}"
    assert not wrong, "a part depends on one above it:\n  " + "\n  ".join(wrong)


def names():
    """The agent does not name the tools that the editor adds to it."""
    agent, added = {}, set()
    for path, part, text in sources():
        if part in ("service", "web"):
            added.update(TOOL.findall(text))
        else:
            agent[path] = text
    assert "save_widget" in added and "save_block" in added, added
    wrong = [f"{path}: {name}" for path, text in agent.items() for name in sorted(added)
             if re.search(rf"\b{name}\b", text)]
    assert not wrong, "the agent names a tool of the editor:\n  " + "\n  ".join(wrong)


def loaded(teia):
    """What the terminal, the scripts and the MCP server use loads nothing of the editor."""
    script = """
for _, name in ipairs({ "chat", "agent", "mcp", "tools_fs", "tools_code", "tools_agents", "tools_lua", "runlua", "bots" }) do
  require("teia." .. name)
end
for name in pairs(package.loaded) do
  if name:find("^teia%.service") or name:find("^teia%.web") then print(name) end
end
"""
    with tempfile.TemporaryDirectory() as tmp:
        path = os.path.join(tmp, "loaded.lua")
        with open(path, "w", encoding="utf-8") as f:
            f.write(script)
        env = dict(os.environ, TEIA_DB=":memory:", TEIA_CONFIG_DIR=tmp)
        r = subprocess.run([teia, path], env=env, capture_output=True, text=True, timeout=30)
    assert r.returncode == 0, r.stderr
    assert r.stdout == "", "loaded without the editor:\n" + r.stdout


requires()
names()
loaded(sys.argv[1])
print("layers ok")
