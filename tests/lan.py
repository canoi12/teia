#!/usr/bin/env python3
"""The page on the local network: https, who gets in and how it is turned off. Usage: lan.py <teia>"""
import http.client, json, os, signal, socket, ssl, subprocess, sys, tempfile, time

TEIA = os.path.abspath(sys.argv[1])
tmp = tempfile.TemporaryDirectory()
env = dict(os.environ, TEIA_DB=os.path.join(tmp.name, "lan.db"), TEIA_CONFIG_DIR=tmp.name)
address = subprocess.run([TEIA, "-e", 'print(require("teia.core").lan_address() or "")'], env=env, capture_output=True, text=True).stdout.strip()
if not address:
    print("lan skipped: this computer has no address in a private network")
    sys.exit(0)

def free_port():
    while True:
        with socket.socket() as a, socket.socket() as b:
            a.bind(("127.0.0.1", 0)); p = a.getsockname()[1]
            try: b.bind((address, p + 1)); return p
            except (OSError, OverflowError): pass
port = free_port()
host = "%s:%d" % (address, port + 1)
ui = None

def start():
    global ui, token
    ui = subprocess.Popen([TEIA, "ui", str(port)], env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
    token = ui.stdout.readline().split("#")[1].split("&")[0]
def stop():
    ui.send_signal(signal.SIGTERM)
    _, err = ui.communicate(timeout=10)
    check(not err, "stderr: " + err)
def check(cond, what):
    if not cond: raise AssertionError(what)

def local(path, body=None, headers=None):
    c = http.client.HTTPConnection("127.0.0.1", port, timeout=15)
    c.request("POST" if body is not None else "GET", path, None if body is None else json.dumps(body),
              {"X-Teia-Token": token, "Content-Type": "application/json", **(headers or {})})
    r = c.getresponse()
    return r.status, json.loads(r.read() or b"null") if r.getheader("Content-Type").startswith("application/json") else None

trust = None
def phone(path, headers=None, method="GET", body=None, context=None):
    c = http.client.HTTPSConnection(address, port + 1, timeout=15, context=context or trust)
    c.putrequest(method, path, skip_host=True)
    data = None if body is None else json.dumps(body).encode()
    for k, v in {"Host": host, **({"Content-Length": str(len(data)), "Content-Type": "application/json"} if data else {}), **(headers or {})}.items(): c.putheader(k, v)
    c.endheaders(data)
    r = c.getresponse()
    return r.status, r.read(), dict(r.getheaders())
def pair(code): return phone("/api/token", {"X-Teia-Phone-Code": code, "Origin": "https://" + host}, "POST")
def closed():
    try: socket.create_connection((address, port + 1), timeout=2).close(); return False
    except OSError: return True

try:
    start()
    check(closed() and local("/api/phones")[1]["lan"] == {"on": False}, "off until the user turns it on")
    check(local("/api/phones/invite", {"way": "lan"})[0] == 409, "no code while it is off")
    check(local("/api/phones/lan", {"on": 1})[0] == 400 and closed(), "on must be a boolean")
    check(local("/api/phones/lan", {"on": True}, {"X-Teia-Token": "0" * 32})[0] == 403 and closed(), "only who has the token turns it on")
    s, got = local("/api/phones/lan", {"on": True})
    check(s == 200 and got["lan"] == {"on": True, "host": host}, got)

    # The certificate: an authority the phone may install, limited to private networks.
    blind = ssl._create_unverified_context()
    s, pem, headers = phone("/teia.crt", context=blind)
    check(s == 200 and headers["Content-Type"] == "application/x-x509-ca-cert" and b"BEGIN CERTIFICATE" in pem and b"KEY" not in pem, "the authority")
    trust = ssl.create_default_context(cadata=pem.decode())
    check(phone("/")[0] == 200, "a phone with the authority trusts the page")
    try: phone("/", context=ssl.create_default_context()); check(False, "trusted without the authority")
    except ssl.SSLCertVerificationError: pass
    check(local("/teia.crt")[0] == 404, "only by the network")

    # Without a key, only the files of the page.
    invite = local("/api/phones/invite", {"way": "lan"})[1]["invite"]
    check(invite["state"] == "ready" and invite["url"] == "https://%s/#phone=%s" % (host, invite["code"]), invite)
    for path in ("/api/state", "/api/home", "/api/phones"):
        check(phone(path)[0] == 403 and phone(path, {"X-Teia-Token": token})[0] == 403, "no access: " + path)
    for bad in ({"Host": "127.0.0.1:%d" % port}, {"Host": "localhost:%d" % port}, {"Host": address}, {"Host": "evil.example"}, {"Origin": "http://" + host}, {"Origin": "https://evil.example"}):
        check(phone("/", bad)[0] == 403, "refused: %r" % bad)
    key = local("/api/app-key", {})[1]["key"]
    check(phone("/api/token", {"X-Teia-App-Key": key}, "POST")[0] == 403, "the key of the app is not for phones")
    check(local("/api/token", {}, {"X-Teia-Phone-Code": invite["code"]})[0] == 403, "the code is not for this computer")

    # The code and the key are good for this way only.
    s, body, _ = pair(invite["code"])
    mine = {"X-Teia-Token": json.loads(body)["token"], "Origin": "https://" + host}
    check(s == 200 and phone("/api/state", mine)[0] == 200 and pair(invite["code"])[0] == 403, "the code connects one phone")
    check(local("/api/phones")[1]["invite"] == {"state": "connected", "way": "lan"}, "the panel sees it")
    ts = {"Host": "note.tail1.ts.net", "Tailscale-User-Login": "me@example.com"}
    code = local("/api/phones/code", {"host": ts["Host"], "login": "me@example.com"})[1]["code"]
    check(local("/api/state", None, {**ts, **mine, "Origin": "https://" + ts["Host"]})[0] == 403, "its key does not work through Tailscale")
    check(phone("/api/token", {"X-Teia-Phone-Code": code}, "POST")[0] == 403 and phone("/", ts)[0] == 403, "nor a code of Tailscale here")
    for path in ("/api/phones", "/api/phones/lan", "/api/phones/lan/code", "/api/phones/invite", "/api/reload", "/api/dev", "/api/dev/install", "/api/codes", "/api/app-key"):
        check(phone(path, mine, "POST", {"way": "lan", "on": False})[0] == 403, "a phone gives no access: " + path)
    st_p, body_p, _ = phone("/api/projects", mine, "POST", {"path": tmp.name})
    check(st_p == 200, "a phone can work")
    lan_project = json.loads(body_p)["id"]
    big = "x" * 200000 # more than one TLS record each way
    check(phone("/api/widget-frames", mine, "POST", {"html": big[:150000]})[0] == 200, "a long request")
    check(len(phone("/app.css")[1]) == len(open(os.path.join(os.path.dirname(TEIA), "runtime/teia/ui/app.css"), "rb").read()), "a long answer")
    check(phone("/api/projects", mine, "POST", {"path": big * 25})[0] == 413, "too long") # the answer arrives while the client still sends

    # Noise from the network neither stops teia nor takes the place of this computer.
    for noise in (b"GET / HTTP/1.1\r\nHost: %s\r\n\r\n" % host.encode(), b"\x16\x03\x01\xff\xff" + b"\0" * 300, os.urandom(5000), b""):
        s = socket.create_connection((address, port + 1), timeout=15)
        s.sendall(noise); s.shutdown(socket.SHUT_WR)
        try: check(b"HTTP" not in s.recv(4096), "answered without TLS")
        except ConnectionError: pass
        s.close()
    idle = [socket.create_connection((address, port + 1), timeout=15) for _ in range(40)]
    began = time.time()
    check(local("/api/state")[0] == 200 and time.time() - began < 3, "the network does not take the slots of loopback")
    for s in idle: s.close()
    check(phone("/api/state", mine)[0] == 200, "recovers from idle clients")

    # A restart keeps the choice, the authority and the phones; turning it off closes the door.
    stop(); start()
    check(phone("/api/state", mine)[0] == 200 and phone("/teia.crt")[1] == pem, "the same after a restart")
    held = socket.create_connection((address, port + 1), timeout=15)
    check(local("/api/phones/lan", {"on": False})[1]["lan"] == {"on": False} and closed(), "off")
    check(held.recv(1) == b"", "off closes what was open")
    check(local("/api/phones/lan", {"on": True})[1]["lan"]["host"] == host and phone("/api/state", mine)[0] == 200, "on again")

    # A PDF over TLS: several chunks, the viewer's ranges, and a removed key loses it at once.
    doc = b"%PDF-1.4\n" + bytes(range(256)) * 1200 + b"\n%%EOF\n"
    with open(os.path.join(tmp.name, "lan-doc.pdf"), "wb") as f: f.write(doc)
    s, got = local("/api/pdf", {"scope": "project", "id": lan_project, "path": "lan-doc.pdf"})
    check(s == 200 and got.get("size") == len(doc), (s, got))
    pdf_url = got["url"] + "?t=" + mine["X-Teia-Token"]
    st_pdf, raw, headers = phone(pdf_url, mine)
    check(st_pdf == 200 and raw == doc and headers["Accept-Ranges"] == "bytes", (st_pdf, len(raw)))
    st_pdf, raw, headers = phone(pdf_url, {**mine, "Range": "bytes=0-99"})
    check(st_pdf == 206 and len(raw) == 100 and headers["Content-Range"] == "bytes 0-99/%d" % len(doc), (st_pdf, headers))
    st_pdf, raw, headers = phone(pdf_url, {**mine, "Range": "bytes=-16"})
    check(st_pdf == 206 and raw == doc[-16:], "suffix over TLS")

    check(local("/api/phones/1/remove", {})[0] == 200 and phone("/api/state", mine)[0] == 403, "a removed phone")
    st_pdf, raw, _ = phone(pdf_url, mine)
    check(st_pdf == 403, "a removed phone loses the PDF")
    stop()
    check(closed(), "stopped")
    print("lan ok")
finally:
    if ui and ui.poll() is None:
        ui.kill(); ui.wait(timeout=5)
