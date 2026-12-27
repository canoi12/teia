#!/usr/bin/env python3
"""`teia daemon`, `teia open` and database upgrades. Never touches the real systemd. Usage: daemon.py <teia>"""
import http.client, json, os, re, shutil, signal, socket, sqlite3, subprocess, sys, tempfile, time

TEIA = os.path.abspath(sys.argv[1])
T = tempfile.TemporaryDirectory()
D = os.path.realpath(T.name)
for d in ("bin", "proj", "home", "conf"): os.makedirs(D + "/" + d)
def put(path, s, mode=0o644):
    with open(path, "w") as f: f.write(s)
    os.chmod(path, mode)
# Stand-ins that record how they were called.
for name in ("systemctl", "xdg-open"):
    put(D + "/bin/" + name, '#!/bin/sh\necho "%s $*" >> "%s/calls"\n' % (name, D), 0o755)
def calls():
    try: s = open(D + "/calls").read().splitlines(); os.unlink(D + "/calls"); return s
    except FileNotFoundError: return []

env = dict(os.environ, HOME=D + "/home", PATH=D + "/bin:/usr/bin:/bin", TEIA_DB=D + "/m.db", TEIA_CONFIG_DIR=D + "/conf",
           XDG_CONFIG_HOME=D + "/100% \"odd\" $dir", http_proxy="http://127.0.0.1:9", all_proxy="http://127.0.0.1:9")
for k in ("TEIA_DEPTH", "MICO_DEPTH", "MICO_DB", "MICO_CONFIG_DIR", "XDG_STATE_HOME", "no_proxy", "NO_PROXY"): env.pop(k, None)
def run(*args, cwd=D + "/proj"):
    r = subprocess.run([TEIA, *args], cwd=cwd, env=env, capture_output=True, text=True, timeout=20)
    return r.returncode, r.stdout, r.stderr
def check(cond, what):
    if not cond: raise AssertionError(what)
def test(fn): fn(); print("ok ", fn.__name__); return fn
def free_port():
    with socket.socket() as s: s.bind(("127.0.0.1", 0)); return s.getsockname()[1]
def req(method, path, headers, body=None):
    c = http.client.HTTPConnection("127.0.0.1", port, timeout=10)
    c.request(method, path, body, headers); r = c.getresponse(); data = r.read()
    return r.status, data
