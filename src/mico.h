#ifndef MICO_H
#define MICO_H
#include <lua.h>
#include <lauxlib.h>
#include <lualib.h>
#include <uv.h>

/* Limites aplicados pelo nucleo; o Lua pode apertar, nunca afrouxar. */
#define MICO_MAX_PROCS 64
#define MICO_MAX_DEPTH 3
#define MICO_MAX_OUTPUT (64u * 1024 * 1024)
#define MICO_KILL_GRACE_MS 2000
#define MICO_DRAIN_MS 500

typedef struct {
  uv_loop_t loop;
  lua_State *L;
  int depth;         /* quantos micos existem acima deste */
  int stopping;      /* nao aceita processos novos; sai quando todos terminarem */
  int exit_code;
} mico_t;

extern mico_t mico;

/* Chama a funcao no topo com nargs argumentos. Erro em callback e bug: encerra. */
void mico_call(lua_State *L, int nargs);
void mico_stop(int exit_code);

int mico_process(lua_State *L);        /* core.process(opts) */
int mico_live_procs(void);
void mico_kill_all(int sig, const char *reason);
void mico_process_init(lua_State *L);

void mico_json_init(lua_State *L);     /* core.json_* */
void mico_db_init(lua_State *L);       /* core.db */
void mico_http_init(lua_State *L);     /* core.http */
void mico_http_close(void);
void mico_fs_init(lua_State *L);       /* core.stat, scandir, realpath, stdin... */
#endif
