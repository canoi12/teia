#!/usr/bin/env python3
"""`teia ui` seen from outside: what it serves, what it refuses and how it stops."""
import http.client, json, os, shutil, signal, socket, subprocess, sys, tempfile, threading, time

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
    with open(path, "w", newline="\n") as f:
        f.write(text)
put("voice.js", "// my voice\n")
put("lib/extra.js", "// my library\n")
put("themes/teia/bots/orb.js", "// my orb\n")
put("themes/teia/bots/owl.js", "// my owl\n")
put("sw.js", "// my worker\n")
put(".git/HEAD", "ref: refs/heads/main\n")
put(".git/config", "[core]\n\trepositoryformatversion = 0\n")
for name in (".hidden.js", "notes.md", "themes/teia/bots/bad name.js", "themes/teia/bots/readme.txt", "../ui-secret/x.js", "../outside.js"):
    put(name, "not served")
linked = True
try:
    os.symlink(os.path.join(tmp.name, "runtime", "teia", "outside.js"), os.path.join(mine, "leak.js"))
    os.symlink(os.path.join(tmp.name, "runtime", "teia", "ui-secret"), os.path.join(mine, "leaks"))
    # MSYS2's python falls back to copying the target instead of linking: there is no link to test then.
    linked = os.path.islink(os.path.join(mine, "leak.js")) and os.path.islink(os.path.join(mine, "leaks"))
except OSError:
    linked = False # Windows without the privilege

