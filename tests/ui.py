#!/usr/bin/env python3
"""`teia ui` seen from outside: what it serves, what it refuses and how it stops."""
import http.client, json, os, shutil, signal, socket, subprocess, sys, tempfile, time

TEIA = os.path.abspath(sys.argv[1])
tmp = tempfile.TemporaryDirectory()
env = dict(os.environ, TEIA_DB=os.path.join(tmp.name, "ui.db"), TEIA_CONFIG_DIR=tmp.name)

SEED = r'''
teia.agent.register("sh", { command = function(o) return { argv = { "sh", "-c", o.prompt } } end })
teia.spawn("sh", { prompt = "printf 'ok \\377\n'; # </script><img src=x>" }):wait()
'''
subprocess.run([TEIA, "-e", SEED], env=env, check=True, capture_output=True)

# What the user changed in the page: beside them, things that must never be served.
mine = os.path.join(tmp.name, "runtime", "teia", "ui")
def put(path, text):
    path = os.path.join(mine, *path.split("/"))
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "w") as f:
        f.write(text)
put("voice.js", "// my voice\n")
put("lib/extra.js", "// my library\n")
put("themes/teia/bots/orb.js", "// my orb\n")
put("themes/teia/bots/owl.js", "// my owl\n")
for name in (".hidden.js", "notes.md", "themes/teia/bots/bad name.js", "themes/teia/bots/readme.txt", "../ui-secret/x.js", "../outside.js"):
    put(name, "not served")
linked = True
try:
    os.symlink(os.path.join(tmp.name, "runtime", "teia", "outside.js"), os.path.join(mine, "leak.js"))
    os.symlink(os.path.join(tmp.name, "runtime", "teia", "ui-secret"), os.path.join(mine, "leaks"))
except OSError:
    linked = False # Windows without the privilege

