#!/usr/bin/env python3
"""PTY tests for the terminal UI (TUI) of `teia chat`. Usage: term.py <teia>"""
import fcntl
import http.server
import json
import os
import pty
import re
import select
import struct
import sys
import tempfile
import termios
import threading
import time

TEIA = os.path.abspath(sys.argv[1])
T = tempfile.TemporaryDirectory()
P = os.path.realpath(T.name) + "/proj"
C = os.path.realpath(T.name) + "/cfg"
os.makedirs(P)
os.makedirs(C + "/providers")

requests = []
stall = threading.Event()


def sse_delta(delta):
    return b"data: " + json.dumps({"choices": [{"delta": delta}]}, ensure_ascii=False).encode() + b"\r\n\r\n"


class H(http.server.BaseHTTPRequestHandler):
    def log_message(self, *a):
        pass

    def do_GET(self):
        self.send_response(404)
        self.end_headers()

    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        requests.append(body)
        user = [m["content"] for m in body["messages"] if m["role"] == "user"][-1]
        self.send_response(200)
        self.end_headers()
        try:
            if user == "stream":
                # Delay between chunks so the 33ms live coalescer renders chunk 1 before commit.
                self.wfile.write(sse_delta({"content": "alpha_one "}))
                self.wfile.flush()
                time.sleep(0.06)
                self.wfile.write(sse_delta({"content": "beta_two"}))
                self.wfile.flush()
            elif user == "slow":
                self.wfile.write(sse_delta({"content": "started "}))
                self.wfile.flush()
                stall.wait(10)
            elif user == "think":
                self.wfile.write(sse_delta({"reasoning_content": "secret_thought_xyz"}))
                self.wfile.flush()
                stall.wait(10)
                self.wfile.write(sse_delta({"content": "final_answer"}))
                self.wfile.flush()
            elif user == "long":
                self.wfile.write(sse_delta({"content": "word " * 30}))
                self.wfile.flush()
            elif user == "md":
                self.wfile.write(sse_delta({"content": "# T\n\n- a\n- b\n\n```lua\nprint(1)\n```\n"}))
                self.wfile.flush()
            else:
                self.wfile.write(sse_delta({"content": "echo: " + user}))
                self.wfile.flush()
            self.wfile.write(b"data: " + json.dumps({"choices": [{"delta": {}, "finish_reason": "stop"}]}).encode() + b"\r\n\r\n")
            self.wfile.write(b"data: [DONE]\r\n\r\n")
            self.wfile.flush()
        except OSError:
            pass


class ThreadingServer(http.server.ThreadingHTTPServer):
    daemon_threads = True


srv = ThreadingServer(("127.0.0.1", 0), H)
threading.Thread(target=srv.serve_forever, daemon=True).start()

with open(C + "/config.lua", "w") as f:
    f.write('return { model = "fake/m1" }\n')
with open(C + "/providers/fake.lua", "w") as f:
    f.write(f'return {{ base_url = "http://127.0.0.1:{srv.server_port}/v1" }}\n')

BASE_ENV = {
    "PATH": os.environ.get("PATH", ""),
    "HOME": T.name,
    "TERM": "xterm-256color",
    "LANG": "C.UTF-8",
    "TEIA_DB": ":memory:",
    "TEIA_CONFIG_DIR": C,
}
if "TEIA_RUNTIME" in os.environ:
    BASE_ENV["TEIA_RUNTIME"] = os.environ["TEIA_RUNTIME"]


def check(cond, msg=""):
    if not cond:
        raise AssertionError(msg)


def set_winsize(fd, rows, cols):
    fcntl.ioctl(fd, termios.TIOCSWINSZ, struct.pack("HHHH", rows, cols, 0, 0))


class PtyChat:
    def __init__(self, extra_env=None, rows=24, cols=80):
        self.pid, self.fd = pty.fork()
        if self.pid == 0:
            os.chdir(P)
            e = dict(BASE_ENV)
            if extra_env:
                e.update(extra_env)
            os.execve(TEIA, [TEIA, "chat", "-m", "fake/m1"], e)
        set_winsize(self.fd, rows, cols)
        self.buf = ""
        self.all = ""

    def read_until(self, pat, timeout=8):
        end = time.time() + timeout
        while not re.search(pat, self.buf):
            left = end - time.time()
            if left <= 0 or not select.select([self.fd], [], [], left)[0]:
                check(False, f"timeout waiting for {pat!r}, got {self.buf[-600:]!r}")
            try:
                chunk = os.read(self.fd, 65536).decode(errors="replace")
            except OSError:
                check(False, f"eof before {pat!r}: {self.buf[-600:]!r}")
            if not chunk:
                check(False, f"eof before {pat!r}")
            self.buf += chunk
            self.all += chunk
        m = re.search(pat, self.buf)
        got = self.buf[:m.end()]
        self.buf = self.buf[m.end():]
        return got

    def drain(self, timeout=0.15):
        end = time.time() + timeout
        while True:
            left = end - time.time()
            if left <= 0 or not select.select([self.fd], [], [], left)[0]:
                break
            try:
                chunk = os.read(self.fd, 65536).decode(errors="replace")
            except OSError:
                break
            if not chunk:
                break
            self.buf += chunk
            self.all += chunk

    def send(self, s):
        os.write(self.fd, s.encode())

    def tcgetattr(self):
        return termios.tcgetattr(self.fd)

    def close(self):
        end = time.time() + 5
        while time.time() < end:
            try:
                if select.select([self.fd], [], [], 0.05)[0]:
                    chunk = os.read(self.fd, 65536).decode(errors="replace")
                    self.all += chunk
            except OSError:
                pass
            pid, st = os.waitpid(self.pid, os.WNOHANG)
            if pid:
                os.close(self.fd)
                return os.waitstatus_to_exitcode(st)
        check(False, "chat did not exit")


