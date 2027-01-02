#!/usr/bin/env python3
"""`teia daemon`, `teia open` and database upgrades. Never touches the real systemd. Usage: daemon.py <teia>"""
import http.client, http.server, json, os, re, shutil, signal, socket, sqlite3, subprocess, sys, tempfile, threading, time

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
        check(db.execute("PRAGMA user_version").fetchone() == (30,), "version")
        check(db.execute("SELECT name FROM sqlite_master WHERE type='table' AND name='blocks'").fetchone() == ("blocks",), "blocks table")
        cols = {r[1] for r in db.execute("PRAGMA table_info(chats)").fetchall()}
        check({"delegate_agent", "delegate_model", "tokens_in", "tokens_out", "tokens_cached", "context_size", "engine", "ext_session_id", "tool_groups", "effort", "policy", "approval_mode", "worker_level"} <= cols, cols)
        check(db.execute("SELECT DISTINCT tool_groups FROM chats").fetchall() == [(None,)], "existing chats tool_groups null")
        bot_cols = {r[1] for r in db.execute("PRAGMA table_info(bots)").fetchall()}
        check({"color", "avatar", "style", "policy", "label"} <= bot_cols, bot_cols)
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
        check(db.execute("PRAGMA user_version").fetchone() == (30,), "v14 version")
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
        check(db.execute("PRAGMA user_version").fetchone() == (30,), "v18 version")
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
        check(db.execute("PRAGMA user_version").fetchone() == (30,), "v19 version")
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
        check(db.execute("PRAGMA user_version").fetchone() == (30,), "v22 version")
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
        check(db.execute("PRAGMA user_version").fetchone() == (30,), "v23 version")
        check(db.execute("SELECT effort, requests, tokens_cached, cost_estimated, context_used, context_size FROM tasks WHERE id = 90").fetchone()
              == ("high", 3, None, None, None, None), "what was known stays")
        db.close()

    @test
    def upgrades_v24_to_v25():
        path = D + "/v24.db"; e = {**env, "TEIA_DB": path}
        subprocess.run([TEIA, "tasks"], env=e, check=True, capture_output=True, timeout=20)
        db = sqlite3.connect(path)
        db.executescript("""
            ALTER TABLE bots DROP COLUMN label;
            INSERT INTO bots (id, workspace_id, name, dir, created_at) VALUES (1, 1, 'LabeledBot', 'labeled-bot', 1);
            PRAGMA user_version = 24;""")
        db.close()
        r = subprocess.run([TEIA, "tasks"], env=e, capture_output=True, text=True, timeout=20)
        check(r.returncode == 0, r.stderr)
        db = sqlite3.connect(path)
        check(db.execute("PRAGMA user_version").fetchone() == (30,), "v25 version")
        bot_cols = {r[1] for r in db.execute("PRAGMA table_info(bots)").fetchall()}
        check("label" in bot_cols, bot_cols)
        check(db.execute("SELECT label FROM bots WHERE id = 1").fetchone() == (None,), "v24 bot preserved with NULL label")
        db.close()

    @test
    def upgrades_v25_to_v26():
        path = D + "/v25.db"; e = {**env, "TEIA_DB": path}
        subprocess.run([TEIA, "tasks"], env=e, check=True, capture_output=True, timeout=20)
        db = sqlite3.connect(path)
        db.executescript("""
            ALTER TABLE chats DROP COLUMN approval_mode;
            ALTER TABLE chats DROP COLUMN worker_level;
            INSERT INTO chats (id, cwd, model, created_at, workspace_id) VALUES (1, '/proj', 'fake/m1', 1, 1);
            PRAGMA user_version = 25;""")
        db.close()
        r = subprocess.run([TEIA, "tasks"], env=e, capture_output=True, text=True, timeout=20)
        check(r.returncode == 0, r.stderr)
        db = sqlite3.connect(path)
        check(db.execute("PRAGMA user_version").fetchone() == (30,), "v25 version")
        cols = {r[1] for r in db.execute("PRAGMA table_info(chats)").fetchall()}
        check({"approval_mode", "worker_level"} <= cols, cols)
        check(db.execute("SELECT approval_mode, worker_level FROM chats WHERE id = 1").fetchone() == (None, None), "v25 chat preserved with NULL permissions")
        db.close()

    @test
    def upgrades_v26_to_v27():
        path = D + "/v26.db"; e = {**env, "TEIA_DB": path}
        subprocess.run([TEIA, "tasks"], env=e, check=True, capture_output=True, timeout=20)
        db = sqlite3.connect(path)
        # Rebuild bots in its v26 shape: workspace_id NOT NULL, no tool_groups. The sequence is
        # bumped past the surviving rows by a bot that is then removed.
        db.executescript("""
            INSERT INTO projects (id, path, created_at) VALUES (1, '/proj', 1);
            DROP TABLE bots;
            CREATE TABLE bots (
              id INTEGER PRIMARY KEY AUTOINCREMENT, workspace_id INTEGER NOT NULL REFERENCES workspaces(id),
              name TEXT NOT NULL, dir TEXT NOT NULL UNIQUE, model TEXT, color TEXT, avatar TEXT,
              style TEXT, policy TEXT, label TEXT, created_at INTEGER NOT NULL);
            INSERT INTO bots (id, workspace_id, name, dir, model, color, label, created_at)
              VALUES (1, 1, 'KeptBot', 'kept-bot', 'fake/m1', '#112233', 'Keeper', 111);
            INSERT INTO bots (id, workspace_id, name, dir, created_at) VALUES (50, 1, 'Ghost', 'ghost-bot', 222);
            DELETE FROM bots WHERE id = 50;
            INSERT INTO bot_projects (bot_id, project_id) VALUES (1, 1);
            PRAGMA user_version = 26;""")
        db.close()
        r = subprocess.run([TEIA, "tasks"], env=e, capture_output=True, text=True, timeout=20)
        check(r.returncode == 0, r.stderr)
        db = sqlite3.connect(path)
        check(db.execute("PRAGMA user_version").fetchone() == (30,), "v26 version")
        cols = {r[1]: r for r in db.execute("PRAGMA table_info(bots)").fetchall()}
        check("tool_groups" in cols and cols["workspace_id"][3] == 0, cols)
        check(db.execute("SELECT id, workspace_id, name, dir, model, color, label, created_at, tool_groups FROM bots").fetchall()
              == [(1, 1, "KeptBot", "kept-bot", "fake/m1", "#112233", "Keeper", 111, None)], "row kept")
        check(db.execute("SELECT * FROM bot_projects").fetchall() == [(1, 1)], "links kept")
        # The global bot is allowed now, and the sequence did not go back to the surviving id.
        db.execute("INSERT INTO bots (workspace_id, name, dir, created_at) VALUES (NULL, 'Global', 'global-bot', 1)")
        check(db.execute("SELECT id FROM bots WHERE dir = 'global-bot'").fetchone() == (51,), "sequence kept")
        db.close()

    @test
    def upgrades_v27_to_v28():
        path = D + "/v27.db"; e = {**env, "TEIA_DB": path}
        subprocess.run([TEIA, "tasks"], env=e, check=True, capture_output=True, timeout=20)
        db = sqlite3.connect(path)
        db.executescript("""
            ALTER TABLE tasks DROP COLUMN acp;
            INSERT INTO tasks (id, run_id, agent, prompt, status, created_at) VALUES (91, 1, 'claude', 'kept across acp', 'succeeded', 1);
            PRAGMA user_version = 27;""")
        db.close()
        r = subprocess.run([TEIA, "tasks"], env=e, capture_output=True, text=True, timeout=20)
        check(r.returncode == 0 and "kept across acp" in r.stdout, r.stderr)
        db = sqlite3.connect(path)
        check(db.execute("PRAGMA user_version").fetchone() == (30,), "v27 version")
        cols = {r[1] for r in db.execute("PRAGMA table_info(tasks)").fetchall()}
        check("acp" in cols, cols)
        check(db.execute("SELECT prompt, acp FROM tasks WHERE id = 91").fetchone() == ("kept across acp", None), "v27 task preserved with NULL acp")
        db.close()

    @test
    def upgrades_v28_to_v29():
        path = D + "/v28.db"; e = {**env, "TEIA_DB": path}
        subprocess.run([TEIA, "tasks"], env=e, check=True, capture_output=True, timeout=20)
        db = sqlite3.connect(path)
        db.executescript("""
            DROP TABLE input_history;
            PRAGMA user_version = 28;""")
        db.close()
        r = subprocess.run([TEIA, "tasks"], env=e, capture_output=True, text=True, timeout=20)
        check(r.returncode == 0, r.stderr)
        db = sqlite3.connect(path)
        check(db.execute("PRAGMA user_version").fetchone() == (30,), "v28 version")
        cols = {r[1] for r in db.execute("PRAGMA table_info(input_history)").fetchall()}
        check({"id", "text", "at"} <= cols, cols)
        db.close()

    @test
    def upgrades_v29_to_v30():
        path = D + "/v29.db"; e = {**env, "TEIA_DB": path}
        subprocess.run([TEIA, "tasks"], env=e, check=True, capture_output=True, timeout=20)
        db = sqlite3.connect(path)
        db.executescript("""
            ALTER TABLE tasks DROP COLUMN delivered;
            INSERT INTO tasks (id, run_id, agent, prompt, status, created_at) VALUES (92, 1, 'claude', 'kept across delivered', 'succeeded', 1);
            PRAGMA user_version = 29;""")
        db.close()
        r = subprocess.run([TEIA, "tasks"], env=e, capture_output=True, text=True, timeout=20)
        check(r.returncode == 0 and "kept across delivered" in r.stdout, r.stderr)
        db = sqlite3.connect(path)
        check(db.execute("PRAGMA user_version").fetchone() == (30,), "v29 version")
        cols = {r[1] for r in db.execute("PRAGMA table_info(tasks)").fetchall()}
        check("delivered" in cols, cols)
        check(db.execute("SELECT prompt, delivered FROM tasks WHERE id = 92").fetchone() == ("kept across delivered", None), "v29 task preserved with NULL delivered")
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
            if shutil.which("tailscale", path=env["PATH"]) is None:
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
        def reloads_in_place():
            global daemon
            # An installed copy, whose files may change as in an update.
            inst = D + "/inst"; os.mkdir(inst); shutil.copy(TEIA, inst + "/teia")
            shutil.copytree(os.path.dirname(TEIA) + "/runtime", inst + "/runtime"); os.chmod(inst + "/runtime", 0o755)
            exe, bare = inst + "/teia", {k: v for k, v in env.items() if k not in ("TEIA_RUNTIME", "MICO_RUNTIME")}
            os.makedirs(D + "/conf/agents", exist_ok=True)
            put(D + "/conf/agents/slow.lua", 'return { command = function() return { argv = { "sleep", "30" } } end, on_line = function() end }')
            # A model that asks to write a file, then says so.
            class Model(http.server.BaseHTTPRequestHandler):
                def log_message(self, *a): pass
                def do_GET(self): self.send_error(404)
                def do_POST(self):
                    said = json.loads(self.rfile.read(int(self.headers["content-length"])))["messages"][-1]["role"] == "tool"
                    delta = {"content": "It is written."} if said else {"tool_calls": [{"index": 0, "id": "c1", "function":
                        {"name": "write_file", "arguments": json.dumps({"path": "kept.txt", "content": "kept"})}}]}
                    out = "".join("data: %s\n\n" % json.dumps({"choices": [c]}) for c in ({"index": 0, "delta": delta},
                        {"index": 0, "delta": {}, "finish_reason": "stop" if said else "tool_calls"})) + "data: [DONE]\n\n"
                    self.send_response(200); self.send_header("Content-Type", "text/event-stream"); self.end_headers(); self.wfile.write(out.encode())

            srv = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Model); threading.Thread(target=srv.serve_forever, daemon=True).start()
            os.makedirs(D + "/conf/providers", exist_ok=True)
            put(D + "/conf/providers/fake.lua", 'return { base_url = "http://127.0.0.1:%d/v1" }' % srv.server_port)
            daemon = subprocess.Popen([exe, "daemon", str(port)], cwd=D + "/home", env=bare, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
            daemon.stdout.readline()
            def sql(q, *a):
                db = sqlite3.connect(env["TEIA_DB"]); r = db.execute(q, a).fetchall(); db.commit(); db.close(); return r
            def saved(): return json.loads(sql("SELECT value FROM settings WHERE key = 'daemon'")[0][0])
            first = saved()
            def ask(path, body=None):
                s, b = req("POST" if body is not None else "GET", path, {"X-Teia-Token": first["token"], "Content-Type": "application/json"}, None if body is None else json.dumps(body))
                check(s == 200, (path, s, b)); return json.loads(b)
            def cli(*args): return subprocess.Popen([exe, "reload", *args], cwd=D + "/proj", env=bare, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
            def end(p):
                out, err = p.communicate(timeout=30); return p.returncode, out, err
            def came_back(before):
                now = saved()
                check(now["run"] != before["run"] and {**now, "run": 0} == {**before, "run": 0}, ("same process, port and token", before, now))
                check(ask("/api/state")["run"] == now["run"] and daemon.poll() is None, "answers")
                return now
            def edit(name, old, new):
                path = inst + "/runtime/teia/" + name; s = open(path).read(); check(old in s, name)
                put(path, s.replace(old, new, 1)); return lambda: put(path, s)
            def fds(): return len(os.listdir("/proc/%d/fd" % daemon.pid))

            # Nobody works: at once, with the new code, also twice.
            open_before = fds()
            edit("web/ui.lua", "state.run = run", 'state.run, state.new = run, "code"')
            check("new" not in ask("/api/state"), "Lua files are not read again by themselves")
            now = first
            for _ in range(2):
                rc, out, err = end(cli()); check((rc, out) == (0, "teia reloaded\n"), (rc, out, err)); now = came_back(now)
            check(ask("/api/state")["new"] == "code" and fds() <= open_before + 1, ("open files", open_before, fds()))

            # What does not load leaves the daemon as it was, and says why: a module, the binary, the database.
            def refused(why):
                rc, out, err = end(cli()); check(rc == 1 and "does not start" in err and why in err, (rc, out, err))
                rc, out, err = end(cli("--now")); check(rc == 1 and why in err, (rc, out, err))
                check(saved() == now and ask("/api/state")["run"] == now["run"], "the old one goes on")
            for name in ("service/tasks.lua", "chat.lua"): # the second is not used by the daemon
                undo = edit(name, "local ", "local = "); refused(name); undo()
            undo = edit("service/tasks.lua", "local ", 'error("broken at load")\nlocal '); refused("broken at load"); undo()
            os.rename(exe, exe + ".ok"); put(exe, "not a program", 0o755)
            s, b = req("POST", "/api/reload", {"X-Teia-Token": first["token"], "Content-Type": "application/json"}, '{"start":true}')
            for _ in range(100):
                r = ask("/api/reload", {})
                if r["state"] == "failed": break
                time.sleep(0.05)
            check(r["state"] == "failed" and r["error"] and saved() == now, r)
            os.unlink(exe); os.rename(exe + ".ok", exe)
            sql("PRAGMA user_version = 99"); refused("newer version"); sql("PRAGMA user_version = 23")
            sql("CREATE TABLE keep (x)"); undo = edit("store.lua", 'h:exec("PRAGMA user_version = " .. VERSION)', 'error("bad upgrade")'); refused("bad upgrade"); undo()
            check(sql("PRAGMA user_version") == [(23,)] and not [f for f in os.listdir(D) if ".check-" in f], "tried on a copy")
            rc, out, err = end(cli()); check(rc == 0 and sql("PRAGMA user_version") == [(30,)], (out, err)); now = came_back(now); sql("DROP TABLE keep")

            # Who works is waited for; a question of a workflow is not, and goes on after.
            bot = ask("/api/workspaces/1/bots", {"name": "Reloads"})["id"]
            def flow(code):
                w = ask("/api/workspaces/1/extensions", {"type": "workflow", "title": "Long one", "parent_key": "bot:%d" % bot, "body": code})["id"]
                return w, ask("/api/workflows/%d/run" % w, {})["id"]
            def status(w): return ask("/api/workflows/%d" % w)["run"]
            def until(fn):
                for _ in range(200):
                    v = fn()
                    if v: return v
                    time.sleep(0.05)
                raise AssertionError("never happened")
            w1, r1 = flow('return flow.ask("go", "Go on?")'); until(lambda: status(w1)["status"] == "waiting")
            w2, _ = flow('teia.sleep(2) return "whole"'); until(lambda: status(w2)["status"] == "running")
            rc, out, err = end(cli()); check(rc == 0 and 'workflow "Long one"' in out and out.endswith("teia reloaded\n"), (rc, out, err)); now = came_back(now)
            check(status(w2)["status"] == "done" and status(w2)["value"] == "whole", status(w2))
            v = status(w1); check(v["status"] == "waiting", v)
            ask("/api/workflows/runs/%d/answer" % r1, {"question": v["asks"][0]["id"], "option": "1"}); until(lambda: status(w1)["status"] == "done")

            # An open approval keeps its conversation: the answer still counts, and only then it reloads.
            project = ask("/api/projects", {"path": D + "/proj"})["id"]
            c = ask("/api/workspaces/1/projects/%d/chats" % project, {"text": "write it", "model": "fake/m"})["id"]
            a = until(lambda: ask("/api/chats/%d" % c).get("approval"))
            p = cli(); check("waiting for" in p.stdout.readline() and "waits for your answer" in p.stdout.readline(), "says that it waits for an answer")
            time.sleep(1); check(saved() == now and ask("/api/chats/%d" % c)["approval"]["id"] == a["id"], "the question is still open")
            ask("/api/chats/%d/approve" % c, {"approval": a["id"], "allow": True})
            rc, out, err = end(p); check(rc == 0, (out, err)); now = came_back(now)
            check(open(D + "/proj/kept.txt").read() == "kept" and "It is written." in json.dumps(ask("/api/chats/%d" % c)), "the turn ended whole")

            # A worker: giving up leaves it alone, --now stops it, and it does not stay as running.
            sql("INSERT INTO tasks (run_id, agent, mode, cwd, prompt, status, created_at) VALUES (1, 'slow', 'read', ?, 'x', 'failed', 1)", D + "/proj")
            old = sql("SELECT max(id) FROM tasks")[0][0]
            t = ask("/api/tasks/%d/repeat" % old, {})["id"]; until(lambda: ask("/api/tasks/%d" % t)["status"] == "running")
            p = cli(); check("waiting for" in p.stdout.readline() and "worker #%d (slow)" % t in p.stdout.readline(), "says who works")
            p.send_signal(signal.SIGINT); p.communicate(timeout=10); time.sleep(11)
            ask("/api/tasks/%d/cancel" % t, {}); time.sleep(1); check(saved() == now, "given up")
            t = ask("/api/tasks/%d/repeat" % old, {})["id"]; until(lambda: ask("/api/tasks/%d" % t)["status"] == "running")
            rc, out, err = end(cli("--now")); check(rc == 0 and "it stopped what was working: 1" in out, (rc, out, err)); now = came_back(now)
            check(ask("/api/tasks/%d" % t)["status"] in ("cancelled", "interrupted"), "the worker ended")
            check(sql("SELECT count(*) FROM runs WHERE status = 'running' AND pid = ?", daemon.pid)[0][0] <= 1, "the runs before a reload ended")
            check(stop(daemon) == 143, "stops as before")
            rc, out, err = end(cli()); check(rc == 1 and "not running" in err, err)

        @test
        def dev_install_builds_and_installs():
            global daemon
            # A fake cmake that records what it was asked and manufactures the artifacts: the build
            # writes a stub, and the stub decides whether --check passes, from a marker file.
            devrepo, devprefix = D + "/devrepo", D + "/devprefix"
            os.makedirs(devrepo + "/runtime/teia", exist_ok=True)
            put(devrepo + "/CMakeLists.txt", "project(teia C)\n")
            put(devrepo + "/runtime/teia/boot.lua", "return {}\n")
            calls_path, buildfail, checkfail, slow = D + "/cmake.calls", D + "/buildfail", D + "/checkfail", D + "/slow"
            build = devrepo + "/build"
            put(D + "/bin/cmake", """#!/bin/sh
echo "$*" >> %s
case "$1" in
  -S) sleep 0.4; exit 0 ;;
  --build)
    [ -f %s ] && exit 3
    sleep 0.3
    mkdir -p %s
    cat > %s/teia <<'EOS'
#!/bin/sh
echo "check $0 $*" >> %s
sleep 0.4
[ -f %s ] && { echo "bad runtime" >&2; exit 1; }
exit 0
EOS
    chmod +x %s/teia
    [ -f %s ] && sleep 30
    exit 0 ;;
  --install)
    sleep 0.4
    mkdir -p %s/bin
    cp %s/teia %s/bin/teia
    exit 0 ;;
esac
""" % (calls_path, buildfail, build, build, calls_path, checkfail, build, slow, devprefix, build, devprefix), 0o755)
            def cmake_calls():
                try: s = open(calls_path).read().splitlines(); os.unlink(calls_path); return s
                except FileNotFoundError: return []
            def clear_calls():
                try: os.unlink(calls_path)
                except FileNotFoundError: pass
            def marker(path, on):
                if on: put(path, "1")
                else:
                    try: os.unlink(path)
                    except FileNotFoundError: pass
            daemon = start()
            token = json.loads(sqlite3.connect(env["TEIA_DB"]).execute("SELECT value FROM settings WHERE key = 'daemon'").fetchone()[0])["token"]
            def ask(path, body=None):
                s, b = req("POST" if body is not None else "GET", path, {"X-Teia-Token": token, "Content-Type": "application/json"},
                           None if body is None else json.dumps(body))
                check(s == 200, (path, s, b)); return json.loads(b or b"null")
            def start_dev():
                s, b = req("POST", "/api/dev/install", {"X-Teia-Token": token, "Content-Type": "application/json"},
                           json.dumps({"repo": devrepo, "prefix": devprefix}))
                return s, json.loads(b or b"null")
            def wait_done():
                seen, last = set(), None
                for _ in range(400):
                    last = ask("/api/dev"); seen.add(last["step"])
                    if last["state"] != "running": return last, seen
                    time.sleep(0.025)
                raise AssertionError(("the dev job never ended", last))

            clear_calls()
            s, body = start_dev()
            check(s == 200 and body["state"] == "running", (s, body))
            last, seen = wait_done()
            check(last["state"] == "done" and last.get("note"), last) # the daemon runs another binary: no reload
            check(cmake_calls() == ["-S %s -B %s" % (devrepo, build), "--build %s --target teia -j" % build,
                  "check %s --check" % (build + "/teia"), "--install %s --prefix %s" % (build, devprefix)], "configure, build, check, install")
            check({"configure", "build", "check", "install"} <= seen, seen)

            # A failing build stops there, and nothing is installed.
            marker(buildfail, True); clear_calls()
            start_dev(); last, _ = wait_done()
            check(last["state"] == "failed" and "build" in (last.get("error") or ""), last)
            check(cmake_calls() == ["-S %s -B %s" % (devrepo, build), "--build %s --target teia -j" % build], "no install after a failed build")
            marker(buildfail, False)

            # A new binary that does not pass --check is never installed.
            marker(checkfail, True); clear_calls()
            start_dev(); last, _ = wait_done()
            check(last["state"] == "failed" and "check" in (last.get("error") or ""), last)
            check(not [c for c in cmake_calls() if c.startswith("--install")], "no install after a failed check")
            marker(checkfail, False)

            # One job at a time, and it can be given up.
            marker(slow, True); clear_calls()
            start_dev()
            for _ in range(200):
                if ask("/api/dev")["step"] == "build": break
                time.sleep(0.02)
            s, _ = start_dev()
            check(s == 409, "a second job while one runs")
            check(ask("/api/dev/cancel", {})["state"] in ("running", "cancelled"), "cancel answered")
            last, _ = wait_done()
            check(last["state"] == "cancelled", last)
            marker(slow, False)
            # The daemon writes the plan to its log; stop() would refuse that stderr, so finish here.
            daemon.send_signal(signal.SIGTERM)
            _, err = daemon.communicate(timeout=10)
            check("$ cmake -S" in err and "prefix:" in err, "the plan is written to the log: " + err)
            daemon = None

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