ui = subprocess.Popen([TEIA, "ui", "0"], env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
url = ui.stdout.readline().split()[-1]
port, token = int(url.split(":")[2].split("/")[0]), url.split("#")[1].split("&")[0]
host = "127.0.0.1:%d" % port

def get(path, headers=None, method="GET", auth=True, body=None):
    c = http.client.HTTPConnection("127.0.0.1", port, timeout=15)
    h = {"Host": host, **({"X-Teia-Token": token} if auth else {}), **(headers or {})}
    c.putrequest(method, path, skip_host=True)
    for k, v in h.items():
        c.putheader(k, v)
    if body is not None:
        c.putheader("Content-Length", str(len(body)))
    c.endheaders()
    if body is not None:
        c.send(body)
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
    for path in ("/", "/app.js", "/app.css", "/graph.js", "/physics.js", "/fx.js", "/overlay.js", "/focus.js", "/palette.js", "/skills_panel.js", "/settings_panel.js", "/plan.js", "/sketch.js", "/widget.js", "/botdoc.js", "/filetree.js", "/filegrid.js", "/explorer.js", "/highlight.js", "/markdown.js", "/voice.js", "/bot_styles.js", "/theme.js", "/theme.css", "/shades.css", "/themes/teia/icons/spider.svg", "/themes/paper/theme.json", "/themes/teia/bots/web.js", "/themes/teia/bots/spider.js", "/themes/teia/gel.js", "/themes/teia/light.js", "/themes/teia/links.js", "/themes/teia/nodes/project.js", "/parts.js", "/links.js", "/elements.js", "/scene_view.js", "/vendor/preact.js"):
        status, headers, body = get(path, auth=False)
        csp = headers["Content-Security-Policy"]
        check(status == 200 and body and "default-src 'none'" in csp, "asset " + path)
        check("script-src 'self'" in csp and "unsafe-inline" not in csp and "frame-src 'self'" in csp, "csp " + path)
        check(token.encode() not in body, "token in " + path)

    # Files of the user win one by one; /safe/ is the page without them.
    for path, body in (("/voice.js", b"// my voice\n"), ("/lib/extra.js", b"// my library\n"), ("/themes/teia/bots/owl.js", b"// my owl\n")):
        check(get(path, auth=False)[2] == body, "file of the user " + path)
    for path in ("/safe/", "/safe/app.js", "/safe/voice.js", "/safe/vendor/preact.js", "/safe/themes/teia/gel.js", "/safe/themes/teia/bots/orb.js"):
        status, headers, body = get(path, auth=False)
        check(status == 200 and body and b"// my" not in body and "default-src 'none'" in headers["Content-Security-Policy"], "safe " + path)
    check(b'"/app' not in get("/safe/", auth=False)[2], "the safe page asks for its own files")
    for path in ("/safe/lib/extra.js", "/safe/themes/teia/bots/owl.js", "/.hidden.js", "/notes.md", "/themes/teia/bots/bad%20name.js",
                 "/../outside.js", "/lib/../../outside.js", "/%2e%2e/outside.js", "/lib/..%2f..%2foutside.js", "/safe/../../outside.js", "//voice.js",
                 "/lib", "/lib/", "/lib/extra.js/", "/themes/teia/bots", "/voice.js?x", "/ui.lua", "/pi_approval.js", "/preact.js",
                 "/..\\outside.js", "/safe", *(["/leak.js", "/leaks/x.js"] if linked else [])):
        check(get(path, auth=False)[0] == 404, "must not serve " + path)
    check(get("/voice.js", method="POST", auth=False)[0] == 405, "post to a file")
    themes = lambda q="": json.loads(get("/api/theme" + q)[2])
    styles = lambda q="": sorted(p[5:] for p in themes(q)["parts"] if p.startswith("bots/"))
    check(styles() == ["orb", "owl", "spider", "web"] and styles("?safe=1") == ["orb", "spider", "web"], "bot styles")
    put("themes/teia/bots/late.js", "// added while it runs\n")
    check("late" in styles(), "a new style needs no restart")

    # Themes: a style sheet and icons that complete the default ones.
    css = lambda path="/theme.css": get(path, auth=False)[2].decode()
    def choose(value):
        return get("/api/settings", {"Content-Type": "application/json"}, "POST", body=json.dumps({"appearance": {"theme": value}}).encode())[0]
    t = themes()
    check(t["active"] == "teia" and [x["id"] for x in t["themes"]] == ["paper", "teia"] and t["icons"]["spider"].startswith("<svg"), "default theme")
    check("--bg:#14161a;" in css() and "color-scheme:dark" in css() and "@import" not in css(), "default colors")
    check(not any(x["problems"] for x in t["themes"]), "problems in a shipped theme")
    check(get("/api/theme", auth=False)[0] == 403, "no token on the theme")
    put("themes/night/theme.json", json.dumps({"name": "Night", "colors": {"bg": "#000010", "accent": "hsl(30 90% 60%)"}, "fonts": {"text": "Georgia, serif"}}))
    put("themes/night/icons/spider.svg", "<svg>mine</svg>")
    for name in ("app", "agent-aranha", "agent-new"):
        put("themes/night/icons/%s.svg" % name, "<svg>mine</svg>")
    put("themes/night/style.css", "b { color: red }\n")
    check(not next(x for x in themes()["themes"] if x["id"] == "night")["code"], "a theme without code")
    for part in ("nodes/task", "nodes/chat", "links", "background", "scene", "helper", "bots/moon"):
        put("themes/night/" + part + ".js", "// mine\n")
    put("themes/bad/theme.json", json.dumps({"scheme": "blue", "colors": {"bg": "red;} b{x:y", "fg": "url(//evil.example/x)", "a;b": "#fff", "ok": 3, "err": "#f00"}, "bot": "../x", "fonts": {"text": "a;b"}}))
    put("themes/worse/theme.json", "{")
    check(choose("night") == 200 and themes()["active"] == "night", "choose a theme")
    check(css().startswith('@import url("themes/night/style.css");') and "--bg:#000010;" in css() and "--accent:hsl(30 90% 60%);" in css()
          and "--ok:#4cc38a;" in css() and "--font-text:Georgia, serif;" in css(), "colors of the theme over the default: " + css())
    check(themes()["icons"]["spider"] == "<svg>mine</svg>" and len(themes()["icons"]) == len(t["icons"]), "icons of the theme over the default")
    check(all(themes()["icons"][x] == t["icons"][x] for x in ("app", "agent-aranha")), "teia and its agents keep their icons in any theme")
    check(get("/themes/night/style.css", auth=False)[0] == 200 and css("/theme.css?12") == css(), "files of the theme")
    check("#000010" not in css("/safe/theme.css") and themes("?safe=1")["active"] == "teia"
          and [x["id"] for x in themes("?safe=1")["themes"]] == ["paper", "teia"], "safe theme")
    parts = themes()["parts"]
    check(parts["nodes/task"] == ["night", "teia"] and parts["nodes/chat"] == ["night"] and parts["nodes/bot"] == ["teia"]
          and parts["links"] == ["night", "teia"] and parts["background"] == parts["scene"] == ["night"] and "helper" not in parts
          and parts["bots/moon"] == ["night"] and parts["bots/web"] == ["teia"], "parts of the theme over the default: %r" % parts)
    check(next(x for x in themes()["themes"] if x["id"] == "night")["code"], "a theme with code says so")
    check(all(v == ["teia"] for v in themes("?safe=1")["parts"].values()) and not any(x["code"] for x in themes("?safe=1")["themes"]), "safe parts")
    check(choose("bad") == 200 and "--err:#f00;" in css() and "--bg:#14161a;" in css(), "a bad value gives way to the default")
    check(not any(x in css() for x in ("evil", "x:y", "a;b")), "theme.json cannot carry rules")
    check(len(next(x for x in themes()["themes"] if x["id"] == "bad")["problems"]) == 7, "problems are explained")
    check(choose("worse") == 200 and "--bg:#14161a;" in css() and themes()["themes"][-1]["problems"], "broken theme.json")
    for bad in ("none", "../teia", "a/b", 3, {"a": 1}):
        check(choose(bad) == 400, "theme %r" % (bad,))
    check(themes()["active"] == "worse", "a refused theme changes nothing")
    shutil.rmtree(os.path.join(env["TEIA_CONFIG_DIR"], "runtime/teia/ui/themes/worse"))
    check(themes()["active"] == "teia" and "--bg:#14161a;" in css(), "a theme that is gone")
    check(choose(None) == 200, "back to the default")

    # The binary alone, without the runtime directory beside it, explains itself.
    alone = os.path.join(tmp.name, "alone", os.path.basename(TEIA))
    os.mkdir(os.path.dirname(alone))
    shutil.copy(TEIA, alone)
    bare = {k: v for k, v in env.items() if k not in ("TEIA_RUNTIME", "MICO_RUNTIME")}
    r = subprocess.run([alone, "ui", "0"], env=bare, capture_output=True, text=True, timeout=10)
    check(r.returncode == 1 and "beside the teia binary" in r.stderr and not r.stdout, "missing page: " + r.stderr)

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

    # A widget is a document the page composes and we serve for a minute, because a blob: iframe
    # would inherit the policy above and could not run its own inline script or style.
    doc = b'<!DOCTYPE html><html><head><script>var x = 1;</script></head><body>hi</body></html>'
    widget = json.dumps({"html": doc.decode()}).encode()
    js = {"Content-Type": "application/json"}
    check(get("/api/widget-frames", js, "POST", auth=False, body=widget)[0] == 403, "widget frame needs the token")
    for bad in ({"html": 3}, {"html": ""}, {"html": "a" * (200 * 1024)}):
        raw_body = json.dumps(bad).encode()
        check(get("/api/widget-frames", js, "POST", body=raw_body)[0] in (400, 413), "widget frame body")
    status, _, body_out = get("/api/widget-frames", js, "POST", body=widget)
    url = json.loads(body_out)["url"]
    check(status == 200 and url.startswith("/frame/") and len(url) == len("/frame/") + 32, "widget frame url")
    status, headers, served = get(url, auth=False)
    frame_csp = headers["Content-Security-Policy"]
    check(status == 200 and served == doc and "text/html" in headers["Content-Type"], "served widget document")
    check("script-src 'unsafe-inline'" in frame_csp and "style-src 'unsafe-inline'" in frame_csp
          and "frame-ancestors 'self'" in frame_csp, "widget frame csp")
    check(get("/frame/" + "0" * 32, auth=False)[0] == 404, "unknown widget frame")
    check(get("/frame/xyz", auth=False)[0] == 404, "malformed widget frame")
    check(get(url, {"Host": "evil.example"}, auth=False)[0] == 403, "foreign host on a widget frame")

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
    if os.name == "nt":
        ui.terminate()
        _, err = ui.communicate(timeout=10)
        check(not err, "stderr: " + err)
    else:
        ui.send_signal(signal.SIGINT)
        _, err = ui.communicate(timeout=10)
        check(ui.returncode == 130, "exit code %s on Ctrl-C: %s" % (ui.returncode, err))
        check(not err, "stderr: " + err)
    held.close()
    print("ui ok")
finally:
    if ui.poll() is None:
        ui.kill()
        ui.wait(timeout=5)