# 1. Streaming: live updates and single committed scrollback copy.
t = PtyChat()
t.read_until(r"> ")
t.all = ""
t.buf = ""
t.send("stream\r")
t.read_until(r"beta_two")
t.read_until(r"> ")
# Count occurrences of the full final string in the turn output before the next prompt.
check(t.all.count("alpha_one beta_two") == 1, f"expected 1 final copy, got {t.all.count('alpha_one beta_two')} in {t.all!r}")

# 2. Editor prompt and backspace editing.
t.send("abc\x7fd\r")
t.read_until(r"echo: abd")
t.read_until(r"> ")
check(requests[-1]["messages"][-1]["content"] == "abd", requests[-1]["messages"][-1])

# 3. Alt-Enter / Shift-Enter inserts a newline instead of submitting.
t.send("line1\x1b\rline2\r")
t.read_until(r"echo: line1")
t.read_until(r"> ")
check(requests[-1]["messages"][-1]["content"] == "line1\nline2", requests[-1]["messages"][-1])

# 5. Resize: cursor-up sequences never exceed terminal rows.
set_winsize(t.fd, 12, 30)
t.all = ""
t.send("long\r")
t.read_until(r"word ")
t.read_until(r"> ")
ups = [int(n) for n in re.findall(r"\x1b\[(\d+)A", t.all)]
check(all(n <= 12 for n in ups), f"cursor-up exceeded rows=12: {ups}")

# 6. Ctrl-C during a slow turn keeps the session alive; exiting restores ICANON and ECHO.
stall.clear()
t.send("slow\r")
t.read_until(r"started ")
t.send("\x03")
t.read_until(r"\(interrupted\)")
t.read_until(r"> ")
t.send("/quit\r")
# Wait a moment for tty_raw(0, false) before checking termios, then wait for exit.
t.drain(0.2)
attrs = t.tcgetattr()
check(bool(attrs[3] & termios.ICANON), "ICANON not restored")
check(bool(attrs[3] & termios.ECHO), "ECHO not restored")
check(t.close() == 0, "clean exit after /quit")

# 7. Markdown rendering in TUI (headings, list markers, code fence, single copy).
m = PtyChat(extra_env={"NO_COLOR": "1"})
m.read_until(r"> ")
m.all = ""
m.buf = ""
m.send("md\r")
m.read_until(r"print\(1\)")
m.read_until(r"> ")
check("# T" not in m.all, f"raw heading marker leaked in {m.all!r}")
check(re.search(r"(?m)^T\r*$", m.all), f"heading text missing in {m.all!r}")
check("- a" in m.all and "- b" in m.all, f"list markers missing in {m.all!r}")
check(m.all.count("print(1)") == 1, f"expected 1 copy of print(1), got {m.all.count('print(1)')} in {m.all!r}")

# 8. /help, unknown /command, /tool turn, Tab completion, and Ctrl-R reasoning.
# (a) /help lists internal commands, keys, and skills/tools.
m.all = ""
m.buf = ""
m.send("/help\r")
m.read_until(r"Skills & tools:")
m.read_until(r"> ")
check("/clear" in m.all and "Ctrl-R" in m.all and "Ctrl-L" in m.all, m.all)
check("read_file" in m.all or "/pdf" in m.all, m.all)

# (b) Unknown /nope does not trigger a model turn.
before_reqs = len(requests)
m.send("/nope\r")
m.read_until(r"unknown command /nope")
m.read_until(r"> ")
check(len(requests) == before_reqs, f"unknown command triggered turn: {len(requests)} vs {before_reqs}")

# (c) /read_file triggers a model turn.
m.send("/read_file foo.lua\r")
m.read_until(r"echo: /read_file foo\.lua")
m.read_until(r"> ")
check(len(requests) == before_reqs + 1, "expected /read_file to trigger a turn")

# (d) Tab completes /he -> /help and Enter runs it.
m.all = ""
m.buf = ""
m.send("/he\t")
m.read_until(r"/help ")
m.send("\r")
m.read_until(r"Skills & tools:")
m.read_until(r"> ")

# (e) Reasoning starts collapsed, Ctrl-R expands it during the turn, and nothing stays in scrollback.
stall.clear()
m.all = ""
m.buf = ""
m.send("think\r")
m.read_until(r"thinking")
m.send("\x12")
m.read_until(r"secret_thought_xyz")
stall.set()
m.read_until(r"final_answer")
m.read_until(r"> ")
check(m.all.count("secret_thought_xyz") == 1, f"expected 1 reasoning display, got {m.all.count('secret_thought_xyz')} in {m.all!r}")
m.send("after_think\r")
m.read_until(r"echo: after_think")
m.read_until(r"> ")
check(m.all.count("secret_thought_xyz") == 1, f"reasoning leaked into later output: {m.all.count('secret_thought_xyz')}")

m.send("/quit\r")
check(m.close() == 0, "clean exit after md")

# 4. TEIA_TERM=plain emits no ANSI CSI escapes.
p = PtyChat(extra_env={"TEIA_TERM": "plain", "NO_COLOR": "1"})
p.read_until(r"\n> ")
p.send("hi\n")
p.read_until(r"echo: hi")
p.read_until(r"\n> ")
p.send("\x04")
check(p.close() == 0, "plain exit")
check("\x1b[" not in p.all, f"unexpected escape in plain mode: {p.all!r}")

srv.shutdown()
T.cleanup()
print("term ok")
