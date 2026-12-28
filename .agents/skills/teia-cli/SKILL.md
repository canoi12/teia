---
name: teia-cli
description: Operate the teia agent from the command line. Use when asked to run teia, ask it a question, delegate work to aranha, claude, opencode, codex, pi, agy or hermes through it, inspect its past tasks, or find out why a teia task failed.
---

# Operating teia

Use `teia` from PATH or, inside its repository, `build/teia`. Run it from the project it should work
on: the current directory is the project root and the limit of what it reads without approval.

## Check what is available

```sh
teia agents            # which agent CLIs are installed
teia providers         # which LLM providers are ready, and the variable each one needs
teia models <provider> # model ids, already in the provider/model form
teia models --agent <agent> [provider] # model ids an agent offers
```

Scripts only need an agent, except that `aranha` also needs a model. `ask`, `chat` and `aranha` take it
from `-m provider/model`, the resumed conversation (skipped when `TEIA_BASE_URL` is set), `$TEIA_MODEL`
or `~/.config/teia/config.lua`; the full order is in [docs/CONFIGURATION.md](../../../docs/CONFIGURATION.md).

## Pick a command

| Need | Command |
|---|---|
| One answer; teia decides what to read or delegate | `teia ask -m provider/model "..."` |
| Exact control over who does what | `teia script.lua args...` (see the `teia-scripts` skill) |
| A quick one-off | `teia -e 'print(teia.spawn("claude", { prompt = "..." }):wait().text)'` |

`teia chat` is interactive and meant for people. Do not drive it from another agent; use `ask`.

`ask` prints the answer on stdout and progress on stderr. It has no terminal to ask on, so anything
that needs approval is refused. `--edit` approves edits (not shell-capable delegations): pass it only when
the user asked for changes. `--read-only` restricts the run to read tools and denies edits, commands,
and delegations. Reads outside the project and of files that look secret stay refused.
With `--json --approvals` the program that runs it answers instead: standard input has `{"prompt": ...}` in one
line, and each `approval` event expects a line `{"id": ..., "allow": true}` back; `"unlimited": true` in the
answer to a step-limit question lifts the limit.

Also: `--stdin` reads the question from standard input, `--session <id>` continues a conversation,
`--max-steps n` sets the step limit (`0` removes it) and `--effort level` the reasoning effort. The full
list is in [docs/CLI.md](../../../docs/CLI.md), which also covers `teia usage`, `teia mcp` and `teia daemon`.

Permissions: `agy` uses `--mode plan` in read mode and `--mode accept-edits` in edit mode; `hermes`
supports edit mode only and refuses `mode = "read"`.

Delegated work can take many minutes. Run it in the background or with a generous timeout.

## Inspect results

```sh
teia tasks 20      # latest tasks: id, status, agent, model, time, cost
teia show <id>     # prompt, answer, error and session of one task
teia events <id>   # the agent's raw output; look here when the error is not clear
teia open          # web page for the user, with chat and tasks (needs `teia daemon install`, once)
teia reload        # the daemon takes the version installed now, once nobody is working; ask the user before --now
teia open --link   # only print its address, which works once, for 10 minutes
teia ui            # the same page without the daemon; blocks until Ctrl-C, so do not run it yourself
```

| Status | Meaning |
|---|---|
| `succeeded` | The agent finished. It is not proof that the work is right: check it |
| `failed` | The CLI failed or gave no final answer; see `error` |
| `timeout`, `idle_timeout` | Ran for too long, or went silent. Silence often means an unreachable model |
| `output_limit` | Too much output |
| `cancelled`, `interrupted` | Stopped by teia or the user; teia itself died |

Exit codes: `0` success, `1` error or no answer, `2` bad usage or configuration, `70` the script waits
for something that never happens, `130` Ctrl-C. A script can also return its own code.

## Self-made tools

`teia tools` lists the tools teia wrote for itself, `teia tools show <name>` prints one, and
`teia tools remove <name>` deletes it (only when the user asks). They are created in `teia chat`, where a
person approves each one; `ask` always refuses to install them.

## Limits

teia runs at most 64 processes, keeps at most 64 MB of output per process, and can run inside teia up to
3 levels. If you are an agent that teia started, do the task yourself
instead of delegating it again, unless you were told otherwise.

Prompts and answers are stored in plain text in `~/.local/state/teia/teia.db`. Do not put secrets in
prompts. Set `TEIA_DB=:memory:` to leave no record.
