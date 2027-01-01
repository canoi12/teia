/* Files (stat, scandir, realpath, mkdir, rmdir, replace_file) and asynchronous reading of standard input. */
#include "teia.h"
#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <string.h>
#include <sys/stat.h>
#ifdef _WIN32
#include <io.h>
#define isatty _isatty
#define read _read
#define is_sep(c) ((c) == '/' || (c) == '\\')
#else
#include <regex.h>
#include <unistd.h>
#define is_sep(c) ((c) == '/')
#define TEIA_MAX_REGEX 512
#endif

static int fs_fail(lua_State *L, const char *path, int rc) {
  lua_pushnil(L);
  lua_pushfstring(L, "%s: %s", path, uv_strerror(rc));
  return 2;
}

/* { type, size, mtime }; mtime is in milliseconds since the epoch, like core.now(). */
static int l_stat(lua_State *L) {
  const char *p = luaL_checkstring(L, 1);
  uv_fs_t q;
  int rc = uv_fs_stat(NULL, &q, p, NULL);
  uv_stat_t st = q.statbuf;
  uv_fs_req_cleanup(&q);
  if (rc) return fs_fail(L, p, rc);
  int fmt = (int)(st.st_mode & S_IFMT);
  lua_createtable(L, 0, 3);
  lua_pushstring(L, fmt == S_IFREG ? "file" : fmt == S_IFDIR ? "dir" : "other");
  lua_setfield(L, -2, "type");
  lua_pushnumber(L, (lua_Number)st.st_size);
  lua_setfield(L, -2, "size");
  lua_pushnumber(L, (lua_Number)st.st_mtim.tv_sec * 1000.0 + st.st_mtim.tv_nsec / 1e6);
  lua_setfield(L, -2, "mtime");
  return 1;
}

static int l_realpath(lua_State *L) {
  const char *p = luaL_checkstring(L, 1);
  uv_fs_t q;
  int rc = uv_fs_realpath(NULL, &q, p, NULL);
  if (rc) { uv_fs_req_cleanup(&q); return fs_fail(L, p, rc); }
  lua_pushstring(L, q.ptr);
  uv_fs_req_cleanup(&q);
  return 1;
}

static int l_scandir(lua_State *L) { /* list of { name, type = file|dir|link|other } */
  const char *p = luaL_checkstring(L, 1);
  uv_fs_t q;
  uv_dirent_t d;
  int rc = uv_fs_scandir(NULL, &q, p, 0, NULL);
  if (rc < 0) { uv_fs_req_cleanup(&q); return fs_fail(L, p, rc); }
  lua_newtable(L);
  for (int i = 1; uv_fs_scandir_next(&q, &d) != UV_EOF; i++) {
    lua_createtable(L, 0, 2);
    lua_pushstring(L, d.name);
    lua_setfield(L, -2, "name");
    lua_pushstring(L, d.type == UV_DIRENT_FILE ? "file" : d.type == UV_DIRENT_DIR ? "dir"
                    : d.type == UV_DIRENT_LINK ? "link" : "other");
    lua_setfield(L, -2, "type");
    lua_rawseti(L, -2, i);
  }
  uv_fs_req_cleanup(&q);
  return 1;
}

static int l_mkdir(lua_State *L) { /* creates parents; owner-only access */
  char p[4096];
  size_t n;
  const char *s = luaL_checklstring(L, 1, &n);
  if (!n) return luaL_error(L, "empty path");
  if (n >= sizeof p) return luaL_error(L, "path too long");
  memcpy(p, s, n + 1);
  char *c = p + 1;
#ifdef _WIN32
  if (n >= 2 && p[1] == ':') c = p + (is_sep(p[2]) ? 3 : 2);
#endif
  for (;; c++) {
    if (*c && !is_sep(*c)) continue;
    if (c > p && is_sep(c[-1])) { if (!*c) break; continue; }
    char old = *c;
    *c = 0;
    uv_fs_t q;
    int rc = uv_fs_mkdir(NULL, &q, p, 0700, NULL);
    uv_fs_req_cleanup(&q);
    if (rc && rc != UV_EEXIST) return fs_fail(L, p, rc);
    if (!(*c = old)) break;
  }
  lua_pushboolean(L, 1);
  return 1;
}