def start():
    p = subprocess.Popen([TEIA, "daemon", str(port)], cwd=D + "/home", env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
    line = p.stdout.readline()
    check("teia daemon on port %d" % port in line and "#" not in line, line or p.stderr.read())
    return p
def stop(p, sig=signal.SIGTERM):
    p.send_signal(sig); _, err = p.communicate(timeout=10); check(not err, err); return p.returncode

port, daemon = free_port(), None
try:
    @test
    def upgrades_an_old_database():
        db = sqlite3.connect(env["TEIA_DB"])
        db.executescript("""
            CREATE TABLE runs (id INTEGER PRIMARY KEY, pid INTEGER NOT NULL, script TEXT, cwd TEXT, status TEXT NOT NULL, started_at INTEGER NOT NULL, ended_at INTEGER);
            CREATE TABLE tasks (id INTEGER PRIMARY KEY, run_id INTEGER NOT NULL REFERENCES runs(id), agent TEXT NOT NULL, model TEXT, mode TEXT, cwd TEXT,
              prompt TEXT, status TEXT NOT NULL, text TEXT, error TEXT, session_id TEXT, exit_code INTEGER, cost_usd REAL, tokens_in INTEGER, tokens_out INTEGER,
              created_at INTEGER NOT NULL, started_at INTEGER, ended_at INTEGER);
            CREATE TABLE chats (id INTEGER PRIMARY KEY, cwd TEXT NOT NULL, model TEXT, created_at INTEGER NOT NULL);
            CREATE TABLE messages (id INTEGER PRIMARY KEY, chat_id INTEGER NOT NULL REFERENCES chats(id), at INTEGER NOT NULL, json TEXT NOT NULL);
            INSERT INTO runs VALUES (1, 1, 'x', '/', 'finished', 1, 2);
            INSERT INTO tasks (id, run_id, agent, prompt, status, created_at) VALUES (7, 1, 'claude', 'old prompt', 'succeeded', 1);
            INSERT INTO chats VALUES (3, '/usr', 'a/b', 5), (4, '/usr', 'a/b', 6);
            INSERT INTO messages VALUES (1, 3, 5, '{"role":"user","content":"old question"}');
            PRAGMA user_version = 2;""")
        db.close()
        # Several at once: only one upgrades, the others wait for it.
        ps = [subprocess.Popen([TEIA, "tasks"], env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True) for _ in range(6)]
        for p in ps:
            out, err = p.communicate(timeout=20)
            check(p.returncode == 0 and "old prompt" in out, err)
        db = sqlite3.connect(env["TEIA_DB"])
        check(db.execute("PRAGMA user_version").fetchone() == (24,), "version")
        check(db.execute("SELECT name FROM sqlite_master WHERE type='table' AND name='blocks'").fetchone() == ("blocks",), "blocks table")
        cols = {r[1] for r in db.execute("PRAGMA table_info(chats)").fetchall()}
        check({"delegate_agent", "delegate_model", "tokens_in", "tokens_out", "tokens_cached", "context_size", "engine", "ext_session_id", "tool_groups", "effort", "policy"} <= cols, cols)
        check(db.execute("SELECT DISTINCT tool_groups FROM chats").fetchall() == [(None,)], "existing chats tool_groups null")
        bot_cols = {r[1] for r in db.execute("PRAGMA table_info(bots)").fetchall()}
        check({"color", "avatar", "style", "policy"} <= bot_cols, bot_cols)
        check(db.execute("SELECT path FROM projects").fetchall() == [("/usr",)], "projects")
        check(db.execute("SELECT * FROM workspace_projects").fetchall() == [(1, 1)] and db.execute("SELECT DISTINCT workspace_id FROM chats").fetchall() == [(1,)], "workspace")
        check(db.execute("SELECT chat_id FROM tasks").fetchall() == [(None,)], "tasks")
        db.close()

    @test
    def upgrades_the_single_canvas():
        path = D + "/v4.db"; e = {**env, "TEIA_DB": path}
        subprocess.run([TEIA, "tasks"], env=e, check=True, capture_output=True, timeout=20)
        db = sqlite3.connect(path)
        db.executescript("""
            DROP TABLE workspaces; DROP TABLE workspace_projects; DROP TABLE canvas; DROP TABLE chats;
            CREATE TABLE chats (id INTEGER PRIMARY KEY, cwd TEXT NOT NULL, model TEXT, created_at INTEGER NOT NULL);
            DROP INDEX tasks_closed; ALTER TABLE tasks DROP COLUMN closed;
            ALTER TABLE tasks DROP COLUMN by_user; ALTER TABLE tasks DROP COLUMN changes; ALTER TABLE tasks DROP COLUMN diff;
            CREATE TABLE layout (key TEXT PRIMARY KEY, json TEXT NOT NULL);
            INSERT INTO projects VALUES (1, '/a', 1), (2, '/b', 2);
            INSERT INTO chats VALUES (1, '/a', 'm', 1), (2, '/b', 'm', 1);
            INSERT INTO layout VALUES ('project:1', '{"x":3,"hidden":false}'), ('project:2', '{"hidden":true}'), ('chat:1', '{"open":true}');
            PRAGMA user_version = 4;""")
        db.close()
        r = subprocess.run([TEIA, "tasks"], env=e, capture_output=True, text=True, timeout=20)
        check(r.returncode == 0, r.stderr)
        db = sqlite3.connect(path)
        check(db.execute("SELECT * FROM canvas ORDER BY key").fetchall() == [(1, "chat:1", '{"open":true}'), (1, "project:1", '{"x":3}'), (1, "project:2", "{}")], "canvas")
        check(db.execute("SELECT * FROM workspace_projects").fetchall() == [(1, 1)], "a hidden project stays out")
        check(db.execute("SELECT id, workspace_id FROM chats").fetchall() == [(1, 1), (2, None)], "conversations")
        db.close()

    @test
    def upgrades_v14_to_v15():
        path = D + "/v14.db"; e = {**env, "TEIA_DB": path}
        subprocess.run([TEIA, "tasks"], env=e, check=True, capture_output=True, timeout=20)
        db = sqlite3.connect(path)
        db.executescript("""
            ALTER TABLE chats DROP COLUMN tool_groups;
            DROP INDEX tasks_closed; ALTER TABLE tasks DROP COLUMN closed;
            INSERT INTO chats (id, cwd, model, created_at, workspace_id) VALUES (10, '/proj', 'fake/m1', 1, 1);
            PRAGMA user_version = 14;""")
        db.close()
        r = subprocess.run([TEIA, "tasks"], env=e, capture_output=True, text=True, timeout=20)
        check(r.returncode == 0, r.stderr)
        db = sqlite3.connect(path)
        check(db.execute("PRAGMA user_version").fetchone() == (24,), "v14 version")
        cols = {r[1] for r in db.execute("PRAGMA table_info(chats)").fetchall()}
        check("tool_groups" in cols, cols)
        check(db.execute("SELECT tool_groups FROM chats WHERE id = 10").fetchone() == (None,), "v14 chat preserved with NULL tool_groups")
        check("closed" in {r[1] for r in db.execute("PRAGMA table_info(tasks)")}, "tasks can be closed")
        check(db.execute("SELECT count(*) FROM sqlite_master WHERE name = 'tasks_closed'").fetchone() == (1,), "index")
        db.close()

    @test
    def upgrades_v18_to_v19():
        path = D + "/v18.db"; e = {**env, "TEIA_DB": path}
        subprocess.run([TEIA, "tasks"], env=e, check=True, capture_output=True, timeout=20)
        db = sqlite3.connect(path)
        db.executescript("""
            ALTER TABLE bots DROP COLUMN policy;
            INSERT INTO bots (id, workspace_id, name, dir, created_at) VALUES (1, 1, 'OldBot', 'old-bot', 1);
            PRAGMA user_version = 18;""")
        db.close()
        r = subprocess.run([TEIA, "tasks"], env=e, capture_output=True, text=True, timeout=20)
        check(r.returncode == 0, r.stderr)
        db = sqlite3.connect(path)
        check(db.execute("PRAGMA user_version").fetchone() == (24,), "v18 version")
        bot_cols = {r[1] for r in db.execute("PRAGMA table_info(bots)").fetchall()}
        check("policy" in bot_cols, bot_cols)
        check(db.execute("SELECT policy FROM bots WHERE id = 1").fetchone() == (None,), "v18 bot preserved with NULL policy")
        db.close()

    @test
    def upgrades_v19_to_v20():
        path = D + "/v19.db"; e = {**env, "TEIA_DB": path}
        subprocess.run([TEIA, "tasks"], env=e, check=True, capture_output=True, timeout=20)
        db = sqlite3.connect(path)
        db.executescript("""
            ALTER TABLE chats DROP COLUMN policy;
            INSERT INTO chats (id, cwd, model, created_at, workspace_id) VALUES (1, '/proj', 'fake/m1', 1, 1);
            PRAGMA user_version = 19;""")
        db.close()
        r = subprocess.run([TEIA, "tasks"], env=e, capture_output=True, text=True, timeout=20)
        check(r.returncode == 0, r.stderr)
        db = sqlite3.connect(path)
        check(db.execute("PRAGMA user_version").fetchone() == (24,), "v19 version")
        cols = {r[1] for r in db.execute("PRAGMA table_info(chats)").fetchall()}
        check("policy" in cols, cols)
        check(db.execute("SELECT policy FROM chats WHERE id = 1").fetchone() == (None,), "v19 chat preserved with NULL policy")
        db.close()

    @test
    def upgrades_v22_to_v24():
        path = D + "/v22.db"; e = {**env, "TEIA_DB": path}
        subprocess.run([TEIA, "tasks"], env=e, check=True, capture_output=True, timeout=20)
        db = sqlite3.connect(path)
        db.executescript("""
            ALTER TABLE tasks DROP COLUMN effort; ALTER TABLE tasks DROP COLUMN requests; ALTER TABLE tasks DROP COLUMN waited_ms;
            ALTER TABLE tasks DROP COLUMN tokens_cached; ALTER TABLE tasks DROP COLUMN cost_estimated;
            ALTER TABLE tasks DROP COLUMN context_used; ALTER TABLE tasks DROP COLUMN context_size;
            INSERT INTO tasks (id, run_id, agent, prompt, status, created_at) VALUES (90, 1, 'claude', 'kept', 'succeeded', 1);
            PRAGMA user_version = 22;""")
        db.close()
        r = subprocess.run([TEIA, "tasks"], env=e, capture_output=True, text=True, timeout=20)
        check(r.returncode == 0 and "kept" in r.stdout, r.stderr)
        db = sqlite3.connect(path)
        check(db.execute("PRAGMA user_version").fetchone() == (24,), "v22 version")
        check(db.execute("SELECT effort, requests, waited_ms FROM tasks WHERE id = 90").fetchone() == (None, None, None), "an old worker has no data")
        db.close()

    @test
    def upgrades_v23_to_v24():
        path = D + "/v23.db"; e = {**env, "TEIA_DB": path}
        subprocess.run([TEIA, "tasks"], env=e, check=True, capture_output=True, timeout=20)
        db = sqlite3.connect(path)
        db.executescript("""
            ALTER TABLE tasks DROP COLUMN tokens_cached; ALTER TABLE tasks DROP COLUMN cost_estimated;
            ALTER TABLE tasks DROP COLUMN context_used; ALTER TABLE tasks DROP COLUMN context_size;
            INSERT INTO tasks (id, run_id, agent, prompt, status, effort, requests, created_at) VALUES (90, 1, 'claude', 'kept', 'succeeded', 'high', 3, 1);
            PRAGMA user_version = 23;""")
        db.close()
        r = subprocess.run([TEIA, "tasks"], env=e, capture_output=True, text=True, timeout=20)
        check(r.returncode == 0 and "kept" in r.stdout, r.stderr)
        db = sqlite3.connect(path)
        check(db.execute("PRAGMA user_version").fetchone() == (24,), "v23 version")
        check(db.execute("SELECT effort, requests, tokens_cached, cost_estimated, context_used, context_size FROM tasks WHERE id = 90").fetchone()
              == ("high", 3, None, None, None, None), "what was known stays")
        db.close()

    @test
    def open_without_a_daemon():
        rc, out, err = run("open")
        check(rc == 1 and "not running" in err and not out and not calls(), (rc, out, err))

    if sys.platform == "linux":
        @test
        def open_finds_the_daemon():
            global daemon
            daemon = start()
            rc, out, err = run("open")
            check(rc == 0, err)
            url = out.split()[0]
            check(calls() == ["xdg-open " + url], "browser")
            fragment = dict(p.split("=") for p in url.split("#")[1].split("&"))
            stored = json.loads(sqlite3.connect(env["TEIA_DB"]).execute("SELECT value FROM settings WHERE key = 'daemon'").fetchone()[0])
            check(stored["token"] not in out + err, "the token is not printed")
            status, body = req("POST", "/api/token", {"X-Teia-Code": fragment["code"]})
            check(status == 200 and json.loads(body)["token"] == stored["token"], "code")
            rc, out, err = run("open", "--safe", D + "/proj")
            check(rc == 0 and "/safe/#code=" in out and calls() == ["xdg-open " + out.split()[0]], (rc, out, err))
            rc, out, err = run("open", "--link", "--safe", D + "/proj")
            check(rc == 0 and calls() == [] and len(out.split()) == 1 and "/safe/#code=" in out and "10 minutes" in err, (rc, out, err))
            code = {"X-Teia-Code": out.strip().split("code=")[1].split("&")[0]}
            check([req("POST", "/api/token", code)[0] for _ in range(2)] == [200, 403], "a link works once")
            check("usage" in run("open", "--lnk")[2], "unknown option")
            h = {"X-Teia-Token": stored["token"]}
            ps = {p["path"]: p["id"] for p in json.loads(req("GET", "/api/home", h)[1])["projects"]}
            check(ps == {"/usr": 1, D + "/proj": int(fragment["project"])}, ps)
            check("old question" in req("GET", "/api/chats/3", h)[1].decode(), "old conversation")
            run("open", cwd=D + "/home")
            check(D + "/home" not in req("GET", "/api/home", h)[1].decode(), "home is not a project by accident")
            check(run("open", "nope")[0] == 1, "missing directory")
            rc, _, err = run("ui", str(port))
            check(rc == 1 and "teia open" in err, "port taken: " + err)
            first_run = json.loads(req("GET", "/api/state", h)[1])["run"]
            app_key = json.loads(req("POST", "/api/app-key", {**h, "Content-Type": "application/json"}, "{}")[1])["key"]
            check(stop(daemon) == 143, "exit code")
            daemon = start()
            status, body = req("GET", "/api/state", h)
            check(status == 200, "the token survives a restart")
            check(json.loads(body)["run"] != first_run, "a page can tell that the daemon started again")
            check(json.loads(req("POST", "/api/token", {"X-Teia-App-Key": app_key})[1])["token"] == stored["token"], "the key of the installed app survives it too")
            # teia phone: Tailscale is the user's to set up; each missing step is explained.
            check("Install Tailscale" in run("phone")[2], "without Tailscale")
            state = {"BackendState": "Stopped"}
            web = {}
            def tailscale():
                put(D + "/bin/tailscale", "#!/bin/sh\n[ $1 = serve ] && cat '%s/serve.json' || cat '%s/status.json'\n" % (D, D), 0o755)
                put(D + "/status.json", json.dumps(state)); put(D + "/serve.json", json.dumps(web))
                return run("phone")
            check("sudo tailscale up" in tailscale()[2], "not connected")
            state.update(BackendState="Running", Self={"DNSName": "note.tail1.ts.net.", "UserID": 1234567890123456}, User={"1234567890123456": {"LoginName": "me@example.com"}})
            check("HTTPS Certificates" in tailscale()[2], "no certificates")
            state["CertDomains"] = ["note.tail1.ts.net"]
            check("sudo tailscale serve --bg %d" % port in tailscale()[2], "not served")
            proxy = lambda p: {"note.tail1.ts.net:443": {"Handlers": {"/": {"Proxy": "http://127.0.0.1:%d" % p}}}}
            web["Web"] = proxy(1)
            check("already leads to http://127.0.0.1:1" in tailscale()[2], "serves something else")
            web["Web"], web["AllowFunnel"] = proxy(port), {"note.tail1.ts.net:443": True}
            check("Funnel" in tailscale()[2], "published on the internet")
            del web["AllowFunnel"]
            state["Self"]["Tags"] = ["tag:server"]
            check("tagged" in tailscale()[2], "no account")
            del state["Self"]["Tags"]
            rc, out, err = tailscale()
            check(rc == 0 and "https://note.tail1.ts.net/" in out and stored["token"] not in out, (rc, out, err))
            check("\x1b" not in out, "no drawing outside a terminal")
            code = "".join(re.search(r"^  (\d{4}) (\d{4})$", out, re.M).groups())
            phone = {"Host": "note.tail1.ts.net", "Tailscale-User-Login": "me@example.com"}
            status, body = req("POST", "/api/token", {**phone, "X-Teia-Phone-Code": code})
            phone["X-Teia-Token"] = json.loads(body)["token"]
            check(status == 200 and req("GET", "/api/state", phone)[0] == 200, "the code connects the phone")
            # The page asks the daemon for the same.
            def ask(method="GET", path="/api/phones", body={"way": "tailscale"}):
                s, b = req(method, path, {**h, "Content-Type": "application/json"}, json.dumps(body) if method == "POST" else None)
                check(s == 200, (s, b))
                return json.loads(b)
            def invite():
                got = ask("POST", "/api/phones/invite")
                for _ in range(100):
                    if got["invite"]["state"] != "checking": break
                    time.sleep(0.05); got = ask()
                return got["invite"]
            got = invite()
            check(got["state"] == "ready" and got["url"] == "https://note.tail1.ts.net/#phone=" + got["code"] and len(got["qr"]) == len(got["qr"][0]), got)
            check(req("POST", "/api/token", {**phone, "X-Teia-Phone-Code": got["code"]})[0] == 200, "the code of the page")
            check(ask()["invite"] == {"state": "connected", "way": "tailscale"} and len(ask()["phones"]) == 2, "the page sees the phone arrive")
            state["BackendState"] = "Stopped"; tailscale()
            check(invite()["missing"]["command"] == "sudo tailscale up", "the page explains what is missing")
            stop(daemon); daemon = start()
            check(req("GET", "/api/state", phone)[0] == 200, "the phone survives a restart")
            check(stop(daemon) == 143 and run("open")[0] == 1, "stopped")

        @test
        def workflows_go_on_after_a_crash():
            global daemon
            daemon = start()
            token = json.loads(sqlite3.connect(env["TEIA_DB"]).execute("SELECT value FROM settings WHERE key = 'daemon'").fetchone()[0])["token"]
            def ask(path, body=None):
                s, b = req("POST" if body is not None else "GET", path, {"X-Teia-Token": token, "Content-Type": "application/json"}, None if body is None else json.dumps(body))
                check(s == 200, (path, s, b)); return json.loads(b)
            def wait(*states, step=None):
                for _ in range(200):
                    v = ask("/api/workflows/%d" % w)["run"]
                    if v["status"] in states and (not step or any(x["name"] == step and x["status"] == "running" for x in v["steps"])): return v
                    time.sleep(0.05)
                raise AssertionError((states, v))
            def crash(change=None):
                global daemon
                daemon.kill(); daemon.communicate()
                if change:
                    db = sqlite3.connect(env["TEIA_DB"]); db.execute(change); db.commit(); db.close()
                daemon = start()
            def count(): return [x["value"] for x in v["steps"] if x["name"] == "count"]
            bot = ask("/api/workspaces/1/bots", {"name": "Flows"})["id"]
            code = """
                local n = flow.step("count", function() flow.remember((flow.recall() or 0) + 1); return flow.recall() end)
                local a = flow.ask("go", "Go on?")
                flow.step("slow", function() flow.remember(flow.recall() + 100); teia.sleep(1.5) end)
                return a .. " " .. n .. " " .. flow.recall()"""
            w = ask("/api/workspaces/1/extensions", {"type": "workflow", "parent_key": "bot:%d" % bot, "body": code})["id"]
            # The question is still there, and so is the answer; a step without workers starts again by itself.
            r = ask("/api/workflows/%d/run" % w, {})["id"]; wait("waiting"); crash()
            v = wait("waiting"); check(v["asks"][0]["question"] == "Go on?" and count() == ["1"], v)
            ask("/api/workflows/runs/%d/answer" % r, {"question": v["asks"][0]["id"], "option": "1"})
            wait("running", step="slow"); crash()
            v = wait("done", "failed"); check(v["value"] == "Yes 1 201" and count() == ["1"], v)
            # One that had started a worker is only repeated if the user says so.
            for option, status in (("again", "done"), ("stop", "cancelled")):
                r = ask("/api/workflows/%d/run" % w, {})["id"]; v = wait("waiting")
                ask("/api/workflows/runs/%d/answer" % r, {"question": v["asks"][0]["id"], "option": "1"})
                wait("running", step="slow"); crash("UPDATE workflow_steps SET effects = 1 WHERE status = 'running'")
                v = wait("waiting"); check('in the middle of "slow"' in v["asks"][0]["question"], v)
                ask("/api/workflows/runs/%d/answer" % r, {"question": v["asks"][0]["id"], "option": option})
                v = wait("done", "failed", "cancelled"); check(v["status"] == status, v)
            check(stop(daemon) == 143, "exit code")

        @test
        def service_file():
            calls()
            rc, out, err = run("daemon", "install", str(port))
            check(rc == 0 and "secrets.env" in out, err)
            check(calls() == ["systemctl --user " + c for c in ("daemon-reload", "enable teia.service", "restart teia.service")], "systemctl")
            path = env["XDG_CONFIG_HOME"] + "/systemd/user/teia.service"
            unit = open(path).read()
            check('ExecStart="%s" daemon %d' % (os.path.realpath(TEIA), port) in unit and '100%% \\"odd\\" $dir' in unit, unit)
            check("EnvironmentFile=-%s/conf/secrets.env\n" % D in unit, unit)
            if shutil.which("systemd-analyze"):
                shutil.copy(path, D + "/teia-check.service")
                r = subprocess.run(["systemd-analyze", "--user", "verify", D + "/teia-check.service"], capture_output=True, text=True, timeout=20)
                check("teia-check" not in r.stderr, r.stderr)
            check(run("daemon", "install", "99999")[0] == 1 and run("daemon", "install", "x")[0] == 1, "port")
            old = env["TEIA_DB"]; env["TEIA_DB"] = D + "/a\nExecStartPre=evil"
            check(run("daemon", "install")[0] == 1 and open(path).read() == unit, "line break"); env["TEIA_DB"] = old
            calls()
            check(run("daemon", "uninstall")[0] == 0 and not os.path.exists(path) and len(calls()) == 2, "uninstall")
            check(run("daemon", "uninstall")[0] == 1, "nothing to uninstall")
            put(D + "/bin/systemctl", "#!/bin/sh\necho 'no bus' >&2; exit 1\n", 0o755)
            rc, _, err = run("daemon", "install")
            check(rc == 1 and "no bus" in err, "systemctl failure")
    print("daemon ok")
except AssertionError as e:
    sys.exit("FAILED: %s" % (e,))
finally:
    if daemon and daemon.poll() is None: daemon.kill()
