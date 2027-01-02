#!/usr/bin/env python3
"""PTY tests for the terminal UI (TUI) of `teia chat`. Usage: term.py <teia>"""
import fcntl
import http.server
import json
import os
import pty
import re
import select
import sqlite3
import struct
import subprocess
import sys
import tempfile
import termios
import threading
import time

TEIA = os.path.abspath(sys.argv[1])
PROMPT = r"(?:❯|>) "
T = tempfile.TemporaryDirectory()
P = os.path.realpath(T.name) + "/proj"
C = os.path.realpath(T.name) + "/cfg"
os.makedirs(P)
os.makedirs(C + "/providers")
os.makedirs(C + "/agents")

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
        last_msg = body["messages"][-1]
        user = [m["content"] for m in body["messages"] if m["role"] == "user"][-1]
        self.send_response(200)
        self.end_headers()
        try:
            finish_reason = "stop"
            if last_msg["role"] == "tool":
                self.wfile.write(sse_delta({"content": "tool_done: " + last_msg["content"]}))
                self.wfile.flush()
            elif user == "start_bg":
                self.wfile.write(sse_delta({"tool_calls": [{
                    "index": 0,
                    "id": "call_bg",
                    "type": "function",
                    "function": {
                        "name": "delegate",
                        "arguments": json.dumps({
                            "tasks": [{"agent": "slowecho", "prompt": "sleep 0.6; echo bg_result"}],
                            "background": True,
                        }),
                    },
                }]}))
                self.wfile.flush()
                finish_reason = "tool_calls"
            elif user == "write_test":
                self.wfile.write(sse_delta({"tool_calls": [{
                    "index": 0,
                    "id": "call_1",
                    "type": "function",
                    "function": {
                        "name": "write_file",
                        "arguments": json.dumps({"path": "approved.txt", "content": "hello_approved\n"}),
                    },
                }]}))
                self.wfile.flush()
                finish_reason = "tool_calls"
            elif user == "write_stall":
                stall.wait(10)
                self.wfile.write(sse_delta({"tool_calls": [{
                    "index": 0,
                    "id": "call_2",
                    "type": "function",
                    "function": {
                        "name": "write_file",
                        "arguments": json.dumps({"path": "stall.txt", "content": "should_not_exist\n"}),
                    },
                }]}))
                self.wfile.flush()
                finish_reason = "tool_calls"
            elif user == "stream":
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
            elif user == "stream_resize":
                self.wfile.write(sse_delta({"content": "RESIZE_START\n\n"}))
                self.wfile.flush()
                stall.wait(10)
                self.wfile.write(sse_delta({"content": "middle paragraph with enough words to wrap\n\nRESIZE_END"}))
                self.wfile.flush()
            elif user == "many_lines":
                self.wfile.write(sse_delta({"content": "\n\n".join(f"line {i}" for i in range(1, 501))}))
                self.wfile.flush()
            elif user == "md":
                self.wfile.write(sse_delta({"content": "# T\n\n- a\n- b\n\n| colA | colB |\n| --- | ---: |\n| v1 | 42 |\n\n```lua\nprint(1)\n```\n"}))
                self.wfile.flush()
            elif user == "usage_test":
                self.wfile.write(sse_delta({"content": "counted"}))
                self.wfile.flush()
            else:
                self.wfile.write(sse_delta({"content": "echo: " + user}))
                self.wfile.flush()
            end_chunk = {"choices": [{"delta": {}, "finish_reason": finish_reason}]}
            if user == "usage_test":
                end_chunk["usage"] = {"prompt_tokens": 1200, "completion_tokens": 50, "prompt_cache_hit_tokens": 900}
            self.wfile.write(b"data: " + json.dumps(end_chunk).encode() + b"\r\n\r\n")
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
with open(C + "/agents/slowecho.lua", "w") as f:
    f.write('return { command = function(o) return { argv = { "sh", "-c", o.prompt } } end }\n')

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
    def __init__(self, extra_env=None, rows=24, cols=80, extra_args=None):
        self.pid, self.fd = pty.fork()
        if self.pid == 0:
            os.chdir(P)
            e = dict(BASE_ENV)
            if extra_env:
                e.update(extra_env)
            os.execve(TEIA, [TEIA, "chat", "-m", "fake/m1"] + (extra_args or []), e)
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
resume_db = os.path.realpath(T.name) + "/resume.sqlite"
resume_env = {"TEIA_DB": resume_db}
first = PtyChat(extra_env=resume_env)
first.read_until(PROMPT)
first.send("remember_me\r")
first.read_until(r"echo: remember_me")
first.read_until(PROMPT)
first.send("\x04")
check(first.close() == 0, "first resumed-chat session exits")
second = PtyChat(extra_env=resume_env, extra_args=["-c"])
# The history draws user messages with the prompt symbol, so read past it before the prompt.
second.read_until(r"remember_me")
second.read_until(PROMPT)
check("teia" in second.all and re.search(r"\d+\.\d+\.\d+", second.all), second.all)
check("remember_me" in second.all, f"resumed history missing: {second.all!r}")
second.send("/quit\r")
check(second.close() == 0, "resumed-chat session exits")