static int l_rmdir(lua_State *L) { /* empty directory: os.remove only does this on POSIX */
  const char *p = luaL_checkstring(L, 1);
  uv_fs_t q;
  int rc = uv_fs_rmdir(NULL, &q, p, NULL);
  uv_fs_req_cleanup(&q);
  if (rc) return fs_fail(L, p, rc);
  lua_pushboolean(L, 1);
  return 1;
}

static int write_all(uv_file fd, const char *s, size_t n) {
  while (n) {
    uv_fs_t q;
    uv_buf_t b = uv_buf_init((char *)s, n < (1u << 30) ? (unsigned)n : 1u << 30);
    int rc = uv_fs_write(NULL, &q, fd, &b, 1, -1, NULL);
    uv_fs_req_cleanup(&q);
    if (rc <= 0) return rc ? rc : UV_EIO;
    s += rc;
    n -= (size_t)rc;
  }
  return 0;
}

/* core.replace_file(path, content): whoever reads at the same time sees the old content or the new
   one. The temporary has a random name and must not exist yet, so nothing of the user is destroyed
   and no link is followed. An existing file keeps its permissions. */
static int l_replace_file(lua_State *L) {
  const char *path = luaL_checkstring(L, 1);
  size_t n, dir = 0;
  const char *s = luaL_checklstring(L, 2, &n);
  unsigned char r[8];
  int rc = uv_random(NULL, NULL, r, sizeof r, 0, NULL);
  if (rc) return fs_fail(L, path, rc);
  char name[] = ".teia-0000000000000000.tmp";
  for (size_t i = 0; i < sizeof r; i++) {
    name[6 + 2 * i] = "0123456789abcdef"[r[i] >> 4];
    name[7 + 2 * i] = "0123456789abcdef"[r[i] & 15];
  }
  for (size_t i = 0; path[i]; i++)
    if (is_sep(path[i])) dir = i + 1;
  lua_pushlstring(L, path, dir);
  lua_pushstring(L, name);
  lua_concat(L, 2);
  const char *tmp = lua_tostring(L, -1);

  uv_fs_t q;
  rc = uv_fs_stat(NULL, &q, path, NULL);
  int keep = rc == 0 && (q.statbuf.st_mode & S_IFMT) == S_IFREG;
  int mode = keep ? (int)(q.statbuf.st_mode & 0777) : 0;
  uv_fs_req_cleanup(&q);

  /* Owner-only until it has the mode of the original; a new file is left to the umask. */
  int fd = uv_fs_open(NULL, &q, tmp, UV_FS_O_CREAT | UV_FS_O_EXCL | UV_FS_O_WRONLY, keep ? 0600 : 0666, NULL);
  uv_fs_req_cleanup(&q);
  if (fd < 0) return fs_fail(L, path, fd);
  rc = 0;
  if (keep) {
    rc = uv_fs_fchmod(NULL, &q, fd, mode, NULL);
    uv_fs_req_cleanup(&q);
  }
  if (!rc) rc = write_all(fd, s, n);
  int closed = uv_fs_close(NULL, &q, fd, NULL);
  uv_fs_req_cleanup(&q);
  if (!rc) rc = closed;
  if (!rc) {
    rc = uv_fs_rename(NULL, &q, tmp, path, NULL);
    uv_fs_req_cleanup(&q);
  }
  if (rc) {
    uv_fs_unlink(NULL, &q, tmp, NULL);
    uv_fs_req_cleanup(&q);
    return fs_fail(L, path, rc);
  }
  lua_pushboolean(L, 1);
  return 1;
}

static int l_isatty(lua_State *L) { lua_pushboolean(L, isatty(luaL_checkint(L, 1))); return 1; }

static union { uv_tty_t tty; uv_pipe_t pipe; } in;
static int in_ref = LUA_NOREF, in_open;
#ifdef _WIN32
static int stdin_raw_pending;
int teia_fs_stdin_raw(int on) {
  stdin_raw_pending = !!on;
  if (!on && in_open && uv_guess_handle(0) == UV_TTY) uv_read_stop((uv_stream_t *)&in.tty);
  return 1;
}
#else
int teia_fs_stdin_raw(int on) { (void)on; return 0; }
#endif

