/* Child processes: own group, timeouts, output limit and guaranteed termination. */
#include "teia.h"
#ifdef _WIN32
#include <windows.h>
#ifndef SIGKILL
#define SIGKILL 9
#endif
#endif
#include <signal.h>
#include <stdlib.h>
#include <string.h>

#define PROC_MT "teia.process"

typedef struct proc proc;
struct proc {
  uv_process_t h;
  uv_pipe_t in, out, err;
  uv_timer_t timer; /* total time -> SIGKILL -> pipe drain */
  uv_timer_t idle;
  uv_write_t wr;
  char *input;
  proc *prev, *next;
  int nhandles, spawned, exited, out_open, err_open, done, has_in;
  int64_t code;
  int sig;
  const char *reason; /* why teia stopped the process, or NULL */
  uint64_t idle_ms;
  size_t bytes, max_bytes;
  int ref_out, ref_err, ref_exit, ref_ud;
#ifdef _WIN32
  HANDLE job;
#endif
};
typedef struct { proc *p; } proc_ud;

static proc *procs;
static int nprocs;

int teia_live_procs(void) { return nprocs; }

static void kill_group(proc *p, int sig) {
  if (!p->spawned) return;
#ifdef _WIN32
  if (p->job) TerminateJobObject(p->job, 1);
  else uv_process_kill(&p->h, sig);
#else
  uv_kill(-p->h.pid, sig);
#endif
}

static void on_close(uv_handle_t *h) {
  proc *p = h->data;
  if (--p->nhandles) return;
#ifdef _WIN32
  if (p->job) { CloseHandle(p->job); p->job = NULL; }
#endif
  free(p->input);
  free(p);
}
static void close_h(void *h) {
  if (!uv_is_closing(h)) uv_close(h, on_close);
}
static void close_all(proc *p) {
  close_h(&p->h); close_h(&p->in); close_h(&p->out);
  close_h(&p->err); close_h(&p->timer); close_h(&p->idle);
}

static void finish(proc *p) {
  if (p->done || !p->exited || p->out_open || p->err_open) return;
  p->done = 1;
  lua_State *L = teia.L;
  lua_rawgeti(L, LUA_REGISTRYINDEX, p->ref_ud);
  ((proc_ud *)lua_touserdata(L, -1))->p = NULL;
  lua_pop(L, 1);
  if (p->prev) p->prev->next = p->next; else procs = p->next;
  if (p->next) p->next->prev = p->prev;

  lua_rawgeti(L, LUA_REGISTRYINDEX, p->ref_exit);
  lua_pushnumber(L, (lua_Number)p->code);
  lua_pushinteger(L, p->sig);
  if (p->reason) lua_pushstring(L, p->reason); else lua_pushnil(L);
  luaL_unref(L, LUA_REGISTRYINDEX, p->ref_out);
  luaL_unref(L, LUA_REGISTRYINDEX, p->ref_err);
  luaL_unref(L, LUA_REGISTRYINDEX, p->ref_exit);
  luaL_unref(L, LUA_REGISTRYINDEX, p->ref_ud);
  close_all(p);
  nprocs--;
  teia_call(L, 3);
  if (teia.stopping && nprocs == 0) uv_stop(&teia.loop);
}

static void on_kill_grace(uv_timer_t *t) { kill_group(t->data, SIGKILL); }

static void terminate(proc *p, int sig, const char *reason) {
  if (p->exited) return;
  if (!p->reason) p->reason = reason;
  uv_timer_stop(&p->idle);
  kill_group(p, sig);
  uv_timer_start(&p->timer, on_kill_grace, TEIA_KILL_GRACE_MS, 0);
}

void teia_kill_all(int sig, const char *reason) {
  for (proc *p = procs; p; p = p->next) terminate(p, sig, reason);
}

static void on_timeout(uv_timer_t *t) { terminate(t->data, SIGTERM, "timeout"); }
static void on_idle(uv_timer_t *t) { terminate(t->data, SIGTERM, "idle_timeout"); }

static void end_stream(proc *p, uv_stream_t *s) {
  int *open = s == (uv_stream_t *)&p->out ? &p->out_open : &p->err_open;
  if (!*open) return;
  *open = 0;
  uv_read_stop(s);
}