t = PtyChat()
t.read_until(PROMPT)
t.all = ""
t.buf = ""
t.send("stream\r")
t.read_until(r"beta_two")
t.read_until(PROMPT)
# Count occurrences of the full final string in the turn output before the next prompt.
check(t.all.count("alpha_one beta_two") == 1, f"expected 1 final copy, got {t.all.count('alpha_one beta_two')} in {t.all!r}")

# 2. Editor prompt and backspace editing.
t.send("abc\x7fd\r")
t.read_until(r"echo: abd")
t.read_until(PROMPT)
check(requests[-1]["messages"][-1]["content"] == "abd", requests[-1]["messages"][-1])

# 3. Alt-Enter / Shift-Enter inserts a newline instead of submitting.
t.send("line1\x1b\rline2\r")
t.read_until(r"echo: line1")
t.read_until(PROMPT)
check(requests[-1]["messages"][-1]["content"] == "line1\nline2", requests[-1]["messages"][-1])

# 5. Resize: cursor-up sequences never exceed terminal rows.
set_winsize(t.fd, 12, 30)
t.all = ""
t.send("long\r")
t.read_until(r"word ")
t.read_until(PROMPT)
ups = [int(n) for n in re.findall(r"\x1b\[(\d+)A", t.all)]
check(all(n <= 12 for n in ups), f"cursor-up exceeded rows=12: {ups}")

# 5b. Resize during streaming: closed blocks are not duplicated.
stall.clear()
t.all = ""
t.buf = ""
t.send("stream_resize\r")
t.read_until(r"RESIZE_START")
set_winsize(t.fd, 16, 35)
stall.set()
t.read_until(r"RESIZE_END")
t.read_until(PROMPT)
check(t.all.count("RESIZE_START") == 1, f"expected 1 RESIZE_START, got {t.all.count('RESIZE_START')} in {t.all!r}")
check(t.all.count("RESIZE_END") == 1, f"expected 1 RESIZE_END, got {t.all.count('RESIZE_END')} in {t.all!r}")

# 5c. Answers > 400 lines are not truncated.
t.all = ""
t.buf = ""
t.send("many_lines\r")
t.read_until(r"line 500")
t.read_until(PROMPT)

# 6. Ctrl-C during a slow turn keeps the session alive; exiting restores ICANON and ECHO.
stall.clear()
t.send("slow\r")
t.read_until(r"started ")
t.send("\x03")
t.read_until(r"\(interrupted\)")
t.read_until(PROMPT)
t.send("/quit\r")
# Wait a moment for tty_raw(0, false) before checking termios, then wait for exit.
t.drain(0.2)
attrs = t.tcgetattr()
check(bool(attrs[3] & termios.ICANON), "ICANON not restored")
check(bool(attrs[3] & termios.ECHO), "ECHO not restored")
check(t.close() == 0, "clean exit after /quit")

