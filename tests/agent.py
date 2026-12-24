#!/usr/bin/env python3
"""Loop do agente e chat contra um servidor falso no formato OpenAI. Uso: agent.py <mico>"""
import http.server, json, os, pty, re, select, signal, subprocess, sys, tempfile, threading, time

MICO = os.path.abspath(sys.argv[1])
T = tempfile.TemporaryDirectory()
P = os.path.realpath(T.name) + "/proj"
os.makedirs(P + "/src"); os.makedirs(P + "/bin")
def put(path, s, mode=0o644):
    with open(path, "w") as f: f.write(s)
    os.chmod(path, mode)
put(P + "/src/a.lua", "um\ndois AGULHA\ntres\n")
put(P + "/.env", "SEGREDO=abc123 AGULHA\n")
put(T.name + "/fora.txt", "conteudo de fora\n")
# Um "opencode" falso: grava o que recebeu e responde no formato real.
put(P + "/bin/opencode", """#!/bin/sh
for a; do p=$a; done
case "$p" in *DORMIR*) echo $$ > "$PIDFILE"; exec sleep 30;; *EDITAR*) echo ok > editado.txt;; esac
echo '{"type":"step_start","sessionID":"s1"}'
echo '{"type":"text","sessionID":"s1","part":{"text":"feito pelo worker"}}'
""", 0o755)

requests, hits = [], {}
def text(s): return {"content": s}
def call(name, args, id="c1", index=0):
    return {"tool_calls": [{"index": index, "id": id, "function": {"name": name, "arguments": args if isinstance(args, str) else json.dumps(args)}}]}

def script(body):
    """Decide a resposta: (status, lista de deltas, finish) a partir da conversa."""
    msgs = body["messages"]
    user = [m["content"] for m in msgs if m["role"] == "user"][-1]
    last = msgs[-1]
    if last["role"] == "tool":
        tail = []
        for m in reversed(msgs):
            if m["role"] != "tool": break
            tail.insert(0, m["content"])
        return 200, [text("RESULTADO<" + "|".join(tail) + ">")], "stop"
    n = hits[user] = hits.get(user, 0) + 1
    if user == "retry" and n < 3: return 503, {"error": {"message": "ocupado"}}, None
    if user == "401": return 401, {"error": {"message": "chave ruim"}}, None
    if user == "cai": return 200, [text("parcial")], None
    if user == "lento": return 200, [text("comecou "), 30, text("fim")], "stop"
    if user == "esc": return 200, [text("a\x1b[31mb\u009bc\u00e7")], "stop"
    if user.startswith("tool "):
        _, name, args = user.split(" ", 2)
        return 200, [call(name, args)], "tool_calls"
    if user == "partido":
        a = '{"path":"src/a.lua","offset":2,"limit":1}'
        ds = [call("read_file", a[:9])] + [{"tool_calls": [{"index": 0, "function": {"arguments": c}}]} for c in a[9:]]
        return 200, ds + [call("list_dir", {}, "c2", 1)], "tool_calls"
    if user == "pensa": return 200, [{"reasoning_content": "hmm"}, call("list_dir", {})], "tool_calls"
    if user == "truncado": return 200, [call("read_file", '{"path":"sr')], "length"
    return 200, [text("eco: "), text(user)], "stop"

