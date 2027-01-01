/* Terminal primitives: window size, raw mode with restore, and SIGWINCH. */
#include "teia.h"

#ifdef _WIN32
/* Windows console TTY support. */
#include <errno.h>
#include <stdint.h>
#include <stdlib.h>
#include <io.h>
#ifndef ENABLE_VIRTUAL_TERMINAL_INPUT
#define ENABLE_VIRTUAL_TERMINAL_INPUT 0x0200
#endif

static HANDLE raw_handle = INVALID_HANDLE_VALUE;
static DWORD orig_in_mode;
static int raw_active, alt_active, atexit_registered;
static uv_signal_t resize_sig;
static int resize_init, resize_active, resize_ref = LUA_NOREF;

static int parse_dim(const char *name, int fallback) {
  const char *s = getenv(name);
  if (!s || !*s) return fallback;
  char *end = NULL;
  errno = 0;
  long v = strtol(s, &end, 10);
  return errno || !end || *end || v < 1 || v > 10000 ? fallback : (int)v;
}

void teia_tty_restore(void) {
  int was_raw = raw_active;
  int was_alt = alt_active;
  if (!was_raw && !was_alt) return;
  raw_active = 0;
  alt_active = 0;
  if (was_raw) SetConsoleMode(raw_handle, orig_in_mode);
  static const char seqs[] = "\x1b[?25h\x1b[?2004l\x1b[?2026l";
  static const char seqs_alt[] = "\x1b[?25h\x1b[?2004l\x1b[?2026l\x1b[?1049l";
  const char *p = was_alt ? seqs_alt : seqs;
  DWORD len = (DWORD)(was_alt ? sizeof seqs_alt - 1 : sizeof seqs - 1);
  DWORD n = 0;
  WriteFile(GetStdHandle(STD_OUTPUT_HANDLE), p, len, &n, NULL);
}

static HANDLE fd_handle(int fd) {
  intptr_t osfd = _get_osfhandle(fd);
  if (osfd != -1) return (HANDLE)osfd;
  if (fd == 0) return GetStdHandle(STD_INPUT_HANDLE);
  if (fd == 1) return GetStdHandle(STD_OUTPUT_HANDLE);
  if (fd == 2) return GetStdHandle(STD_ERROR_HANDLE);
  return INVALID_HANDLE_VALUE;
}

static int l_tty_size(lua_State *L) {
  int fd = luaL_checkint(L, 1), cols = 0, rows = 0;
  CONSOLE_SCREEN_BUFFER_INFO info;
  HANDLE h = fd_handle(fd);
  if (h != INVALID_HANDLE_VALUE && GetConsoleScreenBufferInfo(h, &info)) {
    cols = info.srWindow.Right - info.srWindow.Left + 1;
    rows = info.srWindow.Bottom - info.srWindow.Top + 1;
    if (cols < 1 || cols > 10000) cols = 0;
    if (rows < 1 || rows > 10000) rows = 0;
  }
  if (!cols) cols = parse_dim("COLUMNS", 80);
  if (!rows) rows = parse_dim("LINES", 24);
  lua_pushinteger(L, cols); lua_pushinteger(L, rows);
  return 2;
}

static int l_tty_raw(lua_State *L) {
  int fd = luaL_checkint(L, 1), on = lua_toboolean(L, 2);
  if (!on) {
    teia_fs_stdin_raw(0);
    teia_tty_restore();
    lua_pushboolean(L, 1);
    return 1;
  }
  if (fd != 0 || !teia_vterm_ok) { lua_pushboolean(L, 0); return 1; }
  HANDLE h = GetStdHandle(STD_INPUT_HANDLE);
  DWORD mode;
  if (h == INVALID_HANDLE_VALUE || !GetConsoleMode(h, &mode)) { lua_pushboolean(L, 0); return 1; }
  if (!raw_active) {
    raw_handle = h;
    orig_in_mode = mode;
    raw_active = 1;
  }
  teia_fs_stdin_raw(1);
  if (!atexit_registered) { atexit(teia_tty_restore); atexit_registered = 1; }
  lua_pushboolean(L, 1);
  return 1;
}