ui = subprocess.Popen([TEIA, "ui", "0"], env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
# A reader thread: select() only takes sockets on Windows, and the pipe has to be drained anyway.
ui_err = []
def drain_err():
    for chunk in iter(lambda: ui.stderr.read(4096), ""):
        ui_err.append(chunk)
err_reader = threading.Thread(target=drain_err, daemon=True)
err_reader.start()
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
    for path in ("/", "/app.js", "/app.css", "/graph.js", "/physics.js", "/fx.js", "/overlay.js", "/artifact_shell.js", "/focus.js", "/conversation.js", "/copy.js", "/extensions.js", "/workflow.js", "/rule_form.js", "/drafts.js", "/suggest.js", "/images.js", "/palette.js", "/catalog.js", "/skills_panel.js", "/settings_panel.js", "/settings_fields.js", "/settings_permissions.js", "/settings_appearance.js", "/settings_voice.js", "/settings_providers.js", "/settings_agents.js", "/settings_plugins.js", "/settings_dev.js", "/plan.js", "/sketch.js", "/widget.js", "/plugin.js", "/botdoc.js", "/filetree.js", "/filegrid.js", "/explorer.js", "/highlight.js", "/markdown.js", "/voice.js", "/bot_styles.js", "/theme.js", "/theme.css", "/shades.css", "/teia_bot.js", "/themes/base/icons/spider.svg", "/themes/base/icons/widget.svg", "/themes/base/icons/sketch.svg", "/themes/base/colors/paper.json", "/themes/teia/bots/web.js", "/themes/teia/bots/spider.js", "/themes/teia/gel.js", "/themes/teia/light.js", "/themes/teia/links.js", "/themes/teia/nodes/project.js", "/themes/orbit/bots/planet.js", "/parts.js", "/links.js", "/drag.js", "/screen.js", "/back.js", "/elements.js", "/scene_view.js", "/vendor/preact.js", "/installed.js", "/inbox.js", "/notify.js", "/phone.js", "/pair.js", "/sw.js", "/app/manifest.json", "/app/icon.svg", "/app/icon-192.png"):
        status, headers, body = get(path, auth=False)
        csp = headers["Content-Security-Policy"]
        check(status == 200 and body and "default-src 'none'" in csp, "asset " + path)
        check("script-src 'self'" in csp and "unsafe-inline" not in csp and "frame-src 'self'" in csp, "csp " + path)
        check(token.encode() not in body, "token in " + path)

    state = json.loads(get("/api/state")[2])
    check(isinstance(state.get("ui_rev"), int) and state["ui_rev"] >= 1, "ui_rev in state")

    # Files of the user win one by one; /safe/ is the page without them.
    for path, body in (("/voice.js", b"// my voice\n"), ("/lib/extra.js", b"// my library\n"), ("/themes/teia/bots/owl.js", b"// my owl\n")):
        check(get(path, auth=False)[2] == body, "file of the user " + path)
    for path in ("/safe/", "/safe/app.js", "/safe/voice.js", "/safe/vendor/preact.js", "/safe/themes/teia/gel.js", "/safe/themes/teia/bots/orb.js"):
        status, headers, body = get(path, auth=False)
        check(status == 200 and body and b"// my" not in body and "default-src 'none'" in headers["Content-Security-Policy"], "safe " + path)
    check(b'"/app' not in get("/safe/", auth=False)[2], "the safe page asks for its own files")
    for path in ("/safe/lib/extra.js", "/safe/themes/teia/bots/owl.js", "/.hidden.js", "/notes.md", "/themes/teia/bots/bad%20name.js",
                 "/.git/HEAD", "/.git/config", "/.git/",
                 "/../outside.js", "/lib/../../outside.js", "/%2e%2e/outside.js", "/lib/..%2f..%2foutside.js", "/safe/../../outside.js", "//voice.js",
                 "/lib", "/lib/", "/lib/extra.js/", "/themes/teia/bots", "/voice.js?x", "/ui.lua", "/pi_approval.js", "/preact.js",
                 "/..\\outside.js", "/safe", *(["/leak.js", "/leaks/x.js"] if linked else [])):
        status, _, body = get(path, auth=False)
        check(status == 404, "must not serve %s: %d %r" % (path, status, body[:60]))
    check(get("/voice.js", method="POST", auth=False)[0] == 405, "post to a file")

    # The installed app: a service worker sees every page of this address, so it is never a file of the user.
    worker = {"Service-Worker": "script"}
    check(b"my worker" not in get("/sw.js", worker, auth=False)[2] and get("/sw.js", worker, auth=False)[0] == 200, "the worker is the shipped one")
    for path in ("/voice.js", "/lib/extra.js", "/safe/app.js", "/app.js"):
        check(get(path, worker, auth=False)[0] == 403, "another service worker: " + path)
    manifest = json.loads(get("/app/manifest.json", auth=False)[2])
    check(manifest["start_url"] == "/" and "token" not in json.dumps(manifest), "manifest")
    for icon in manifest["icons"]:
        status, headers, body = get("/app/" + icon["src"], auth=False)
        check(status == 200 and headers["Content-Type"] == "image/png" and b"\x89PNG" == body[:4], "icon " + icon["src"])
    js = {"Content-Type": "application/json"}
    def enter(key): return get("/api/token", {"X-Teia-App-Key": key}, "POST", auth=False)
    for key in ("", "0" * 32, token):
        check(enter(key)[0] == 403, "app key before there is one: %r" % key)
    check(get("/api/app-key", js, "POST", auth=False, body=b"{}")[0] == 403, "an app key needs the token")
    key = json.loads(get("/api/app-key", js, "POST", body=b"{}")[2])["key"]
    check(len(key) == 32 and key != token and json.loads(get("/api/app-key", js, "POST", body=b"{}")[2])["key"] == key, "one app key")
    check(json.loads(enter(key)[2])["token"] == token, "the app key gets the token")
    check(get("/api/state", {"X-Teia-Token": key})[0] == 403, "the app key is not the token")
    check(get("/api/token", {"X-Teia-App-Key": key}, auth=False)[0] == 403, "only POST")
    for bad in ({"Host": "evil.example:%d" % port}, {"Origin": "http://evil.example"}):
        check(get("/api/token", {"X-Teia-App-Key": key, **bad}, "POST", auth=False)[0] == 403, "app key from elsewhere")
    check(get("/api/app-key/remove", js, "POST", auth=False, body=b"{}")[0] == 403 and enter(key)[0] == 200, "removing needs the token")
    check(get("/api/app-key/remove", js, "POST", body=b"{}")[0] == 200 and enter(key)[0] == 403 and enter("")[0] == 403, "a removed key is refused")
    check(json.loads(get("/api/app-key", js, "POST", body=b"{}")[2])["key"] != key and enter(key)[0] == 403, "the next key is another")
    themes = lambda q="": json.loads(get("/api/theme" + q)[2])
    styles = lambda q="": sorted(p[5:] for p in themes(q)["parts"] if p.startswith("bots/"))
    check(styles() == ["block", "orb", "owl", "spider", "web"] and styles("?safe=1") == ["block", "orb", "spider", "web"], "bot styles")
    put("themes/teia/bots/late.js", "// added while it runs\n")
    check("late" in styles(), "a new style needs no restart")

    # Themes: a style sheet and icons that complete the default ones. A theme with code is a scene, with
    # themes of its own. The root scene "base" owns the identity icons and the ultimate fallback; "teia"
    # extends it and is the theme of whoever never chose.
    shipped = ["teia", "teia/dracula", "teia/github-dark", "teia/github-light", "teia/monokai", "teia/one-dark", "teia/paper"]
    def scenes(q=""): return {w["id"]: w for w in themes(q)["scenes"]}
    def ids(scene, q=""): return [x["id"] for x in scenes(q)[scene]["themes"]]
    def problems(x): return next(y["problems"] for w in scenes().values() for y in w["themes"] if y["id"] == x)
    css = lambda path="/theme.css": get(path, auth=False)[2].decode()
    def choose(value):
        return get("/api/settings", {"Content-Type": "application/json"}, "POST", body=json.dumps({"appearance": {"theme": value}}).encode())[0]
    t = themes()
    check(t["active"] == "teia" and t["scene"] == "teia" and t["bot"] == "web" and t["shipped"] == ["teia", "base"]
          and list(scenes()) == ["teia", "base", "orbit"] and ids("teia") == shipped
          and ids("base") == ["base", "base/dracula", "base/github-dark", "base/github-light", "base/monokai", "base/one-dark", "base/paper"]
          and ids("orbit") == ["orbit", "orbit/aurora", "orbit/mars", "orbit/nebula"] and t["icons"]["spider"].startswith("<svg"), "default theme")
    check("--bg:#14161a;" in css() and "color-scheme:dark" in css() and css().startswith('@import url("themes/teia/style.css");'), "default colors")
    check(not any(problems(x) for x in shipped + ids("base") + ids("orbit")), "problems in a shipped theme")
    check(get("/api/theme", auth=False)[0] == 403, "no token on the theme")
    put("themes/night/theme.json", json.dumps({"name": "Night", "colors": {"bg": "#000010", "accent": "hsl(30 90% 60%)"}, "fonts": {"text": "Georgia, serif"}}))
    put("themes/night/icons/spider.svg", "<svg>mine</svg>")
    for name in ("app", "agent-aranha", "agent-new"):
        put("themes/night/icons/%s.svg" % name, "<svg>mine</svg>")
    put("themes/night/style.css", "b { color: red }\n")
    check(list(scenes()) == ["teia", "base", "orbit"] and ids("teia") == shipped + ["night"], "a directory without code is a theme of the default scene")
    check(choose("night") == 200 and themes()["scene"] == "teia" and themes()["active"] == "night" and "--bg:#000010;" in css(), "and can be used")
    check("night" not in scenes() and themes()["parts"]["nodes/bot"] == ["teia"] and themes()["parts"]["nodes/project"] == ["teia", "base"],
          "a codeless directory rides the chain of its scene: %r" % themes()["parts"])
    for part in ("nodes/task", "nodes/chat", "links", "background", "scene", "helper", "bots/moon"):
        put("themes/night/" + part + ".js", "// mine\n")
    put("themes/bad/theme.json", json.dumps({"scheme": "blue", "colors": {"bg": "red;} b{x:y", "fg": "url(//evil.example/x)", "a;b": "#fff", "ok": 3, "err": "#f00"}, "bot": "../x", "fonts": {"text": "a;b"}}))
    put("themes/worse/theme.json", "{")
    check(choose("night") == 200 and themes()["active"] == themes()["scene"] == "night", "choose a scene")
    check(css().startswith('@import url("themes/night/style.css");') and "--bg:#000010;" in css() and "--accent:hsl(30 90% 60%);" in css()
          and "--ok:#4cc38a;" in css() and "--font-text:Georgia, serif;" in css(), "colors of the theme over the default: " + css())
    check(themes()["icons"]["spider"] == "<svg>mine</svg>" and len(themes()["icons"]) == len(t["icons"]), "icons of the theme over the default")
    check(all(themes()["icons"][x] == t["icons"][x] for x in ("app", "agent-aranha")), "teia and its agents keep their icons in any theme")
    check(get("/themes/night/style.css", auth=False)[0] == 200 and css("/theme.css?12") == css(), "files of the theme")
    check("#000010" not in css("/safe/theme.css") and themes("?safe=1")["active"] == "teia"
          and list(scenes("?safe=1")) == ["teia", "base", "orbit"] and ids("teia", "?safe=1") == shipped, "safe theme")
    parts = themes()["parts"]
    check(parts["nodes/task"] == ["night"] and parts["nodes/chat"] == ["night"] and "nodes/bot" not in parts
          and parts["links"] == ["night", "base"] and parts["background"] == parts["scene"] == ["night"] and "helper" not in parts
          and parts["nodes/project"] == ["base"] and parts["bots/moon"] == ["night"]
          and "bots/web" not in parts and parts["bots/block"] == ["base"], "parts of the theme over the base: %r" % parts)
    check(scenes()["night"]["code"] and not scenes()["teia"]["code"] and not scenes()["base"]["code"] and not scenes()["orbit"]["code"], "a scene with code says so")
    check(themes("?safe=1")["parts"]["nodes/project"] == ["teia", "base"] and themes("?safe=1")["parts"]["bots/web"] == ["teia"]
          and themes("?safe=1")["parts"]["bots/block"] == ["base"] and not any(x["code"] for x in scenes("?safe=1").values()), "safe parts")

    # The themes of a scene change its colors and nothing else of it.
    put("themes/night/colors/dawn.json", json.dumps({"scheme": "light", "colors": {"bg": "#ffeedd"}}))
    check(ids("night") == ["night", "night/dawn"] and "night" not in ids("teia"), "each scene has its themes")
    check(choose("night/dawn") == 200 and themes()["scene"] == "night" and themes()["active"] == "night/dawn" and themes()["parts"] == parts, "a theme of a scene")
    check(css().startswith('@import url("themes/night/style.css");') and "--bg:#ffeedd;" in css() and "--accent:hsl(30 90% 60%);" in css()
          and "--ok:#4cc38a;" in css() and "color-scheme:light" in css() and "--font-text:Georgia, serif;" in css(), "colors over those of the scene: " + css())
    os.remove(os.path.join(env["TEIA_CONFIG_DIR"], "runtime/teia/ui/themes/night/colors/dawn.json"))
    check(themes()["active"] == "night", "a theme that is gone gives way to its scene")
    check(choose("teia/paper") == 200 and themes()["scene"] == "teia" and "--bg:#f6f3ec;" in css(), "a theme of the default scene")
    with open(os.path.join(env["TEIA_CONFIG_DIR"], "prefs.json"), "w") as f: json.dump({"appearance": {"theme": "paper"}}, f)
    check(themes()["active"] == "teia/paper", "the choice of Paper from before")
    check(choose("bad") == 200 and "--err:#f00;" in css() and "--bg:#14161a;" in css(), "a bad value gives way to the default")
    check(not any(x in css() for x in ("evil", "x:y", "a;b")), "theme.json cannot carry rules")
    check(len(problems("bad")) == 7, "problems are explained")
    check(choose("worse") == 200 and "--bg:#14161a;" in css() and problems("worse"), "broken theme.json")
    for bad in ("none", "../teia", "a/b", "teia/none", "teia/", "/teia", "teia/../teia", "teia/paper/x", 3, {"a": 1}):
        check(choose(bad) == 400, "theme %r" % (bad,))
    check(themes()["active"] == "worse", "a refused theme changes nothing")
    shutil.rmtree(os.path.join(env["TEIA_CONFIG_DIR"], "runtime/teia/ui/themes/worse"))
    check(themes()["active"] == "teia" and "--bg:#14161a;" in css(), "a theme that is gone")
    check(choose(None) == 200, "back to the default")

    # Base is a scene of its own and is where the icons and the fallback colors live; choosing it keeps
    # the look of its own theme.json. The ids of before still resolve.
    check(choose("base") == 200 and themes()["active"] == themes()["scene"] == "base" and themes()["bot"] == "block", "the root scene")
    check(css().startswith('@import url("themes/base/style.css");') and "--bg:#14161a;" in css(), "the colors and the sheet of base")
    check(choose("base/paper") == 200 and themes()["active"] == "base/paper" and themes()["bot"] == "block" and "--bg:#f6f3ec;" in css(), "a palette of base")
    for value, active, bot in (("teia", "teia", "web"), ("orbit", "orbit", "planet"), ("orbit/mars", "orbit/mars", "planet")):
        check(choose(value) == 200 and themes()["active"] == active and themes()["bot"] == bot, "legacy id " + value)
    check(choose(None) == 200, "back to the default again")

    # A scene of yours extends another and overrides one file at a time; the chain decides which file of
    # a part is used, nearest first, and ends at base.
    put("themes/forest/theme.json", json.dumps({"name": "Forest", "extends": "teia"}))
    put("themes/forest/nodes/project.js", "// forest\n")
    put("themes/forest/colors/leaf.json", json.dumps({"colors": {"bg": "#0b1f0b"}}))
    check("forest" in scenes() and scenes()["forest"]["code"] and ids("forest")[:2] == ["forest", "forest/leaf"], "a scene extends another")
    check(choose("forest") == 200 and themes()["scene"] == "forest" and themes()["bot"] == "web" and themes()["shipped"] == ["teia", "base"], "and is chosen")
    forest_parts = themes()["parts"]
    check(forest_parts["nodes/project"] == ["forest", "teia", "base"] and forest_parts["nodes/task"] == ["teia"]
          and forest_parts["bots/web"] == ["teia"] and forest_parts["bots/block"] == ["base"], "the child wins, then its parents: %r" % forest_parts)
    check(choose("forest/leaf") == 200 and themes()["active"] == "forest/leaf" and "--bg:#0b1f0b;" in css(), "a palette of the chain")

    # A directory that only declares an extends is a scene too, without code: it keeps the sheet and the
    # icons of base, may override a normal icon, but not app or agent-*.
    put("themes/plain/theme.json", json.dumps({"name": "Plain", "extends": "base"}))
    put("themes/plain/icons/spider.svg", "<svg>plain</svg>")
    put("themes/plain/icons/bell.svg", "<svg>plain-bell</svg>")
    for name in ("app", "agent-aranha"):
        put("themes/plain/icons/%s.svg" % name, "<svg>plain</svg>")
    check("plain" in scenes() and not scenes()["plain"]["code"], "a codeless scene")
    check(choose("plain") == 200 and themes()["active"] == themes()["scene"] == "plain" and themes()["bot"] == "block"
          and themes()["shipped"] == ["base"], "a codeless child of base")
    check(css().startswith('@import url("themes/base/style.css");'), "the sheet of base: " + css())
    check(themes()["icons"]["spider"] == "<svg>plain</svg>" and themes()["icons"]["bell"] == "<svg>plain-bell</svg>"
          and all(themes()["icons"][x] == t["icons"][x] for x in ("app", "agent-aranha")), "its icons, but never the identity")
    check(ids("plain") == ["plain"] + ["plain/" + x.split("/")[1] for x in shipped if "/" in x], "the palettes of base")

    # A chain that cannot be followed stops and says why, and the rest still counts.
    put("themes/loop-a/theme.json", json.dumps({"name": "A", "extends": "loop-b"}))
    put("themes/loop-b/theme.json", json.dumps({"name": "B", "extends": "loop-a"}))
    check("loop-a" in scenes() and choose("loop-a") == 200 and themes()["active"] == themes()["scene"] == "loop-a", "a cycle is still a scene")
    check(any("extends cycle" in p for p in problems("loop-a")), "a cycle says so: %r" % problems("loop-a"))
    check(css().startswith(":root {") and themes()["bot"] == "block", "a cycle falls back to base")
    put("themes/orphan/theme.json", json.dumps({"name": "Orphan", "extends": "nope"}))
    check("orphan" in scenes() and choose("orphan") == 200 and themes()["active"] == themes()["scene"] == "orphan", "a missing parent is still a scene")
    check(any("unknown scene" in p for p in problems("orphan")) and themes()["bot"] == "block"
          and themes()["parts"]["nodes/project"] == ["base"], "a missing parent falls back to base: %r" % problems("orphan"))
    put("themes/tricky/theme.json", json.dumps({"name": "Tricky", "extends": "../base"}))
    check("tricky" not in scenes() and any("name of a scene" in p for p in problems("tricky")), "a parent that is not a name")
    check(choose("tricky") == 200 and themes()["active"] == "tricky" and themes()["scene"] == "teia", "an invalid extends is a theme of the default")

    # Safe mode hides the whole user tree: the scenes of yours and their parents are gone.
    check(list(scenes("?safe=1")) == ["teia", "base", "orbit"] and not any(x in scenes("?safe=1") for x in ("forest", "plain", "loop-a", "loop-b", "orphan"))
          and ids("teia", "?safe=1") == shipped and themes("?safe=1")["active"] == "teia", "safe hides the user scenes")
    choose(None)
    for gone in ("forest", "plain", "loop-a", "loop-b", "orphan", "tricky"):
        shutil.rmtree(os.path.join(env["TEIA_CONFIG_DIR"], "runtime/teia/ui/themes", gone))
    check(themes()["active"] == "teia" and "--bg:#14161a;" in css(), "and the default comes back")

    # A phone, through Tailscale Serve: it keeps the Host of the phone and says whose device it is.
    ts = "note.tail1.ts.net"
    phone = {"Host": ts, "Tailscale-User-Login": "me@example.com", "X-Forwarded-For": "100.64.0.2", "X-Forwarded-Host": ts}
    without = lambda name: {k: v for k, v in phone.items() if k != name}
    def post(path, body=b"{}", headers=None, auth=True): return get(path, {**js, **(headers or {})}, "POST", auth=auth, body=body)
    def pair(code, headers=phone, name="Pixel"): return get("/api/token", {**headers, "X-Teia-Phone-Code": code, "X-Teia-Phone-Name": name}, "POST", auth=False)
    def new_code(): return json.loads(post("/api/phones/code", json.dumps({"host": ts, "login": "me@example.com"}).encode())[2])["code"]
    check(get("/", phone, auth=False)[0] == 403, "no address of Tailscale before teia phone")
    for bad in ({}, {"host": "localhost", "login": "me"}, {"host": "127.0.0.1", "login": "me"}, {"host": ts + ":443", "login": "me"}, {"host": ts + "/x", "login": "me"},
                {"host": ts, "login": ""}, {"host": ts, "login": "a\nb"}, {"host": 3, "login": "me"}):
        check(post("/api/phones/code", json.dumps(bad).encode())[0] == 400, "phone code for %r" % bad)
    code = new_code()
    check(len(code) == 8 and code.isdigit() and get("/", phone, auth=False)[0] == 200, "the page for the phone")
    check(b"token" not in get("/", phone, auth=False)[2] and get("/api/state", phone, auth=False)[0] == 403, "without a key it gets only the page")
    for what, bad in (("no login", without("Tailscale-User-Login")), ("another account", {**phone, "Tailscale-User-Login": "you@example.com"}),
                      ("funnel", {**without("Tailscale-User-Login"), "Tailscale-Funnel-Request": "?1"}), ("funnel with a login", {**phone, "Tailscale-Funnel-Request": "?1"}),
                      ("another name", {**phone, "Host": "evil.tail1.ts.net"}), ("http origin", {**phone, "Origin": "http://" + ts}), ("foreign origin", {**phone, "Origin": "https://evil.example"}),
                      ("the local name through a proxy", {**phone, "Host": host}), ("the local name, forwarded", {"X-Forwarded-For": "100.64.0.2"})):
        check(get("/", bad, auth=False)[0] == 403 and get("/api/state", bad)[0] == 403 and pair(code, bad)[0] == 403, "phone: " + what)
    check(get("/api/state", phone)[0] == 403, "the token of the daemon does not work there")
    key = json.loads(post("/api/app-key")[2])["key"]
    check(get("/api/token", {**phone, "X-Teia-App-Key": key}, "POST", auth=False)[0] == 403, "nor the key of the app")
    check(get("/api/token", {**phone, "X-Teia-Code": json.loads(post("/api/codes")[2])["code"]}, "POST", auth=False)[0] == 403, "nor a code of teia open")
    check(get("/api/token", {"X-Teia-Phone-Code": code}, "POST", auth=False)[0] == 403, "a phone code only works on a phone")
    status, _, body = pair(code, name="Pix\x1bel " + "x" * 100)
    mine_ = json.loads(body)["token"]
    with_key = {**phone, "X-Teia-Token": mine_, "Origin": "https://" + ts}
    check(status == 200 and len(mine_) == 32 and mine_ not in (token, key) and get("/api/state", with_key)[0] == 200, "a phone gets its key")
    check(pair(code)[0] == 403, "a code works once")
    check(get("/api/state", {"X-Teia-Token": mine_})[0] == 403, "the key of a phone does not work on the computer")
    for path, method in (("/api/phones", "GET"), ("/api/phones/code", "POST"), ("/api/phones/invite", "POST"), ("/api/phones/1/remove", "POST"), ("/api/codes", "POST"), ("/api/reload", "POST"), ("/api/dev", "GET"), ("/api/dev/install", "POST"), ("/api/app-key", "POST"), ("/api/app-key/remove", "POST")):
        check(get(path, {**with_key, **js}, method, body=b"{}" if method == "POST" else None)[0] == 403, "a phone gives no access: " + path)
    listed = get("/api/phones")[2]
    check(mine_.encode() not in listed and [p["id"] for p in json.loads(listed)["phones"]] == [1] and "\x1b" not in json.loads(listed)["phones"][0]["name"], "list of phones")
    code = new_code()
    wrong = "%08d" % ((int(code) + 1) % 10**8)
    check([pair(wrong)[0] for _ in range(5)] == [403] * 5 and pair(code)[0] == 403, "a code dies after wrong ones")
    old, code = new_code(), new_code()
    check(old == code or pair(old)[0] == 403, "a new code replaces the last")
    second = json.loads(pair(code)[2])["token"]
    check(post("/api/phones/1/remove")[0] == 200 and post("/api/phones/1/remove")[0] == 404, "remove a phone")
    check(get("/api/state", with_key)[0] == 403 and get("/api/state", {**phone, "X-Teia-Token": second})[0] == 200, "only the removed one loses access")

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

    for path in ("/api/state", "/api/tasks/1", "/api/dev", "/api/assistant"):
        check(get(path, auth=False)[0] == 403, "no token on " + path)
        check(get(path, {"X-Teia-Token": "0" * 32})[0] == 403, "wrong token on " + path)
    check(get("/api/dev/install", js, "POST", auth=False, body=b"{}")[0] == 403, "no token on /api/dev/install")
    check(get("/api/assistant", js, "POST", auth=False, body=b"{}")[0] == 403, "no token on creating the assistant")
    made = [get("/api/assistant", js, "POST", body=b"{}") for _ in range(2)]
    check([r[0] for r in made] == [200, 200] and json.loads(made[0][2])["id"] == json.loads(made[1][2])["id"], "one assistant")
    check(json.loads(get("/api/home")[2])["assistant"] == json.loads(made[0][2])["id"], "home tells which bot is the assistant")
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
    check(raw(b"GET / HTTP/1.1\r\nX: " + b"a" * 100000)[:12] == b"HTTP/1.1 400", "oversized request")

    # A request refused before it arrives whole: the answer gets there, and what is left is read only up to a limit.
    def too_long(size):
        s = socket.create_connection(("127.0.0.1", port), timeout=15)
        sent, answer = 0, b""
        try:
            s.sendall(b"POST /api/widget-frames HTTP/1.1\r\nHost: 127.0.0.1:%d\r\nX-Teia-Token: %s\r\nContent-Type: application/json\r\nContent-Length: %d\r\n\r\n" % (port, token.encode(), size))
            while sent < size:
                s.sendall(b"x" * 65536); sent += 65536
            answer = s.recv(100)
        except ConnectionError: pass
        s.close()
        return sent, answer[:12]
    check(too_long(5 * 1024 * 1024)[1] == b"HTTP/1.1 413", "the answer to a long request")
    check(too_long(1024 * 1024 * 1024)[0] < 64 * 1024 * 1024, "reads without end")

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

    # The PDF viewer: a file body streamed with Range, and the page token in the query.
    pdfdir = os.path.join(tmp.name, "pdfs")
    os.makedirs(pdfdir, exist_ok=True)
    st, _, body = get("/api/projects", js, "POST", body=json.dumps({"path": pdfdir}).encode())
    check(st == 200, "add a project for the PDFs")
    pdf_project = json.loads(body)["id"]

    def put_pdf(name, data):
        with open(os.path.join(pdfdir, name), "wb") as f: f.write(data)

    def mint(name):
        st, _, body = get("/api/pdf", js, "POST", body=json.dumps({"scope": "project", "id": pdf_project, "path": name}).encode())
        check(st == 200, "mint " + name)
        return json.loads(body)["url"] + "?t=" + token

    doc = b"%PDF-1.4\n" + bytes(range(256)) * 40 + b"\n%%EOF\n"
    put_pdf("doc.pdf", doc)
    pdf_url = mint("doc.pdf")
    check(get(pdf_url, auth=False)[0] == 200 and get(pdf_url.replace("?t=" + token, ""), auth=False)[0] == 403
          and get(pdf_url.replace("?t=" + token, "?t=" + "0" * 32), auth=False)[0] == 403, "the pdf needs the token")
    st, h, body = get(pdf_url, auth=False)
    check(st == 200 and body == doc and h.get("Accept-Ranges") == "bytes", (st, h))
    etag = h.get("ETag", "")
    check(etag.startswith('"') and not etag.startswith("W/") and h.get("Content-Length") == str(len(doc)) and "Content-Range" not in h, h)

    def ranged(value): return get(pdf_url, {"Range": value}, auth=False)

    st, h, body = ranged("bytes=0-9")
    check(st == 206 and body == doc[:10] and h.get("Content-Range") == "bytes 0-9/%d" % len(doc) and h.get("Content-Length") == "10", (st, h, body))
    st, h, body = ranged("bytes=10-")
    check(st == 206 and body == doc[10:] and h.get("Content-Range") == "bytes 10-%d/%d" % (len(doc) - 1, len(doc)), (st, h))
    st, h, body = ranged("bytes=-16")
    check(st == 206 and body == doc[-16:] and h.get("Content-Range") == "bytes %d-%d/%d" % (len(doc) - 16, len(doc) - 1, len(doc)), (st, h))
    st, h, body = ranged("bytes=0-999999")
    check(st == 206 and body == doc and h.get("Content-Range") == "bytes 0-%d/%d" % (len(doc) - 1, len(doc)), (st, h))
    for bad in ("bytes=999999-", "bytes=-0"):
        st, h, body = ranged(bad)
        check(st == 416 and body == b"" and h.get("Content-Range") == "bytes */%d" % len(doc), (bad, st, h))
    for ignore in ("bytes=0-4,10-14", "bytes=hello", "bytes=5-2"):
        st, h, body = ranged(ignore)
        check(st == 200 and body == doc, (ignore, st))
    st, h, body = get(pdf_url, {"Range": "bytes=0-9", "If-Range": etag}, auth=False)
    check(st == 206 and len(body) == 10, (st, h))
    st, h, body = get(pdf_url, {"Range": "bytes=0-9", "If-Range": '"other"'}, auth=False)
    check(st == 200 and body == doc, (st, h))

    st, h, body = get(pdf_url, method="HEAD", auth=False)
    check(st == 200 and body == b"" and h.get("Content-Length") == str(len(doc)) and h.get("Accept-Ranges") == "bytes", (st, h))
    check(get(pdf_url.replace("?t=" + token, ""), method="HEAD", auth=False)[0] == 403, "HEAD without the token")
    check(get("/api/state", method="HEAD")[0] == 405, "HEAD elsewhere")

    # A rewritten file changes the ETag, so an If-Range from the old one gets the new whole file.
    put_pdf("doc.pdf", doc + b"more")
    st, h, body = get(pdf_url, {"Range": "bytes=0-9", "If-Range": etag}, auth=False)
    check(st == 200 and body == doc + b"more", (st, body))

    # A 64 MB sparse file: the suffix (where the xref is) comes at once, and the whole body arrives.
    with open(os.path.join(pdfdir, "big.pdf"), "wb") as f:
        f.write(b"%PDF-1.4\n")
        f.truncate(64 * 1024 * 1024)
    big_url = mint("big.pdf")
    began = time.time()
    st, h, body = get(big_url, {"Range": "bytes=-16"}, auth=False)
    check(st == 206 and len(body) == 16 and time.time() - began < 5, "the suffix of a big file comes at once")
    st, h, body = get(big_url, auth=False)
    check(st == 200 and len(body) == 64 * 1024 * 1024, (st, None if body is None else len(body)))

    # A reader that stops taking the body does not take a slot from /api/state, and is dropped.
    stalled = socket.create_connection(("127.0.0.1", port), timeout=20)
    stalled.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, 65536)
    stalled.sendall(("GET %s HTTP/1.1\r\nHost: %s\r\n\r\n" % (big_url, host)).encode())
    head = b""
    while b"\r\n\r\n" not in head:
        head += stalled.recv(1)
    check(b"HTTP/1.1 200" in head, "the big body starts")
    began = time.time()
    check(get("/api/state")[0] == 200 and time.time() - began < 3, "a stalled body does not block the server")
    # Well past TEIA_STREAM_IDLE_MS (10s), counted from the write the server completed last: the
    # deadline restarts on every piece sent, so a client that resumes reading a moment before it
    # would restart it and drain the whole file. Sleeping twice the limit leaves room for a runner
    # slow to fill the socket buffers.
    time.sleep(20)
    stalled.settimeout(10)
    got = len(head)
    try:
        while chunk := stalled.recv(65536): got += len(chunk)
    except ConnectionError:
        pass
    stalled.close()
    check(got < 64 * 1024 * 1024, "a stalled reader does not get the whole file")

    # A client that leaves in the middle of the body leaves the server alive, with nothing on stderr.
    leaving = socket.create_connection(("127.0.0.1", port), timeout=20)
    leaving.sendall(("GET %s HTTP/1.1\r\nHost: %s\r\n\r\n" % (big_url, host)).encode())
    leaving.recv(1024)
    leaving.close()
    time.sleep(0.5)
    check(get("/api/state")[0] == 200, "the server is alive after a client left")
    time.sleep(0.1)
    noise = "".join(ui_err)
    check(not noise, "nothing on stderr after a client left: " + repr(noise))

    # A proxy opens many connections at once: past the limit they wait.
    many = [socket.create_connection(("127.0.0.1", port), timeout=15) for _ in range(100)]
    time.sleep(0.5) # all of them reach the server before any slot is free
    for s in many:
        s.sendall(("GET /app.js HTTP/1.1\r\nHost: %s\r\n\r\n" % host).encode())
    check(all(s.recv(12) == b"HTTP/1.1 200" for s in many), "many connections at once")
    for s in many:
        s.close()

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
    else:
        ui.send_signal(signal.SIGINT)
    ui.wait(timeout=10)
    err_reader.join(timeout=2)
    err = "".join(ui_err)
    if os.name != "nt":
        check(ui.returncode == 130, "exit code %s on Ctrl-C: %s" % (ui.returncode, err))
    check(not err, "stderr: " + err)
    held.close()
    print("ui ok")
finally:
    if ui.poll() is None:
        ui.kill()
        ui.wait(timeout=5)