/* A grandchild may inherit the pipe and never close it: after exit, wait only briefly. */
static void on_drain(uv_timer_t *t) {
  proc *p = t->data;
  end_stream(p, (uv_stream_t *)&p->out);
  end_stream(p, (uv_stream_t *)&p->err);
  finish(p);
}

static void on_exit_cb(uv_process_t *h, int64_t code, int sig) {
  proc *p = h->data;
  p->exited = 1;
  p->code = code;
  p->sig = sig;
  uv_timer_stop(&p->idle);
  uv_timer_stop(&p->timer);
  if (p->reason) kill_group(p, SIGKILL); /* leftovers of the group we stopped */
#ifdef _WIN32
  if (p->job) { CloseHandle(p->job); p->job = NULL; }
#endif
  uv_timer_start(&p->timer, on_drain, TEIA_DRAIN_MS, 0);
  finish(p);
}

static void on_alloc(uv_handle_t *h, size_t n, uv_buf_t *b) {
  static char buf[65536]; /* consumed inside the read callback itself */
  *b = uv_buf_init(buf, sizeof buf);
}

static void on_read(uv_stream_t *s, ssize_t n, const uv_buf_t *b) {
  proc *p = s->data;
  if (n == 0) return;
  if (n < 0) {
    end_stream(p, s);
    finish(p);
    return;
  }
  if (p->idle_ms && !p->reason && !p->exited)
    uv_timer_start(&p->idle, on_idle, p->idle_ms, 0);
  if (p->bytes + (size_t)n > p->max_bytes) {
    terminate(p, SIGTERM, "output_limit");
    return; /* drop the excess, but keep draining the pipe */
  }
  p->bytes += (size_t)n;
  int ref = s == (uv_stream_t *)&p->out ? p->ref_out : p->ref_err;
  if (ref == LUA_NOREF) return;
  lua_rawgeti(teia.L, LUA_REGISTRYINDEX, ref);
  lua_pushlstring(teia.L, b->base, (size_t)n);
  teia_call(teia.L, 1);
}

/* Input that stays open (opts.stdin = true): h:write(s). */
typedef struct { uv_write_t w; char data[]; } wreq;
static int fail(lua_State *L, const char *msg) {
  lua_pushnil(L);
  lua_pushstring(L, msg);
  return 2;
}
static void on_wrote(uv_write_t *w, int status) { free(w->data); }
static int l_write(lua_State *L) {
  proc_ud *ud = luaL_checkudata(L, 1, PROC_MT);
  size_t n;
  const char *s = luaL_checklstring(L, 2, &n);
  proc *p = ud->p;
  if (!p || !p->has_in) return fail(L, "stdin is closed");
  int ok = !p->exited && !uv_is_closing((uv_handle_t *)&p->in)
    && uv_stream_get_write_queue_size((uv_stream_t *)&p->in) + n <= TEIA_MAX_OUTPUT;
  wreq *r = ok ? malloc(sizeof *r + n) : NULL;
  if (r) {
    memcpy(r->data, s, n);
    r->w.data = r;
    uv_buf_t b = uv_buf_init(r->data, (unsigned)n);
    if (uv_write(&r->w, (uv_stream_t *)&p->in, &b, 1, on_wrote)) { free(r); r = NULL; }
  }
  lua_pushboolean(L, r != NULL);
  return 1;
}

/* h:close_stdin(): end of input for the child. Whatever was not written yet is dropped. */
static int l_close_stdin(lua_State *L) {
  proc_ud *ud = luaL_checkudata(L, 1, PROC_MT);
  if (ud->p && ud->p->has_in) close_h(&ud->p->in);
  return 0;
}

static void on_written(uv_write_t *w, int status) {
  proc *p = w->data;
  close_h(&p->in);
}

static int opt_fn(lua_State *L, const char *k) {
  lua_getfield(L, 1, k);
  if (lua_isnil(L, -1)) { lua_pop(L, 1); return LUA_NOREF; }
  luaL_checktype(L, -1, LUA_TFUNCTION);
  return luaL_ref(L, LUA_REGISTRYINDEX);
}
static lua_Number opt_num(lua_State *L, const char *k) {
  lua_getfield(L, 1, k);
  lua_Number v = lua_tonumber(L, -1);
  lua_pop(L, 1);
  return v > 0 ? v : 0;
}

