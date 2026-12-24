/* Nucleo do mico: event loop + mecanismos. Toda a politica mora em runtime/ (Lua). */
#include "mico.h"
#include "embed.h"
#include <errno.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

mico_t mico;

static int traceback(lua_State *L) {
  if (lua_type(L, 1) != LUA_TSTRING) return 1;
  luaL_traceback(L, L, lua_tostring(L, 1), 1);
  return 1;
}

void mico_call(lua_State *L, int nargs) {
  int base = lua_gettop(L) - nargs;
  lua_pushcfunction(L, traceback);
  lua_insert(L, base);
  if (lua_pcall(L, nargs, 0, base)) {
    fprintf(stderr, "mico: erro interno: %s\n", lua_tostring(L, -1));
    lua_pop(L, 1);
    mico_stop(70);
  }
  lua_remove(L, base);
}

void mico_stop(int code) {
  if (!mico.stopping) {
    mico.stopping = 1;
    mico.exit_code = code;
    mico_kill_all(SIGTERM, "cancelled");
  }
  if (mico_live_procs() == 0) uv_stop(&mico.loop);
}

/* Primeiro sinal: encerra os workers com calma. Segundo: SIGKILL. */
static int interrupt_ref = LUA_NOREF;
static int l_on_interrupt(lua_State *L) { /* fn() devolve true se tratou o Ctrl-C */
  luaL_checktype(L, 1, LUA_TFUNCTION);
  lua_settop(L, 1);
  luaL_unref(L, LUA_REGISTRYINDEX, interrupt_ref);
  interrupt_ref = luaL_ref(L, LUA_REGISTRYINDEX);
  return 0;
}
static int interrupt_handled(void) {
  lua_State *L = mico.L;
  if (interrupt_ref == LUA_NOREF) return 0;
  lua_rawgeti(L, LUA_REGISTRYINDEX, interrupt_ref);
  int ok = lua_pcall(L, 0, 1, 0) == 0 && lua_toboolean(L, -1);
  lua_pop(L, 1);
  return ok;
}

static void on_signal(uv_signal_t *h, int sig) {
  if (sig == SIGINT && !mico.stopping && interrupt_handled()) return;
  if (mico.stopping) mico_kill_all(SIGKILL, "cancelled");
  else mico_stop(128 + sig);
}

typedef struct { uv_timer_t t; int ref; } timer_req;
static void on_timer_closed(uv_handle_t *h) { free(h->data); }
static void on_timer(uv_timer_t *t) {
  timer_req *r = t->data;
  lua_rawgeti(mico.L, LUA_REGISTRYINDEX, r->ref);
  luaL_unref(mico.L, LUA_REGISTRYINDEX, r->ref);
  uv_close((uv_handle_t *)t, on_timer_closed);
  if (mico.stopping) lua_pop(mico.L, 1); else mico_call(mico.L, 0);
}
static int l_timer(lua_State *L) { /* core.timer(ms, fn) */
  lua_Number ms = luaL_checknumber(L, 1);
  luaL_checktype(L, 2, LUA_TFUNCTION);
  timer_req *r = malloc(sizeof *r);
  if (!r) return luaL_error(L, "sem memoria");
  uv_timer_init(&mico.loop, &r->t);
  r->t.data = r;
  lua_settop(L, 2);
  r->ref = luaL_ref(L, LUA_REGISTRYINDEX);
  uv_timer_start(&r->t, on_timer, ms > 0 ? (uint64_t)ms : 0, 0);
  return 0;
}

static int l_stop(lua_State *L) { mico_stop((int)luaL_checkinteger(L, 1)); return 0; }
static int l_stopping(lua_State *L) { lua_pushboolean(L, mico.stopping); return 1; }
static int l_now(lua_State *L) {
  uv_timeval64_t t;
  uv_gettimeofday(&t);
  lua_pushnumber(L, (lua_Number)t.tv_sec * 1000.0 + t.tv_usec / 1000);
  return 1;
}
static int l_hrtime(lua_State *L) { lua_pushnumber(L, (lua_Number)uv_hrtime() / 1e6); return 1; }
static int l_pid(lua_State *L) { lua_pushinteger(L, uv_os_getpid()); return 1; }
static int l_alive(lua_State *L) {
  lua_pushboolean(L, uv_kill(luaL_checkint(L, 1), 0) != UV_ESRCH);
  return 1;
}
static int l_cwd(lua_State *L) {
  char buf[4096]; size_t n = sizeof buf;
  if (uv_cwd(buf, &n)) return luaL_error(L, "nao foi possivel ler o diretorio atual");
  lua_pushlstring(L, buf, n);
  return 1;
}
static int l_mkdir(lua_State *L) { /* cria os pais; so o dono acessa */
  char p[4096];
  size_t n;
  const char *s = luaL_checklstring(L, 1, &n);
  if (n >= sizeof p) return luaL_error(L, "caminho longo demais");
  memcpy(p, s, n + 1);
  for (char *c = p + 1;; c++) {
    if (*c != '/' && *c) continue;
    char old = *c;
    *c = 0;
    if (mkdir(p, 0700) && errno != EEXIST) {
      lua_pushnil(L);
      lua_pushfstring(L, "%s: %s", p, strerror(errno));
      return 2;
    }
    if (!(*c = old)) break;
  }
  lua_pushboolean(L, 1);
  return 1;
}

