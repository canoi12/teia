/* A loopback-only request/response server: one request per connection. */
#include "teia.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

typedef struct conn conn;
struct conn {
  uv_tcp_t tcp;
  uv_timer_t timer; /* whole exchange: a slow client cannot hold a slot */
  uv_write_t wr;
  conn *prev, *next;
  char *out;
  size_t len;
  int nhandles, closing;
  char in[TEIA_MAX_REQUEST];
};

static uv_tcp_t server;
static int serving, waiting, nconns, handler_ref = LUA_NOREF;
static conn *conns;

static void on_connection(uv_stream_t *s, int status);

static void on_close(uv_handle_t *h) {
  conn *c = h->data;
  if (--c->nhandles) return;
  if (c->prev) c->prev->next = c->next; else conns = c->next;
  if (c->next) c->next->prev = c->prev;
  nconns--;
  free(c->out);
  free(c);
  if (waiting && serving) {
    waiting = 0;
    on_connection((uv_stream_t *)&server, 0);
  }
}
static void drop(conn *c) {
  if (c->closing) return;
  c->closing = 1;
  uv_close((uv_handle_t *)&c->tcp, on_close);
  uv_close((uv_handle_t *)&c->timer, on_close);
}
static void on_timeout(uv_timer_t *t) { drop(t->data); }
static void on_written(uv_write_t *w, int status) { drop(w->data); }

static void alloc(uv_handle_t *h, size_t n, uv_buf_t *b) {
  conn *c = h->data;
  *b = uv_buf_init(c->in + c->len, (unsigned)(sizeof c->in - c->len));
}

/* handler(bytes so far) returns the response, or nil while the request is incomplete. */
static void on_read(uv_stream_t *s, ssize_t n, const uv_buf_t *b) {
  conn *c = s->data;
  lua_State *L = teia.L;
  if (n == 0) return;
  if (n < 0 || teia.stopping) { drop(c); return; }
  c->len += (size_t)n;
  lua_rawgeti(L, LUA_REGISTRYINDEX, handler_ref);
  lua_pushlstring(L, c->in, c->len);
  if (lua_pcall(L, 1, 1, 0)) {
    fprintf(stderr, "teia: internal error: %s\n", lua_tostring(L, -1));
    lua_pop(L, 1);
    drop(c);
    teia_stop(70);
    return;
  }
  size_t len;
  const char *res = lua_type(L, -1) == LUA_TSTRING ? lua_tolstring(L, -1, &len) : NULL;
  if (res && (c->out = malloc(len ? len : 1))) {
    memcpy(c->out, res, len);
    uv_buf_t out = uv_buf_init(c->out, (unsigned)len);
    uv_read_stop(s);
    c->wr.data = c;
    if (uv_write(&c->wr, s, &out, 1, on_written)) drop(c);
  } else if (res || c->len == sizeof c->in) {
    drop(c);
  }
  lua_pop(L, 1);
}

static void on_connection(uv_stream_t *s, int status) {
  if (status < 0) return;
  /* When full, the next one waits: libuv stops listening until it is taken. A proxy opens many at once. */
  conn *c = nconns < TEIA_MAX_CONNS ? calloc(1, sizeof *c) : NULL;
  if (!c) {
    waiting = 1;
    return;
  }
  uv_tcp_init(&teia.loop, &c->tcp);
  uv_timer_init(&teia.loop, &c->timer);
  c->tcp.data = c->timer.data = c;
  c->nhandles = 2;
  c->next = conns;
  if (conns) conns->prev = c;
  conns = c;
  nconns++;
  if (uv_accept(s, (uv_stream_t *)&c->tcp)) {
    drop(c);
    return;
  }
  uv_timer_start(&c->timer, on_timeout, TEIA_REQUEST_MS, 0);
  uv_read_start((uv_stream_t *)&c->tcp, alloc, on_read);
}

/* core.serve(port, handler) -> port, or nil and a message. The address is not configurable. */
static int l_serve(lua_State *L) {
  int port = luaL_checkint(L, 1);
  luaL_checktype(L, 2, LUA_TFUNCTION);
  if (port < 0 || port > 65535) return luaL_error(L, "invalid port");
  if (serving) return luaL_error(L, "already serving");
  if (uv_is_closing((uv_handle_t *)&server)) {
    lua_pushnil(L);
    lua_pushliteral(L, "server is closing");
    return 2;
  }
  struct sockaddr_in addr;
  struct sockaddr_storage got;
  int size = sizeof got;
  uv_ip4_addr("127.0.0.1", port, &addr);
  uv_tcp_init(&teia.loop, &server);
  int rc = uv_tcp_bind(&server, (const struct sockaddr *)&addr, 0);
  if (!rc) rc = uv_listen((uv_stream_t *)&server, 128, on_connection);
  if (!rc) rc = uv_tcp_getsockname(&server, (struct sockaddr *)&got, &size);
  if (rc) {
    uv_close((uv_handle_t *)&server, NULL);
    lua_pushnil(L);
    lua_pushstring(L, uv_strerror(rc));
    return 2;
  }
  serving = 1;
  lua_settop(L, 2);
  handler_ref = luaL_ref(L, LUA_REGISTRYINDEX);
  lua_pushinteger(L, ntohs(((struct sockaddr_in *)&got)->sin_port));
  return 1;
}

void teia_serve_close(void) {
  for (conn *c = conns; c; c = c->next) drop(c);
  if (serving) uv_close((uv_handle_t *)&server, NULL);
  serving = 0;
  uv_run(&teia.loop, UV_RUN_NOWAIT);
}

void teia_serve_init(lua_State *L) {
  lua_pushcfunction(L, l_serve);
  lua_setfield(L, -2, "serve");
  lua_pushinteger(L, TEIA_MAX_REQUEST);
  lua_setfield(L, -2, "max_request");
}
