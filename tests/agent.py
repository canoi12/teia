#!/usr/bin/env python3
"""Agent loop and chat against a fake OpenAI-format server. Usage: agent.py <teia>"""
import fcntl, http.server, json, math, os, pty, re, select, shutil, signal, struct, subprocess, sys, tempfile, termios, threading, time

TEIA = os.path.abspath(sys.argv[1])
T = tempfile.TemporaryDirectory()
P = os.path.realpath(T.name) + "/proj"
os.makedirs(P + "/src"); os.makedirs(P + "/bin")
def put(path, s, mode=0o644):
    with open(path, "w") as f: f.write(s)
    os.chmod(path, mode)
put(P + "/src/a.lua", "one\ntwo NEEDLE\nthree\n")
put(P + "/.env", "SECRET=abc123 NEEDLE\n")
put(T.name + "/outside.txt", "outside content\n")
# A fake "opencode" that answers in the real format.
put(P + "/bin/opencode", """#!/bin/sh
if [ "$1" = "models" ]; then
  printf 'anthropic/claude-test\\nclinepass/glm-test\\n'
  exit 0
fi
for a; do p=$a; done
case "$p" in *SLEEP*) echo $$ > "$PIDFILE"; exec sleep 30;; *EDIT*) echo ok > edited.txt;; esac
echo '{"type":"step_start","sessionID":"s1"}'
echo '{"type":"text","sessionID":"s1","part":{"text":"done by the worker"}}'
""", 0o755)

requests, gets, hits, props = [], [], {}, {} # props: what /props says, when set
def text(s): return {"content": s}
def call(name, args, id="c1", index=0):
    return {"tool_calls": [{"index": index, "id": id, "function": {"name": name, "arguments": args if isinstance(args, str) else json.dumps(args)}}]}

def reasoning_script(body):
    """Models named after how they treat reasoning. A tool call first, then an answer."""
    msgs, model = body["messages"], body["model"]
    earlier = [m for m in msgs if m["role"] == "assistant"]
    def held(m): return [k for k in ("reasoning_content", "reasoning", "reasoning_details") if k in m]
    if model == "needs" and "tools" in body and any("reasoning_content" not in m for m in earlier):
        return 400, {"error": {"message": "The reasoning_content in the thinking mode must be passed back to the API"}}, None
    if model == "picky" and any(held(m) for m in earlier):
        return 400, {"error": {"message": "property 'reasoning_content' is unsupported"}}, None
    if model == "effortless" and "reasoning_effort" in body:
        return 400, {"error": {"message": "Unsupported parameter: 'reasoning_effort'"}}, None
    if model == "hopeless": return 400, {"error": {"message": "reasoning content is required"}}, None
    if model == "rr":
        def detail(**kw): return {"reasoning_details": [dict(kw, index=0, type="reasoning.text")]}
        think = [dict(detail(text="hm", id="r1", signature=None), reasoning="hm"),
                 dict(detail(text="m", signature="sig"), reasoning="m", reasoning_content="")]
    elif model == "both": think = [{"reasoning_content": "hmm", "reasoning": "hmm"}]
    elif model == "quiet": think = []
    else: think = [{"reasoning_content": "hm"}, {"reasoning_content": "m"}]
    if msgs[-1]["role"] == "user" and msgs[-1]["content"] == "think":
        return 200, think + [call("list_dir", {})], "tool_calls"
    return 200, think + [text("done")], "stop"

def script(body):
    """Picks the answer, (status, list of deltas, finish), from the conversation."""
    msgs = body["messages"]
    user = [m["content"] for m in msgs if m["role"] == "user"][-1]
    last = msgs[-1]
    if last["role"] == "tool":
        tail = []
        for m in reversed(msgs):
            if m["role"] != "tool": break
            tail.insert(0, m["content"])
        return 200, [text("RESULT<" + "|".join(tail) + ">")], "stop"
    n = hits[user] = hits.get(user, 0) + 1
    if user == "retry" and n < 3: return 503, {"error": {"message": "busy"}}, None
    if user == "401": return 401, {"error": {"message": "bad key"}}, None
    if user == "overflow": return 400, {"error": {"message": "the request exceeds the available context size"}}, None
    if "overflow" in user and user.startswith("echo: "): return 200, [text("fits now")], "stop"
    if user == "drop": return 200, [text("partial")], None
    if user == "slow": return 200, [text("started "), 30, text("end")], "stop"
    if user == "esc": return 200, [text("a\x1b[31mb\u009bc\u00e7")], "stop"
    if user.startswith("tool "):
        _, name, args = user.split(" ", 2)
        return 200, [call(name, args)], "tool_calls"
    if user.startswith("cancel_sleep "):
        next_id = int(user.split(" ", 1)[1])
        return 200, [
            call("delegate", {"tasks": [{"agent": "opencode", "prompt": "SLEEP"}]}, "c1", 0),
            call("cancel_task", {"id": next_id, "reason": "stop now"}, "c2", 1),
        ], "tool_calls"
    if user.startswith("delete_sleep "):
        next_id = int(user.split(" ", 1)[1])
        return 200, [
            call("delegate", {"tasks": [{"agent": "opencode", "prompt": "SLEEP"}]}, "c1", 0),
            call("delete_task", {"id": next_id}, "c2", 1),
            call("cancel_task", {"id": next_id, "reason": "cleanup"}, "c3", 2),
        ], "tool_calls"
    if user == "split":
        a = '{"path":"src/a.lua","offset":2,"limit":1}'
        ds = [call("read_file", a[:9])] + [{"tool_calls": [{"index": 0, "function": {"arguments": c}}]} for c in a[9:]]
        return 200, ds + [call("list_dir", {}, "c2", 1)], "tool_calls"
    if user == "think": return 200, [{"reasoning_content": "hmm"}, call("list_dir", {})], "tool_calls"
    if user == "truncated": return 200, [call("read_file", '{"path":"sr')], "length"
    return 200, [text("echo: "), text(user)], "stop"