static const luaL_Reg core[] = {
  {"process", mico_process}, {"timer", l_timer}, {"stop", l_stop}, {"stopping", l_stopping}, {"now", l_now},
  {"hrtime", l_hrtime}, {"pid", l_pid}, {"alive", l_alive}, {"cwd", l_cwd},
  {"mkdir", l_mkdir}, {"on_interrupt", l_on_interrupt}, {NULL, NULL}};

static int open_core(lua_State *L) {
  lua_newtable(L);
  luaL_setfuncs(L, core, 0);
  mico_process_init(L);
  mico_json_init(L);
  mico_db_init(L);
  mico_http_init(L);
  mico_fs_init(L);
  lua_newtable(L); /* modulos embutidos, para descobrir providers e agentes */
  for (int i = 0; mico_embedded[i].mod; i++) {
    lua_pushstring(L, mico_embedded[i].mod);
    lua_rawseti(L, -2, i + 1);
  }
  lua_setfield(L, -2, "modules");
  lua_pushinteger(L, mico.depth); lua_setfield(L, -2, "depth");
  lua_pushliteral(L, MICO_VERSION); lua_setfield(L, -2, "version");
  return 1;
}

/* Modulo embutido, ou o equivalente em $MICO_RUNTIME durante o desenvolvimento. */
static int load_embedded(lua_State *L) {
  const mico_embed *e = lua_touserdata(L, lua_upvalueindex(1));
  const char *dir = getenv("MICO_RUNTIME");
  int rc;
  if (dir && *dir) {
    lua_pushfstring(L, "%s/%s", dir, e->path);
    rc = luaL_loadfile(L, lua_tostring(L, -1));
  } else {
    lua_pushfstring(L, "@mico:%s", e->path);
    rc = luaL_loadbuffer(L, (const char *)e->data, e->len, lua_tostring(L, -1));
  }
  if (rc) return lua_error(L);
  lua_pushstring(L, e->mod);
  lua_call(L, 1, 1);
  return 1;
}

static int setup(lua_State *L) {
  int argc = (int)lua_tointeger(L, 1);
  char **argv = lua_touserdata(L, 2);
  luaL_openlibs(L);
  lua_getglobal(L, "package");
  lua_getfield(L, -1, "preload");
  lua_pushcfunction(L, open_core);
  lua_setfield(L, -2, "mico.core");
  for (const mico_embed *e = mico_embedded; e->mod; e++) {
    lua_pushlightuserdata(L, (void *)e);
    lua_pushcclosure(L, load_embedded, 1);
    lua_setfield(L, -2, e->mod);
  }
  lua_getglobal(L, "require");
  lua_pushliteral(L, "mico.boot");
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
  static uv_signal_t sigs[3];
  static const int signums[] = {SIGINT, SIGTERM, SIGHUP};
  argv = uv_setup_args(argc, argv);
  signal(SIGPIPE, SIG_IGN);
  const char *d = getenv("MICO_DEPTH");
  mico.depth = d ? atoi(d) : 0;
  if (mico.depth < 0) mico.depth = 0;
  uv_loop_init(&mico.loop);
  for (int i = 0; i < 3; i++) {
    uv_signal_init(&mico.loop, &sigs[i]);
    uv_signal_start(&sigs[i], on_signal, signums[i]);
    uv_unref((uv_handle_t *)&sigs[i]);
  }
  lua_State *L = mico.L = luaL_newstate();
  if (!L) return fputs("mico: sem memoria\n", stderr), 70;

  lua_pushcfunction(L, setup);
  lua_pushinteger(L, argc);
  lua_pushlightuserdata(L, argv);
  mico_call(L, 2);
  /* uv_stop antes do uv_run seria consumido por uma iteracao; checa explicitamente. */
  if (!(mico.stopping && mico_live_procs() == 0)) uv_run(&mico.loop, UV_RUN_DEFAULT);
  if (!mico.stopping) {
    fputs("mico: o script ficou esperando algo que nunca vai acontecer\n", stderr);
    mico.exit_code = 70;
  }
  fflush(stdout);
  mico_http_close();
  lua_close(L);
  return mico.exit_code;
}
