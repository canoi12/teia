#!/usr/bin/env python3
"""The chat of `mico ui` against a fake provider and a fake agent. Usage: webchat.py <mico>"""
import http.client, http.server, json, os, shutil, signal, socket, subprocess, sys, tempfile, threading, time

MICO = os.path.abspath(sys.argv[1])
T = tempfile.TemporaryDirectory()
P = os.path.realpath(T.name) + "/proj"
os.makedirs(P + "/bin"); os.makedirs(P + "/other")
def put(path, s, mode=0o644):
    with open(path, "w") as f: f.write(s)
    os.chmod(path, mode)
put(P + "/a.txt", "file content\n")
put(P + "/bin/opencode", """#!/bin/sh
for a; do p=$a; done
case "$p" in *SLEEP*) echo $$ > "$PIDFILE"; exec sleep 30;; *EDIT*) echo ok > edited.txt;; esac
echo '{"type":"text","sessionID":"s1","part":{"text":"done by the worker"}}'
""", 0o755)

requests, stall = [], threading.Event()
class H(http.server.BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def do_GET(self):
        self.send_response(200); self.end_headers()
        self.wfile.write(b'{"data":[{"id":"m2"},{"id":"m1"}]}')
    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        requests.append(body)
        last, finish = body["messages"][-1], "stop"
        if last["role"] == "tool": out = [{"content": "RESULT<%s>" % last["content"]}]
        elif last["content"] == "401":
            self.send_response(401); self.end_headers(); self.wfile.write(b'{"error":{"message":"bad key"}}'); return
        elif last["content"] == "slow": out = [{"content": "started <b>"}, None, {"content": "end"}]
        elif last["content"].startswith("tool "):
            _, name, args = last["content"].split(" ", 2)
            out, finish = [{"tool_calls": [{"index": 0, "id": "c1", "function": {"name": name, "arguments": args}}]}], "tool_calls"
        else: out = [{"content": "echo: " + last["content"]}]
        self.send_response(200); self.end_headers()
        try:
            for d in out:
                if d is None: stall.wait(30); continue
                self.wfile.write(b"data: " + json.dumps({"choices": [{"delta": d}]}).encode() + b"\n\n"); self.wfile.flush()
            self.wfile.write(b"data: " + json.dumps({"choices": [{"delta": {}, "finish_reason": finish}]}).encode() + b"\n\ndata: [DONE]\n\n")
        except (BrokenPipeError, ConnectionResetError): pass
srv = http.server.ThreadingHTTPServer(("127.0.0.1", 0), H)
srv.daemon_threads = True
threading.Thread(target=srv.serve_forever, daemon=True).start()

conf, PIDFILE = T.name + "/conf", T.name + "/pid"
os.makedirs(conf + "/providers")
put(conf + "/config.lua", 'return { model = "fake/m1" }')
put(conf + "/providers/fake.lua", 'return { base_url = "http://127.0.0.1:%d/v1" }' % srv.server_port)
env = dict(os.environ, MICO_DB=T.name + "/m.db", MICO_CONFIG_DIR=conf, PATH=P + "/bin:/usr/bin:/bin", PIDFILE=PIDFILE)
for k in list(env):
    if k in ("MICO_DEPTH", "MICO_MODEL", "MICO_BASE_URL") or k.endswith("_API_KEY"): del env[k]

def start(cwd=P):
    p = subprocess.Popen([MICO, "ui", "0"], cwd=cwd, env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
    url = p.stdout.readline().split()[-1]
    return p, int(url.split(":")[2].split("/")[0]), url.split("#")[1].split("&")[0]
ui, port, token = start()

def req(path, body=None, headers=None, at=None):
    pt, tk = at or (port, token)
    c = http.client.HTTPConnection("127.0.0.1", pt, timeout=10)
    h = {"X-Mico-Token": tk, "Content-Type": "application/json", **(headers or {})}
    c.request("GET" if body is None else "POST", path, None if body is None else body if isinstance(body, (bytes, str)) else json.dumps(body),
              {k: v for k, v in h.items() if v is not None})
    r = c.getresponse(); data = r.read()
    try: return r.status, json.loads(data)
    except ValueError: return r.status, data
def check(cond, what):
    if not cond: raise AssertionError(what)
def until(id, cond, what):
    for _ in range(200):
        v = req("/api/chats/%d" % id)[1]
        if cond(v): return v
        time.sleep(0.03)
    raise AssertionError((what, v))
def send(text, id=None, project=1, space=1, **kw):
    status, r = req("/api/chats/%d" % id if id else "/api/workspaces/%d/projects/%d/chats" % (space, project), {"text": text, **kw})
    check(status == 200, r)
    return r["id"]
def finish(id): return until(id, lambda v: not v["busy"], "did not finish")
def tool(name, **args): return "tool %s %s" % (name, json.dumps(args))
def alive(pid):
    try: os.kill(pid, 0); return True
    except ProcessLookupError: return False
def test(fn): fn(); print("ok ", fn.__name__); return fn

try:
    @test
    def conversation():
        id = send("hi \u00e7 <img>")
        v = finish(id)
        check([(i["role"], i["text"]) for i in v["items"]] == [("user", "hi \u00e7 <img>"), ("assistant", "echo: hi \u00e7 <img>")], v)
        check("items" not in req("/api/chats/%d?rev=%s" % (id, v["rev"]))[1], "unchanged messages are not sent again")
        send("again", id); v = finish(id)
        check(len(v["items"]) == 4 and [m["role"] for m in requests[-1]["messages"]] == ["system", "user", "assistant", "user"], "history")
        l = req("/api/workspaces/1/projects/1/chats")[1]["chats"]
        check(l[0]["id"] == id and l[0]["title"].startswith("hi"), l)
        h = req("/api/home")[1]
        check(h["model"] == "fake/m1" and [p["path"] for p in h["projects"]] == [P], h)
        send("other model", id, model="fake/m2")
        check(finish(id)["model"] == "fake/m2" and requests[-1]["model"] == "m2", "model")
        r = subprocess.run([MICO, "chat", "-c"], cwd=P, env=env, input="from the terminal\n", capture_output=True, text=True, timeout=10)
        check("echo: from the terminal" in r.stdout and requests[-1]["model"] == "m2", r)
        check(finish(id)["items"][-1]["text"] == "echo: from the terminal", "shared with the terminal")

    @test
    def streaming_and_stop():
        id = send("slow")
        v = until(id, lambda v: v.get("live"), "live text")
        check(v["live"] == "started <b>" and v["busy"], v)
        check(req("/api/chats/%d" % id, {"text": "x"})[0] == 409, "one turn at a time")
        other = send("meanwhile")
        check(finish(other)["items"][-1]["text"] == "echo: meanwhile", "conversations are independent")
        req("/api/chats/%d/cancel" % id, {})
        v = finish(id)
        check("interrupted" in v["items"][-1]["text"] and v["error"] == "interrupted" and not v.get("live"), v)

    @test
    def provider_error_gives_the_question_back():
        v = finish(send("401"))
        check("bad key" in v["error"] and v["lost"] == "401" and v["items"] == [], v)

    @test
    def tools_and_approval():
        v = finish(send(tool("read_file", path="a.txt")))
        check(v["items"][1]["name"] == "read_file" and "file content" in v["items"][1]["result"], v)
        edit = tool("delegate", tasks=[{"agent": "opencode", "prompt": "EDIT", "mode": "edit"}])
        id = send(edit)
        a = until(id, lambda v: v.get("approval"), "approval")["approval"]
        check("edit files in " + P in a["question"] and not os.path.exists(P + "/edited.txt"), a)
        for body in ({"approval": a["id"] + 1, "allow": True}, {"approval": str(a["id"]), "allow": True}, {"allow": True}):
            check(req("/api/chats/%d/approve" % id, body)[0] == 409, "wrong question")
        for allow in ("yes", 1, None):
            check(req("/api/chats/%d/approve" % id, {"approval": a["id"], "allow": allow})[0] == 400, "not a boolean")
        check(req("/api/chats/%d/approve" % id, {"approval": a["id"], "allow": True}, {"X-Mico-Token": None})[0] == 403, "no token")
        check(not os.path.exists(P + "/edited.txt"), "refused answers changed nothing")
        req("/api/chats/%d/approve" % id, {"approval": a["id"], "allow": False})
        check("did not authorize" in finish(id)["items"][1]["result"] and not os.path.exists(P + "/edited.txt"), "denied")
        id = send(edit)
        a = until(id, lambda v: v.get("approval"), "approval")["approval"]
        req("/api/chats/%d/approve" % id, {"approval": a["id"], "allow": True})
        check("done by the worker" in finish(id)["items"][1]["result"] and os.path.exists(P + "/edited.txt"), "allowed")
        check(req("/api/chats/%d/approve" % id, {"approval": a["id"], "allow": True})[0] == 409, "already answered")
        id = send(edit); until(id, lambda v: v.get("approval"), "approval")
        req("/api/chats/%d/cancel" % id, {})
        v = finish(id)
        check("approval" not in v and v["error"] == "interrupted", "stop closes the question")

    @test
    def only_the_page_can_start_work():
        n = len(requests)
        body = {"text": "evil"}
        check(req("/api/workspaces/1/projects/1/chats", body, {"X-Mico-Token": None})[0] == 403, "no token")
        check(req("/api/workspaces/1/projects/1/chats", body, {"Origin": "http://evil.example"})[0] == 403, "origin")
        check(req("/api/workspaces/1/projects/1/chats", body, {"Host": "evil.example"})[0] == 403, "host")
        check(req("/api/workspaces/1/projects/1/chats", body, {"Content-Type": "text/plain"})[0] == 415, "content type")
        for bad in ("{", "3", "[]", '{"text":3}', '{"text":"  "}', '{"text":"a","model":{}}', '{"text":"a","model":"nope/x"}'):
            check(req("/api/workspaces/1/projects/1/chats", bad)[0] == 400, "body " + bad)
        check(req("/api/chats/999", body)[0] == 404 and req("/api/chats/999")[0] == 404, "unknown conversation")
        check(req("/app.js", body)[0] == 405 and req("/api/state", body)[0] == 404, "post elsewhere")
        s = socket.create_connection(("127.0.0.1", port), timeout=5)
        head = "POST /api/workspaces/1/projects/1/chats HTTP/1.1\r\nHost: 127.0.0.1:%d\r\nX-Mico-Token: %s\r\nContent-Type: application/json\r\n" % (port, token)
        s.sendall((head + "Content-Length: 99999999\r\n\r\n").encode())
        check(s.recv(100).startswith(b"HTTP/1.1 413"), "too large"); s.close()
        s = socket.create_connection(("127.0.0.1", port), timeout=5)
        s.sendall((head + "\r\n").encode())
        check(s.recv(100).startswith(b"HTTP/1.1 411"), "no length"); s.close()
        check(len(requests) == n, "nothing reached the provider")
        big = "x" * 200000
        check(finish(send(big))["items"][0]["text"] == big[:100000], "large message")

    @test
    def projects():
        os.symlink(P + "/other", P + "/link")
        a = req("/api/projects", {"path": P + "/link"})[1]["id"]
        check(req("/api/projects", {"path": P + "/other/"})[1]["id"] == a, "one project per real directory")
        for bad in ("relative", P + "/nope", P + "/a.txt", "/tmp\0/x", 3, None):
            check(req("/api/projects", {"path": bad})[0] == 400, "path %r" % (bad,))
        check(req("/api/workspaces/1/projects/%d/chats" % a)[1]["chats"] == [], "conversations are per project")
        # Tools and agents work in the project of the conversation, not where mico was started.
        id = send(tool("read_file", path="../a.txt"), project=a)
        q = until(id, lambda v: v.get("approval"), "approval")["approval"]
        check("outside the project" in q["question"], q)
        w = req("/api/home")[1]["active"]
        check(len(w) == 1 and w[0]["chat"] == id and w[0]["project"] == a and w[0]["activity"] == "waiting", w)
        req("/api/chats/%d/approve" % id, {"approval": q["id"], "allow": False}); finish(id)
        id = send(tool("delegate", tasks=[{"agent": "opencode", "prompt": "x"}]), project=a)
        finish(id)
        t = req("/api/state")[1]["tasks"][-1]
        check(t["chat_id"] == id and t["project"] == a, t)
        check(req("/api/tasks/%d" % t["id"])[1]["cwd"] == P + "/other", "cwd of the agent")
        shutil.move(P + "/other", P + "/moved")
        check("gone" in req("/api/chats/%d" % id, {"text": "x"})[1]["error"], "directory removed")
        check(req("/api/workspaces/1/projects/99/chats", {"text": "x"})[0] == 404 and req("/api/workspaces/1/projects/99/chats")[0] == 404, "unknown project")

    @test
    def canvas_layout():
        id = send("keep me"); finish(id)
        chat = {"x": -10.5, "y": 3, "w": 500, "open": True, "at": 1798000000000}
        def save(items): return req("/api/workspaces/1/layout", {"items": items})[0]
        check(save({"chat:%d" % id: chat, "project:1": {"min": True}, "task:1": {"x": 1, "y": 2}}) == 200, "save")
        l = req("/api/workspaces/1/layout")[1]
        check(l["items"]["chat:%d" % id] == chat and l["items"]["project:1"] == {"min": True}, l)
        check(l["chats"] == {str(id): {"project": 1, "title": "keep me"}}, l)
        check(save({"task:1": None}) == 200 and "task:1" not in req("/api/workspaces/1/layout")[1]["items"], "forget")
        for bad in ({"x:1": {}}, {"chat:x": {}}, {"chat:1; DROP": {}}, {"chat:1": 3}, {"chat:1": {"x": "1"}}, {"chat:1": {"html": "x"}},
                    {"chat:1": {"x": 1e300}}, {"chat:1": {"open": 1}}, 3, {"task:%d" % i: {} for i in range(1001)}):
            check(save({"project:1": {"min": False}, **bad} if isinstance(bad, dict) else bad) == 400, bad)
        check(req("/api/workspaces/1/layout")[1]["items"]["project:1"] == {"min": True}, "all or nothing")
        check(req("/api/workspaces/1/layout", {"items": {}}, {"X-Mico-Token": None})[0] == 403, "token")
        check(save({"chat:9999": {"open": True}}) == 200 and "chat:9999" not in req("/api/workspaces/1/layout")[1]["items"], "unknown conversation")

    @test
    def workspaces():
        W = "/api/workspaces"
        def home(): return {w["id"]: w for w in req("/api/home")[1]["workspaces"]}
        def titles(w, p): return [c["title"] for c in req("%s/%d/projects/%d/chats" % (W, w, p))[1]["chats"]]
        os.mkdir(P + "/shared")
        two = req(W, {"name": "  Two \x1b[31m\n"})[1]["id"]
        check("\x1b" not in home()[two]["name"] and "\n" not in home()[two]["name"] and home()[two]["projects"] == [], home())
        for bad in ("", " \n", 3, None): check(req(W, {"name": bad})[0] == 400, "name")
        check(req("%s/%d" % (W, two), {"name": "Second"})[0] == 200 and home()[two]["name"] == "Second", "rename")
        r = req("/api/projects", {"path": P + "/shared", "workspace": two})[1]; s = r["id"]
        check(r["workspace"] == two and home()[two]["projects"] == [s] and s not in home()[1]["projects"], home())
        check(req("/api/projects", {"path": P + "/shared"})[1]["workspace"] == two, "mico open finds where it is")
        check(req("%s/1/projects/%d/chats" % (W, s), {"text": "x"})[0] == 404, "a project works only from its workspace")
        check(req("/api/projects", {"path": P + "/shared", "workspace": 1})[1]["workspace"] == 1, "in both")
        for bad in (99, "1", -1): check(req("/api/projects", {"path": P, "workspace": bad})[0] == 404, "unknown workspace")
        # Conversations and canvas are separate, even for the same project.
        a = send("in one", project=s); finish(a)
        b = send("in two", project=s, space=two); finish(b)
        check(titles(1, s) == ["in one"] and titles(two, s) == ["in two"], "separate conversations")
        req("%s/%d/layout" % (W, two), {"items": {"project:%d" % s: {"x": 5}, "chat:%d" % a: {"open": True}, "chat:%d" % b: {"open": True}}})
        l = req("%s/%d/layout" % (W, two))[1]
        check(set(l["items"]) == {"project:%d" % s, "chat:%d" % b} and set(l["chats"]) == {str(b)}, l)
        check("project:%d" % s not in req(W + "/1/layout")[1]["items"], "separate canvas")
        # From the terminal: seen from both until one uses it.
        subprocess.run([MICO, "chat"], cwd=P + "/shared", env=env, input="typed\n", capture_output=True, text=True, timeout=10)
        check("typed" in titles(1, s) and "typed" in titles(two, s), "terminal conversation")
        t = max(c["id"] for c in req("%s/1/projects/%d/chats" % (W, s))[1]["chats"])
        check(req("/api/chats/%d" % t, {"text": "x", "workspace": 99})[0] == 404, "unknown workspace")
        send("mine", t, workspace=two); finish(t)
        check("typed" not in titles(1, s) and "typed" in titles(two, s), "joined")
        send("still mine", t, workspace=1); finish(t)
        check("typed" not in titles(1, s), "stays where it is")
        # Not while something works there; then nothing is lost.
        slow = send("slow", project=s, space=two)
        active = [x for x in req("/api/home")[1]["active"] if x["chat"] == slow][0]
        check(active["workspace"] == two and active["project"] == s, active)
        check(req("%s/%d/remove" % (W, two), {})[0] == 409 and req("%s/%d/projects/%d/remove" % (W, two, s), {})[0] == 409, "busy")
        req("/api/chats/%d/cancel" % slow, {}); finish(slow)
        check(req("%s/%d/remove" % (W, two), {}, {"X-Mico-Token": None})[0] == 403 and two in home(), "token")
        check(req("%s/%d/projects/%d/remove" % (W, two, s), {})[0] == 200 and home()[two]["projects"] == [], "project out")
        check("in two" in titles(1, s) and os.path.isdir(P + "/shared"), "conversations are kept")
        check(req("%s/%d/remove" % (W, two), {})[0] == 200 and list(home()) == [1], "removed")
        check(req("%s/%d/layout" % (W, two))[0] == 404 and req("%s/%d" % (W, two), {"name": "x"})[0] == 404, "gone")
        check(req(W + "/1/remove", {})[0] == 409, "the last one stays")
        check(req(W, {"name": "new"})[1]["id"] != two, "ids are not reused")

    @test
    def codes_give_the_token_once():
        def exchange(code): return req("/api/token", b"", {"X-Mico-Token": None, "X-Mico-Code": code})
        code = req("/api/codes", {})[1]["code"]
        check(req("/api/codes", {}, {"X-Mico-Token": None})[0] == 403, "asking for a code needs the token")
        check(exchange("0" * 32)[0] == 403 and exchange(None)[0] == 403, "wrong code")
        check(req("/api/state", headers={"X-Mico-Token": code})[0] == 403, "a code is not a token")
        check(req("/api/token", b"", {"X-Mico-Token": None, "X-Mico-Code": code, "Origin": "http://evil.example"})[0] == 403, "origin")
        check(exchange(code)[1] == {"token": token} and exchange(code)[0] == 403, "works once")

    @test
    def model_list():
        for _ in range(100):
            r = req("/api/models")[1]
            if not r["loading"]: break
            time.sleep(0.05)
        check("fake/m1" in r["models"] and "fake/m2" in r["models"], r)

    @test
    def ctrl_c_stops_the_workers():
        id = send(tool("delegate", tasks=[{"agent": "opencode", "prompt": "SLEEP"}]))
        for _ in range(100):
            if os.path.exists(PIDFILE) and open(PIDFILE).read().strip(): break
            time.sleep(0.05)
        pid = int(open(PIDFILE).read())
        check(any("#" in l for l in req("/api/chats/%d" % id)[1]["log"]), "progress")
        ui.send_signal(signal.SIGINT)
        _, err = ui.communicate(timeout=10)
        check(ui.returncode == 130 and not err, (ui.returncode, err))
        time.sleep(0.2)
        check(not alive(pid), "orphan worker")
    print("webchat ok")
except AssertionError as e:
    sys.exit("FAILED: %s" % (e,))
finally:
    stall.set()
    if ui.poll() is None: ui.kill(); print(ui.stderr.read(), file=sys.stderr)
