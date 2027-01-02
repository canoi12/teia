# Configuration (Providers & Agents)

## Config Directory Layout

Configuration lives in `$TEIA_CONFIG_DIR`, or else `$XDG_CONFIG_HOME/teia` (default `~/.config/teia`),
with one file per provider and per agent. The database is apart, in `$TEIA_DB` or
`$XDG_STATE_HOME/teia/teia.db` (default `~/.local/state/teia/teia.db`).

`config.lua` accepts `model`, `max_parallel`, `voice` and `mcp`:

```
config.lua            return { model = "ollama/qwen3:8b", max_parallel = 4 }
secrets.env           optional NAME=value API keys (fallback when unset; never passed to agents)
providers/<name>.lua
agents/<name>.lua
skills/<name>/SKILL.md global skills (overrides/additions over built-ins, available as `@skills/...`)
runtime/teia/ui/       your changes to the web page; see docs/WEB_UI.md ("Changing the Interface")
tools/<name>/          written by teia; see docs/CLI.md ("Self-Made Tools")
```

A file named after a built-in item overrides only the fields it sets. With `base`, it starts from
another item and creates a new one. `enabled = false` hides the item.

### Developer Builds

`prefs.json` keeps two paths for the **Settings → Developer** tab and `teia dev install`:
`dev.repo` (the teia checkout to build) and `dev.prefix` (where `cmake --install` puts `bin/teia`).
Both accept `~/`; without them the repository defaults to the current directory and the prefix to
the one the running binary was installed to, else `~/.local`.

## Providers

Any service that speaks OpenAI's Chat Completions format and supports tools works as a provider.
`ollama`, `lmstudio`, `openai`, `anthropic`, `openrouter`, `requesty`, `nanogpt`, `chutes`, `deepinfra`, `vercel`, `opencode_go`, `opencode_console`, `deepseek`, `groq`, `gemini`, `cline`, `synthetic`, `litellm`, and `magnitude` are built in. The local
`ollama` and `lmstudio` need no key; for a provider that does, just set its environment variable (`teia providers` shows
the name of a missing one). Requesty, NanoGPT, Chutes, DeepInfra and Vercel AI Gateway publish their catalogs
without a key, so their models, context windows, prices and reasoning levels are read before you add one.
`anthropic` speaks Anthropic's own API through its OpenAI-compatible layer; its catalog needs the key, so
no model is listed before you set `ANTHROPIC_API_KEY`.

```lua
-- providers/work.lua  ->  use it as work/<model>
return {
  base_url = "https://llm.example.com/v1",
  api_key_env = "WORK_API_KEY",        -- variable name; the key itself stays out of the file
  model = "default-model",             -- optional: allows plain "work"
  headers = { ["X-Team"] = "infra" },  -- optional
  session_header = "x-opencode-session", -- optional: header that carries the id of the conversation (opencode_go)
  extra = { temperature = 0.2 },       -- optional: additional body fields
  models_url = "https://...",          -- optional: model list, if it is not at base_url/models
  models_list = "data",                -- optional: key that holds the list there
  context = 32768,                     -- optional: context window in tokens (>= 1024), or one for each
                                       -- model: { ["big-model"] = 1000000, ["small-model"] = 32768 }
  context_url = "https://...",         -- optional: model list that tells the windows (OpenAI format, with
                                       -- context_length or context_window in each model; OpenCode Go: limit.context,
                                       -- DeepInfra: metadata.context_length, Anthropic: max_input_tokens)
  price_refs = { ["my-model"] = "vendor/model" }, -- optional: ids in the OpenRouter catalog that price this provider's models
}
```

`context` (or `TEIA_CONTEXT` with `TEIA_BASE_URL`) sizes tool results, history pruning and automatic
compaction of teia's own agent. Without it, teia asks a server on this machine or local network
(Ollama, llama.cpp, LM Studio) what it loaded, which may be a smaller window than the model supports:
Ollama's is set with `OLLAMA_CONTEXT_LENGTH`. For DeepSeek, Groq, OpenRouter, Requesty, NanoGPT, Chutes, DeepInfra,
Vercel AI Gateway, OpenCode Go, Synthetic, Anthropic directly (its catalog holds `max_input_tokens`) and the
`vendor/model` ones of Cline it reads the model list of the provider, once an hour (`context_url`). A `cline-pass/...` model gets the
window of the same model in the Cline catalog, when that is unambiguous. The other providers do not
publish it. Where the window is unknown, automatic compaction only happens after the provider refuses a
request, unless `context` or the limit in Settings says it. A wrong value here is worse than none.

Settings on the page (Providers tab) sets three things for all the models of a provider, or for one of them,
which wins field by field. They count for teia's own agent, its workers included, from the next message on:

