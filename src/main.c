/* teia core: event loop + mechanisms. All policy lives in runtime/ (Lua). */
#include "teia.h"
#include <errno.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#ifndef _WIN32
#include <fcntl.h>
#include <unistd.h>
#endif
#ifdef _WIN32
#include <windows.h>
#ifndef ENABLE_VIRTUAL_TERMINAL_PROCESSING
#define ENABLE_VIRTUAL_TERMINAL_PROCESSING 0x0004
#endif
#endif

teia_t teia;
#ifdef _WIN32
int teia_vterm_ok;
#endif

/* Found once, at startup: after a rebuild the system would give "... (deleted)". */
static char exe_path[4096];
static int exe_error;
static void find_exe(void) {
  size_t n = sizeof exe_path;
  exe_error = uv_exepath(exe_path, &n);
}

static int traceback(lua_State *L) {
  if (lua_type(L, 1) != LUA_TSTRING) return 1;
  luaL_traceback(L, L, lua_tostring(L, 1), 1);
  return 1;
}

void teia_call(lua_State *L, int nargs) {
  int base = lua_gettop(L) - nargs;
  lua_pushcfunction(L, traceback);
  lua_insert(L, base);
  if (lua_pcall(L, nargs, 0, base)) {
    fprintf(stderr, "teia: internal error: %s\n", lua_tostring(L, -1));
    lua_pop(L, 1);
    teia_stop(70);
  }
  lua_remove(L, base);
}

void teia_stop(int code) {
  if (code) teia.restarting = 0; /* something went wrong on the way */
  if (!teia.stopping) {
    teia.stopping = 1;
    teia.exit_code = code;
    teia_kill_all(SIGTERM, "cancelled");
  }
  teia_tty_restore();
  if (teia_live_procs() == 0) uv_stop(&teia.loop);
}

/* First signal: stop the workers gracefully. Second: SIGKILL. */
static int interrupt_ref = LUA_NOREF;
static int l_on_interrupt(lua_State *L) { /* fn() returns true if it handled Ctrl-C */
  luaL_checktype(L, 1, LUA_TFUNCTION);
  lua_settop(L, 1);
  luaL_unref(L, LUA_REGISTRYINDEX, interrupt_ref);
  interrupt_ref = luaL_ref(L, LUA_REGISTRYINDEX);
  return 0;
}
static int interrupt_handled(void) {
  lua_State *L = teia.L;
  if (interrupt_ref == LUA_NOREF) return 0;
  lua_rawgeti(L, LUA_REGISTRYINDEX, interrupt_ref);
  int ok = lua_pcall(L, 0, 1, 0) == 0 && lua_toboolean(L, -1);
  lua_pop(L, 1);
  return ok;
}

static void on_signal(uv_signal_t *h, int sig) {
  if (sig == SIGINT && !teia.stopping && interrupt_handled()) return;
  if (teia.restarting) teia.exit_code = 128 + sig; /* asked to stop during a reload: it does not come back */
  teia.restarting = 0;
  if (teia.stopping) teia_kill_all(SIGKILL, "cancelled");
  else teia_stop(128 + sig);
}

static int l_interrupt(lua_State *L) {
  (void)L;
  if (teia.L) on_signal(NULL, SIGINT);
  return 0;
}

typedef struct { uv_timer_t t; int ref; } timer_req;
static void on_timer_closed(uv_handle_t *h) { free(h->data); }
static void on_timer(uv_timer_t *t) {
  timer_req *r = t->data;
  lua_rawgeti(teia.L, LUA_REGISTRYINDEX, r->ref);
  luaL_unref(teia.L, LUA_REGISTRYINDEX, r->ref);
  uv_close((uv_handle_t *)t, on_timer_closed);
  if (teia.stopping) lua_pop(teia.L, 1); else teia_call(teia.L, 0);
}
static int l_timer(lua_State *L) { /* core.timer(ms, fn) */
  lua_Number ms = luaL_checknumber(L, 1);
  luaL_checktype(L, 2, LUA_TFUNCTION);
  timer_req *r = malloc(sizeof *r);
  if (!r) return luaL_error(L, "out of memory");
  uv_timer_init(&teia.loop, &r->t);
  r->t.data = r;
  lua_settop(L, 2);
  r->ref = luaL_ref(L, LUA_REGISTRYINDEX);
  uv_timer_start(&r->t, on_timer, teia_ms(ms), 0);
  return 0;
}