static void in_alloc(uv_handle_t *h, size_t n, uv_buf_t *b) {
  static char buf[65536];
  *b = uv_buf_init(buf, sizeof buf);
}
static void in_read(uv_stream_t *s, ssize_t n, const uv_buf_t *b) {
  if (n == 0 || teia.stopping) return;
  lua_rawgeti(teia.L, LUA_REGISTRYINDEX, in_ref);
  if (n < 0) { uv_read_stop(s); lua_pushnil(teia.L); }
  else lua_pushlstring(teia.L, b->base, (size_t)n);
  teia_call(teia.L, 1);
}
/* core.stdin(fn): fn(chunk) on every read and fn(nil) at the end. Once per process. */
static int l_stdin(lua_State *L) {
  luaL_checktype(L, 1, LUA_TFUNCTION);
  if (in_open) return luaL_error(L, "standard input is already in use");
  in_open = 1;
  lua_settop(L, 1);
  uv_handle_type t = uv_guess_handle(0);
  int rc;
  /* libuv reopens the terminal, so non-blocking mode does not leak into the shell. */
  if (t == UV_TTY) rc = uv_tty_init(&teia.loop, &in.tty, 0, 0);
  else if (t == UV_NAMED_PIPE) rc = uv_pipe_init(&teia.loop, &in.pipe, 0) ? : uv_pipe_open(&in.pipe, 0);
  else { /* file or /dev/null: reading does not block */
    char buf[65536];
    ssize_t n;
    while ((n = read(0, buf, sizeof buf)) > 0 || (n < 0 && errno == EINTR)) {
      if (n < 0) continue;
      lua_pushvalue(L, 1);
      lua_pushlstring(L, buf, (size_t)n);
      lua_call(L, 1, 0);
    }
    lua_pushnil(L);
    lua_call(L, 1, 0);
    return 0;
  }
  if (rc) return luaL_error(L, "standard input: %s", uv_strerror(rc));
#ifdef _WIN32
  /* Set raw mode before reading: libuv may inject a synthetic Return when changing a live console reader. */
  if (t == UV_TTY && stdin_raw_pending) {
    int mode_rc = uv_tty_set_mode(&in.tty, UV_TTY_MODE_RAW_VT);
    if (mode_rc) fprintf(stderr, "teia: cannot set raw console input: %s\n", uv_strerror(mode_rc));
  }
#endif
  in_ref = luaL_ref(L, LUA_REGISTRYINDEX);
  uv_read_start((uv_stream_t *)&in, in_alloc, in_read);
  return 0;
}

#ifndef _WIN32
typedef struct {
  regex_t re;
  int compiled;
} teia_regex;

static int append_str(char *dst, size_t *pos, size_t cap, const char *src, size_t n) {
  if (*pos + n >= cap) return 0;
  memcpy(dst + *pos, src, n);
  *pos += n;
  return 1;
}

static int expand_regex(const char *pat, size_t len, char *norm, size_t cap) {
  size_t out = 0;
  int in_class = 0;
  size_t class_start = 0;
  for (size_t i = 0; i < len; i++) {
    char c = pat[i];
    if (!in_class) {
      if (c == '\\' && i + 1 < len) {
        char next = pat[i + 1];
        if (next == 'd') {
          if (!append_str(norm, &out, cap, "[0-9]", 5)) return 0;
          i++;
        } else if (next == 'w') {
          if (!append_str(norm, &out, cap, "[A-Za-z0-9_]", 12)) return 0;
          i++;
        } else if (next == 's') {
          if (!append_str(norm, &out, cap, "[ \t\r\n]", 6)) return 0;
          i++;
        } else {
          if (!append_str(norm, &out, cap, pat + i, 2)) return 0;
          i++;
        }
      } else {
        if (!append_str(norm, &out, cap, &c, 1)) return 0;
        if (c == '[') {
          in_class = 1;
          class_start = i + 1;
          if (class_start < len && pat[class_start] == '^') class_start++;
        }
      }
    } else {
      if (c == ']' && i > class_start) {
        if (!append_str(norm, &out, cap, &c, 1)) return 0;
        in_class = 0;
      } else if (c == '\\' && i + 1 < len) {
        char next = pat[i + 1];
        if (next == 'd') {
          if (!append_str(norm, &out, cap, "0-9", 3)) return 0;
          i++;
        } else if (next == 'w') {
          if (!append_str(norm, &out, cap, "A-Za-z0-9_", 10)) return 0;
          i++;
        } else if (next == 's') {
          if (!append_str(norm, &out, cap, " \t\r\n", 4)) return 0;
          i++;
        } else {
          if (!append_str(norm, &out, cap, pat + i, 2)) return 0;
          i++;
        }
      } else {
        if (!append_str(norm, &out, cap, &c, 1)) return 0;
      }
    }
  }
  norm[out] = '\0';
  return 1;
}