# 7. Markdown rendering in TUI (headings, list markers, code fence, single copy).
m = PtyChat(extra_env={"NO_COLOR": "1"})
m.read_until(PROMPT)
m.all = ""
m.buf = ""
m.send("md\r")
m.read_until(r"print\(1\)")
m.read_until(PROMPT)
check("# T" not in m.all, f"raw heading marker leaked in {m.all!r}")
check(re.search(r"(?m)^T\r*$", m.all), f"heading text missing in {m.all!r}")
check("• a" in m.all and "• b" in m.all, f"list markers missing in {m.all!r}")
check("colA" in m.all and "v1" in m.all and "42" in m.all and "├─" in m.all, f"table missing in {m.all!r}")
check(m.all.count("print(1)") == 1, f"expected 1 copy of print(1), got {m.all.count('print(1)')} in {m.all!r}")

# 8. /help, unknown /command, /tool turn, Tab completion, and Ctrl-R reasoning.
# (a) /help lists internal commands, keys, and skills/tools.
m.all = ""
m.buf = ""
m.send("/help\r")
m.read_until(r"Skills & tools:")
m.read_until(PROMPT)
check("/clear" in m.all and "Ctrl-R" in m.all and "Ctrl-L" in m.all, m.all)
check("read_file" in m.all or "/pdf" in m.all, m.all)

# (b) Unknown /nope does not trigger a model turn.
before_reqs = len(requests)
m.send("/nope\r")
m.read_until(r"unknown command /nope")
m.read_until(PROMPT)
check(len(requests) == before_reqs, f"unknown command triggered turn: {len(requests)} vs {before_reqs}")

# (c) /read_file triggers a model turn.
m.send("/read_file foo.lua\r")
m.read_until(r"echo: /read_file foo\.lua")
m.read_until(PROMPT)
check(len(requests) == before_reqs + 1, "expected /read_file to trigger a turn")

# (d) Tab completes /he -> /help and Enter runs it.
m.all = ""
m.buf = ""
m.send("/he\t")
m.read_until(r"/help ")
m.send("\r")
m.read_until(r"Skills & tools:")
m.read_until(PROMPT)

# (d2) Multi-line draft: Alt+Enter adds lines, Up moves within draft, Enter sends whole text.
m.all = ""
m.buf = ""
m.send("line1\x1b\rline2\x1b[A!")
m.read_until(r"line1!")
m.send("\r")
m.read_until(r"echo: ")
m.read_until(PROMPT)
check(requests[-1]["messages"][-1]["content"] == "line1!\nline2", requests[-1]["messages"][-1])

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
m.read_until(PROMPT)
check(m.all.count("secret_thought_xyz") == 1, f"expected 1 reasoning display, got {m.all.count('secret_thought_xyz')} in {m.all!r}")
m.send("after_think\r")
m.read_until(r"echo: after_think")
m.read_until(PROMPT)
check(m.all.count("secret_thought_xyz") == 1, f"reasoning leaked into later output: {m.all.count('secret_thought_xyz')}")

# (f) Status line shows formatted context usage (1.2k) after a turn with usage.
m.all = ""
m.buf = ""
m.send("usage_test\r")
m.read_until(r"counted")
m.read_until(PROMPT)
m.drain(0.1)
check("1.2k" in m.all, f"expected 1.2k in status line, got {m.all!r}")

m.send("/quit\r")
check(m.close() == 0, "clean exit after md")

# 9. TUI approval panel: deny (n), approve (y), and type-ahead does not approve.
a = PtyChat(extra_env={"NO_COLOR": "1"})
a.read_until(PROMPT)

# (a) Deny write_file with 'n': file is not written, tool role is sent back.
a.send("write_test\r")
a.read_until(r"\[y\]es.*\[n\]o")
time.sleep(0.2)
a.send("n")
a.read_until(r"tool_done:")
a.read_until(PROMPT)
check(not os.path.exists(os.path.join(P, "approved.txt")), "approved.txt created despite 'n'")
check(requests[-1]["messages"][-1]["role"] == "tool", requests[-1]["messages"][-1])

