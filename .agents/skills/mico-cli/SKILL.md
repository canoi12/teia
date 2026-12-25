---
name: mico-cli
description: Operate the mico orchestrator from the command line. Use when asked to run mico, ask it a question, delegate work to claude, opencode, codex, pi, agy or hermes through it, inspect its past tasks, or find out why a mico task failed.
---

# Operating mico

Use `mico` from PATH or, inside its repository, `build/mico`. Run it from the project it should work
on: the current directory is the project root and the limit of what it reads without approval.

## Check what is available

```sh
mico agents            # which agent CLIs are installed
mico providers         # which LLM providers are ready, and the variable each one needs
mico models <provider> # model ids, already in the provider/model form
mico models --agent <agent> [provider] # model ids an agent offers
```

Scripts only need an agent. `ask` and `chat` also need a model: `-m provider/model`, `$MICO_MODEL` or
`~/.config/mico/config.lua`.

## Pick a command

| Need | Command |
|---|---|
| One answer; mico decides what to read or delegate | `mico ask -m provider/model "..."` |
| Exact control over who does what | `mico script.lua args...` (see the `mico-scripts` skill) |
| A quick one-off | `mico -e 'print(mico.spawn("claude", { prompt = "..." }):wait().text)'` |

`mico chat` is interactive and meant for people. Do not drive it from another agent; use `ask`.

`ask` prints the answer on stdout and progress on stderr. It has no terminal to ask on, so anything
that needs approval is refused. `--edit` approves every edit delegated in that run: pass it only when
the user asked for changes. Reads outside the project and of files that look secret stay refused.

Permissions: `agy` uses `--mode plan` in read mode and `--mode accept-edits` in edit mode; `hermes`
supports edit mode only and refuses `mode = "read"`.

Delegated work can take many minutes. Run it in the background or with a generous timeout.

## Inspect results

```sh
mico tasks 20      # latest tasks: id, status, agent, model, time, cost
mico show <id>     # prompt, answer, error and session of one task
mico events <id>   # the agent's raw output; look here when the error is not clear
mico open          # web page for the user, with chat and tasks (needs `mico daemon install`, once)
mico ui            # the same page without the daemon; blocks until Ctrl-C, so do not run it yourself
```

| Status | Meaning |
|---|---|
| `succeeded` | The agent finished. It is not proof that the work is right: check it |
| `failed` | The CLI failed or gave no final answer; see `error` |
| `timeout`, `idle_timeout` | Ran for too long, or went silent. Silence often means an unreachable model |
| `output_limit` | Too much output |
| `cancelled`, `interrupted` | Stopped by mico or the user; mico itself died |

Exit codes: `0` success, `1` error or no answer, `2` bad usage or configuration, `70` the script waits
for something that never happens, `130` Ctrl-C. A script can also return its own code.

## Self-made tools

`mico tools` lists the tools mico wrote for itself, `mico tools show <name>` prints one, and
`mico tools remove <name>` deletes it (only when the user asks). They are created in `mico chat`, where a
person approves each one; `ask` always refuses to install them.

## Limits

mico can run inside mico up to 3 levels. If you are an agent that mico started, do the task yourself
instead of delegating it again, unless you were told otherwise.

Prompts and answers are stored in plain text in `~/.local/state/mico/mico.db`. Do not put secrets in
prompts. Set `MICO_DB=:memory:` to leave no record.
