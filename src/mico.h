#ifndef MICO_H
#define MICO_H
#include <lua.h>
#include <lauxlib.h>
#include <lualib.h>
#include <uv.h>

/* Limits enforced by the core; Lua may tighten them, never loosen them. */
#define MICO_MAX_PROCS 64
#define MICO_MAX_DEPTH 3
#define MICO_MAX_OUTPUT (64u * 1024 * 1024)
#define MICO_KILL_GRACE_MS 2000
#define MICO_DRAIN_MS 500
#define MICO_MAX_CONNS 32
#define MICO_MAX_REQUEST (256 * 1024)
#define MICO_REQUEST_MS 10000
#define MICO_SANDBOX_CPU_S 20
#define MICO_SANDBOX_MEM (512ul * 1024 * 1024)

typedef struct {
  uv_loop_t loop;
  lua_State *L;
  int depth;         /* how many micos are above this one */
  int stopping;      /* accepts no new processes; exits once all have finished */
  int exit_code;
} mico_t;

extern mico_t mico;

/* Calls the function on top with nargs arguments. An error in a callback is a bug: exits. */
void mico_call(lua_State *L, int nargs);
void mico_stop(int exit_code);

int mico_process(lua_State *L);        /* core.process(opts) */
int mico_live_procs(void);
void mico_kill_all(int sig, const char *reason);
void mico_process_init(lua_State *L);

void mico_json_init(lua_State *L);     /* core.json_* */
void mico_db_init(lua_State *L);       /* core.db */
int mico_hrtime(lua_State *L);
void mico_preload(lua_State *L, lua_CFunction open_core); /* embedded modules */
int mico_sandbox_main(void);           /* mico --sandbox */

void mico_http_init(lua_State *L);     /* core.http */
void mico_http_close(void);
void mico_serve_init(lua_State *L);    /* core.serve */
void mico_serve_close(void);
void mico_fs_init(lua_State *L);       /* core.stat, scandir, realpath, stdin... */
#endif