static int l_regex_match(lua_State *L) {
  teia_regex *u = luaL_checkudata(L, 1, "teia.regex");
  size_t len;
  const char *s = luaL_checklstring(L, 2, &len);
  if (!u->compiled || memchr(s, '\0', len)) {
    lua_pushboolean(L, 0);
    return 1;
  }
  lua_pushboolean(L, regexec(&u->re, s, 0, NULL, 0) == 0);
  return 1;
}

static int l_regex_gc(lua_State *L) {
  teia_regex *u = luaL_checkudata(L, 1, "teia.regex");
  if (u->compiled) {
    regfree(&u->re);
    u->compiled = 0;
  }
  return 0;
}

static int l_regex(lua_State *L) {
  size_t len;
  const char *pat = luaL_checklstring(L, 1, &len);
  int icase = lua_toboolean(L, 2);
  if (len == 0) {
    lua_pushnil(L);
    lua_pushliteral(L, "empty regex pattern");
    return 2;
  }
  if (len > TEIA_MAX_REGEX) {
    lua_pushnil(L);
    lua_pushliteral(L, "regex pattern too long");
    return 2;
  }
  if (memchr(pat, '\0', len)) {
    lua_pushnil(L);
    lua_pushliteral(L, "invalid regex pattern");
    return 2;
  }
  char norm[2048];
  if (!expand_regex(pat, len, norm, sizeof norm)) {
    lua_pushnil(L);
    lua_pushliteral(L, "regex pattern too long");
    return 2;
  }
  teia_regex *u = lua_newuserdata(L, sizeof *u);
  u->compiled = 0;
  luaL_getmetatable(L, "teia.regex");
  lua_setmetatable(L, -2);
  int flags = REG_EXTENDED | REG_NOSUB | (icase ? REG_ICASE : 0);
  int rc = regcomp(&u->re, norm, flags);
  if (rc != 0) {
    char errbuf[256];
    regerror(rc, &u->re, errbuf, sizeof errbuf);
    lua_pushnil(L);
    lua_pushstring(L, errbuf);
    return 2;
  }
  u->compiled = 1;
  return 1;
}
#else
static int l_regex(lua_State *L) {
  lua_pushnil(L);
  lua_pushliteral(L, "regex is not supported on Windows");
  return 2;
}
#endif

void teia_fs_init(lua_State *L) {
#ifndef _WIN32
  if (luaL_newmetatable(L, "teia.regex")) {
    static const luaL_Reg methods[] = {
      {"match", l_regex_match},
      {"__gc", l_regex_gc},
      {NULL, NULL}
    };
    luaL_setfuncs(L, methods, 0);
    lua_pushvalue(L, -1);
    lua_setfield(L, -2, "__index");
  }
  lua_pop(L, 1);
#endif
  static const luaL_Reg fns[] = {{"stat", l_stat}, {"realpath", l_realpath}, {"scandir", l_scandir},
                                 {"mkdir", l_mkdir}, {"rmdir", l_rmdir},
                                 {"replace_file", l_replace_file},
                                 {"isatty", l_isatty}, {"stdin", l_stdin},
                                 {"regex", l_regex}, {NULL, NULL}};
  luaL_setfuncs(L, fns, 0);
}