static int l_stop(lua_State *L) { teia_stop((int)luaL_checkinteger(L, 1)); return 0; }
#ifndef _WIN32
/* core.restart(): stops as core.stop(0) and runs the binary at the same path, with the same arguments and process id. */
static int l_restart(lua_State *L) {
  if (teia.stopping) return 0;
  teia.restarting = 1;
  teia_stop(0);
  return 0;
}
static int start_again(char **argv) {
  /* The libraries mark theirs already; one that does not must not keep the port or the database open. */
  long maxfd = sysconf(_SC_OPEN_MAX);
  if (maxfd <= 0 || maxfd > 65536) maxfd = 65536;
  for (int fd = 3; fd < (int)maxfd; fd++) fcntl(fd, F_SETFD, FD_CLOEXEC);
  execv(exe_path, argv);
  fprintf(stderr, "teia: cannot start again: %s: %s\n", exe_path, strerror(errno));
  return 1;
}
#endif
static int l_stopping(lua_State *L) { lua_pushboolean(L, teia.stopping); return 1; }
static int l_now(lua_State *L) {
  uv_timeval64_t t;
  uv_gettimeofday(&t);
  lua_pushnumber(L, (lua_Number)t.tv_sec * 1000.0 + t.tv_usec / 1000);
  return 1;
}
int teia_hrtime(lua_State *L) { lua_pushnumber(L, (lua_Number)uv_hrtime() / 1e6); return 1; }
static int l_pid(lua_State *L) { lua_pushinteger(L, uv_os_getpid()); return 1; }
static int l_alive(lua_State *L) {
  lua_pushboolean(L, uv_kill(luaL_checkint(L, 1), 0) != UV_ESRCH);
  return 1;
}
static int l_cwd(lua_State *L) {
  char buf[4096]; size_t n = sizeof buf;
  if (uv_cwd(buf, &n)) return luaL_error(L, "cannot read the current directory");
  lua_pushlstring(L, buf, n);
  return 1;
}
static int l_exepath(lua_State *L) {
  if (exe_error) {
    lua_pushnil(L);
    lua_pushstring(L, uv_strerror(exe_error));
    return 2;
  }
  lua_pushstring(L, exe_path);
  return 1;
}
static int l_random(lua_State *L) {
  lua_Integer n = luaL_checkinteger(L, 1);
  if (n < 1) n = 1;
  if (n > 256) n = 256;
  char buf[256];
  int r = uv_random(NULL, NULL, buf, (size_t)n, 0, NULL);
  if (r) return luaL_error(L, "random: %s", uv_strerror(r));
  lua_pushlstring(L, buf, (size_t)n);
  return 1;
}
static const char *runtime_dir(void) {
  const char *dir = getenv("TEIA_RUNTIME");
  if (dir && *dir) return dir;
  dir = getenv("MICO_RUNTIME");
  return (dir && *dir) ? dir : NULL;
}

/* The runtime tree on disk, canonical: core.runtime. */
static char runtime_root[4096];

static int has_boot(const char *root) {
  char path[4200];
  uv_fs_t q;
  snprintf(path, sizeof path, "%s/teia/boot.lua", root);
  int ok = uv_fs_stat(NULL, &q, path, NULL) == 0 && (q.statbuf.st_mode & S_IFMT) == S_IFREG;
  uv_fs_req_cleanup(&q);
  return ok;
}

static int canonical_root(const char *root) {
  uv_fs_t q;
  int ok = uv_fs_realpath(NULL, &q, root, NULL) == 0 && strlen(q.ptr) < sizeof runtime_root;
  if (ok) strcpy(runtime_root, q.ptr);
  else fprintf(stderr, "teia: cannot resolve the runtime directory %s\n", root);
  uv_fs_req_cleanup(&q);
  return ok;
}

/* What is found without being asked for runs as teia: nobody else may have put it there. */
static int trusted_root(void) {
#ifndef _WIN32
  uv_fs_t q;
  int ok = uv_fs_stat(NULL, &q, runtime_root, NULL) == 0 &&
           (q.statbuf.st_uid == geteuid() || q.statbuf.st_uid == 0) &&
           !(q.statbuf.st_mode & (S_IWGRP | S_IWOTH));
  uv_fs_req_cleanup(&q);
  if (!ok) {
    fprintf(stderr, "teia: refusing the runtime in %s: it must belong to you or root, "
                    "and not be writable by group or others\n", runtime_root);
    return 0;
  }
#endif
  return 1;
}