# (b) Approve write_file with 'y': file is written on disk.
a.send("write_test\r")
a.read_until(r"\[y\]es.*\[n\]o")
time.sleep(0.2)
a.send("y")
a.read_until(r"tool_done:")
a.read_until(PROMPT)
with open(os.path.join(P, "approved.txt")) as f:
    check(f.read() == "hello_approved\n", "approved.txt content mismatch")
check(requests[-1]["messages"][-1]["role"] == "tool", requests[-1]["messages"][-1])

# (c) Type-ahead 'a' before approval prompt opens does not answer it.
stall.clear()
a.send("write_stall\r")
time.sleep(0.05)
a.send("a")
stall.set()
a.read_until(r"\[y\]es.*\[n\]o")
a.drain(0.2)
check(not os.path.exists(os.path.join(P, "stall.txt")), "type-ahead 'a' approved write_file")
a.send("n")
a.read_until(r"tool_done:")
a.read_until(PROMPT)
check(not os.path.exists(os.path.join(P, "stall.txt")), "stall.txt created despite 'n'")
a.send("\x15/quit\r")
check(a.close() == 0, "clean exit after approval tests")

# 4. TEIA_TERM=plain emits no ANSI CSI escapes.
p = PtyChat(extra_env={"TEIA_TERM": "plain", "NO_COLOR": "1"})
p.read_until(r"\n> ")
p.send("hi\n")
p.read_until(r"echo: hi")
p.read_until(r"\n> ")
p.send("\x04")
check(p.close() == 0, "plain exit")
check("\x1b[" not in p.all, f"unexpected escape in plain mode: {p.all!r}")

# 10. Persistent prompt history across sessions (Up recalls previous session's line).
hist_db = os.path.join(T.name, "hist.db")
h1 = PtyChat(extra_env={"TEIA_DB": hist_db, "NO_COLOR": "1"})
h1.read_until(PROMPT)
h1.send("persist_one\r")
h1.read_until(r"echo: persist_one")
h1.read_until(PROMPT)
h1.send("\x04")
check(h1.close() == 0, "clean exit after h1")

h2 = PtyChat(extra_env={"TEIA_DB": hist_db, "NO_COLOR": "1"})
h2.read_until(PROMPT)
h2.send("\x1b[A\r")
h2.read_until(r"echo: persist_one")
h2.read_until(PROMPT)
h2.send("/quit\r")
check(h2.close() == 0, "clean exit after h2")

# 11. Full-screen mode enters/leaves the alternate screen and keeps chat interactive.
f = PtyChat(extra_env={"TEIA_TERM": "fullscreen", "NO_COLOR": "1"}, rows=12, cols=50)
f.read_until(r"\x1b\[\?1049h")
f.read_until(r"❯ | > ")

# Full-screen help is a modal; Esc closes it and the prompt remains usable.
f.send("/help\r")
f.read_until(r"Help")
f.read_until(r"/clear")
f.send("\x1b")
time.sleep(0.2)
f.drain(0.1)
f.send("after_help\r")
f.read_until(r"echo: after_help")
f.read_until(r"❯ | > ")

# The slash picker is visible without pressing Tab.
f.send("/")
f.read_until(r"/clear")
f.send("\x15")
f.read_until(r"❯ | > ")

# Ctrl-C closes help, and a later turn still runs.
f.send("/help\r")
f.read_until(r"Help")
f.send("\x03")
time.sleep(0.1)
f.drain(0.1)
f.send("after_ctrl_c_help\r")
f.read_until(r"echo: after_ctrl_c_help")
f.read_until(r"❯ | > ")
f.send("echo_x\r")
f.read_until(r"echo: echo_x")
f.read_until(r"❯ | > ")

# A long transcript can be scrolled independently of the live prompt.
f.send("many_lines\r")
f.read_until(r"line 500")
f.read_until(r"❯ | > ")
f.send("\x1b[5~")
f.read_until(r"lines below.*PageDown")
f.send("\x1b[6~")
f.drain(0.1)