#ifdef _WIN32
static void push_lower(lua_State *L, const char *s, size_t len) {
  luaL_Buffer b;
  luaL_buffinit(L, &b);
  for (size_t i = 0; i < len; i++) {
    unsigned char ch = (unsigned char)s[i];
    luaL_addchar(&b, (ch >= 'A' && ch <= 'Z') ? (char)(ch + ('a' - 'A')) : (char)ch);
  }
  luaL_pushresult(&b);
}

/* Removes any existing entry matching key case-insensitively and records key as canonical. */
static void env_set(lua_State *L, int env_idx, int canon_idx, int key_idx, const char *val) {
  size_t len;
  const char *k = lua_tolstring(L, key_idx, &len);
  push_lower(L, k, len);
  lua_pushvalue(L, -1);
  lua_rawget(L, canon_idx);
  if (!lua_isnil(L, -1)) {
    lua_pushnil(L);
    lua_rawset(L, env_idx);
  } else {
    lua_pop(L, 1);
  }
  if (val) {
    lua_pushvalue(L, key_idx);
    lua_pushvalue(L, -1);
    lua_pushstring(L, val);
    lua_rawset(L, env_idx);
    lua_rawset(L, canon_idx);
  } else {
    lua_pushnil(L);
    lua_rawset(L, canon_idx);
  }
}
#endif

/* Inherited environment + opts.env (false removes) + TEIA_DEPTH. Anchored on the Lua stack. */
static char **build_env(lua_State *L) {
  uv_env_item_t *items;
  int n;
  lua_getfield(L, 1, "clean_env"); /* opts.env only: no inherited keys */
  int clean = lua_toboolean(L, -1);
  lua_pop(L, 1);
  lua_newtable(L);
  int env_idx = lua_gettop(L);
#ifdef _WIN32
  lua_newtable(L);
  int canon_idx = lua_gettop(L);
#endif
  if (!clean && uv_os_environ(&items, &n) == 0) {
    for (int i = 0; i < n; i++) {
#ifdef _WIN32
      lua_pushstring(L, items[i].name);
      env_set(L, env_idx, canon_idx, lua_gettop(L), items[i].value);
      lua_pop(L, 1);
#else
      lua_pushstring(L, items[i].value);
      lua_setfield(L, env_idx, items[i].name);
#endif
    }
    uv_os_free_environ(items, n);
  }
  lua_getfield(L, 1, "env");
  if (lua_istable(L, -1)) {
    int opt_idx = lua_gettop(L);
    for (lua_pushnil(L); lua_next(L, opt_idx); lua_pop(L, 1)) {
      if (lua_type(L, -2) != LUA_TSTRING) continue;
#ifdef _WIN32
      const char *val = lua_toboolean(L, -1) ? lua_tostring(L, -1) : NULL;
      env_set(L, env_idx, canon_idx, opt_idx + 1, val);
#else
      lua_pushvalue(L, -2);
      if (lua_toboolean(L, -2)) lua_pushstring(L, lua_tostring(L, -2)); else lua_pushnil(L);
      lua_settable(L, env_idx);
#endif
    }
  }
  lua_pop(L, 1);
#ifdef _WIN32
  const char *depth = lua_pushfstring(L, "%d", teia.depth + 1);
  lua_pushliteral(L, "TEIA_DEPTH");
  env_set(L, env_idx, canon_idx, lua_gettop(L), depth);
  lua_pop(L, 2); /* "TEIA_DEPTH", depth */
  lua_remove(L, canon_idx);
#else
  lua_pushfstring(L, "%d", teia.depth + 1);
  lua_setfield(L, env_idx, "TEIA_DEPTH");
#endif
  n = 0;
  for (lua_pushnil(L); lua_next(L, -2); lua_pop(L, 1)) n++;
  char **env = lua_newuserdata(L, sizeof(char *) * (size_t)(n + 1));
  lua_newtable(L); /* anchors the "K=V" strings */
  int i = 0;
  for (lua_pushnil(L); lua_next(L, -4); lua_pop(L, 1)) {
    lua_pushfstring(L, "%s=%s", lua_tostring(L, -2), lua_tostring(L, -1));
    env[i] = (char *)lua_tostring(L, -1);
    lua_rawseti(L, -4, ++i);
  }
  env[i] = NULL;
  return env;
}