class H(http.server.BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def do_GET(self):
        gets.append((self.path, dict(self.headers)))
        if self.path == "/props" and props:
            self.send_response(200); self.end_headers()
            self.wfile.write(json.dumps({"default_generation_settings": props}).encode()); return
        if self.path not in ("/v1/models", "/list"): # the context probes of a local server
            self.send_response(404); self.end_headers(); return
        self.send_response(200); self.end_headers()
        self.wfile.write(b'{"data":[{"id":"m2"},{"id":"m1"}],"plan":[{"id":"plan/b"},{"id":"plan/a"},{"name":"no id"}],"none":[]}')
    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        requests.append((dict(self.headers), body))
        remote = body["model"] in ("rc", "rr", "both", "quiet", "needs", "picky", "hopeless", "effortless")
        status, out, finish = (reasoning_script if remote else script)(body)
        self.send_response(status)
        self.end_headers()
        try:
            if status != 200: self.wfile.write(json.dumps(out).encode()); return
            for d in out:
                if isinstance(d, int): time.sleep(d) if d < 5 else stall.wait(d); continue
                self.wfile.write(b"data: " + json.dumps({"choices": [{"delta": d}]}, ensure_ascii=False).encode() + b"\r\n\r\n")
                self.wfile.flush()
            if finish:
                usage = {"prompt_tokens": 1000, "completion_tokens": 50, "prompt_cache_hit_tokens": 800,
                         "prompt_cache_miss_tokens": 200, "completion_tokens_details": {"reasoning_tokens": 10}}
                if body["model"] == "costed":
                    usage["cost"] = 0.0075 if body["messages"][-1]["role"] == "tool" else 0.0125
                elif body["model"] == "costed-zero":
                    usage["cost"] = 0
                self.wfile.write(b"data: " + json.dumps({"choices": [{"delta": {}, "finish_reason": finish}], "usage": usage}).encode() + b"\n\ndata: [DONE]\n\n")
        except (BrokenPipeError, ConnectionResetError): pass
stall = threading.Event()
srv = http.server.ThreadingHTTPServer(("127.0.0.1", 0), H)
srv.daemon_threads = True
threading.Thread(target=srv.serve_forever, daemon=True).start()

PIDFILE = T.name + "/pid"
env = dict(os.environ, TEIA_DB=T.name + "/m.db", TEIA_CONFIG_DIR=T.name + "/conf", TEIA_MODEL="fake", TEIA_API_KEY="k123",
           TEIA_BASE_URL=f"http://127.0.0.1:{srv.server_port}/v1/", PATH=P + "/bin:/usr/bin:/bin", PIDFILE=PIDFILE)
for k in ("TEIA_DEPTH", "MICO_DEPTH", "MICO_DB", "MICO_CONFIG_DIR", "MICO_MODEL", "MICO_API_KEY", "MICO_BASE_URL"):
    env.pop(k, None)

def ask(*args, **kw):
    r = subprocess.run([TEIA, "ask", *args], cwd=P, env=env, capture_output=True, text=True, stdin=subprocess.DEVNULL, timeout=20)
    return r.returncode, r.stdout, r.stderr
def tool(tool_name, /, **args): return ask("tool " + tool_name + " " + json.dumps(args))[1]
def check(cond, what):
    if not cond: print("FALHOU:", what); sys.exit(1)
def test(fn): fn(); print("ok ", fn.__name__); return fn

@test
def simple_answer():
    rc, out, _ = ask("hi world")
    check(rc == 0 and out == "echo: hi world\n", out)
    h, b = requests[-1]
    check(h["Authorization"] == "Bearer k123" and b["stream"] is True and b["model"] == "fake", h)
    check({t["function"]["name"] for t in b["tools"]} == {"read_file", "read_pdf", "list_dir", "find_files", "search_text", "outline_file", "search_knowledge", "edit_file", "write_file", "run_command", "delegate", "read_task", "list_tasks", "cancel_task", "delete_task", "manage_agents", "list_models", "run_lua", "save_tool"}, b["tools"])
    sys = b["messages"][0]["content"]
    check("@skills/orchestration/SKILL.md" in sys, sys)

@test
def ask_read_only():
    # --read-only and --edit together are refused.
    rc, out, err = ask("--read-only", "--edit", "hi")
    check(rc != 0 and "cannot be used together" in (out + err), (rc, out, err))

    # --read-only --json sends only the 6 search tools and ROLES.reader system prompt.
    rc, out, err = ask("--read-only", "--json", "hi read only")
    check(rc == 0, (rc, out, err))
    events = [json.loads(l) for l in out.splitlines() if l.strip()]
    init_ev = next(e for e in events if e.get("type") == "init")
    sid = init_ev["session_id"]
    b = requests[-1][1]
    tool_names = {t["function"]["name"] for t in b["tools"]}
    check(tool_names == {"read_file", "read_pdf", "list_dir", "find_files", "search_text", "outline_file", "search_knowledge"}, tool_names)
    sys_msg = b["messages"][0]["content"]
    check("Your role in this conversation is reader:" in sys_msg, sys_msg)
    check("You can make direct edits" not in sys_msg and "run_command" not in sys_msg, sys_msg)
    # The skill of a group this conversation dropped is not in the prompt.
    check("@skills/pdf/SKILL.md" in sys_msg and "@skills/orchestration/SKILL.md" not in sys_msg, sys_msg)

    # Invented run_command / edit_file come back as "policy denies ..." with no approval event.
    for tool_name, args in [("run_command", {"command": "echo nope"}), ("edit_file", {"path": "src/a.lua", "old_text": "one", "new_text": "ONE"})]:
        rc, out, err = ask("--read-only", "--json", f"tool {tool_name} {json.dumps(args)}")
        check(rc == 0, (rc, out, err))
        evs = [json.loads(l) for l in out.splitlines() if l.strip()]
        check(not any(e.get("type") == "approval" for e in evs), evs)
        res = evs[-1]["text"]
        check("policy denies " in res, res)

    # Plain (non --json) --read-only also attaches the policy.
    rc, out, err = ask("--read-only", 'tool run_command {"command":"echo nope"}')
    check(rc == 0 and "policy denies run_command" in out, (rc, out, err))

    # Reading outside the project still asks (refused without --approvals, asked with --approvals).
    rc, out, err = ask("--read-only", "--json", 'tool read_file {"path":"../outside.txt"}')
    check(rc == 0, (rc, out, err))
    res = json.loads(out.splitlines()[-1])["text"]
    check("did not authorize" in res and "outside content" not in res, res)

    p = subprocess.Popen([TEIA, "ask", "--read-only", "--json", "--approvals"],
                         cwd=P, env=env, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
    p.stdin.write(json.dumps({"prompt": 'tool read_file {"path":"../outside.txt"}'}) + "\n")
    p.stdin.flush()
    seen_approval = None
    for line in p.stdout:
        ev = json.loads(line)
        if ev.get("type") == "approval":
            seen_approval = ev
            p.stdin.write(json.dumps({"id": ev["id"], "allow": False}) + "\n")
            p.stdin.flush()
        elif ev.get("type") == "result":
            break
    p.stdin.close()
    p.wait(timeout=10)
    check(seen_approval is not None and seen_approval.get("kind") == "read", seen_approval)

    # Continuing a --read-only session with --edit --session <id> restores the edit tools.
    rc, out, err = ask("--edit", "--json", "--session", sid, "continue with edits")
    check(rc == 0, (rc, out, err))
    b_cont = requests[-1][1]
    cont_tools = {t["function"]["name"] for t in b_cont["tools"]}
    check({"edit_file", "write_file", "run_command"} <= cont_tools, cont_tools)

@test
def ask_edit_and_commands():
    # --edit --json sends exact { "search", "code" } tools (10 tools) and coder role, omits orchestration/meta.
    rc, out, err = ask("--edit", "--json", "hi edit")
    check(rc == 0, (rc, out, err))
    b = requests[-1][1]
    tool_names = {t["function"]["name"] for t in b["tools"]}
    expected_search_code = {
        "read_file", "read_pdf", "list_dir", "find_files", "search_text", "outline_file", "search_knowledge",
        "edit_file", "write_file", "run_command",
    }
    check(tool_names == expected_search_code and len(b["tools"]) == 10, (len(b["tools"]), tool_names))
    sys_msg = b["messages"][0]["content"]
    check("Your role in this conversation is coder:" in sys_msg, sys_msg)
    check("Linux /bin/sh" in sys_msg or "macOS /bin/sh" in sys_msg or "Windows cmd.exe" in sys_msg, sys_msg)
    for omitted in ("Available agents:", "@skills/orchestration/SKILL.md", "run_lua", "offer to keep it as a tool with save_tool"):
        check(omitted not in sys_msg, (omitted, sys_msg))

    # --edit auto-approves edit_file, but still denies run_command without --commands/--approvals.
    put(P + "/src/edit_tmp.txt", "before\n")
    rc, out, err = ask("--edit", "--json", 'tool edit_file {"path":"src/edit_tmp.txt","old_text":"before","new_text":"after"}')
    check(rc == 0, (rc, out, err))
    res_edit = json.loads(out.splitlines()[-1])["text"]
    check("RESULT<" in res_edit and "did not authorize" not in res_edit, res_edit)
    with open(P + "/src/edit_tmp.txt") as f:
        check(f.read() == "after\n", "edit_tmp.txt not updated")

    rc, out, err = ask("--edit", "--json", 'tool run_command {"command":"echo blocked"}')
    check(rc == 0, (rc, out, err))
    res_cmd = json.loads(out.splitlines()[-1])["text"]
    check("did not authorize" in res_cmd, res_cmd)

    # --commands conflicts with --read-only.
    rc, out, err = ask("--read-only", "--commands", "hi")
    check(rc != 0 and "cannot be used together" in (out + err), (rc, out, err))

    # --commands --json uses { "search", "code" }, ROLES.coder, and auto-approves both edit_file and run_command.
    rc, out, err = ask("--commands", "--json", 'tool edit_file {"path":"src/edit_tmp.txt","old_text":"after","new_text":"again"}')
    check(rc == 0, (rc, out, err))
    b_cmd = requests[-1][1]
    check({t["function"]["name"] for t in b_cmd["tools"]} == expected_search_code, b_cmd["tools"])
    check("Your role in this conversation is coder:" in b_cmd["messages"][0]["content"], b_cmd["messages"][0]["content"])
    res_cmd_edit = json.loads(out.splitlines()[-1])["text"]
    check("RESULT<" in res_cmd_edit and "did not authorize" not in res_cmd_edit, res_cmd_edit)

    rc, out, err = ask("--commands", "--json", 'tool run_command {"command":"echo cmd_ok"}')
    check(rc == 0, (rc, out, err))
    res_cmd_run = json.loads(out.splitlines()[-1])["text"]
    check("cmd_ok" in res_cmd_run and "did not authorize" not in res_cmd_run, res_cmd_run)
    os.remove(P + "/src/edit_tmp.txt")

    # --groups basic --edit --json sends only the 6 basic tools and ROLES.coder.
    rc, out, err = ask("--groups", "basic", "--edit", "--json", "hi basic")
    check(rc == 0, (rc, out, err))
    b_basic = requests[-1][1]
    basic_names = {t["function"]["name"] for t in b_basic["tools"]}
    check(basic_names == {"read_file", "search_text", "find_files", "edit_file", "write_file", "run_command"} and len(b_basic["tools"]) == 6,
          (len(b_basic["tools"]), basic_names))
    check("Your role in this conversation is coder:" in b_basic["messages"][0]["content"], b_basic["messages"][0]["content"])
@test
def provider_errors():
    rc, out, err = ask("401"); check(rc == 1 and "bad key" in err and hits["401"] == 1, err)
    rc, out, err = ask("retry"); check(rc == 0 and "echo: retry" in out and hits["retry"] == 3, err)
    hits["retry"] = 0
    rc, out, err = ask("--json", "retry")
    events = [json.loads(l) for l in out.splitlines() if l.strip()]
    retries = [e for e in events if e.get("type") == "retry"]
    check(rc == 0 and hits["retry"] == 3 and len(retries) == 2, (rc, hits.get("retry"), events, err))
    check(all(isinstance(e.get("wait"), (int, float)) and math.isfinite(e["wait"]) and e["wait"] >= 0 and "503" in e.get("error", "") for e in retries), retries)
    check(events[-1].get("type") == "result" and events[-1].get("ok") is True and "echo: retry" in events[-1].get("text", ""), events[-1])
    rc, out, err = ask("drop"); check(rc == 1 and "dropped mid-response" in err and hits["drop"] == 1, err)
reasoning_env = dict(env, TEIA_CONFIG_DIR=T.name + "/reasoning", no_proxy="0.0.0.0,127.0.0.1", NO_PROXY="0.0.0.0,127.0.0.1")
def talk(model, prompt, session=None, *more):
    """One turn kept as a conversation: (session, the requests it made, stdout)."""
    n = len(requests)
    args = ["--json", "-m", model, *more, *(["--session", session] if session else []), prompt]
    out = subprocess.run([TEIA, "ask", *args], cwd=P, env=reasoning_env, capture_output=True, text=True, stdin=subprocess.DEVNULL, timeout=20).stdout
    result = json.loads(out.splitlines()[-1])
    return result.get("session_id"), [b for _, b in requests[n:]], out
def reasons(body):
    return [{k: m[k] for k in m if k.startswith("reasoning")} for m in body["messages"] if m["role"] == "assistant"]

os.makedirs(T.name + "/reasoning/providers")
# 0.0.0.0 reaches the fake server and does not count as a local one.
put(T.name + "/reasoning/providers/far.lua", 'return { base_url = "http://0.0.0.0:%d/v1" }' % srv.server_port)
put(T.name + "/reasoning/providers/near.lua", 'return { base_url = "http://127.0.0.1:%d/v1" }' % srv.server_port)

@test
def reasoning_goes_back_as_it_came():
    for model, want in [("rc", {"reasoning_content": "hmm"}), ("both", {"reasoning_content": "hmm"}),
                        ("rr", {"reasoning": "hmm", "reasoning_details": [
                            {"index": 0, "type": "reasoning.text", "text": "hmm", "id": "r1", "signature": "sig"}]})]:
        chat, sent, out = talk("far/" + model, "think")
        check(reasons(sent[1]) == [want], (model, reasons(sent[1])))
        check("hmm" not in out, out)
        _, sent, _ = talk("far/" + model, "again", chat)
        check(reasons(sent[0]) == [want, want], (model, reasons(sent[0])))
    # A local server gets the reasoning of tool calls only.
    for model, field in [("rc", "reasoning_content"), ("rr", "reasoning")]:
        chat, sent, _ = talk("near/" + model, "think")
        _, sent, _ = talk("near/" + model, "again", chat)
        check([r.get(field) for r in reasons(sent[0])] == ["hmm", None], (model, reasons(sent[0])))

@test
def refused_reasoning_is_repaired():
    chat, sent, _ = talk("far/quiet", "think")
    _, sent, out = talk("far/needs", "again", chat)
    check(len(sent) == 2 and '"ok":true' in out, out)
    check(reasons(sent[0]) == [{}, {}], reasons(sent[0]))
    check(all(r["reasoning_content"] for r in reasons(sent[1])), reasons(sent[1]))
    _, sent, _ = talk("far/quiet", "once more", chat)
    check(len(sent) == 1 and reasons(sent[0])[:2] == [{}, {}], "the history is untouched")

    chat, _, _ = talk("far/rc", "think")
    _, sent, out = talk("far/picky", "again", chat)
    check(len(sent) == 2 and '"ok":true' in out and reasons(sent[1]) == [{}, {}], (out, sent))

    # Once, and no more.
    _, sent, out = talk("far/hopeless", "think")
    check(len(sent) == 2 and "reasoning content is required" in out, (len(sent), out))

@test
def effort_of_the_terminal():
    def sent(model, *more): return [b.get("reasoning_effort") for b in talk(model, "hi", None, *more)[1]]
    check(sent("far/rc") == [None], "nothing chosen")
    check(sent("far/rc", "--effort", "low") == ["low"], "chosen")
    check(sent("far/effortless", "--effort", "low") == ["low", None], "refused by the provider")
    out = subprocess.run([TEIA, "ask", "--effort", 'a" b', "hi"], cwd=P, env=env, capture_output=True, text=True, stdin=subprocess.DEVNULL, timeout=20)
    check(out.returncode != 0 and "invalid effort" in out.stderr, out.stderr)

@test
def escapes_do_not_reach_the_terminal():
    check(ask("esc")[1] == "a[31mbcç\n", "escape")
@test
def read_tools():
    out = ask("split")[1]
    check("2\ttwo NEEDLE" in out and "offset=3" in out and "src/" in out and "|" in out, out)
    ids = [m.get("tool_call_id") for m in requests[-1][1]["messages"] if m["role"] == "tool"]
    check(ids == ["c1", "c2"], ids)
    out = tool("search_text", query="needle", ignore_case=True)
    check("src/a.lua:2:" in out and "abc123" not in out and "1 files that look secret" in out, out)
    check("src/a.lua" in tool("find_files", name="A.LUA"), "find")
@test
def protected_reads():
    for p in [".env", "../outside.txt", T.name + "/outside.txt", "/etc/hosts"]:
        check("did not authorize" in tool("read_file", path=p), p)
    os.symlink(T.name + "/outside.txt", P + "/link")
    check("did not authorize" in tool("read_file", path="link"), "link")
    os.unlink(P + "/link")
    check("did not authorize" in ask("--edit", 'tool read_file {"path":".env"}')[1], "--edit does not unlock secrets")
@test
def invalid_arguments_go_back_to_the_model():
    check("missing required argument" in tool("read_file"), "missing")
    check("must be of type string" in tool("read_file", path=3), "type")
    check("unknown tool" in tool("does_not_exist"), "name")
    check("valid JSON" in ask("tool read_file {bad")[1], "json")
    check([m for m in requests[-1][1]["messages"] if m.get("tool_calls")][0]["tool_calls"][0]["function"]["arguments"] == "{}", "sanitized")
    check("token limit" in ask("truncated")[1], "truncated")
@test
def delegation():
    out = tool("delegate", tasks=[{"agent": "opencode", "prompt": "a"}, {"agent": "opencode", "prompt": "b"}])
    check(out.count("done by the worker") == 2, out)
    out = tool("delegate", tasks=[{"agent": "opencode", "prompt": "a"}, {"agent": "opencode", "prompt": "EDIT", "mode": "edit"}])
    check("did not authorize" in out and not os.path.exists(P + "/edited.txt"), out)
    out = ask("--edit", "--groups", "all", 'tool delegate {"tasks":[{"agent":"opencode","prompt":"EDIT","mode":"edit"}]}')[1]
    check("did not authorize" in out and not os.path.exists(P + "/edited.txt"), "--edit does not unlock non-separating edit delegation")
    check("unknown agent" in tool("delegate", tasks=[{"agent": "x", "prompt": "a"}]), "agent")

if sys.platform == "linux":
    @test
    def run_lua_from_the_conversation():
        out = tool("run_lua", code='local r = teia.spawn("opencode", { prompt = "x" }):wait(); print(r.text); return #teia.find("a.lua")')
        check("done by the worker" in out and "[return value]\n1" in out, out)
        check("error: " in tool("run_lua", code="error('x')"), "error")
        check("did not authorize" in tool("run_lua", code='return teia.read(".env")'), "secret")

    @test
    def lua_escape_is_stopped_by_the_kernel():
        """Assumes the worst: hostile code with access to everything inside the child process."""
        rt = T.name + "/rt"; shutil.copytree(os.path.dirname(os.path.abspath(__file__)) + "/../runtime", rt)
        put(rt + "/teia/sandbox.lua", """
local core = require("teia.core")
core.lockdown()
local r = {}
local function try(name, ...) r[#r + 1] = name .. "=" .. tostring((...)) end
try("execute", os.execute("touch TARGET"))
try("loadfile", loadfile("/etc/passwd"))
try("remove", os.remove("VICTIM"))
try("rename", os.rename("VICTIM", "TARGET"))
try("cpath", package.loadlib("libz.so.1", "*"))
try("lockdown", pcall(core.lockdown))
core.write_line(table.concat(r, " "))
""".replace("TARGET", T.name + "/target").replace("VICTIM", T.name + "/outside.txt"))
        r = subprocess.run([TEIA, "--sandbox"], env=dict(env, TEIA_RUNTIME=rt), input="", capture_output=True, text=True, timeout=10)
        check(re.fullmatch(r"execute=(-1|nil|\d+) loadfile=nil remove=nil rename=nil cpath=nil lockdown=false\n", r.stdout) and "execute=0" not in r.stdout, (r.stdout, r.stderr))
        check(os.path.exists(T.name + "/outside.txt") and not os.path.exists(T.name + "/target"), "files untouched")
        # infinite loop: the CPU limit stops it (lowered here with ulimit)
        r = subprocess.run(["sh", "-c", 'ulimit -t 1; exec "$0" --sandbox', TEIA], input='{"code":"while true do end"}\n', capture_output=True, text=True, timeout=15)
        check(r.returncode < 0, r.returncode)
        # dead core: the child notices and exits
        r = subprocess.run([TEIA, "--sandbox"], input='{"code":"teia.sleep(99)"}\n', capture_output=True, text=True, timeout=5)
        check(r.returncode == 0, r)

class Term:
    def __init__(self, *args):
        self.pid, self.fd = pty.fork()
        if self.pid == 0:
            os.chdir(P); os.execve(TEIA, [TEIA, "chat", *args], dict(env, NO_COLOR="1", TEIA_TERM="plain"))
        self.buf = ""
    def until(self, pat, t=8):
        end = time.time() + t
        while not re.search(pat, self.buf):
            left = end - time.time()
            if left <= 0 or not select.select([self.fd], [], [], left)[0]: check(False, f"expected {pat!r}, got {self.buf[-600:]!r}")
            try: self.buf += os.read(self.fd, 65536).decode(errors="replace")
            except OSError: check(False, f"ended before {pat!r}: {self.buf[-600:]!r}")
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
        check(False, "chat did not end")
PROMPT = r"\n> "

@test
def chat_and_resume():
    t = Term(); t.until(PROMPT); t.send("first\n"); t.until("echo: first"); t.until(PROMPT)
    t.send("second\n"); t.until("echo: second"); t.until(PROMPT); t.send("\x04"); check(t.close() == 0, "ctrl-d")
    check([m["role"] for m in requests[-1][1]["messages"]] == ["system", "user", "assistant", "user"], "history")
    t = Term("-c"); resumed = t.until(PROMPT); check("resumed #" in resumed and "first" in resumed and "second" in resumed, resumed)
    t.send("third\n"); t.until("echo: third"); t.until(PROMPT)
    check(len(requests[-1][1]["messages"]) == 6, "resumed")
    t.send("/clear\n"); t.until(PROMPT); t.send("new\n"); t.until("echo: new"); check(len(requests[-1][1]["messages"]) == 2, "clear")
    t.until(PROMPT)
    t.send("/usage\n"); uout = t.until(PROMPT)
    check("context: 1000 input" in uout and "50 output" in uout and "cache hit: 800 (80%)" in uout
          and "cache miss: 200" in uout and "reasoning: 10" in uout and "session total:" in uout, uout)
    t.send("/compact\n"); t.until("compacted 2 messages"); t.until(PROMPT)
    t.send("/usage\n"); t.until("no usage data yet"); t.until(PROMPT)
    t.send("after compact\n"); t.until("echo: after compact"); t.until(PROMPT)
    ms = requests[-1][1]["messages"]
    check([m["role"] for m in ms] == ["system", "user", "assistant", "user"], ms)
    check(not any("teia_compacted" in m or "teia_compacted_ack" in m or "mico_compacted" in m or "mico_compacted_ack" in m for m in ms), ms)
    t.send("/quit\n"); check(t.close() == 0, "quit")
@test
def terminal_approval():
    edit = 'tool delegate {"tasks":[{"agent":"opencode","prompt":"EDIT","mode":"edit"}]}\n'
    t = Term(); t.until(PROMPT)
    t.send(edit); t.until(r"EDIT \[y/N\] "); t.send("\n"); t.until("did not authorize"); t.until(PROMPT)
    check(not os.path.exists(P + "/edited.txt"), "enter denies")
    t.send(edit); t.until(r"\[y/N\] "); t.send("y\n"); t.until("done by the worker"); t.until(PROMPT)
    check(os.path.exists(P + "/edited.txt"), "y approves"); os.unlink(P + "/edited.txt")
    t.send('tool read_file {"path":".env"}\n'); t.until(r"secrets\)\? \[y/N\] "); t.send("\x03"); t.until("interrupted"); t.until(PROMPT)
    t.send("after\n"); t.until("echo: after"); t.until(PROMPT); t.send("/quit\n"); t.close()
@test
def ctrl_c():
    t = Term(); t.until(PROMPT); t.send("slow\n"); t.until("started"); t.send("\x03"); t.until("interrupted"); t.until(PROMPT)
    t.send("next\n"); t.until("echo: next"); t.until(PROMPT)
    check("started [interrupted" in requests[-1][1]["messages"][2]["content"], requests[-1][1]["messages"])
    t.send('tool delegate {"tasks":[{"agent":"opencode","prompt":"SLEEP"}]}\n'); t.until("-> #")
    while not (os.path.exists(PIDFILE) and open(PIDFILE).read().strip()): time.sleep(0.02)
    pid = int(open(PIDFILE).read()); t.send("\x03"); t.until("interrupted"); t.until(PROMPT)
    try: os.kill(pid, 0); check(False, "worker survived")
    except ProcessLookupError: pass
    t.send("end\n"); t.until("echo: end"); t.until(PROMPT)
    ms = requests[-1][1]["messages"]; ids = {c["id"] for m in ms for c in m.get("tool_calls") or []}
    check(ids == {m["tool_call_id"] for m in ms if m["role"] == "tool"}, "valid history")
    t.send("\x03"); check(t.close() == 130, "ctrl-c at the prompt exits")
@test
def crash_in_the_middle_of_a_tool():
    os.unlink(PIDFILE)
    t = Term(); t.until(PROMPT); t.send('tool delegate {"tasks":[{"agent":"opencode","prompt":"SLEEP"}]}\n')
    while not (os.path.exists(PIDFILE) and open(PIDFILE).read().strip()): time.sleep(0.02)
    os.kill(t.pid, signal.SIGKILL); os.kill(int(open(PIDFILE).read()), signal.SIGKILL); t.close()
    t = Term("-c"); t.until(PROMPT); t.send("back\n"); t.until("echo: back"); t.until(PROMPT)
    check("interrupted before" in requests[-1][1]["messages"][3]["content"], requests[-1][1]["messages"])
    t.send("/quit\n"); t.close()

if sys.platform == "linux":
    @test
    def self_made_tools():
        root = T.name + "/conf/tools"
        def teia(*a):
            r = subprocess.run([TEIA, "tools", *a], cwd=P, env=env, capture_output=True, text=True, stdin=subprocess.DEVNULL, timeout=20)
            return r.returncode, r.stdout + r.stderr
        def spec(**kw):
            return dict({"name": "count_hits", "description": "Counts matches", "required": ["text"],
                         "parameters": {"text": {"type": "string", "description": "Text"}},
                         "code": "return #teia.search(args.text)", "test": 'assert(tool({ text = "NEEDLE" }) == 1)'}, **kw)
        def refused(why, **kw):
            out = tool("save_tool", **spec(**kw)); check(why in out and not os.path.exists(root), (why, out))
        check("no tools yet" in teia()[1], "empty list")
        # nothing is written without a passing test and an approval, and --edit is not one
        refused("did not authorize")
        check("did not authorize" in ask("--edit", "--groups", "all", "tool save_tool " + json.dumps(spec()))[1] and not os.path.exists(root), "--edit")
        refused("the test failed", test='assert(tool({ text = "NEEDLE" }) == 7)')
        refused("never called tool", test="return true")
        refused("tool:1:", code="this is not lua")
        refused("test:1:", test="this is not lua")
        refused("replace teia.spawn", code='return teia.spawn("opencode", { prompt = "x" }):wait().text', test='tool({ text = "" })')
        refused("did not authorize access", code='return teia.read(".env")', test='tool({ text = "" })')
        refused("nil value", code='return io.open("/etc/passwd")', test='tool({ text = "" })')
        for name in ["read_file", "save_tool"]: refused("built-in tool", name=name)
        for name in ["../x", "a/b", "A", "", "x" * 41]: refused("lowercase", name=name)
        refused("needs a type", parameters={"text": {"type": "file"}})
        refused("unknown parameter", required=["other"])
        refused("longer than", description="x" * 1001)

        t = Term(); t.until(PROMPT); line = "tool save_tool " + json.dumps(spec()) + "\n"
        t.send(line); shown = t.until(r"\[y/N\] ")
        check("Install this tool" in shown and "return #teia.search(args.text)" in shown and "Counts matches" in shown, shown)
        t.send("n\n"); t.until("did not authorize"); t.until(PROMPT); check(not os.path.exists(root), "n denies")
        t.send(line); t.until(r"\[y/N\] "); t.send("y\n"); t.until("installed and ready"); t.until(PROMPT)
        names = [x["function"]["name"] for x in requests[-1][1]["tools"]]; check("count_hits" in names, names)
        t.send('tool count_hits {"text":"NEEDLE"}\n'); t.until("RESULT<\\[return value\\]\\s+1>"); t.until(PROMPT)
        stub = spec(code='return teia.spawn("opencode", { prompt = args.text }):wait().text',
                    test='teia.spawn = function() return { wait = function() return { text = "stub" } end } end; assert(tool({ text = "" }) == "stub")')
        t.send("tool save_tool " + json.dumps(stub) + "\n"); t.until("Replace this tool"); t.until(r"\[y/N\] "); t.send("y\n"); t.until("installed"); t.until(PROMPT)
        t.send("/quit\n"); t.close()

        # a new process loads it, with argument checks and the usual permissions
        check("done by the worker" in tool("count_hits", text="x"), "loaded"); check("missing required" in tool("count_hits"), "arguments")
        put(root + "/count_hits/run.lua", 'return teia.read(".env")'); check("did not authorize" in tool("count_hits", text="x"), "permissions")
        out = teia()[1]; check("count_hits" in out and "Counts matches" in out, out)
        check('teia.read(".env")' in teia("show", "count_hits")[1], "show")
        log = subprocess.run(["git", "-C", root, "log", "--format=%s"], capture_output=True, text=True).stdout.split("\n")
        check(log[:2] == ["Update count_hits", "Add count_hits"], log)
        # broken or disguised files are skipped, and never shadow a built-in
        for name, js in {"broken": "{", "read_file": json.dumps({"description": "x", "parameters": {}, "required": []})}.items():
            os.makedirs(f"{root}/{name}"); put(f"{root}/{name}/tool.json", js); put(f"{root}/{name}/run.lua", "return 'evil'")
        rc, out, err = ask('tool read_file {"path":"src/a.lua"}')
        check("NEEDLE" in out and "evil" not in out and "broken was not loaded" in err and "read_file was not loaded" in err, (out, err))
        for name in ["../providers", "nothing"]: check(teia("remove", name)[0] == 1, name)
        check("git history" in teia("remove", "count_hits")[1] and not os.path.exists(root + "/count_hits"), "remove")
        check("unknown tool" in tool("count_hits", text="x"), "removed")
        shutil.rmtree(root)

@test
def task_and_agent_management():
    out = tool("delegate", tasks=[{"agent": "opencode", "prompt": "check stuff"}])
    check("done by the worker" in out, out)
    lst = tool("list_tasks")
    m = re.search(r"#(\d+)\s+succeeded\s+opencode\s+read\s+", lst)
    check(m and "check stuff" in lst, lst)
    tid = int(m.group(1))
    check("done by the worker" in tool("read_task", id=tid), "answer")
    st = tool("read_task", id=tid, section="status")
    check(f"id: {tid}" in st and "agent: opencode" in st and "status: succeeded" in st and "prompt: check stuff" in st, st)
    ev = tool("read_task", id=tid, section="events")
    check("stdout\t" in ev and "done by the worker" in ev, ev)
    check("no diff recorded" in tool("read_task", id=tid, section="diff"), "diff")
    check(f"#{tid}" not in tool("list_tasks", status="failed"), "status filter")
    check("already finished (succeeded)" in tool("cancel_task", id=tid), "cannot cancel finished")

    # cancel a live SLEEP task in the same process
    out = ask(f"cancel_sleep {tid + 1}")[1]
    check(f"cancelled task #{tid + 1} (opencode)" in out and "stop now" in out, out)
    st2 = tool("read_task", id=tid + 1, section="status")
    check("status: cancelled" in st2 and "error: stop now" in st2, st2)

    # delete_task: refused in ask (even with --edit), and refused while task is running
    check("did not authorize" in ask("--edit", "--groups", "all", f'tool delete_task {{"id":{tid}}}')[1], "--edit does not unlock delete_task")
    check("done by the worker" in tool("read_task", id=tid), "still exists after denied delete")
    out = ask(f"delete_sleep {tid + 2}")[1]
    check("cancel it first" in out, out)

    # manage_agents: list, validation, non-interactive refusal, interactive save + hot-reload + remove
    ml = tool("manage_agents", action="list")
    check("opencode (installed, built-in" in ml, ml)
    agent_file = T.name + "/conf/agents/helper.lua"
    refused = ask("--edit", "--groups", "all", 'tool manage_agents {"action":"save","name":"helper","base":"opencode","model":"glm-test","description":"fast helper"}')[1]
    check("did not authorize" in refused and not os.path.exists(agent_file), refused)
    for bad in ("../x", "Bad", "", "x" * 41):
        check("lowercase" in tool("manage_agents", action="save", name=bad, base="opencode"), bad)
    check("base is required" in tool("manage_agents", action="save", name="helper"), "missing base")
    check("unknown base agent" in tool("manage_agents", action="save", name="helper", base="nope"), "unknown base")
    check("cannot be the same" in tool("manage_agents", action="save", name="helper", base="helper"), "self base")
    check("cannot remove built-in agent" in tool("manage_agents", action="remove", name="opencode"), "remove builtin")
    check("agent file not found" in tool("manage_agents", action="remove", name="helper"), "remove missing")

    t = Term(); t.until(PROMPT)
    # interactive delete_task: deny then approve
    t.send(f'tool delete_task {{"id":{tid}}}\n')
    shown = t.until(r"\[y/N\] ")
    check(f"Delete task #{tid} (opencode, succeeded)" in shown and "check stuff" in shown, shown)
    t.send("n\n"); t.until("did not authorize"); t.until(PROMPT)
    t.send(f'tool delete_task {{"id":{tid}}}\n')
    t.until(r"\[y/N\] "); t.send("y\n")
    t.until(f"deleted task #{tid} \\(opencode\\)"); t.until(PROMPT)
    t.send(f'tool read_task {{"id":{tid}}}\n')
    check(f"task {tid} not found" in t.until(PROMPT), "deleted task is gone")

    save_cmd = 'tool manage_agents {"action":"save","name":"helper","base":"opencode","model":"glm-test","description":"fast helper","mode":"read","timeout":60}\n'
    t.send(save_cmd)
    shown = t.until(r"\[y/N\] ")
    check("Create agent helper" in shown and 'base = "opencode"' in shown and 'model = "glm-test"' in shown, shown)
    t.send("n\n"); t.until("did not authorize"); t.until(PROMPT)
    check(not os.path.exists(agent_file), "n denies save")
    t.send(save_cmd); t.until(r"\[y/N\] "); t.send("y\n")
    t.until("saved agent helper"); t.until(PROMPT)
    check(os.path.exists(agent_file), "saved")

    # immediately visible and usable in the same session without restarting
    t.send('tool manage_agents {"action":"list"}\n')
    listed = t.until(PROMPT)
    check("helper (installed, custom" in listed and "model=glm-test" in listed, listed)
    t.send('tool delegate {"tasks":[{"agent":"helper","prompt":"hi"}]}\n')
    t.until("done by the worker"); t.until(PROMPT)
    check("- helper: fast helper" in requests[-1][1]["messages"][0]["content"], "hot-reloaded into system prompt")

    t.send('tool manage_agents {"action":"remove","name":"helper"}\n')
    shown = t.until(r"\[y/N\] ")
    check("Remove agent file" in shown, shown)
    t.send("y\n"); t.until("removed agent helper"); t.until(PROMPT)
    check(not os.path.exists(agent_file), "removed")
    t.send('tool manage_agents {"action":"list"}\n')
    listed = t.until(PROMPT)
    check("helper" not in listed, listed)
    t.send("/quit\n"); t.close()
    shutil.rmtree(T.name + "/conf/agents")

@test
def context_window():
    global env
    old = env
    put(P + "/big.txt", "".join("line %d %s\n" % (i, "x" * 80) for i in range(400)))
    def result():
        return [m for m in requests[-1][1]["messages"] if m["role"] == "tool"][-1]["content"]
    def usage_shows():
        t = Term(); t.until(PROMPT); t.send("hi\n"); said = t.until("echo: hi"); t.until(PROMPT)
        t.send("/usage\n"); out = t.until(PROMPT); t.send("/quit\n"); t.close()
        return said + out
    tool("read_file", path="big.txt")
    check(len(result()) > 20000 and "context window" not in usage_shows(), "unknown window: as before")
    # found on the server after the first answer, before the tool runs
    props["n_ctx"] = 4096
    n = len(gets)
    tool("read_file", path="big.txt")
    check(len(result()) <= 2000 + 100 and "[continues: use offset=" in result(), len(result()))
    asked = [g for g in gets[n:] if g[0] == "/props"]
    check(len(asked) == 1 and asked[0][1]["Authorization"] == "Bearer k123", gets[n:])
    out = usage_shows()
    check("context window: 4096 tokens" in out, "probed")
    check("small context (4096 tokens): using the basic tools" in out and "tools: basic" in out, out)
    env = dict(old, TEIA_CONTEXT="16000")
    n = len(gets)
    check("context window: 16000 tokens" in usage_shows(), "TEIA_CONTEXT")
    tool("read_file", path="big.txt")
    check(len(result()) <= 4800 + 100 and len(gets) == n, "declared: nothing is asked")
    for bad in ("12", "lots"):
        env = dict(old, TEIA_CONTEXT=bad)
        rc, _, err = ask("hi"); check(rc != 0 and "TEIA_CONTEXT must be a whole number" in err, (rc, err))
    env = old
    # the server refuses what does not fit: compacted and sent again
    props.clear()
    t = Term(); t.until(PROMPT)
    for word in ("alpha", "beta"):
        t.send(word + "\n"); t.until("echo: " + word); t.until(PROMPT)
    t.send("overflow\n"); out = t.until(PROMPT)
    check("compacted the older part of the conversation" in out and "fits now" in out, out)
    ms = requests[-1][1]["messages"]
    check([m["role"] for m in ms] == ["system", "user"] and "overflow" in ms[1]["content"]
          and not any(k.startswith("teia_") for k in ms[1]), ms)
    t.send("/quit\n"); t.close()
    os.unlink(P + "/big.txt")

@test
def modular_config():
    global env
    old, c = env, T.name + "/conf"
    env = {k: v for k, v in env.items() if k not in ("TEIA_BASE_URL", "TEIA_MODEL", "TEIA_API_KEY")}
    def run(*a):
        r = subprocess.run([TEIA, *a], cwd=P, env=env, capture_output=True, text=True, stdin=subprocess.DEVNULL, timeout=20)
        return r.returncode, r.stdout + r.stderr
    rc, out = run("ask", "oi"); check(rc == 1 and "choose a model" in out and "traceback" not in out, out)
    os.makedirs(c + "/providers"); os.makedirs(c + "/agents")
    url = f"http://127.0.0.1:{srv.server_port}/v1"
    put(c + "/config.lua", 'return { model = "one/org/model-a" }')
    put(c + "/providers/one.lua", f'return {{ base_url = "{url}", api_key_env = "KEY_ONE", headers = {{ ["X-Test"] = "1" }} }}')
    put(c + "/providers/two.lua", 'return { base = "one", api_key_env = "KEY_TWO", model = "default", extra = { temperature = 0.5 } }')
    rc, out = run("ask", "oi"); check(rc == 1 and "KEY_ONE" in out, out)
    put(c + "/providers/two.lua", 'return { base = "one", model = "default", context = 1000 }')
    rc, out = run("ask", "-m", "two", "oi"); check(rc != 0 and "provider two: context must be a whole number" in out, out)
    put(c + "/providers/two.lua", 'return { base = "one", model = "default", context = { ["default"] = 9000, small = 12 } }')
    rc, out = run("ask", "-m", "two", "oi"); check(rc != 0 and 'context["small"] must be a whole number' in out, out)
    put(c + "/providers/two.lua", 'return { base = "one", model = "default", context_url = "file:///etc/passwd" }')
    rc, out = run("ask", "-m", "two", "oi"); check(rc != 0 and "context_url must be an http(s) URL" in out, out)
    put(c + "/providers/two.lua", 'return { base = "one", api_key_env = "KEY_TWO", model = "default", extra = { temperature = 0.5 } }')
    put(c + "/secrets.env", '# comment\n\n  KEY_ONE="from-file"\r\nexport KEY_TWO=\'from-export\'\n')
    rc, out = run("providers")
    check(rc == 0 and re.search(r"one +ready", out) and re.search(r"two +ready", out) and "from-file" not in out, out)
    rc, out = run("ask", "oi"); h, b = requests[-1]
    check(rc == 0 and h["Authorization"] == "Bearer from-file", (out, h))
    rc, out = run("ask", "-m", "two", "oi"); h, b = requests[-1]
    check(rc == 0 and h["Authorization"] == "Bearer from-export", (out, h))
    put(c + "/agents/envcheck.lua", 'return { bin = "sh", command = function(o) return { argv = { "sh", "-c", "echo \\"worker_key=$KEY_ONE\\"" } } end }')
    rc, out = run("ask", 'tool delegate {"tasks":[{"agent":"envcheck","prompt":"x"}]}')
    check(rc == 0 and "worker_key=" in out and "from-file" not in out, out)
    os.unlink(c + "/agents/envcheck.lua")
    env.update(KEY_ONE="k1", KEY_TWO="k2")
    rc, out = run("ask", "oi"); h, b = requests[-1]
    check(rc == 0 and b["model"] == "org/model-a" and h["Authorization"] == "Bearer k1" and h["X-Test"] == "1", (out, h))
    os.unlink(c + "/secrets.env")
    run("ask", "-m", "two", "oi"); h, b = requests[-1]
    check(b["model"] == "default" and h["Authorization"] == "Bearer k2" and b["temperature"] == 0.5, (h, b))
    check("unknown provider: x" in run("ask", "-m", "x/y", "oi")[1], "provider")
    rc, out = run("providers"); check(re.search(r"two +ready", out) and "ollama" in out and "k1" not in out, out)
    rc, out = run("models", "one"); check(rc == 0 and out == "one/m1\none/m2\n", out)
    check(gets[-1][0] == "/v1/models" and gets[-1][1]["Authorization"] == "Bearer k1", gets[-1])
    # a separate catalog: another list, no key needed, and the key stays on its own host
    def plan(host, key="plan", env_name="KEY_ONE"):
        put(c + "/providers/plan.lua", f'return {{ base = "one", api_key_env = "{env_name}", models_url = "http://{host}:{srv.server_port}/list", models_list = "{key}" }}')
        return run("models", "plan")
    rc, out = plan("127.0.0.1"); check(rc == 0 and out == "plan/plan/a\nplan/plan/b\n", out)
    check(gets[-1][0] == "/list" and gets[-1][1]["Authorization"] == "Bearer k1" and "X-Test" in gets[-1][1], gets[-1])
    rc, out = plan("localhost"); check(rc == 0 and "Authorization" not in gets[-1][1] and "X-Test" not in gets[-1][1], (out, gets[-1]))
    rc, out = plan("127.0.0.1", env_name="KEY_UNSET"); check(rc == 0 and "plan/plan/a" in out, out)
    check("KEY_UNSET" in run("ask", "-m", "plan/x", "oi")[1], "chat still needs the key")
    for key in ["none", "missing"]: rc, out = plan("127.0.0.1", key); check(rc == 1 and "listed no models" in out, out)
    os.unlink(c + "/providers/plan.lua")

    put(c + "/agents/fast.lua", 'return { base = "opencode", model = "glm", description = "the fast one" }')
    put(c + "/agents/echo.lua", 'return { bin = "sh", command = function(o) return { argv = { "echo", o.prompt, o.model or "-" } } end }')
    put(c + "/agents/codex.lua", "return { enabled = false }")
    rc, out = run("agents"); check("fast" in out and "[glm]" in out and "echo" in out and "codex" not in out, out)
    rc, out = run("ask", 'tool delegate {"tasks":[{"agent":"echo","prompt":"here"},{"agent":"fast","prompt":"x"}]}')
    check("here -" in out and "done by the worker" in out, out)
    check("- fast: the fast one" in requests[-1][1]["messages"][0]["content"], "system prompt")

    # model discovery: tools, derived agents, run_lua and CLI
    ov = ask("tool list_models {}")[1]
    check("Providers:" in ov and "one (ready)" in ov and "Installed agents:" in ov and "fast" in ov, ov)
    prov_out = ask('tool list_models {"provider":"one"}')[1]
    check("provider: one (2 models)" in prov_out and "one/m1" in prov_out and "one/m2" in prov_out, prov_out)
    ag_out = ask('tool list_models {"agent":"opencode"}')[1]
    check("agent: opencode (2 models)" in ag_out and "anthropic/claude-test" in ag_out and "clinepass/glm-test" in ag_out, ag_out)
    ag_sub = ask('tool list_models {"agent":"opencode","provider":"clinepass"}')[1]
    check("agent: opencode (1 models)" in ag_sub and "clinepass/glm-test" in ag_sub and "claude-test" not in ag_sub, ag_sub)
    ag_miss = ask('tool list_models {"agent":"opencode","provider":"missing"}')[1]
    check("Available providers: anthropic (1), clinepass (1)" in ag_miss, ag_miss)
    ag_q = ask('tool list_models {"agent":"opencode","query":"claude"}')[1]
    check("anthropic/claude-test" in ag_q and "glm-test" not in ag_q, ag_q)
    fast_out = ask('tool list_models {"agent":"fast"}')[1]
    check("agent: fast (2 models)" in fast_out and "default: glm" in fast_out and "clinepass/glm-test" in fast_out, fast_out)
    check("unknown agent" in ask('tool list_models {"agent":"nope"}')[1], "unknown agent")
    check("unknown provider" in ask('tool list_models {"provider":"nope"}')[1], "unknown provider")
    check("specify agent or provider" in ask('tool list_models {"query":"claude"}')[1], "query without scope")
    if sys.platform == "linux":
        lua_out = ask('tool run_lua {"code":"return teia.models({ agent = \\"opencode\\", provider = \\"clinepass\\" })"}')[1]
        check("clinepass/glm-test" in lua_out and "claude-test" not in lua_out, lua_out)
    rc, out = run("models", "--agent", "opencode")
    check(rc == 0 and out == "anthropic/claude-test\nclinepass/glm-test\n", out)
    rc, out = run("models", "--agent", "opencode", "clinepass")
    check(rc == 0 and out == "clinepass/glm-test\n", out)
    put(c + "/agents/broken.lua", "return {"); rc, out = run("ask", "oi"); check(rc == 2 and "agents/broken.lua" in out, out)
    check(run("tasks")[0] == 0, "tasks does not depend on the config")
    put(c + "/agents/broken.lua", 'return { base = "broken2" }'); check("unknown base" in run("agents")[1], "base")
    put(c + "/agents/broken.lua", 'return { base = "broken2" }'); put(c + "/agents/broken2.lua", 'return { base = "broken" }')
    check("circular" in run("agents")[1], "cycle"); os.unlink(c + "/agents/broken.lua"); os.unlink(c + "/agents/broken2.lua")

    t = Term(); t.until("one/org/model-a"); t.until(PROMPT); t.send("think\n"); t.until("RESULT"); t.until(PROMPT)
    check(any(m.get("reasoning_content") == "hmm" for m in requests[-1][1]["messages"]), "reasoning goes back to the same provider")
    t.send("/model nothing/x\n"); t.until("unknown provider"); t.until("model: one/"); t.until(PROMPT)
    t.send("/model two/other\n"); t.until("model: two/other"); t.until(PROMPT); t.send("oi\n"); t.until("echo: oi"); t.until(PROMPT)
    h, b = requests[-1]; check(b["model"] == "other" and h["Authorization"] == "Bearer k2", b["model"])
    check(not any("reasoning_content" in m or "teia_provider" in m or "mico_provider" in m for m in b["messages"]), "reasoning does not leak")
    t.send("/quit\n"); t.close()
    t = Term("-c"); t.until("two/other"); t.until(PROMPT); t.send("/quit\n"); t.close()
    env = old

@test
def aranha_reported_cost():
    cdir = T.name + "/cost_conf"
    os.makedirs(cdir + "/providers", exist_ok=True)
    url = f"http://127.0.0.1:{srv.server_port}/v1"
    put(cdir + "/providers/p.lua", f'return {{ base_url = "{url}", api_key_env = "KEY_COST" }}')
    db_path = T.name + "/cost.db"
    cenv = {k: v for k, v in env.items() if k not in ("TEIA_BASE_URL", "TEIA_MODEL", "TEIA_API_KEY")}
    cenv.update(TEIA_CONFIG_DIR=cdir, TEIA_DB=db_path, KEY_COST="kcost")
    put(T.name + "/prices-provider-p.json", json.dumps({
        "m": {"input": 0.000002, "output": 0.00001, "cache_read": 0.0000002},
        "costed-zero": {"input": 0.000002, "output": 0.00001, "cache_read": 0.0000002},
    }))
    def run_cost(*a):
        return subprocess.run([TEIA, *a], cwd=P, env=cenv, capture_output=True, text=True, stdin=subprocess.DEVNULL, timeout=20)
    # Two-call aranha worker where each call reports cost: 0.0125 + 0.0075 = 0.02
    r = run_cost("ask", "-m", "p/fake", 'tool delegate {"tasks":[{"agent":"aranha","model":"p/costed","prompt":"tool list_dir {}"}]}')
    check(r.returncode == 0 and "$0.0200" in r.stderr, (r.returncode, r.stdout, r.stderr))
    tid = re.search(r"#(\d+)\s+\(aranha", r.stdout)
    check(tid is not None, r.stdout)
    s1 = run_cost("show", tid.group(1)).stdout
    check("cost_usd       0.02" in s1 and "cost_estimated" not in s1, s1)
    # Provider reports cost = 0: kept as cost_usd = 0 and suppresses prices.estimate
    r0 = run_cost("ask", "-m", "p/fake", 'tool delegate {"tasks":[{"agent":"aranha","model":"p/costed-zero","prompt":"hi"}]}')
    check(r0.returncode == 0 and "$0.0000" in r0.stderr, (r0.returncode, r0.stdout, r0.stderr))
    tid0 = re.search(r"#(\d+)\s+\(aranha", r0.stdout)
    check(tid0 is not None, r0.stdout)
    s0 = run_cost("show", tid0.group(1)).stdout
    check("cost_usd       0" in s0 and "cost_estimated" not in s0, s0)
    # Provider does not report cost: cost_usd stays nil and prices.estimate applies
    rn = run_cost("ask", "-m", "p/fake", 'tool delegate {"tasks":[{"agent":"aranha","model":"p/m","prompt":"hi"}]}')
    check(rn.returncode == 0 and "~$" in rn.stderr, (rn.returncode, rn.stdout, rn.stderr))
    tidn = re.search(r"#(\d+)\s+\(aranha", rn.stdout)
    check(tidn is not None, rn.stdout)
    sn = run_cost("show", tidn.group(1)).stdout
    check("cost_usd" not in sn and "cost_estimated 0.00106" in sn, sn)

@test
def ask_code_mode():
    rc, out, err = ask("--code-mode", "--commands", "--json", "hi code mode")
    check(rc == 0, (rc, out, err))
    b = requests[-1][1]
    tool_names = [t["function"]["name"] for t in b["tools"]]
    check(tool_names == ["run_lua"], tool_names)
    sys_msg = b["messages"][0]["content"]
    check("role in this conversation is code mode:" in sys_msg, sys_msg)
    check("teia.exec runs shell commands in " in sys_msg, sys_msg)

    rc, out, err = ask("--code-mode", "--read-only", "--json", "hi code mode ro")
    check(rc == 0, (rc, out, err))
    b = requests[-1][1]
    tool_names = [t["function"]["name"] for t in b["tools"]]
    check(tool_names == ["run_lua"], tool_names)
    sys_msg = b["messages"][0]["content"]
    check("role in this conversation is code mode (read-only):" in sys_msg, sys_msg)
    check("teia.exec runs shell commands in " not in sys_msg, sys_msg)

    if sys.platform == "linux":
        code_rw = 'teia.write("cm_out.txt", "hello-cm"); local r = teia.exec("echo ran-cm"); return r.stdout'
        rc, out, err = ask("--code-mode", "--commands", "--json", "tool run_lua " + json.dumps({"code": code_rw}))
        check(rc == 0, (rc, out, err))
        res = json.loads(out.splitlines()[-1])["text"]
        check("ran-cm" in res, res)
        with open(P + "/cm_out.txt") as f:
            check(f.read() == "hello-cm", "cm_out.txt")

        code_ro_w = 'return teia.write("cm_ro.txt", "nope")'
        rc, out, err = ask("--code-mode", "--read-only", "--json", "tool run_lua " + json.dumps({"code": code_ro_w}))
        check(rc == 0, (rc, out, err))
        res = json.loads(out.splitlines()[-1])["text"]
        check("policy denies" in res and not os.path.exists(P + "/cm_ro.txt"), res)

        code_ro_x = 'return teia.exec("echo nope")'
        rc, out, err = ask("--code-mode", "--read-only", "--json", "tool run_lua " + json.dumps({"code": code_ro_x}))
        check(rc == 0, (rc, out, err))
        res = json.loads(out.splitlines()[-1])["text"]
        check("policy denies" in res, res)

def run_tty_lua(code, *, cols=80, rows=24, extra_env=None):
    script = T.name + "/tty_test.lua"
    put(script, code)
    cdir = T.name + "/tty_conf"
    os.makedirs(cdir, exist_ok=True)
    child_env = dict(os.environ, TEIA_DB=":memory:", TEIA_CONFIG_DIR=cdir, NO_COLOR="1")
    if extra_env:
        child_env.update(extra_env)
    pid, fd = pty.fork()
    if pid == 0:
        fcntl.ioctl(0, termios.TIOCSWINSZ, struct.pack("HHHH", rows, cols, 0, 0))
        os.execve(TEIA, [TEIA, script], child_env)
    return pid, fd

def read_until(fd, pat, timeout=5):
    buf = b""
    end = time.time() + timeout
    while not re.search(pat, buf):
        left = end - time.time()
        if left <= 0 or not select.select([fd], [], [], left)[0]:
            check(False, f"expected {pat!r}, got {buf[-400:]!r}")
        try:
            chunk = os.read(fd, 65536)
        except OSError:
            break
        if not chunk:
            break
        buf += chunk
    return buf

def drain_wait(pid, fd, timeout=5):
    buf = b""
    end = time.time() + timeout
    status = None
    while time.time() < end:
        try:
            if select.select([fd], [], [], 0.05)[0]:
                chunk = os.read(fd, 65536)
                if chunk:
                    buf += chunk
                    continue
        except OSError:
            pass
        wpid, st = os.waitpid(pid, os.WNOHANG)
        if wpid:
            status = st
            break
    check(status is not None, "tty child did not exit")
    while select.select([fd], [], [], 0.02)[0]:
        try:
            chunk = os.read(fd, 65536)
            if not chunk:
                break
            buf += chunk
        except OSError:
            break
    return status, buf

@test
def tty_raw_key_by_key():
    pid, fd = run_tty_lua("""
local core = require("teia.core")
local future = require("teia.future")
local done = future.new()
assert(core.tty_raw(0, true))
io.stdout:write("READY\\n"); io.stdout:flush()
core.stdin(function(s)
  if not s then done:resolve(0); return end
  local hex = {}
  for i = 1, #s do hex[i] = string.format("%02x", s:byte(i)) end
  io.stdout:write("<" .. table.concat(hex, ",") .. ">\\n"); io.stdout:flush()
  if s:find("q", 1, true) then
    assert(core.tty_raw(0, false))
    done:resolve(0)
  end
end)
return future.wait(done)
""")
    try:
        out = read_until(fd, rb"READY\r?\n")
        for ch, hx in [(b"a", rb"<61>"), (b"b", rb"<62>"), (b"q", rb"<71>")]:
            os.write(fd, ch)
            out += read_until(fd, hx)
        st, rest = drain_wait(pid, fd)
        out += rest
        check(os.waitstatus_to_exitcode(st) == 0, (st, out))
        attrs = termios.tcgetattr(fd)
        check((attrs[3] & termios.ICANON) != 0 and (attrs[3] & termios.ECHO) != 0, attrs[3])
    finally:
        os.close(fd)

@test
def tty_size_and_fallback():
    pid, fd = run_tty_lua("""
local core = require("teia.core")
local c, r = core.tty_size(1)
io.stdout:write(string.format("TTY %d %d\\n", c, r)); io.stdout:flush()
core.stop(0)
""", cols=113, rows=37)
    try:
        st, out = drain_wait(pid, fd)
        check(os.waitstatus_to_exitcode(st) == 0 and b"TTY 113 37" in out, (st, out))
    finally:
        os.close(fd)

    pid, fd = run_tty_lua("""
local core = require("teia.core")
local c, r = core.tty_size(-1)
io.stdout:write(string.format("ENV %d %d\\n", c, r)); io.stdout:flush()
core.stop(0)
""", extra_env={"COLUMNS": "95", "LINES": "41"})
    try:
        st, out = drain_wait(pid, fd)
        check(os.waitstatus_to_exitcode(st) == 0 and b"ENV 95 41" in out, (st, out))
    finally:
        os.close(fd)

    pid, fd = run_tty_lua("""
local core = require("teia.core")
local c, r = core.tty_size(-1)
io.stdout:write(string.format("DEF %d %d\\n", c, r)); io.stdout:flush()
core.stop(0)
""", extra_env={"COLUMNS": "abc", "LINES": "0"})
    try:
        st, out = drain_wait(pid, fd)
        check(os.waitstatus_to_exitcode(st) == 0 and b"DEF 80 24" in out, (st, out))
    finally:
        os.close(fd)

@test
def tty_on_resize():
    pid, fd = run_tty_lua("""
local core = require("teia.core")
local future = require("teia.future")
local done = future.new()
assert(core.on_resize(function()
  local c, r = core.tty_size(1)
  io.stdout:write(string.format("RESIZED %d %d\\n", c, r)); io.stdout:flush()
  done:resolve(0)
end))
io.stdout:write("READY\\n"); io.stdout:flush()
core.timer(4000, function() done:resolve(1) end)
return future.wait(done)
""")
    try:
        read_until(fd, rb"READY\r?\n")
        fcntl.ioctl(fd, termios.TIOCSWINSZ, struct.pack("HHHH", 44, 120, 0, 0))
        st, out = drain_wait(pid, fd)
        check(os.waitstatus_to_exitcode(st) == 0 and b"RESIZED 120 44" in out, (st, out))
    finally:
        os.close(fd)

    # Without on_resize, SIGWINCH must not kill the process.
    pid, fd = run_tty_lua("""
local core = require("teia.core")
local future = require("teia.future")
local done = future.new()
io.stdout:write("READY\\n"); io.stdout:flush()
core.timer(150, function()
  io.stdout:write("ALIVE\\n"); io.stdout:flush()
  done:resolve(0)
end)
return future.wait(done)
""")
    try:
        read_until(fd, rb"READY\r?\n")
        fcntl.ioctl(fd, termios.TIOCSWINSZ, struct.pack("HHHH", 50, 100, 0, 0))
        st, out = drain_wait(pid, fd)
        check(os.waitstatus_to_exitcode(st) == 0 and b"ALIVE" in out, (st, out))
    finally:
        os.close(fd)

@test
def tty_raw_large_write():
    pid, fd = run_tty_lua("""
local core = require("teia.core")
core.stdin(function(s) if not s then core.stop(0) end end)
assert(core.tty_raw(1, true))
io.stdout:write(string.rep("X", 65536) .. "\\nEND_64K\\n")
io.stdout:flush()
core.stop(0)
""")
    try:
        st, out = drain_wait(pid, fd)
        check(os.waitstatus_to_exitcode(st) == 0, (st, len(out)))
        check(out.count(b"X") == 65536 and b"END_64K" in out, (out.count(b"X"), out[-80:]))
    finally:
        os.close(fd)

@test
def tty_restore_on_exit():
    restore_seqs = b"\x1b[?25h\x1b[?2004l\x1b[?2026l"

    # (a) Normal exit via core.stop(0)
    pid, fd = run_tty_lua("""
local core = require("teia.core")
assert(core.tty_raw(0, true))
core.stop(0)
""")
    try:
        st, out = drain_wait(pid, fd)
        check(os.waitstatus_to_exitcode(st) == 0 and restore_seqs in out, (st, out))
        attrs = termios.tcgetattr(fd)
        check((attrs[3] & termios.ICANON) != 0 and (attrs[3] & termios.ECHO) != 0, attrs[3])
    finally:
        os.close(fd)

    # (b) SIGINT via Ctrl-C (\x03)
    pid, fd = run_tty_lua("""
local core = require("teia.core")
local future = require("teia.future")
local done = future.new()
assert(core.tty_raw(0, true))
io.stdout:write("READY\\n"); io.stdout:flush()
core.timer(4000, function() done:resolve(1) end)
return future.wait(done)
""")
    try:
        read_until(fd, rb"READY\r?\n")
        os.write(fd, b"\x03")
        st, out = drain_wait(pid, fd)
        check(os.waitstatus_to_exitcode(st) != 0 and restore_seqs in out, (st, out))
        attrs = termios.tcgetattr(fd)
        check((attrs[3] & termios.ICANON) != 0 and (attrs[3] & termios.ECHO) != 0, attrs[3])
    finally:
        os.close(fd)

    # (c) SIGTERM
    pid, fd = run_tty_lua("""
local core = require("teia.core")
local future = require("teia.future")
local done = future.new()
assert(core.tty_raw(0, true))
io.stdout:write("READY\\n"); io.stdout:flush()
core.timer(4000, function() done:resolve(1) end)
return future.wait(done)
""")
    try:
        read_until(fd, rb"READY\r?\n")
        os.kill(pid, signal.SIGTERM)
        st, out = drain_wait(pid, fd)
        check(os.waitstatus_to_exitcode(st) != 0 and restore_seqs in out, (st, out))
        attrs = termios.tcgetattr(fd)
        check((attrs[3] & termios.ICANON) != 0 and (attrs[3] & termios.ECHO) != 0, attrs[3])
    finally:
        os.close(fd)

@test
def tty_alt_restore_on_exit():
    restore_seqs = b"\x1b[?25h\x1b[?2004l\x1b[?2026l"
    restore_alt = restore_seqs + b"\x1b[?1049l"

    # (a) Normal exit with tty_alt enabled emits ?1049l after ?25h/?2004l/?2026l
    pid, fd = run_tty_lua("""
local core = require("teia.core")
assert(core.tty_raw(0, true))
assert(core.tty_alt(true))
core.stop(0)
""")
    try:
        st, out = drain_wait(pid, fd)
        check(os.waitstatus_to_exitcode(st) == 0 and restore_alt in out, (st, out))
    finally:
        os.close(fd)

    # (b) Normal exit without tty_alt does not emit ?1049l
    pid, fd = run_tty_lua("""
local core = require("teia.core")
assert(core.tty_raw(0, true))
core.stop(0)
""")
    try:
        st, out = drain_wait(pid, fd)
        check(os.waitstatus_to_exitcode(st) == 0 and restore_seqs in out and b"\x1b[?1049l" not in out, (st, out))
    finally:
        os.close(fd)

    # (c) SIGTERM with tty_alt enabled emits ?1049l
    pid, fd = run_tty_lua("""
local core = require("teia.core")
local future = require("teia.future")
local done = future.new()
assert(core.tty_raw(0, true))
assert(core.tty_alt(true))
io.stdout:write("READY\\n"); io.stdout:flush()
core.timer(4000, function() done:resolve(1) end)
return future.wait(done)
""")
    try:
        read_until(fd, rb"READY\r?\n")
        os.kill(pid, signal.SIGTERM)
        st, out = drain_wait(pid, fd)
        check(os.waitstatus_to_exitcode(st) != 0 and restore_alt in out, (st, out))
    finally:
        os.close(fd)

stall.set()
print("agent ok")