- **Context limit:** the most tokens teia uses, at least 1,024. It never makes the window larger than what is known of it,
  and it does not change the server: Ollama has no way to set the size of the context through the API teia uses, so
  it is set there, with `OLLAMA_CONTEXT_LENGTH` or `num_ctx` in a Modelfile. Where the window is unknown, the limit
  is taken for it, so automatic compaction no longer waits for a refusal. A smaller context also means
  smaller tool results and, on **Auto**, fewer tools.
- **Compact at:** from 50% to 90% of the context, 75% by default.
- **Temperature:** from 0 to 2, before the one in `extra`. A model that refuses it gets the request again without it, with a notice.

They are kept in `prefs.json`: `{"models": {"ollama/*": {"context": 16384}, "cline/cline-pass/<model>": {"context": 200000,
"compact_at": 80, "temperature": 0.2}}}`.

The same tab turns providers on and off. A provider whose API key is not set does not appear in the
model list; the ones you do not use can be disabled there with the checkbox of their row, which hides
them everywhere teia lists or chooses providers, while they stay in Settings so they can be turned back
on. That is kept in `prefs.json` as `{"providers": {"disabled": {"opencode_go": true}}}`, and an empty
map drops the preference. `enabled = false` in a provider file is the other way: it hides the provider
for good and drops it from Settings too.

The page shows what is in the context after the last call to the model: what it read, cached or not, plus
what it wrote, reasoning included. teia compacts only the conversations of its own agent, when the next
request is estimated to pass 75% of the window, or what Settings says. The other agents compact on their own, by their own settings;
for them the page shows the numbers they give, and nothing when they give none.

In a small window the tool definitions and instructions crowd out the work, so by default (**Auto**)
teia's own agent offers all its tools only when they take at most a quarter of the window, and
otherwise the largest of a few smaller sets that does (the smallest if none does). An unknown window
gets everything, except with an Ollama model that is not loaded yet. The default can be changed in
Settings (`agent.tool_groups` in `prefs.json`: `"auto"`, `"all"` or a list of groups), and each
conversation on the page can choose its own under **Tools**.

### What Aranha Is Told

Every request of teia's own agent carries, besides its general instructions and tools:

- **The `AGENTS.md` of the project**, from the project directory: up to a tenth of the window, between 2,000
  and 16,000 bytes (about 5,000 tokens). A longer one is cut at a line, and the model is told to read the rest when it needs it. A bot
  gets that of each project connected to it, all within the same limit. It is read again on every message.
  It is not sent when a policy does not allow `read_project`, or when it is a link that leaves the project.
- **Its role**, from the tools chosen for the conversation (or the default of Settings): **orchestrator** when it
  delegates but cannot edit, **coder** when it edits but does not delegate, **interface builder** with
  the widget, sketch and block tools, **reader** when it only reads. **Auto**, **All tools** and other mixes say nothing,
  except that a policy that only orchestrates always says so. The soul of a bot wins over the role.

Both also apply to `teia chat`, `teia ask` and `aranha` workers. The other agents read the files of the project their own way.

`cline` uses the Cline Pass subscription, with the key in `CLINEPASS_API_KEY`. Pick a model from
`teia models cline`, such as `cline/cline-pass/<model>`: names without `cline-pass/` are charged to
the prepaid balance and fail with HTTP 402 if it is empty.

`litellm` is a self-hosted proxy whose address comes from `LITELLM_API_BASE` (default
`http://localhost:4000`) and whose key is `LITELLM_API_KEY`.

### Large Requests and Gateways (400 "Could not parse request as valid JSON")

Synthetic sits behind a Next.js gateway that turns away a request body over 64 KiB (65536 bytes) sent in one
burst on a new connection: the gateway reads the body as empty and answers 400 `Could not parse request as
valid JSON. Unexpected end of JSON input` (or `Unterminated string in JSON at position N (line 1 column N+1)`
when it cuts the body mid-string). It was reproduced only with the mbedTLS build on Windows, on the first
request of a process and after the keep-alive connection had been closed between turns; bodies up to 64 KiB,
requests reusing a connection, Python and curl.exe on the same machine, and the same build on Linux always
worked. The request teia sends there is plain HTTP/1.1 with `Content-Length`; nothing in the JSON encoder was
wrong.

teia now asks for `Expect: 100-continue` when the body is over 64 KiB (`llm.lua`, `attempt`): the client waits
for the gateway's `100 Continue` before sending the body, and the gateway reads it whole. Smaller bodies keep
the header suppressed, so a provider that ignores 100-continue costs no extra wait.

For a similar message from another provider:

- Every non-200 answer now ends with `(sent N bytes)`. A position in the provider's parse error that is smaller
  than that means the body was cut on the way, not refused by the provider.
- Check whether the body is over 64 KiB and the request opens a new connection: the same request on a reused
  connection (or with a small body) succeeding is the signature of the gateway above.