# Resize and another turn must keep the full-screen UI alive within the new height.
set_winsize(f.fd, 10, 36)
f.send("resize_ok\r")
f.read_until(r"echo: resize_ok")
f.read_until(r"❯ | > ")
ups = [int(n) for n in re.findall(r"\x1b\[(\d+)A", f.all)]
check(all(n <= 10 for n in ups), f"full-screen cursor-up exceeded rows=10: {ups}")
f.send("/quit\r")
check(f.close() == 0, "clean full-screen exit")
check("\x1b[?1049l" in f.all, "full-screen exit did not restore the main screen")

# Full-screen approvals use a modal and preserve yes/no behavior.
modal_approval_path = os.path.join(P, "approved.txt")
if os.path.exists(modal_approval_path):
    os.unlink(modal_approval_path)
fa2 = PtyChat(extra_env={"TEIA_TERM": "fullscreen", "NO_COLOR": "1"}, rows=12, cols=50)
fa2.read_until(r"❯ | > ")
fa2.send("write_test\r")
fa2.read_until(r"Approve")
fa2.read_until(r"\[y\]es.*\[n\]o")
time.sleep(0.2)
fa2.send("n")
fa2.read_until(r"tool_done:")
check(not os.path.exists(modal_approval_path), "full-screen modal approval created file despite 'n'")
fa2.send("/quit\r")
check(fa2.close() == 0, "clean full-screen modal denial exit")

fa3 = PtyChat(extra_env={"TEIA_TERM": "fullscreen", "NO_COLOR": "1"}, rows=12, cols=50)
fa3.read_until(r"❯ | > ")
fa3.send("write_test\r")
fa3.read_until(r"Approve")
fa3.read_until(r"\[y\]es.*\[n\]o")
time.sleep(0.2)
fa3.send("y")
fa3.read_until(r"tool_done:")
check(os.path.exists(modal_approval_path), f"full-screen modal approval did not create the file: {fa3.all[-1200:]!r}")
fa3.send("/quit\r")
check(fa3.close() == 0, "clean full-screen modal approval exit")

# Both explicit flag spellings select the alternate screen.
fa = PtyChat(extra_args=["--fullscreen"])
fa.read_until(r"\x1b\[\?1049h")
fa.send("/quit\r")
check(fa.close() == 0 and "\x1b[?1049l" in fa.all, "--fullscreen did not enter and leave the alternate screen")
fe = PtyChat(extra_env={"TEIA_FULLSCREEN": "1"})
fe.read_until(r"\x1b\[\?1049h")
fe.send("/quit\r")
check(fe.close() == 0 and "\x1b[?1049l" in fe.all, "TEIA_FULLSCREEN=1 did not enter and leave the alternate screen")

# --plain takes precedence over --fullscreen.
fp = PtyChat(extra_env={"NO_COLOR": "1"}, extra_args=["--fullscreen", "--plain"])
fp.read_until(r"\n> ")
fp.send("/quit\n")
check(fp.close() == 0, "clean --fullscreen --plain exit")
check("\x1b[?1049h" not in fp.all, "--plain did not take precedence over --fullscreen")

# --session <id> and /sessions in inline and full-screen modes.
with sqlite3.connect(resume_db) as con:
    resume_id = con.execute("SELECT id FROM chats ORDER BY id DESC LIMIT 1").fetchone()[0]

by_id = PtyChat(extra_env=resume_env, extra_args=["--session", str(resume_id)])
by_id.read_until(r"remember_me")
by_id.read_until(PROMPT)
check("teia" in by_id.all and "remember_me" in by_id.all, f"--session history missing: {by_id.all!r}")
by_id.send("/sessions\r")
by_id.read_until(r"use /sessions <id> to open one")
by_id.read_until(PROMPT)
check(f"#{resume_id}" in by_id.all and "remember_me" in by_id.all, f"/sessions list missing: {by_id.all!r}")
by_id.all = ""
by_id.send(f"/sessions {resume_id}\r")
by_id.read_until(r"remember_me")
by_id.read_until(PROMPT)
check("remember_me" in by_id.all, f"/sessions <id> did not show history: {by_id.all!r}")
by_id.send("/quit\r")
check(by_id.close() == 0, "--session /sessions exit")

