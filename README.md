# mico

Orquestrador de agentes: um núcleo pequeno em C (event loop, processos, HTTP, limites, SQLite)
e toda a lógica em Lua (LuaJIT). O mico lê e investiga o projeto por conta própria, e delega a outros
agentes o que exige editar ou rodar comandos.

## Build

Precisa só de CMake, `make` e um compilador C. As dependências estão em
[third_party/](third_party/README.md) e são ligadas estaticamente.

```sh
cmake -S . -B build
cmake --build build --target mico -j
ctest --test-dir build --output-on-failure
```

O binário `build/mico` leva o runtime Lua embutido e depende apenas da libc. Ele exige uma
glibc igual ou mais nova que a da máquina de build: para distribuir, compile em uma distro antiga.

## Chat

```sh
mico chat                                # conversa; -c continua a última deste diretório
mico chat -m openrouter/vendor/modelo    # escolhe provider e modelo
mico ask "..."                           # uma pergunta só; --editar aprova as edições delegadas
```

No chat, `/modelo provider/modelo` troca no meio da conversa, sem perder o histórico.

| Ferramenta | O que faz |
|---|---|
| `read_file`, `list_dir`, `find_files`, `search_text` | Leitura direta pelo mico |
| `delegate` | Até 8 tarefas em paralelo para claude, opencode ou codex |
| `read_task` | Resposta completa de uma tarefa anterior |

O chat pede sua aprovação antes de delegar uma edição, ler fora do projeto ou ler um arquivo com cara
de segredo (`.env`, chaves, credenciais). Sem terminal, a resposta é não. Isso vale para as
ferramentas do mico; um agente delegado segue as regras da própria CLI. O que o mico lê é enviado ao
provider configurado.

Ctrl-C interrompe o turno e os workers dele. Ainda não há compactação: quando a conversa passar da
janela do modelo, use `/limpar`.

## Configuração

Fica em `~/.config/mico` (ou `$MICO_CONFIG_DIR`), com um arquivo por provider e por agente:

```
config.lua            return { model = "ollama/qwen3:8b", max_parallel = 4 }
providers/<nome>.lua
agents/<nome>.lua
```

Um arquivo com o nome de um item embutido troca só os campos informados. Com `base`, ele parte de
outro item e cria um novo. `enabled = false` esconde o item.

**Providers.** Qualquer serviço no formato Chat Completions da OpenAI que aceite ferramentas. Já vêm
prontos `ollama`, `openai`, `openrouter`, `deepseek`, `groq` e `gemini`; basta definir a variável da chave.

```lua
-- providers/trabalho.lua  ->  use como trabalho/<modelo>
return {
  base_url = "https://llm.exemplo.com/v1",
  api_key_env = "TRABALHO_API_KEY",    -- nome da variável; a chave não fica no arquivo
  model = "modelo-padrao",             -- opcional: permite usar só "trabalho"
  headers = { ["X-Time"] = "infra" },  -- opcional
  extra = { temperature = 0.2 },       -- opcional: campos adicionais do corpo
}
```

**Agentes.** `claude`, `opencode` e `codex` vêm prontos. Os campos que não são do perfil (`bin`,
`description`, `command`, `on_line`) viram padrões do `mico.spawn`.

```lua
-- agents/opencode.lua: muda os padrões do embutido
return { model = "provedor/modelo", timeout = 900 }

-- agents/revisor.lua: segundo agente sobre a mesma CLI
return { base = "claude", model = "opus", description = "revisão cuidadosa de código" }
```

A `description` aparece para o modelo e o ajuda a escolher a quem delegar. Para uma CLI nova, defina
`command`; os exemplos são os de `runtime/mico/agents/`.

`mico providers`, `mico agents` e `mico models <provider>` mostram o que está disponível.

O modelo é escolhido nesta ordem: `-m`, o da conversa retomada, `$MICO_MODEL`, `config.lua`. Sem
arquivo nenhum, `MICO_BASE_URL`, `MICO_MODEL` e `MICO_API_KEY` definem um provider avulso.

## Scripts

```lua
local a = mico.spawn("claude",   { prompt = "Onde fica o parser?", cwd = repo })
local b = mico.spawn("opencode", { prompt = "Liste os testes",     cwd = repo })
for _, r in ipairs(mico.wait_all({ a, b })) do print(r.agent, r.status, r.text or r.error) end
```

```sh
mico script.lua args...   # roda um script
mico tasks                # últimas tarefas
mico show 12              # uma tarefa e a resposta
mico events 12            # saída bruta do agente
```

### API

| Função | O que faz |
|---|---|
| `mico.spawn(agente, opts)` | Inicia (ou enfileira) um worker |
| `w:wait([s])`, `w:cancel()` | Resultado, ou `nil, "timeout"`; cancela |
| `mico.wait_all(ws, {timeout=})`, `mico.wait_any(...)` | Espera todos / o primeiro |
| `mico.go(fn, ...)`, `mico.sleep(s)` | Tarefas Lua concorrentes |
| `mico.exec(argv, opts)` | Comando comum: git, testes... |
| `mico.agent.register(nome, perfil)` | Novo agente; veja `runtime/mico/agents/` |
| `mico.tool.register(t)` | Nova ferramenta para o agente; veja `runtime/mico/tools_fs.lua` |
| `mico.set_parallel(n)` | Workers simultâneos (padrão 4) |
| `mico.json.encode/decode` | JSON |

`opts`: `prompt`, `cwd`, `mode`, `model`, `session` (continua uma sessão), `timeout` (1800 s),
`idle_timeout` (600 s sem saída), `max_cost_usd` (só claude), `on_line`.

Resultado: `ok`, `status` (`succeeded`, `failed`, `timeout`, `idle_timeout`, `output_limit`,
`cancelled`), `text`, `error`, `session_id`, `cost_usd`, `usage`, `duration`.

### Permissões

`mode = "read"` é o padrão e usa a restrição de cada CLI: ferramentas só de leitura no claude,
agente `plan` no opencode e sandbox `read-only` no codex. `mode = "edit"` libera edição; no
opencode isso é `--auto`, que aprova tudo o que a sua configuração não negar. O mico repassa
essas opções, mas ainda não isola os workers por conta própria.

### Garantias do núcleo

- Cada worker roda no próprio grupo de processos; timeout, cancelamento, Ctrl-C e fim do script
  encerram o grupo inteiro (SIGTERM e, 2 s depois, SIGKILL).
- No máximo 64 processos, 64 MB de saída por processo e 3 níveis de mico dentro de mico.
- Prompts, conversas, respostas e saída bruta ficam em `~/.local/state/mico/mico.db` (ou `$MICO_DB`), em
  texto puro. Tarefas de um mico que morreu aparecem como `interrupted`.

Limitações: um laço infinito no seu script Lua não responde a Ctrl-C (use Ctrl-\), e um
`kill -9` no mico deixa os workers em andamento rodando.

## Desenvolvimento

`MICO_RUNTIME=$PWD/runtime build/mico ...` usa os arquivos Lua do disco, sem recompilar.
`-DMICO_SANITIZE=ON` liga ASan e UBSan.