/* Enabled only by the fullscreen backend; emitting ?1049l in inline mode moves the cursor/DECRC in several terminals. */
static int l_tty_alt(lua_State *L) {
  if (lua_isnoneornil(L, 1)) {
    lua_pushboolean(L, alt_active != 0);
    return 1;
  }
  alt_active = lua_toboolean(L, 1) != 0;
  if (alt_active && !atexit_registered) {
    atexit(teia_tty_restore);
    atexit_registered = 1;
  }
  lua_pushboolean(L, 1);
  return 1;
}

static void on_resize_sig(uv_signal_t *h, int sig) {
  (void)h; (void)sig;
  if (teia.stopping || resize_ref == LUA_NOREF) return;
  lua_rawgeti(teia.L, LUA_REGISTRYINDEX, resize_ref);
  teia_call(teia.L, 0);
}

static int l_on_resize(lua_State *L) {
  if (lua_isnoneornil(L, 1)) {
    if (resize_ref != LUA_NOREF) luaL_unref(L, LUA_REGISTRYINDEX, resize_ref);
    resize_ref = LUA_NOREF;
    if (resize_active) { uv_signal_stop(&resize_sig); resize_active = 0; }
    lua_pushboolean(L, 1); return 1;
  }
  luaL_checktype(L, 1, LUA_TFUNCTION);
  lua_settop(L, 1);
  int ref = luaL_ref(L, LUA_REGISTRYINDEX);
  if (!resize_init) {
    if (uv_signal_init(&teia.loop, &resize_sig) != 0) { luaL_unref(L, LUA_REGISTRYINDEX, ref); lua_pushboolean(L, 0); return 1; }
    uv_unref((uv_handle_t *)&resize_sig);
    resize_init = 1;
  }
  if (!resize_active) {
    if (uv_signal_start(&resize_sig, on_resize_sig, SIGWINCH) != 0) { luaL_unref(L, LUA_REGISTRYINDEX, ref); lua_pushboolean(L, 0); return 1; }
    resize_active = 1;
  }
  if (resize_ref != LUA_NOREF) luaL_unref(L, LUA_REGISTRYINDEX, resize_ref);
  resize_ref = ref;
  lua_pushboolean(L, 1); return 1;
}

/*
 * ConPTY is not used: it hosts a child process in a pseudo-console and forwards
 * its VT stream to a terminal emulator, whereas teia writes to its own console.
 * Supporting a pre-1511 Win10 console with no VT at all would instead require a
 * WriteConsoleOutputW drawing backend. We probe VT capabilities and degrade cleanly.
 */
static int l_tty_info(lua_State *L) {
  HANDLE h_in = fd_handle(0), h_out = fd_handle(1);
  DWORD in_mode = 0, out_mode = 0;
  int has_in = h_in != INVALID_HANDLE_VALUE && GetConsoleMode(h_in, &in_mode);
  int has_out = h_out != INVALID_HANDLE_VALUE && GetConsoleMode(h_out, &out_mode);
  /* console: both stdin and stdout are Win32 console handles. */
  int console = has_in && has_out;
  /* vt_out: stdout accepted ENABLE_VIRTUAL_TERMINAL_PROCESSING at startup. */
  int vt_out = teia_vterm_ok != 0;
  /* vt_in: probe ENABLE_VIRTUAL_TERMINAL_INPUT and restore immediately (may toggle mode for microseconds). */
  int vt_in = 0;
  if (has_in && SetConsoleMode(h_in, in_mode | ENABLE_VIRTUAL_TERMINAL_INPUT)) {
    vt_in = 1;
    SetConsoleMode(h_in, in_mode);
  }
  /* wt: running inside Windows Terminal. */
  int wt = getenv("WT_SESSION") != NULL;
  lua_newtable(L);
  lua_pushboolean(L, console); lua_setfield(L, -2, "console");
  lua_pushboolean(L, vt_out);  lua_setfield(L, -2, "vt_out");
  lua_pushboolean(L, vt_in);   lua_setfield(L, -2, "vt_in");
  lua_pushboolean(L, wt);      lua_setfield(L, -2, "wt");
  return 1;
}