static int find_runtime(void) {
  static const char *const beside[] = {"runtime", "../share/teia/runtime"};
  const char *env = runtime_dir();
  if (env) {
    /* The processes teia starts run in other directories. */
    if (has_boot(env)) return canonical_root(env) && uv_os_setenv("TEIA_RUNTIME", runtime_root) == 0;
    fprintf(stderr, "teia: no teia/boot.lua in the runtime directory set by the environment: %s\n", env);
    return 0;
  }
  char exe[sizeof exe_path], root[sizeof exe_path + 64];
  if (exe_error) return fputs("teia: cannot find the path of the binary\n", stderr), 0;
  strcpy(exe, exe_path);
  size_t n = strlen(exe);
  while (n && exe[n - 1] != '/' && exe[n - 1] != '\\') n--;
  exe[n ? n - 1 : 0] = 0;
  for (int i = 0; i < 2; i++) {
    snprintf(root, sizeof root, "%s/%s", n ? exe : ".", beside[i]);
    if (has_boot(root)) return canonical_root(root) && trusted_root();
  }
  fprintf(stderr, "teia: the runtime is not in %s/%s or %s/%s: keep the runtime directory of the build "
                  "beside the teia binary, or set TEIA_RUNTIME to the runtime directory of the source\n",
          exe, beside[0], exe, beside[1]);
  return 0;
}

void teia_push_runtime(lua_State *L) {
  lua_pushstring(L, runtime_root);
  lua_setfield(L, -2, "runtime");
}

/* core.pump(): lets the event loop run one step. It is for the rare request handler that must wait
 * outside a task (approving a plugin runs its tools' tests in the sandbox and answers in the same
 * request); inside a task, Lua waits on a future instead. */
static int l_pump(lua_State *L) { (void)L; uv_run(&teia.loop, UV_RUN_ONCE); return 0; }

static const luaL_Reg core[] = {
  {"process", teia_process}, {"timer", l_timer}, {"stop", l_stop}, {"stopping", l_stopping},
  {"pump", l_pump},
#ifndef _WIN32
  {"restart", l_restart},
#endif
  {"now", l_now},
  {"hrtime", teia_hrtime}, {"pid", l_pid}, {"alive", l_alive}, {"cwd", l_cwd}, {"exepath", l_exepath},
  {"random", l_random}, {"on_interrupt", l_on_interrupt}, {"interrupt", l_interrupt}, {NULL, NULL}};

static int open_core(lua_State *L) {
  lua_newtable(L);
  luaL_setfuncs(L, core, 0);
  teia_process_init(L);
  teia_json_init(L);
  teia_db_init(L);
  teia_http_init(L);
  teia_fs_init(L);
  teia_hash_init(L);
  teia_serve_init(L);
  teia_tty_init(L);
  lua_pushinteger(L, teia.depth); lua_setfield(L, -2, "depth");
  lua_pushliteral(L, TEIA_VERSION); lua_setfield(L, -2, "version");
  teia_push_runtime(L);
  return 1;
}

/* Reads a whole file: pushes its contents and returns 1, or returns 0 with errno set. */
static int push_file(lua_State *L, const char *path) {
  FILE *f = fopen(path, "rb");
  if (!f) return 0;
  luaL_Buffer b;
  luaL_buffinit(L, &b);
  size_t n;
  do {
    n = fread(luaL_prepbuffer(&b), 1, LUAL_BUFFERSIZE, f);
    luaL_addsize(&b, n);
  } while (n);
  int err = ferror(f) ? errno : 0;
  fclose(f);
  luaL_pushresult(&b);
  if (!err) return 1;
  lua_pop(L, 1);
  errno = err;
  return 0;
}

/* "teia" or "teia.a.b", of plain names only: it becomes a path. */
static int is_teia_module(const char *name) {
  if (strncmp(name, "teia", 4)) return 0;
  for (name += 4; *name == '.';) {
    size_t n = strspn(++name, "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_-");
    if (!n) return 0;
    name += n;
  }
  return !*name;
}

/* package.loaders: teia.* comes from the runtime tree and from nowhere else. What is there and does not
 * load, or is not there, is an error, not a reason to go on looking. */
static int load_runtime(lua_State *L) {
  static const char *const forms[] = {"%s.lua", "%s/init.lua"};
  const char *name = luaL_checkstring(L, 1);
  if (!is_teia_module(name)) return 0;
  luaL_checkstack(L, 2 * LUA_MINSTACK, NULL); /* for the buffer */
  const char *base = luaL_gsub(L, name, ".", "/");
  lua_pushliteral(L, "");
  for (int i = 0; i < 2; i++) {
    const char *rel = lua_pushfstring(L, forms[i], base);
    const char *path = lua_pushfstring(L, "%s/%s", runtime_root, rel);
    if (push_file(L, path)) {
      size_t n;
      const char *code = lua_tolstring(L, -1, &n);
      if (luaL_loadbuffer(L, code, n, lua_pushfstring(L, "@teia:%s", rel)))
        return luaL_error(L, "error loading module '%s' from file '%s':\n\t%s", name, path, lua_tostring(L, -1));
      return 1;
    }
    if (errno != ENOENT && errno != ENOTDIR)
      return luaL_error(L, "cannot read module '%s' from file '%s': %s", name, path, strerror(errno));
    lua_pushfstring(L, "\n\tno file '%s'", path);
    lua_remove(L, -2); /* path */
    lua_remove(L, -2); /* rel */
    lua_concat(L, 2);
  }
  return luaL_error(L, "module '%s' not found:%s", name, lua_tostring(L, -1));
}