bad_sess = subprocess.run(
    [TEIA, "chat", "--session", "99999", "-m", "fake/m1"],
    cwd=P,
    env={**BASE_ENV, **resume_env},
    capture_output=True,
    text=True,
)
check(bad_sess.returncode != 0 and "no conversation #99999" in (bad_sess.stderr + bad_sess.stdout),
      f"expected error for missing --session: rc={bad_sess.returncode} out={bad_sess.stderr!r}")

fs_sess = PtyChat(extra_env={**resume_env, "TEIA_TERM": "fullscreen", "NO_COLOR": "1"}, rows=14, cols=70)
fs_sess.read_until(r"❯ | > ")
fs_sess.send("/sessions\r")
fs_sess.read_until(r"Conversations")
fs_sess.send("\x1b")
fs_sess.drain(0.2)
fs_sess.buf = ""
fs_sess.all = ""
fs_sess.send(f"/sessions {resume_id}\r")
fs_sess.read_until(r"remember_me")
fs_sess.read_until(r"❯ | > ")
check("remember_me" in fs_sess.all, f"full-screen /sessions <id> missing history: {fs_sess.all!r}")
fs_sess.all = ""
fs_sess.send("/workers\r")
fs_sess.read_until(r"no workers")
fs_sess.read_until(r"❯ | > ")
check("no workers" in fs_sess.all, f"full-screen /workers missing 'no workers': {fs_sess.all!r}")

# /model, /effort, and /usage open modals in full-screen; /model <ref> still switches.
fs_sess.buf = ""
fs_sess.all = ""
fs_sess.send("/model\r")
fs_sess.read_until(r"Model")
fs_sess.read_until(r"fake/m1")
fs_sess.send("\x1b")
fs_sess.drain(0.2)
fs_sess.buf = ""
fs_sess.all = ""
fs_sess.send("/model fake/m1\r")
fs_sess.read_until(r"model: fake/m1")
fs_sess.read_until(r"❯ | > ")

fs_sess.buf = ""
fs_sess.all = ""
fs_sess.send("/usage\r")
fs_sess.read_until(r"Usage")
fs_sess.send("\x1b")
fs_sess.drain(0.2)

fs_sess.buf = ""
fs_sess.all = ""
fs_sess.send("/effort\r")
fs_sess.read_until(r"Effort")
fs_sess.send("\x1b")
fs_sess.drain(0.2)

fs_sess.send("/quit\r")
check(fs_sess.close() == 0, "clean full-screen /sessions exit")

# Background worker: empty prompt wakes up automatically; non-empty draft waits for Enter.
bg = PtyChat()
bg.read_until(PROMPT)
bg.send("start_bg\r")
bg.read_until(r"started task #", timeout=10)
bg.read_until(PROMPT, timeout=10)
bg.read_until(r"echo: \[worker report\] 1 task\(s\) finished", timeout=10)
bg.read_until(PROMPT, timeout=10)

bg.buf = ""
bg.send("start_bg\r")
bg.read_until(r"started task #", timeout=10)
bg.read_until(PROMPT, timeout=10)
n_req = len(requests)
bg.send("half")
bg.drain(1.0)
check(len(requests) == n_req, f"draft interrupted by background event: {len(requests)} != {n_req}")
bg.send("\r")
bg.read_until(r"echo: ", timeout=10)
bg.read_until(PROMPT, timeout=10)
last_user_msg = requests[-1]["messages"][-1]["content"]
check("half" in last_user_msg and "bg_result" in last_user_msg, f"missing draft or worker result: {last_user_msg!r}")
bg.send("/quit\r")
check(bg.close() == 0, "background worker chat exit")

srv.shutdown()
T.cleanup()
print("term ok")
