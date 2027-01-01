#ifndef TEIA_H
#define TEIA_H
#include <lua.h>
#include <lauxlib.h>
#include <lualib.h>
#include <uv.h>

/* Limits enforced by the core; Lua may tighten them, never loosen them. */
#define TEIA_MAX_PROCS 64
#define TEIA_MAX_DEPTH 3
#define TEIA_MAX_OUTPUT (64u * 1024 * 1024)
#define TEIA_KILL_GRACE_MS 2000
#define TEIA_DRAIN_MS 500
#define TEIA_MAX_CONNS 32
#define TEIA_MAX_REQUEST (256 * 1024)
#define TEIA_MAX_DISCARD (8u * 1024 * 1024)
#define TEIA_REQUEST_MS 10000
#define TEIA_STREAM_CHUNK (64u * 1024)
#define TEIA_STREAM_IDLE_MS 10000
#define TEIA_STREAM_MAX_MS 300000
#define TEIA_MAX_STREAMS 8
#define TEIA_MAX_STREAM (1024ull * 1024 * 1024)
#define TEIA_SANDBOX_CPU_S 20
#define TEIA_SANDBOX_MEM (512ul * 1024 * 1024)

typedef struct {
  uv_loop_t loop;
  lua_State *L;
  int depth;         /* how many teias are above this one */
  int stopping;      /* accepts no new processes; exits once all have finished */
  int exit_code;
  int restarting;    /* once stopped, starts again in the same process */
} teia_t;

extern teia_t teia;

/* Calls the function on top with nargs arguments. An error in a callback is a bug: exits. */
void teia_call(lua_State *L, int nargs);
void teia_stop(int exit_code);

int teia_process(lua_State *L);        /* core.process(opts) */
int teia_live_procs(void);
void teia_kill_all(int sig, const char *reason);
void teia_process_init(lua_State *L);

void teia_json_init(lua_State *L);     /* core.json_* */
void teia_db_init(lua_State *L);       /* core.db */
int teia_hrtime(lua_State *L);
void teia_preload(lua_State *L, lua_CFunction open_core); /* where require finds teia.* */
int teia_sandbox_main(void);           /* teia --sandbox */
void teia_push_runtime(lua_State *L);  /* core.runtime, in the table on top */

void teia_http_init(lua_State *L);     /* core.http */
void teia_http_close(void);
void teia_serve_init(lua_State *L);    /* core.serve */
void teia_serve_close(void);
void teia_fs_init(lua_State *L);       /* core.stat, scandir, realpath, mkdir, replace_file, stdin... */
int teia_fs_stdin_raw(int on);          /* apply raw VT mode before core.stdin starts reading */
void teia_hash_init(lua_State *L);     /* core.sha256 */
void teia_tty_init(lua_State *L);      /* core.tty_size, tty_raw, tty_info, on_resize */
void teia_tty_restore(void);
#ifdef _WIN32
extern int teia_vterm_ok;
#endif

static inline uint64_t teia_ms(lua_Number ms) {
  return !(ms > 0) ? 0 : ms >= 18446744073709551616.0 ? UINT64_MAX : (uint64_t)ms;
}
#endif
