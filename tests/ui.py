#!/usr/bin/env python3
"""`teia ui` seen from outside: what it serves, what it refuses and how it stops."""
import http.client, json, os, signal, socket, subprocess, sys, tempfile, time

TEIA = os.path.abspath(sys.argv[1])
tmp = tempfile.TemporaryDirectory()
env = dict(os.environ, TEIA_DB=os.path.join(tmp.name, "ui.db"), TEIA_CONFIG_DIR=tmp.name)

SEED = r'''
teia.agent.register("sh", { command = function(o) return { argv = { "sh", "-c", o.prompt } } end })
teia.spawn("sh", { prompt = "printf 'ok \255\n'; # </script><img src=x>" }):wait()
'''
subprocess.run([TEIA, "-e", SEED], env=env, check=True, capture_output=True)

ui = subprocess.Popen([TEIA, "ui", "0"], env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
url = ui.stdout.readline().split()[-1]
port, token = int(url.split(":")[2].split("/")[0]), url.split("#")[1].split("&")[0]
host = "127.0.0.1:%d" % port

def get(path, headers=None, method="GET", auth=True):
    c = http.client.HTTPConnection("127.0.0.1", port, timeout=15)
    h = {"Host": host, **({"X-Teia-Token": token} if auth else {}), **(headers or {})}
    c.putrequest(method, path, skip_host=True)
    for k, v in h.items():
        c.putheader(k, v)
    c.endheaders()
    r = c.getresponse()
    return r.status, dict(r.getheaders()), r.read()

def raw(data):
    """Sends bytes and returns everything that comes back before the server closes."""
    s = socket.create_connection(("127.0.0.1", port), timeout=15)
    out = b""
    try:
        s.sendall(data)
        while chunk := s.recv(65536):
            out += chunk
    except ConnectionError:
        pass
    s.close()
    return out

def check(cond, what):
    if not cond:
        ui.kill()
        sys.exit("FAILED: " + what)

try:
    check(len(token) == 32, "token length")
    for path in ("/", "/app.js", "/app.css", "/graph.js", "/physics.js", "/fx.js", "/overlay.js", "/focus.js", "/palette.js", "/skills_panel.js", "/settings_panel.js", "/plan.js", "/sketch.js", "/widget.js", "/botdoc.js", "/filetree.js", "/filegrid.js", "/explorer.js", "/highlight.js", "/markdown.js", "/voice.js", "/vendor/preact.js"):
        status, headers, body = get(path, auth=False)
        csp = headers["Content-Security-Policy"]
        check(status == 200 and body and "default-src 'none'" in csp, "asset " + path)
        check("script-src 'self'" in csp and "unsafe-inline" not in csp and "frame-src blob:" in csp, "csp " + path)
        check(token.encode() not in body, "token in " + path)

    status, _, body = get("/api/state")
    state = json.loads(body)
    check(status == 200 and len(state["tasks"]) == 1 and state["tasks"][0]["status"] == "succeeded", "state")
    status, _, body = get("/api/tasks/1")
    task = json.loads(body)
    check(status == 200 and "</script>" in task["prompt"] and "\ufffd" in task["text"], "task detail")
    check(task["events"][0]["stream"] == "stdout", "events")

    for path in ("/api/state", "/api/tasks/1"):
        check(get(path, auth=False)[0] == 403, "no token on " + path)
        check(get(path, {"X-Teia-Token": "0" * 32})[0] == 403, "wrong token on " + path)
    check(get("/api/state", {"Host": "evil.example:%d" % port})[0] == 403, "foreign host")
    check(get("/", {"Host": "evil.example"}, auth=False)[0] == 403, "foreign host on the page")
    check(get("/api/state", {"Origin": "http://evil.example"})[0] == 403, "foreign origin")
    check(get("/api/state", {"Host": "localhost:%d" % port})[0] == 200, "localhost")
    check(get("/api/state", method="PUT")[0] == 405, "put")
    check(get("/api/state", method="POST")[0] == 415, "post without json")
    for path in ("/../AGENTS.md", "/app.js/..", "/api/tasks/2", "/api/tasks/1%20or%201", "/api/nothing"):
        check(get(path)[0] == 404, "not found " + path)
    two = "GET /api/state HTTP/1.1\r\nHost: %s\r\nHost: evil\r\n\r\n" % host
    check(raw(two.encode()).startswith(b"HTTP/1.1 400"), "repeated header")
    check(raw(b"nonsense\r\n\r\n").startswith(b"HTTP/1.1 400"), "bad request line")
    check(raw(b"GET / HTTP/1.1\r\nX: " + b"a" * 100000)[:12] in (b"", b"HTTP/1.1 400"), "oversized request")

    # Idle clients hold at most the fixed number of slots, and only for a while.
    idle = [socket.create_connection(("127.0.0.1", port), timeout=15) for _ in range(40)]
    time.sleep(11)
    check(get("/api/state")[0] == 200, "recovers from idle clients")
    for s in idle:
        s.close()

    busy = subprocess.run([TEIA, "ui", str(port)], env=env, capture_output=True, text=True, timeout=10)
    check(busy.returncode == 1 and "cannot listen" in busy.stderr, "port in use")

    # A run that died while the page is up shows as interrupted.
    victim = subprocess.Popen([TEIA, "-e", SEED.split("\n")[1] + ' teia.spawn("sh", { prompt = "exec sleep 5" }):wait()'],
                              env=env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    for _ in range(50):
        if any(t["status"] == "running" for t in json.loads(get("/api/state")[2])["tasks"]):
            break
        time.sleep(0.1)
    victim.kill()
    victim.wait()
    check(json.loads(get("/api/state")[2])["tasks"][-1]["status"] == "interrupted", "dead run")

    # Ctrl-C with a client connected.
    held = socket.create_connection(("127.0.0.1", port))
    time.sleep(0.2)
    ui.send_signal(signal.SIGINT)
    _, err = ui.communicate(timeout=10)
    check(ui.returncode == 130, "exit code %s on Ctrl-C: %s" % (ui.returncode, err))
    check(not err, "stderr: " + err)
    held.close()
    print("ui ok")
finally:
    if ui.poll() is None:
        ui.kill()