static const luaL_Reg tty_funcs[] = {{"tty_size", l_tty_size}, {"tty_raw", l_tty_raw}, {"tty_alt", l_tty_alt}, {"tty_info", l_tty_info}, {"on_resize", l_on_resize}, {NULL, NULL}};
void teia_tty_init(lua_State *L) { luaL_setfuncs(L, tty_funcs, 0); }

#else

#include <errno.h>
#include <signal.h>
#include <stdlib.h>
#include <sys/ioctl.h>
#include <termios.h>
#include <unistd.h>

static int raw_fd = -1;
static struct termios orig_termios;
static int raw_active = 0;
static int alt_active = 0;
static int atexit_registered = 0;

static uv_signal_t resize_sig;
static int resize_init = 0;
static int resize_active = 0;
static int resize_ref = LUA_NOREF;

static void write_restore_seqs(int fd, int alt) {
  static const char seqs[] = "\x1b[?25h\x1b[?2004l\x1b[?2026l";
  static const char seqs_alt[] = "\x1b[?25h\x1b[?2004l\x1b[?2026l\x1b[?1049l";
  const char *p = alt ? seqs_alt : seqs;
  size_t len = alt ? sizeof(seqs_alt) - 1 : sizeof(seqs) - 1;
  size_t off = 0;
  while (off < len) {
    ssize_t n = write(fd, p + off, len - off);
    if (n > 0) off += (size_t)n;
    else if (n < 0 && errno == EINTR) continue;
    else break;
  }
}

void teia_tty_restore(void) {
  int was_raw = raw_active;
  int was_alt = alt_active;
  if (!was_raw && !was_alt) return;
  raw_active = 0;
  alt_active = 0;
  if (was_raw) tcsetattr(raw_fd, TCSANOW, &orig_termios);
  /* Write restore sequences to stdout because raw_fd (stdin) may be O_RDONLY. */
  write_restore_seqs(STDOUT_FILENO, was_alt);
}

static int parse_dim(const char *name, int fallback) {
  const char *s = getenv(name);
  if (!s || !*s) return fallback;
  char *end = NULL;
  errno = 0;
  long v = strtol(s, &end, 10);
  if (errno || !end || *end != '\0' || v < 1 || v > 10000) return fallback;
  return (int)v;
}

static int l_tty_size(lua_State *L) {
  int fd = luaL_checkint(L, 1);
  int cols = 0, rows = 0;
  struct winsize ws;
  if (ioctl(fd, TIOCGWINSZ, &ws) == 0) {
    if (ws.ws_col > 0 && ws.ws_col <= 10000) cols = ws.ws_col;
    if (ws.ws_row > 0 && ws.ws_row <= 10000) rows = ws.ws_row;
  }
  if (!cols) cols = parse_dim("COLUMNS", 80);
  if (!rows) rows = parse_dim("LINES", 24);
  lua_pushinteger(L, cols);
  lua_pushinteger(L, rows);
  return 2;
}

static int l_tty_raw(lua_State *L) {
  int fd = luaL_checkint(L, 1);
  int on = lua_toboolean(L, 2);
  if (!on) {
    teia_tty_restore();
    lua_pushboolean(L, 1);
    return 1;
  }
  if (!raw_active && tcgetattr(fd, &orig_termios) != 0) {
    lua_pushboolean(L, 0);
    return 1;
  }
  struct termios raw = orig_termios;
  raw.c_iflag &= ~(tcflag_t)(ICRNL | IXON);
  /* Keep ISIG enabled so Ctrl-C continues to raise SIGINT for core.on_interrupt. */
  raw.c_lflag &= ~(tcflag_t)(ICANON | ECHO);
  raw.c_cc[VSUSP] = 0;
  raw.c_cc[VMIN] = 1;
  raw.c_cc[VTIME] = 0;
  if (tcsetattr(fd, TCSANOW, &raw) != 0) {
    lua_pushboolean(L, 0);
    return 1;
  }
  if (!raw_active) {
    raw_fd = fd;
    raw_active = 1;
  }
  if (!atexit_registered) {
    atexit(teia_tty_restore);
    atexit_registered = 1;
  }
  lua_pushboolean(L, 1);
  return 1;
}