- Send the same body with another HTTP client on the same machine (`curl.exe`, Python): if that works, it is
  the gateway or the client stack, not the network or a firewall.
- `examples/probe_request.lua` sends requests of chosen sizes through `llm.complete`, the same path the chat
  uses, and prints what came back: `teia examples/probe_request.lua 100 300 460 800`.

## Agents

`aranha` (teia itself, always available), `claude`, `opencode`, `codex`, `pi`, `agy`, and `hermes`
are built in. Without a model, `aranha` uses the default one, or the conversation's when there is
none; an `aranha` worker cannot start another. `delegate` uses it when no agent is named or preferred. Fields that are not part of
the profile become defaults for `teia.spawn`. The profile fields (`PROFILE` in `runtime/teia/worker.lua`) are `bin`,
`description`, `command`, `on_line`, `models`, `parse_models`, `efforts`, `parse_efforts`, `effort_in_model`,
`model_hint`, `commands`, `parse_commands`, `parse_skills`, `images_in_commands`, `usage`, `parse_usage`, `price_ref`,
`resumed_total`, `acp`, `approvals`, `modes`, `no_read_only`, `separates_shell`, `parse_subagent_call`,
`parse_subagent_transcript`, `read_subagent`, `probe_subagent`, `probe_session` and `discover_subagents`.

```lua
-- agents/opencode.lua: changes the built-in's defaults
return { model = "provider/model", timeout = 900 }

-- agents/reviewer.lua: a second agent on top of the same CLI
return { base = "claude", model = "opus", description = "careful code review" }
```

Claude Code uses whatever credentials its environment gives it: any `ANTHROPIC_API_KEY` there replaces the
subscription login (billing per token), and `ANTHROPIC_AUTH_TOKEN` outranks that key. The `claude` agent
therefore takes `auth`, one of `subscription` (the Claude Code login), `api` (the key of
`ANTHROPIC_API_KEY`, from the environment or `secrets.env`) or `auto` (the default: the login when it is
found, else the key, else the environment untouched). `auto` reads the local state only
(`CLAUDE_CODE_OAUTH_TOKEN` and `~/.claude/.credentials.json`), and one mode never falls back to another.
teia runs the CLI with the other variables removed, which Claude Code cannot do for itself; a variable
in the `env` block of `~/.claude/settings.json` is out of its reach. `auth = "api"` is the only way the key
of `secrets.env` reaches a child process: it is read in Lua only and passed to no other.

```lua
-- agents/claude.lua: use the subscription login even when the key is exported
return { base = "claude", auth = "subscription" }
```

All the built-in agents take a reasoning effort. The levels belong to the model, and teia reads them from what
each agent or provider tells. The first of these that is set counts:

1. the choice of the conversation, beside its model on the page, `--effort` or `effort` of a script;
2. the one saved in Settings (Agents tab) for the model;
3. the one saved there for all the models of its provider (`openrouter/*`), where models are `provider/model`;
4. the one saved there for the agent;
5. `effort = "high"` in the profile (not for conversations with Aranha).

With none, teia sends nothing, and the agent uses its own configuration or the default of the model. When
the model does not have the level, teia uses the closest one below, but never turns reasoning off for that
(the `effort` of a script goes to a command line as it is).
Workers follow the same order, without a conversation of their own. Settings keeps its choices in
`prefs.json`: `{"efforts": {"claude": {"default": "high", "models": {"claude-opus-5-6": "xhigh"}}}}`.

A name that already says the level wins: `gemini-4-neon-high` (agy), `provider/model#high` (opencode),
`provider/model:high` (pi).

Aranha sends `reasoning_effort` to its providers. OpenRouter, Synthetic, DeepSeek, OpenCode Go, Requesty, NanoGPT
and Vercel AI Gateway publish the levels of each model in their catalogs (Synthetic in `reasoning_parameters`,
DeepSeek direct in `effort`, to which teia adds `none`, which turns thinking off, OpenCode Go in
`capabilities.reasoning`, Requesty in `reasoning.supported_efforts`, NanoGPT in `reasoning_efforts` with
`reasoning.default_effort`, and Vercel in the `effort` values of `reasoning_options`). For the others teia
offers `efforts = { "low", "medium", "high" }`, which a
provider file may change. Anthropic's OpenAI-compatible layer ignores `reasoning_effort`, and its thinking is
only a native field of its own that teia cannot set for a level: its provider offers none
(`efforts = {}`), so the page shows no choice of effort for it. A model that refuses the effort gets the
request again without it, with a notice.

The model sees `description` and uses it to choose whom to delegate to. For a new CLI, define
`command`; see `runtime/teia/agents/` for examples.