int teia_process(lua_State *L) {
  luaL_checktype(L, 1, LUA_TTABLE);
  lua_settop(L, 1);
  luaL_checkstack(L, 20, NULL);
  if (teia.stopping) return fail(L, "teia is shutting down");
  if (teia.depth >= TEIA_MAX_DEPTH) return fail(L, "maximum delegation depth reached");
  if (nprocs >= TEIA_MAX_PROCS) return fail(L, "concurrent process limit reached");

  lua_getfield(L, 1, "argv");
  luaL_argcheck(L, lua_istable(L, -1), 1, "argv must be a list");
  int argc = (int)lua_objlen(L, -1);
  luaL_argcheck(L, argc > 0, 1, "argv is empty");
  char **argv = lua_newuserdata(L, sizeof(char *) * (size_t)(argc + 1));
  for (int i = 0; i < argc; i++) {
    lua_rawgeti(L, 2, i + 1);
    luaL_argcheck(L, lua_type(L, -1) == LUA_TSTRING, 1, "argv must contain only strings");
    argv[i] = (char *)lua_tostring(L, -1); /* anchored by the argv table */
    lua_pop(L, 1);
  }
  argv[argc] = NULL;

  lua_getfield(L, 1, "cwd");
  const char *cwd = lua_tostring(L, -1);
  if (cwd) {
    uv_fs_t st;
    int rc = uv_fs_stat(NULL, &st, cwd, NULL);
    int isdir = rc == 0 && (st.statbuf.st_mode & S_IFMT) == S_IFDIR;
    uv_fs_req_cleanup(&st);
    if (!isdir) {
      lua_pushnil(L);
      lua_pushfstring(L, "cwd does not exist or is not a directory: %s", cwd);
      return 2;
    }
  }
  lua_getfield(L, 1, "on_exit");
  luaL_checktype(L, -1, LUA_TFUNCTION);
  for (const char *const *k = (const char *const[]){"on_stdout", "on_stderr", NULL}; *k; k++) {
    lua_getfield(L, 1, *k);
    if (!lua_isnil(L, -1)) luaL_checktype(L, -1, LUA_TFUNCTION);
    lua_pop(L, 1);
  }
  size_t inlen = 0;
  lua_getfield(L, 1, "stdin");
  const char *input = lua_tolstring(L, -1, &inlen);
  int keep_in = lua_isboolean(L, -1) && lua_toboolean(L, -1);
  char **env = build_env(L);

  proc *p = calloc(1, sizeof *p);
  if (!p) return fail(L, "out of memory");
  if (input) {
    p->input = malloc(inlen ? inlen : 1);
    if (!p->input) { free(p); return fail(L, "out of memory"); }
    memcpy(p->input, input, inlen);
  }
  uv_pipe_init(&teia.loop, &p->in, 0);
  uv_pipe_init(&teia.loop, &p->out, 0);
  uv_pipe_init(&teia.loop, &p->err, 0);
  uv_timer_init(&teia.loop, &p->timer);
  uv_timer_init(&teia.loop, &p->idle);
  p->h.data = p->in.data = p->out.data = p->err.data = p->timer.data = p->idle.data = p->wr.data = p;
  p->nhandles = 6;

  uv_stdio_container_t io[3];
  io[0].flags = input || keep_in ? UV_CREATE_PIPE | UV_READABLE_PIPE : UV_IGNORE;
  io[0].data.stream = (uv_stream_t *)&p->in;
  io[1].flags = io[2].flags = UV_CREATE_PIPE | UV_WRITABLE_PIPE;
  io[1].data.stream = (uv_stream_t *)&p->out;
  io[2].data.stream = (uv_stream_t *)&p->err;
  uv_process_options_t o = {0};
  o.file = argv[0];
  o.args = argv;
  o.env = env;
  o.cwd = cwd;
  o.stdio = io;
  o.stdio_count = 3;
  o.exit_cb = on_exit_cb;
#ifdef _WIN32
  /* DETACHED_PROCESS makes cmd.exe drop the output of its own children: a hidden console keeps the pipes.
     The tree is stopped with the job object below, not with the process group. */
  o.flags = UV_PROCESS_WINDOWS_HIDE_CONSOLE;
#else
  o.flags = UV_PROCESS_DETACHED; /* setsid: lets us stop the whole tree */
#endif
  int rc = uv_spawn(&teia.loop, &p->h, &o);
  if (rc) {
    close_all(p);
    lua_pushnil(L);
    lua_pushfstring(L, "cannot run %s: %s", argv[0], uv_strerror(rc));
    return 2;
  }
  p->spawned = p->out_open = p->err_open = 1;
#ifdef _WIN32
  p->job = CreateJobObjectA(NULL, NULL);
  if (p->job) {
    JOBOBJECT_EXTENDED_LIMIT_INFORMATION jeli = {0};
    jeli.BasicLimitInformation.LimitFlags = JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE;
    SetInformationJobObject(p->job, JobObjectExtendedLimitInformation, &jeli, sizeof jeli);
    HANDLE hp = OpenProcess(PROCESS_SET_QUOTA | PROCESS_TERMINATE, FALSE, (DWORD)p->h.pid);
    if (hp) {
      AssignProcessToJobObject(p->job, hp);
      CloseHandle(hp);
    }
  }
#endif
  p->has_in = input != NULL || keep_in;
  p->next = procs;
  if (procs) procs->prev = p;
  procs = p;
  nprocs++;

  p->ref_out = opt_fn(L, "on_stdout");
  p->ref_err = opt_fn(L, "on_stderr");
  p->ref_exit = opt_fn(L, "on_exit");
  lua_Number max = opt_num(L, "max_output");
  p->max_bytes = max > 0 && max < TEIA_MAX_OUTPUT ? (size_t)max : TEIA_MAX_OUTPUT;
  uint64_t timeout = teia_ms(opt_num(L, "timeout_ms"));
  p->idle_ms = teia_ms(opt_num(L, "idle_ms"));
  if (timeout) uv_timer_start(&p->timer, on_timeout, timeout, 0);
  if (p->idle_ms) uv_timer_start(&p->idle, on_idle, p->idle_ms, 0);
  uv_read_start((uv_stream_t *)&p->out, on_alloc, on_read);
  uv_read_start((uv_stream_t *)&p->err, on_alloc, on_read);
  if (input) {
    uv_buf_t b = uv_buf_init(p->input, (unsigned)inlen);
    if (uv_write(&p->wr, (uv_stream_t *)&p->in, &b, 1, on_written)) close_h(&p->in);
  }

  proc_ud *ud = lua_newuserdata(L, sizeof *ud);
  ud->p = p;
  luaL_getmetatable(L, PROC_MT);
  lua_setmetatable(L, -2);
  lua_pushvalue(L, -1);
  p->ref_ud = luaL_ref(L, LUA_REGISTRYINDEX);
  return 1;
}

static int l_kill(lua_State *L) {
  proc_ud *ud = luaL_checkudata(L, 1, PROC_MT);
  /* literals: p->reason must outlive the Lua string */
  if (ud->p) terminate(ud->p, SIGTERM, "cancelled");
  lua_pushboolean(L, ud->p != NULL);
  return 1;
}
static int l_pid(lua_State *L) {
  proc_ud *ud = luaL_checkudata(L, 1, PROC_MT);
  if (!ud->p) return 0;
  lua_pushinteger(L, ud->p->h.pid);
  return 1;
}

void teia_process_init(lua_State *L) {
  luaL_newmetatable(L, PROC_MT);
  lua_pushvalue(L, -1);
  lua_setfield(L, -2, "__index");
  lua_pushcfunction(L, l_kill); lua_setfield(L, -2, "kill");
  lua_pushcfunction(L, l_pid); lua_setfield(L, -2, "pid");
  lua_pushcfunction(L, l_write); lua_setfield(L, -2, "write");
  lua_pushcfunction(L, l_close_stdin); lua_setfield(L, -2, "close_stdin");
  lua_pop(L, 1);
}