/* Enabled only by the fullscreen backend; emitting ?1049l in inline mode moves the cursor/DECRC in several terminals. */
static int l_tty_alt(lua_State *L) {
  if (lua_isnoneornil(L, 1)) {
    lua_pushboolean(L, alt_active != 0);
    return 1;
  }
  alt_active = lua_toboolean(L, 1) != 0;
  if (alt_active && !atexit_registered) {
    atexit(teia_tty_restore);
    atexit_registered = 1;
  }
  lua_pushboolean(L, 1);
  return 1;
}

static void on_resize_sig(uv_signal_t *h, int sig) {
  (void)h;
  (void)sig;
  if (teia.stopping || resize_ref == LUA_NOREF) return;
  lua_rawgeti(teia.L, LUA_REGISTRYINDEX, resize_ref);
  teia_call(teia.L, 0);
}

static int l_on_resize(lua_State *L) {
  if (lua_isnoneornil(L, 1)) {
    luaL_unref(L, LUA_REGISTRYINDEX, resize_ref);
    resize_ref = LUA_NOREF;
    if (resize_active) {
      uv_signal_stop(&resize_sig);
      resize_active = 0;
    }
    lua_pushboolean(L, 1);
    return 1;
  }
  luaL_checktype(L, 1, LUA_TFUNCTION);
  lua_settop(L, 1);
  int ref = luaL_ref(L, LUA_REGISTRYINDEX);
  if (!resize_init) {
    if (uv_signal_init(&teia.loop, &resize_sig) != 0) {
      luaL_unref(L, LUA_REGISTRYINDEX, ref);
      lua_pushboolean(L, 0);
      return 1;
    }
    /* Do not keep the event loop alive solely for resize notifications. */
    uv_unref((uv_handle_t *)&resize_sig);
    resize_init = 1;
  }
  if (!resize_active) {
    if (uv_signal_start(&resize_sig, on_resize_sig, SIGWINCH) != 0) {
      luaL_unref(L, LUA_REGISTRYINDEX, ref);
      lua_pushboolean(L, 0);
      return 1;
    }
    resize_active = 1;
  }
  luaL_unref(L, LUA_REGISTRYINDEX, resize_ref);
  resize_ref = ref;
  lua_pushboolean(L, 1);
  return 1;
}

static int l_tty_info(lua_State *L) {
  /* console: both stdin and stdout are POSIX terminals. */
  int console = isatty(0) && isatty(1);
  lua_newtable(L);
  lua_pushboolean(L, console); lua_setfield(L, -2, "console");
  /* vt_out / vt_in: POSIX terminals handle VT output and input natively. */
  lua_pushboolean(L, 1);       lua_setfield(L, -2, "vt_out");
  lua_pushboolean(L, 1);       lua_setfield(L, -2, "vt_in");
  /* wt: Windows Terminal is Windows-only. */
  lua_pushboolean(L, 0);       lua_setfield(L, -2, "wt");
  return 1;
}

static const luaL_Reg tty_funcs[] = {
  {"tty_size", l_tty_size},
  {"tty_raw", l_tty_raw},
  {"tty_alt", l_tty_alt},
  {"tty_info", l_tty_info},
  {"on_resize", l_on_resize},
  {NULL, NULL},
};

void teia_tty_init(lua_State *L) {
  luaL_setfuncs(L, tty_funcs, 0);
}

#endif