These profile fields shape how teia uses ACP: `acp = { "bin", "acp" }` is the command that starts the agent over
ACP (without it, the agent does not support ACP); `modes = { read = "plan", edit = "build" }` maps teia's `read`/`edit`
and the page's approval levels (`ask`, `edits`, `commands`, `full`) to the agent's own mode ids;
`no_read_only = true` declares that the agent cannot be kept read-only; and `separates_shell = true` says that it can
allow edits without allowing shell commands, so a chat does not warn that a denied `run_command` cannot be enforced
(an edit delegated over ACP is still treated as able to run commands).
An agent file may also set `quiet`, `idle_timeout`, `subagent_idle_cap` and `cancel_grace` (in
seconds), and `false` disables the corresponding limit. `subagent_idle_cap` defaults to 3600: while a
probed subagent transcript of `agy` or `claude` grows, it counts as output for at most that long
without real parent output; `false` removes the cap.

## Model Selection & Inspection

The model is chosen in this order:
1. `-m` flag
2. The resumed conversation's model (skipped when `TEIA_BASE_URL` is set, or when it can no longer be used)
3. `$TEIA_MODEL`
4. `config.lua`

With no files at all, `TEIA_BASE_URL`, `TEIA_MODEL`, and `TEIA_API_KEY` define a one-off provider. Without `-m`, it
is used instead of the model of `config.lua`, and `TEIA_MODEL` is then required.

Use the CLI inspection commands to check configured items, available models, and quota/usage:

```sh
teia providers
teia agents
teia models <provider>
teia models --agent <agent> [provider]
teia usage [5h|24h|7d|all]
```

## Permission Policy

A policy maps each capability to a decision. It is a JSON object such as
`{"write_project": "deny", "run_command": "deny"}`; capabilities left out are treated as `ask`.

- **Capabilities:** `read_project`, `write_project`, `run_command`, `write_home` (the bot's own
  `@me/` directory), `write_prompt_state` (what reaches later conversations or runs later: memory, skills,
  self-made tools, and the extensions and workflows saved from a chat), `delegate_read`, `delegate_edit`,
  `delegate_command` and `read_outside`.
- **Decisions:** `allow`, `ask` (the person approves each time) and `deny` (refused; tools with a single
  capability are not offered to the model, while multi-capability tools — `delegate`, `run_lua`,
  `manage_agents` and `write_own_file` — stay in the list and fail at run time). `write_prompt_state`
  cannot be `allow` because these writes always ask.
- **Presets:** the four approval levels `ask`, `edits`, `commands` and `full` are presets of the same
  table, and **orchestrator** is a fifth for bots: it reads the project, writes in `@me/docs/`, delegates
  reads freely, asks before edit and command delegations, and denies direct edits, commands and outside
  reads. `GET /api/policy/presets` lists them. No bot has a policy unless one is chosen.
- **Where it is set:** a bot's `policy` (`POST /api/bots/:id`, `null` clears it; the bot panel does this),
  and a `policy` object in a request (stored with the conversation so it persists across restarts). The
  order is request, then conversation, then bot. A bot policy change applies from the next turn (a
  running turn keeps the policy it started with). Widgets do not carry a chat id unless `chat_id` is
  passed, so they follow the bot or request policy. A request that sends both `approval_mode` and
  `policy` is rejected with 400; `approval_mode` alone is still accepted. A stored policy that no longer
  parses refuses the send with an error.
- **Workers:** `workers.approval_mode` in `prefs.json` (Settings → Workers), or `worker_level` in a request,
  gives the workers started from the page a level apart from the conversation's: `ask` (asks before one that
  edits starts), `edits`, `commands` or `full`. Without it they follow the conversation's approval level. Under a
  policy, the level comes from the policy instead: `commands` when both `run_command` and `delegate_command` are
  `allow`, `edits` otherwise. One whose policy denies `write_project` but not `delegate_edit`, such as
  **orchestrator**, always starts workers with `edits`, and its delegations edit when the model names no mode.
  The policy still decides whether a delegation starts
  (`delegate_edit`, `delegate_command`), and `delegate_command = "deny"` keeps commands from the worker too.
  `aranha`, `claude` and `pi` ask on the page, in the middle of the work, for what the level does not cover.
  The others cannot ask: one that would run commands beyond its level needs approval before it starts.
- **Engines:** in chats with an external engine (ACP, CLI or Codex), the policy is translated into the engine's
  own controls: the mode of an ACP agent, the read-only or edit command of a CLI agent, the sandbox and approval
  policy of Codex. The questions an ACP or CLI agent asks are answered by the policy where it says `allow` or
  `deny`. These controls are coarser than the policy; teia warns when a denial of `write_project` or `run_command`
  cannot be enforced.
- **Read delegations:** an agent with no read-only mode cannot be started to read when `write_project`
  is `deny`, because that would let it write; the delegation is refused and names the agent.