class H(http.server.BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def do_GET(self):
        self.send_response(200); self.end_headers(); self.wfile.write(b'{"data":[{"id":"m2"},{"id":"m1"}]}')
    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        requests.append((dict(self.headers), body))
        status, out, finish = script(body)
        self.send_response(status)
        self.end_headers()
        try:
            if status != 200: self.wfile.write(json.dumps(out).encode()); return
            for d in out:
                if isinstance(d, int): time.sleep(d) if d < 5 else stall.wait(d); continue
                self.wfile.write(b"data: " + json.dumps({"choices": [{"delta": d}]}, ensure_ascii=False).encode() + b"\r\n\r\n")
                self.wfile.flush()
            if finish:
                self.wfile.write(b"data: " + json.dumps({"choices": [{"delta": {}, "finish_reason": finish}]}).encode() + b"\n\ndata: [DONE]\n\n")
        except (BrokenPipeError, ConnectionResetError): pass
stall = threading.Event()
srv = http.server.ThreadingHTTPServer(("127.0.0.1", 0), H)
srv.daemon_threads = True
threading.Thread(target=srv.serve_forever, daemon=True).start()

PIDFILE = T.name + "/pid"
env = dict(os.environ, MICO_DB=T.name + "/m.db", MICO_CONFIG_DIR=T.name + "/conf", MICO_MODEL="falso", MICO_API_KEY="k123",
           MICO_BASE_URL=f"http://127.0.0.1:{srv.server_port}/v1/", PATH=P + "/bin:/usr/bin:/bin", PIDFILE=PIDFILE)
env.pop("MICO_DEPTH", None)

def ask(*args, **kw):
    r = subprocess.run([MICO, "ask", *args], cwd=P, env=env, capture_output=True, text=True, stdin=subprocess.DEVNULL, timeout=20)
    return r.returncode, r.stdout, r.stderr
def tool(tool_name, /, **args): return ask("tool " + tool_name + " " + json.dumps(args))[1]
def check(cond, what):
    if not cond: print("FALHOU:", what); sys.exit(1)
def test(fn): fn(); print("ok ", fn.__name__); return fn

@test
def resposta_simples():
    rc, out, _ = ask("oi mundo")
    check(rc == 0 and out == "eco: oi mundo\n", out)
    h, b = requests[-1]
    check(h["Authorization"] == "Bearer k123" and b["stream"] is True and b["model"] == "falso", h)
    check({t["function"]["name"] for t in b["tools"]} == {"read_file", "list_dir", "find_files", "search_text", "delegate", "read_task"}, b["tools"])
@test
def erros_do_provider():
    rc, out, err = ask("401"); check(rc == 1 and "chave ruim" in err and hits["401"] == 1, err)
    rc, out, err = ask("retry"); check(rc == 0 and "eco: retry" in out and hits["retry"] == 3, err)
    rc, out, err = ask("cai"); check(rc == 1 and "caiu no meio" in err and hits["cai"] == 1, err)
@test
def escapes_nao_chegam_ao_terminal():
    check(ask("esc")[1] == "a[31mbcç\n", "escape")
@test
def ferramentas_de_leitura():
    out = ask("partido")[1]
    check("2\tdois AGULHA" in out and "offset=3" in out and "src/" in out and "|" in out, out)
    ids = [m.get("tool_call_id") for m in requests[-1][1]["messages"] if m["role"] == "tool"]
    check(ids == ["c1", "c2"], ids)
    out = tool("search_text", query="agulha", ignore_case=True)
    check("src/a.lua:2:" in out and "abc123" not in out and "1 arquivos com cara de segredo" in out, out)
    check("src/a.lua" in tool("find_files", name="A.LUA"), "find")
@test
def leitura_protegida():
    for p in [".env", "../fora.txt", T.name + "/fora.txt", "/etc/hostname"]:
        check("nao autorizou" in tool("read_file", path=p), p)
    os.symlink(T.name + "/fora.txt", P + "/link")
    check("nao autorizou" in tool("read_file", path="link"), "link")
    os.unlink(P + "/link")
    check("nao autorizou" in ask("--editar", 'tool read_file {"path":".env"}')[1], "--editar nao libera segredo")
@test
def argumentos_invalidos_voltam_ao_modelo():
    check("falta o argumento" in tool("read_file"), "falta")
    check("deve ser string" in tool("read_file", path=3), "tipo")
    check("desconhecida" in tool("nao_existe"), "nome")
    check("JSON valido" in ask("tool read_file {ruim")[1], "json")
    check([m for m in requests[-1][1]["messages"] if m.get("tool_calls")][0]["tool_calls"][0]["function"]["arguments"] == "{}", "saneado")
    check("limite de tokens" in ask("truncado")[1], "truncado")
@test
def delegacao():
    out = tool("delegate", tasks=[{"agent": "opencode", "prompt": "a"}, {"agent": "opencode", "prompt": "b"}])
    check(out.count("feito pelo worker") == 2, out)
    out = tool("delegate", tasks=[{"agent": "opencode", "prompt": "a"}, {"agent": "opencode", "prompt": "EDITAR", "mode": "edit"}])
    check("nao autorizou" in out and not os.path.exists(P + "/editado.txt"), out)
    ask("--editar", 'tool delegate {"tasks":[{"agent":"opencode","prompt":"EDITAR","mode":"edit"}]}')
    check(os.path.exists(P + "/editado.txt"), "--editar"); os.unlink(P + "/editado.txt")
    check("agente desconhecido" in tool("delegate", tasks=[{"agent": "x", "prompt": "a"}]), "agente")

class Term:
    def __init__(self, *args):
        self.pid, self.fd = pty.fork()
        if self.pid == 0:
            os.chdir(P); os.execve(MICO, [MICO, "chat", *args], dict(env, NO_COLOR="1"))
        self.buf = ""
    def until(self, pat, t=8):
        end = time.time() + t
        while not re.search(pat, self.buf):
            left = end - time.time()
            if left <= 0 or not select.select([self.fd], [], [], left)[0]: check(False, f"esperava {pat!r}, veio {self.buf[-600:]!r}")
            try: self.buf += os.read(self.fd, 65536).decode(errors="replace")
            except OSError: check(False, f"terminou antes de {pat!r}: {self.buf[-600:]!r}")
        m = re.search(pat, self.buf); got = self.buf[:m.end()]; self.buf = self.buf[m.end():]
        return got
    def send(self, s): os.write(self.fd, s.encode())
    def close(self):
        end = time.time() + 5
        while time.time() < end:
            try:
                if select.select([self.fd], [], [], 0.05)[0]: os.read(self.fd, 65536)
            except OSError: pass
            pid, st = os.waitpid(self.pid, os.WNOHANG)
            if pid: os.close(self.fd); return os.waitstatus_to_exitcode(st)
        check(False, "chat nao terminou")
PROMPT = r"\n> "

@test
def chat_e_continuacao():
    t = Term(); t.until(PROMPT); t.send("primeira\n"); t.until("eco: primeira"); t.until(PROMPT)
    t.send("segunda\n"); t.until("eco: segunda"); t.until(PROMPT); t.send("\x04"); check(t.close() == 0, "ctrl-d")
    check([m["role"] for m in requests[-1][1]["messages"]] == ["system", "user", "assistant", "user"], "historico")
    t = Term("-c"); t.until("continuando \\(4"); t.until(PROMPT); t.send("terceira\n"); t.until("eco: terceira"); t.until(PROMPT)
    check(len(requests[-1][1]["messages"]) == 6, "retomada")
    t.send("/limpar\n"); t.until(PROMPT); t.send("nova\n"); t.until("eco: nova"); check(len(requests[-1][1]["messages"]) == 2, "limpar")
    t.until(PROMPT); t.send("/sair\n"); check(t.close() == 0, "sair")
@test
def aprovacao_no_terminal():
    edit = 'tool delegate {"tasks":[{"agent":"opencode","prompt":"EDITAR","mode":"edit"}]}\n'
    t = Term(); t.until(PROMPT)
    t.send(edit); t.until(r"EDITAR \[s/N\] "); t.send("\n"); t.until("nao autorizou"); t.until(PROMPT)
    check(not os.path.exists(P + "/editado.txt"), "enter nega")
    t.send(edit); t.until(r"\[s/N\] "); t.send("s\n"); t.until("feito pelo worker"); t.until(PROMPT)
    check(os.path.exists(P + "/editado.txt"), "s aprova"); os.unlink(P + "/editado.txt")
    t.send('tool read_file {"path":".env"}\n'); t.until(r"segredos\)\? \[s/N\] "); t.send("\x03"); t.until("interrompido"); t.until(PROMPT)
    t.send("depois\n"); t.until("eco: depois"); t.until(PROMPT); t.send("/sair\n"); t.close()
@test
def ctrl_c():
    t = Term(); t.until(PROMPT); t.send("lento\n"); t.until("comecou"); t.send("\x03"); t.until("interrompido"); t.until(PROMPT)
    t.send("segue\n"); t.until("eco: segue"); t.until(PROMPT)
    check("comecou [interrompido" in requests[-1][1]["messages"][2]["content"], requests[-1][1]["messages"])
    t.send('tool delegate {"tasks":[{"agent":"opencode","prompt":"DORMIR"}]}\n'); t.until("-> #")
    while not (os.path.exists(PIDFILE) and open(PIDFILE).read().strip()): time.sleep(0.02)
    pid = int(open(PIDFILE).read()); t.send("\x03"); t.until("interrompido"); t.until(PROMPT)
    try: os.kill(pid, 0); check(False, "worker sobreviveu")
    except ProcessLookupError: pass
    t.send("fim\n"); t.until("eco: fim"); t.until(PROMPT)
    ms = requests[-1][1]["messages"]; ids = {c["id"] for m in ms for c in m.get("tool_calls") or []}
    check(ids == {m["tool_call_id"] for m in ms if m["role"] == "tool"}, "historico valido")
    t.send("\x03"); check(t.close() == 130, "ctrl-c no prompt sai")
@test
def queda_no_meio_da_ferramenta():
    os.unlink(PIDFILE)
    t = Term(); t.until(PROMPT); t.send('tool delegate {"tasks":[{"agent":"opencode","prompt":"DORMIR"}]}\n')
    while not (os.path.exists(PIDFILE) and open(PIDFILE).read().strip()): time.sleep(0.02)
    os.kill(t.pid, signal.SIGKILL); os.kill(int(open(PIDFILE).read()), signal.SIGKILL); t.close()
    t = Term("-c"); t.until(PROMPT); t.send("voltei\n"); t.until("eco: voltei"); t.until(PROMPT)
    check("interrompido antes" in requests[-1][1]["messages"][3]["content"], requests[-1][1]["messages"])
    t.send("/sair\n"); t.close()

@test
def configuracao_modular():
    global env
    old, c = env, T.name + "/conf"
    env = {k: v for k, v in env.items() if k not in ("MICO_BASE_URL", "MICO_MODEL", "MICO_API_KEY")}
    def run(*a):
        r = subprocess.run([MICO, *a], cwd=P, env=env, capture_output=True, text=True, stdin=subprocess.DEVNULL, timeout=20)
        return r.returncode, r.stdout + r.stderr
    rc, out = run("ask", "oi"); check(rc == 1 and "escolha um modelo" in out and "traceback" not in out, out)
    os.makedirs(c + "/providers"); os.makedirs(c + "/agents")
    url = f"http://127.0.0.1:{srv.server_port}/v1"
    put(c + "/config.lua", 'return { model = "um/org/modelo-a" }')
    put(c + "/providers/um.lua", f'return {{ base_url = "{url}", api_key_env = "CHAVE_UM", headers = {{ ["X-Teste"] = "1" }} }}')
    put(c + "/providers/dois.lua", 'return { base = "um", api_key_env = "CHAVE_DOIS", model = "padrao", extra = { temperature = 0.5 } }')
    rc, out = run("ask", "oi"); check(rc == 1 and "CHAVE_UM" in out, out)
    env.update(CHAVE_UM="k1", CHAVE_DOIS="k2")
    rc, out = run("ask", "oi"); h, b = requests[-1]
    check(rc == 0 and b["model"] == "org/modelo-a" and h["Authorization"] == "Bearer k1" and h["X-Teste"] == "1", (out, h))
    run("ask", "-m", "dois", "oi"); h, b = requests[-1]
    check(b["model"] == "padrao" and h["Authorization"] == "Bearer k2" and b["temperature"] == 0.5, (h, b))
    check("provider desconhecido: x" in run("ask", "-m", "x/y", "oi")[1], "provider")
    rc, out = run("providers"); check(re.search(r"dois +pronto", out) and "ollama" in out and "k1" not in out, out)
    rc, out = run("models", "um"); check(rc == 0 and out == "um/m1\num/m2\n", out)

    put(c + "/agents/rapido.lua", 'return { base = "opencode", model = "glm", description = "o rapido" }')
    put(c + "/agents/eco.lua", 'return { bin = "sh", command = function(o) return { argv = { "echo", o.prompt, o.model or "-" } } end }')
    put(c + "/agents/codex.lua", "return { enabled = false }")
    rc, out = run("agents"); check("rapido" in out and "[glm]" in out and "eco" in out and "codex" not in out, out)
    rc, out = run("ask", 'tool delegate {"tasks":[{"agent":"eco","prompt":"aqui"},{"agent":"rapido","prompt":"x"}]}')
    check("aqui -" in out and "feito pelo worker" in out, out)
    check("- rapido: o rapido" in requests[-1][1]["messages"][0]["content"], "prompt de sistema")
    put(c + "/agents/ruim.lua", "return {"); rc, out = run("ask", "oi"); check(rc == 2 and "agents/ruim.lua" in out, out)
    check(run("tasks")[0] == 0, "tasks nao depende da configuracao")
    put(c + "/agents/ruim.lua", 'return { base = "ruim2" }'); check("base desconhecida" in run("agents")[1], "base")
    put(c + "/agents/ruim.lua", 'return { base = "ruim2" }'); put(c + "/agents/ruim2.lua", 'return { base = "ruim" }')
    check("circular" in run("agents")[1], "ciclo"); os.unlink(c + "/agents/ruim.lua"); os.unlink(c + "/agents/ruim2.lua")

    t = Term(); t.until("um/org/modelo-a"); t.until(PROMPT); t.send("pensa\n"); t.until("RESULTADO"); t.until(PROMPT)
    check(any(m.get("reasoning_content") == "hmm" for m in requests[-1][1]["messages"]), "raciocinio volta ao mesmo provider")
    t.send("/modelo nada/x\n"); t.until("provider desconhecido"); t.until("modelo: um/"); t.until(PROMPT)
    t.send("/modelo dois/outro\n"); t.until("modelo: dois/outro"); t.until(PROMPT); t.send("oi\n"); t.until("eco: oi"); t.until(PROMPT)
    h, b = requests[-1]; check(b["model"] == "outro" and h["Authorization"] == "Bearer k2", b["model"])
    check(not any("reasoning_content" in m or "mico_provider" in m for m in b["messages"]), "raciocinio nao vaza")
    t.send("/sair\n"); t.close()
    t = Term("-c"); t.until("dois/outro"); t.until(PROMPT); t.send("/sair\n"); t.close()
    env = old

stall.set()
print("agente ok")
