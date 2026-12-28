# teia

A small, general-purpose code agent: a C core (event loop, processes, HTTP, limits, SQLite) in one
binary with its libraries linked statically (system libc apart), and a Lua runtime in the tree of files beside it, which it needs to start. Its
built-in agent, Aranha, reads, edits and runs commands with nothing but a model provider connected.
External coding agents are optional: teia can also hand them tasks via CLI or ACP. It runs headless
over CLI/MCP or visually in a Web IDE.

> **Status:** `teia` is currently in **alpha (`0.1.0-alpha.1`)**. Linux is the primary platform
> (with full seccomp sandbox and systemd daemon); macOS and Windows (MinGW-w64) builds are
> experimental and tested via CI.

## Features

- **Terminal chat & Lua scripting:** `teia chat` and `teia ask` with streaming, approvals, and
  composable Lua orchestration scripts (`teia.spawn`, `wait_all`, `wait_any`, `teia.go`).
- **Multi-agent delegation:** Delegate up to 8 tasks per call across teia's own `aranha` (always available),
  `claude`, `codex`, `opencode`, `pi`, `agy`, and `hermes` (CLI JSONL or ACP); 4 run at once by default
  (`max_parallel`, 1–64).
- **Sandboxed `run_lua` & self-made tools:** Scripts and model-created tools (`save_tool`) execute
  in a seccomp-isolated child process on Linux with strict CPU, memory, and worker limits.
- **Visual Web IDE & Organic Canvas:** Manage workspaces, projects, git worktrees, and persistent
  bots with souls, memory, plans, sketches, sandboxed widgets, and dynamic canvas blocks.
- **MCP stdio server:** Expose teia's orchestration, search, and planning tools to external agents
  via `teia mcp`.

## Quick Start

```sh
cmake -S . -B build && cmake --build build --target teia -j
ctest --test-dir build --output-on-failure -j3
./build/teia chat          # or ./build/teia ui to launch the Web IDE
```

## Documentation

| Guide | Covers |
|---|---|
| [Building & Testing](docs/BUILDING.md) | Prerequisites, Linux/macOS/Windows builds, ASan/UBSan, dev env vars |
| [CLI, Scripting & MCP](docs/CLI.md) | `teia chat`/`ask`, tools, `run_lua` sandbox, Lua API, `teia mcp` |
| [Configuration](docs/CONFIGURATION.md) | `config.lua`, `secrets.env`, providers, agents, model precedence |
| [Web IDE & Organic Canvas](docs/WEB_UI.md) | `teia ui`/daemon, workspaces, bots, graph/focus/canvas, plans, widgets, blocks |
| [Architecture](docs/ARCHITECTURE.md) | The agent, the service of the editor and the web server: what each may use |
| [Contributing / Development](AGENTS.md) | Repo rules, security invariants, test suites, module map |

## License

`teia` is licensed under the [MIT License](LICENSE). Vendored dependencies in
[third_party/](third_party/README.md) are linked statically and carry their own notices.