void teia_preload(lua_State *L, lua_CFunction open_core) {
  lua_getglobal(L, "package");
  lua_getfield(L, -1, "preload");
  lua_pushcfunction(L, open_core);
  lua_setfield(L, -2, "teia.core");
  lua_pop(L, 1);
  /* Nothing from the current directory, LUA_PATH or LUA_CPATH. boot.lua sets the path of a script. */
  lua_pushliteral(L, ""); lua_setfield(L, -2, "path");
  lua_pushliteral(L, ""); lua_setfield(L, -2, "cpath");
  /* After preload, before the paths. */
  lua_getfield(L, -1, "loaders");
  for (int i = (int)lua_objlen(L, -1); i >= 2; i--) {
    lua_rawgeti(L, -1, i);
    lua_rawseti(L, -2, i + 1);
  }
  lua_pushcfunction(L, load_runtime);
  lua_rawseti(L, -2, 2);
  lua_pop(L, 2);
}

static int setup(lua_State *L) {
  int argc = (int)lua_tointeger(L, 1);
  char **argv = lua_touserdata(L, 2);
  luaL_openlibs(L);
  teia_preload(L, open_core);
  lua_getglobal(L, "require");
  lua_pushliteral(L, "teia.boot");
  lua_call(L, 1, 1);
  lua_newtable(L);
  for (int i = 1; i < argc; i++) {
    lua_pushstring(L, argv[i]);
    lua_rawseti(L, -2, i);
  }
  lua_call(L, 1, 0);
  return 0;
}

int main(int argc, char **argv) {
  static const int signums[] = {
    SIGINT,
    SIGTERM,
#ifdef SIGHUP
    SIGHUP,
#endif
#ifdef SIGBREAK
    SIGBREAK,
#endif
  };
  static uv_signal_t sigs[sizeof signums / sizeof *signums];
  find_exe();
  /* Answered here, to say what is wrong with an install that lacks its runtime. */
  if (argc > 1 && strcmp(argv[1], "--version") == 0) {
    puts("teia " TEIA_VERSION);
    fflush(stdout);
    if (!find_runtime()) return 1;
    printf("runtime %s\n", runtime_root);
    return 0;
  }
  if (!find_runtime()) return 1;
  if (argc == 2 && strcmp(argv[1], "--sandbox") == 0) return teia_sandbox_main();
  argv = uv_setup_args(argc, argv);
#ifdef _WIN32
  SetConsoleOutputCP(CP_UTF8);
  SetConsoleCP(CP_UTF8);
  teia_vterm_ok = 0;
  for (int i = 0; i < 2; i++) {
    HANDLE h = GetStdHandle(i == 0 ? STD_OUTPUT_HANDLE : STD_ERROR_HANDLE);
    DWORD mode;
    if (h != INVALID_HANDLE_VALUE && GetConsoleMode(h, &mode)) {
      BOOL ok = SetConsoleMode(h, mode | ENABLE_VIRTUAL_TERMINAL_PROCESSING);
      if (i == 0 && ok) teia_vterm_ok = 1;
    }
  }
#endif
#ifdef SIGPIPE
  signal(SIGPIPE, SIG_IGN);
#endif
  const char *d = getenv("TEIA_DEPTH");
  if (!d || !*d) d = getenv("MICO_DEPTH");
  teia.depth = d ? atoi(d) : 0;
  if (teia.depth < 0) teia.depth = 0;
  uv_loop_init(&teia.loop);
  for (int i = 0; i < (int)(sizeof signums / sizeof *signums); i++) {
    uv_signal_init(&teia.loop, &sigs[i]);
    uv_signal_start(&sigs[i], on_signal, signums[i]);
    uv_unref((uv_handle_t *)&sigs[i]);
  }
  lua_State *L = teia.L = luaL_newstate();
  if (!L) return fputs("teia: out of memory\n", stderr), 70;

  lua_pushcfunction(L, setup);
  lua_pushinteger(L, argc);
  lua_pushlightuserdata(L, argv);
  teia_call(L, 2);
  /* A uv_stop before uv_run would be consumed by one iteration; check explicitly. */
  if (!(teia.stopping && teia_live_procs() == 0)) uv_run(&teia.loop, UV_RUN_DEFAULT);
  if (!teia.stopping) {
    fputs("teia: the script is waiting for something that will never happen\n", stderr);
    teia.exit_code = 70;
  }
  fflush(stdout);
  teia_http_close();
  teia_serve_close();
  lua_close(L);
#ifndef _WIN32
  if (teia.restarting) return fflush(NULL), start_again(argv);
#endif
  return teia.exit_code;
}
