/* A request/response server: one request per connection. It listens on loopback and, only when asked,
   on one address of a private network, always with TLS. */
#include "teia.h"
#include "tls.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

typedef struct conn conn;
typedef struct {
  uv_tcp_t tcp;
  tls_server *tls; /* NULL on loopback */
  int serving, closing, nconns, nstreams, handler_ref; /* each has its own slots: the network cannot take those of loopback */
  int waiting; /* connections libuv told of and nobody took: it does not tell again. One at most on Unix, up to 32 on Windows */
  conn *conns;
} listener;
struct conn {
  listener *on;
  uv_tcp_t tcp;
  uv_timer_t timer; /* whole exchange: a slow client cannot hold a slot */
  tls_conn *tls;
  conn *prev, *next;
  size_t len, discarded;
  int nhandles, closing;
  int discarding, written, ended; /* answered before the request arrived whole: see on_discard */
  uv_shutdown_t shutdown;
  char in[TEIA_MAX_REQUEST];
  /* A file body streamed in chunks: nothing is read ahead, so a slot costs ~TEIA_STREAM_CHUNK. An fs
     request may still be on the libuv threadpool when the connection drops, so the memory waits for it. */
  int pending_fs, handles_closed, stream_counted, streaming, stream_fd_open;
  uv_file stream_fd;
  uv_fs_t fs;
  char *stream_head, *stream_path, *chunk;
  size_t stream_head_len;
  uint64_t stream_off, stream_len, stream_size, stream_read, stream_left, stream_started;
  int stream_has_size;
};
typedef struct {
  uv_write_t req;
  conn *c;
  int last;
  char *data;
} out_write;

static void on_stream_open(uv_fs_t *req);
static void on_stream_stat(uv_fs_t *req);
static void on_stream_read(uv_fs_t *req);
static void send_answer(conn *c, const char *res, size_t len);
static void start_stream(conn *c, lua_State *L);
static void free_conn(conn *c);

static listener loopback, lan;

static void on_connection(uv_stream_t *s, int status);

static void release_stream(conn *c) {
  if (c->stream_counted) {
    c->stream_counted = 0;
    if (c->on->nstreams > 0) c->on->nstreams--;
  }
}
static void free_conn(conn *c) {
  if (c->stream_fd_open) {
    uv_fs_t q;
    if (uv_fs_close(NULL, &q, c->stream_fd, NULL) == 0) uv_fs_req_cleanup(&q);
    c->stream_fd_open = 0;
  }
  free(c->stream_head);
  free(c->stream_path);
  free(c->chunk);
  tls_conn_free(c->tls);
  free(c);
}
static void maybe_free(conn *c) {
  if (c->handles_closed && c->pending_fs == 0) free_conn(c);
}
static void on_close(uv_handle_t *h) {
  conn *c = h->data;
  if (--c->nhandles) return;
  listener *l = c->on;
  if (c->prev) c->prev->next = c->next; else l->conns = c->next;
  if (c->next) c->next->prev = c->prev;
  l->nconns--;
  c->handles_closed = 1;
  if (!c->pending_fs) free_conn(c); /* an fs callback on the threadpool keeps it alive otherwise */
  if (l->waiting && l->serving) {
    l->waiting--;
    on_connection((uv_stream_t *)&l->tcp, 0);
  }
}
static void drop(conn *c) {
  if (c->closing) return;
  c->closing = 1;
  release_stream(c);
  uv_close((uv_handle_t *)&c->tcp, on_close);
  uv_close((uv_handle_t *)&c->timer, on_close);
}
static void on_timeout(uv_timer_t *t) { drop(t->data); }
static void on_shutdown(uv_shutdown_t *r, int status) {
  if (status < 0) drop(r->data); /* nothing to do when it is closing already */
}
static void stream_written(conn *c, int status, int last);

static void on_written(uv_write_t *w, int status) {
  out_write *o = w->data;
  conn *c = o->c;
  int last = o->last;
  free(o->data);
  free(o);
  if (c->streaming) { stream_written(c, status, last); return; }
  if (status < 0 || (last && (!c->discarding || c->ended))) drop(c);
  else if (last) {
    c->written = 1;
    c->shutdown.data = c;
    if (uv_shutdown(&c->shutdown, (uv_stream_t *)&c->tcp, on_shutdown)) drop(c);
  }
}

/* Takes data, malloc'ed. The connection closes after the last one. */
static void write_out(conn *c, char *data, size_t len, int last) {
  out_write *o = malloc(sizeof *o);
  if (!o) { free(data); drop(c); return; }
  o->req.data = o;
  o->c = c;
  o->last = last;
  o->data = data;
  uv_buf_t buf = uv_buf_init(data, (unsigned)len);
  if (uv_write(&o->req, (uv_stream_t *)&c->tcp, &buf, 1, on_written)) {
    free(data);
    free(o);
    drop(c);
  }
}
static void flush_tls(conn *c, int last) {
  size_t len;
  char *data = tls_take(c->tls, &len);
  if (data) write_out(c, data, len, last);
  else if (last) drop(c);
}

/* Answers a stream that cannot be honoured with a small body of its own, before any header was sent. */
static const char STREAM_BAD[] =
  "HTTP/1.1 500 Internal Server Error\r\nContent-Type: text/plain; charset=utf-8\r\n"
  "Content-Length: 15\r\nConnection: close\r\n\r\ninvalid stream\n";
static const char STREAM_BUSY[] =
  "HTTP/1.1 503 Service Unavailable\r\nRetry-After: 1\r\nContent-Type: text/plain; charset=utf-8\r\n"
  "Content-Length: 5\r\nConnection: close\r\n\r\nbusy\n";
static const char STREAM_404[] =
  "HTTP/1.1 404 Not Found\r\nContent-Type: text/plain; charset=utf-8\r\n"
  "Content-Length: 10\r\nConnection: close\r\n\r\nnot found\n";
static const char STREAM_500[] =
  "HTTP/1.1 500 Internal Server Error\r\nContent-Type: text/plain; charset=utf-8\r\n"
  "Content-Length: 21\r\nConnection: close\r\n\r\ncannot read the file\n";

/* The whole answer: a string, encrypted or not. The connection closes after it. */
static void send_answer(conn *c, const char *res, size_t len) {
  if (c->closing) return;
  if (c->tls) {
    if (tls_send(c->tls, res, len)) drop(c);
    else flush_tls(c, 1);
  } else {
    char *out = malloc(len ? len : 1);
    if (out) {
      memcpy(out, res, len);
      write_out(c, out, len, 1);
    } else drop(c);
  }
}
static void stream_fail(conn *c, const char *res) {
  release_stream(c);
  send_answer(c, res, strlen(res));
}
static void close_stream_fd(conn *c) {
  if (c->stream_fd_open) {
    uv_fs_t q;
    if (uv_fs_close(NULL, &q, c->stream_fd, NULL) == 0) uv_fs_req_cleanup(&q);
    c->stream_fd_open = 0;
  }
}

/* One piece of the body. data is malloc'ed and passes to the network (or is freed here for TLS). */
static void stream_send(conn *c, char *data, size_t len, int last) {
  if (c->closing) { free(data); return; }
  if (c->tls) {
    int bad = tls_write(c->tls, data, len);
    free(data);
    if (bad || (last && tls_finish(c->tls))) { drop(c); return; }
    flush_tls(c, last);
  } else {
    write_out(c, data, len, last);
  }
}
/* One chunk, when the last write completed: nothing is read ahead, so a slow client slows itself. */
static void stream_next(conn *c) {
  if (c->closing || teia.stopping) return;
  if (uv_now(&teia.loop) - c->stream_started > TEIA_STREAM_MAX_MS) { drop(c); return; }
  size_t want = c->stream_left < TEIA_STREAM_CHUNK ? (size_t)c->stream_left : TEIA_STREAM_CHUNK;
  char *buf = malloc(want ? want : 1);
  if (!buf) { drop(c); return; }
  c->chunk = buf;
  uv_buf_t b = uv_buf_init(buf, (unsigned)want);
  c->pending_fs++;
  if (uv_fs_read(&teia.loop, &c->fs, c->stream_fd, &b, 1, (int64_t)c->stream_read, on_stream_read) < 0) {
    c->pending_fs--;
    c->chunk = NULL;
    free(buf);
    drop(c);
  }
}
static void stream_written(conn *c, int status, int last) {
  if (c->closing) return;
  if (status < 0) { drop(c); return; } /* a viewer that aborts its first GET is normal here */
  uv_timer_start(&c->timer, on_timeout, TEIA_STREAM_IDLE_MS, 0);
  if (last) { drop(c); return; }
  stream_next(c);
}

/* A non-negative whole number within [0, limit]. */
static int whole_number(lua_State *L, int idx, uint64_t limit, uint64_t *out) {
  if (lua_type(L, idx) != LUA_TNUMBER) return 0;
  lua_Number n = lua_tonumber(L, idx);
  if (!(n >= 0) || n > (lua_Number)limit) return 0;
  uint64_t v = (uint64_t)n;
  if ((lua_Number)v != n) return 0;
  *out = v;
  return 1;
}

/* The handler returned { head, path, offset, length, size? }: check it here, then open the file without
   following a link and stat it before promising a Content-Length. */
static void start_stream(conn *c, lua_State *L) {
  int t = lua_gettop(L) - 1; /* the response table, below the unread flag */
  lua_getfield(L, t, "head");
  lua_getfield(L, t, "path");
  lua_getfield(L, t, "offset");
  lua_getfield(L, t, "length");
  lua_getfield(L, t, "size");
  size_t head_len = 0;
  const char *head = lua_type(L, -5) == LUA_TSTRING ? lua_tolstring(L, -5, &head_len) : NULL;
  const char *path = lua_type(L, -4) == LUA_TSTRING ? lua_tostring(L, -4) : NULL;
  uint64_t off = 0, length = 0, size = 0;
  int has_size = lua_type(L, -1) == LUA_TNUMBER;
  int ok = head && path && whole_number(L, -3, TEIA_MAX_STREAM, &off) &&
           whole_number(L, -2, TEIA_MAX_STREAM, &length) && (!has_size || whole_number(L, -1, TEIA_MAX_STREAM, &size)) &&
           off + length <= TEIA_MAX_STREAM;
  if (!ok) {
    lua_pop(L, 5);
    send_answer(c, STREAM_BAD, sizeof STREAM_BAD - 1);
    return;
  }
  char *spath = strdup(path);
  char *shead = malloc(head_len ? head_len : 1);
  if (!spath || !shead) { free(spath); free(shead); lua_pop(L, 5); drop(c); return; }
  if (head_len) memcpy(shead, head, head_len);
  lua_pop(L, 5);
  if (c->on->nstreams >= TEIA_MAX_STREAMS) {
    free(spath);
    free(shead);
    send_answer(c, STREAM_BUSY, sizeof STREAM_BUSY - 1);
    return;
  }
  uv_read_stop((uv_stream_t *)&c->tcp);
  c->stream_path = spath;
  c->stream_head = shead;
  c->stream_head_len = head_len;
  c->stream_off = off;
  c->stream_len = length;
  c->stream_has_size = has_size;
  c->stream_size = size;
  c->stream_counted = 1;
  c->on->nstreams++;
  c->fs.data = c;
  int flags = UV_FS_O_RDONLY;
#ifdef UV_FS_O_NOFOLLOW
  flags |= UV_FS_O_NOFOLLOW;
#endif
  c->pending_fs++;
  if (uv_fs_open(&teia.loop, &c->fs, c->stream_path, flags, 0, on_stream_open) < 0) {
    c->pending_fs--;
    stream_fail(c, STREAM_500);
  }
}

static void on_stream_open(uv_fs_t *req) {
  conn *c = req->data;
  ssize_t res = req->result;
  uv_fs_req_cleanup(req);
  c->pending_fs--;
  if (c->closing || teia.stopping) {
    if (res >= 0) {
      uv_fs_t q;
      if (uv_fs_close(NULL, &q, (uv_file)res, NULL) == 0) uv_fs_req_cleanup(&q);
    }
    if (teia.stopping && !c->closing) drop(c);
    maybe_free(c);
    return;
  }
  if (res < 0) { stream_fail(c, STREAM_404); return; }
  c->stream_fd = (uv_file)res;
  c->stream_fd_open = 1;
  c->pending_fs++;
  if (uv_fs_fstat(&teia.loop, &c->fs, c->stream_fd, on_stream_stat) < 0) {
    c->pending_fs--;
    stream_fail(c, STREAM_500);
  }
}
static void on_stream_stat(uv_fs_t *req) {
  conn *c = req->data;
  ssize_t res = req->result;
  uv_stat_t st = req->statbuf;
  uv_fs_req_cleanup(req);
  c->pending_fs--;
  if (c->closing || teia.stopping) {
    close_stream_fd(c);
    if (teia.stopping && !c->closing) drop(c);
    maybe_free(c);
    return;
  }
  if (res < 0 || (st.st_mode & S_IFMT) != S_IFREG || c->stream_off + c->stream_len > (uint64_t)st.st_size ||
      (c->stream_has_size && c->stream_size != (uint64_t)st.st_size)) {
    close_stream_fd(c);
    stream_fail(c, STREAM_404);
    return;
  }
  c->stream_read = c->stream_off;
  c->stream_left = c->stream_len;
  c->stream_started = uv_now(&teia.loop);
  c->streaming = 1;
  uv_timer_start(&c->timer, on_timeout, TEIA_STREAM_IDLE_MS, 0);
  char *head = c->stream_head;
  c->stream_head = NULL;
  stream_send(c, head, c->stream_head_len, c->stream_left == 0);
}
static void on_stream_read(uv_fs_t *req) {
  conn *c = req->data;
  ssize_t n = req->result;
  char *buf = c->chunk;
  c->chunk = NULL;
  uv_fs_req_cleanup(req);
  c->pending_fs--;
  if (c->closing || teia.stopping) {
    free(buf);
    if (teia.stopping && !c->closing) drop(c);
    maybe_free(c);
    return;
  }
  if (n <= 0) { free(buf); drop(c); return; }
  size_t got = (size_t)n;
  if ((uint64_t)got > c->stream_left) got = (size_t)c->stream_left;
  c->stream_read += got;
  c->stream_left -= got;
  stream_send(c, buf, got, c->stream_left == 0);
}

static void alloc(uv_handle_t *h, size_t n, uv_buf_t *b) {
  static char wire[65536]; /* encrypted bytes are used at once, in on_read */
  conn *c = h->data;
  *b = c->tls || c->discarding ? uv_buf_init(wire, sizeof wire) : uv_buf_init(c->in + c->len, (unsigned)(sizeof c->in - c->len));
}

/* Closing with bytes still to read makes the system reset the connection, and the client loses the answer. So
   what is left of a refused request is thrown away until the client closes, within TEIA_MAX_DISCARD and the
   time of the whole exchange. */
static void on_discard(conn *c, ssize_t n) {
  if (n > 0) {
    c->discarded += (size_t)n;
    if (c->discarded > TEIA_MAX_DISCARD) drop(c);
  } else if (c->written || n != UV_EOF) drop(c);
  else {
    c->ended = 1; /* it only stopped sending: the answer is on its way */
    uv_read_stop((uv_stream_t *)&c->tcp);
  }
}

/* handler(bytes so far) returns the response, or nil while the request is incomplete; and true after a
   response given before the request arrived whole. */
static void on_read(uv_stream_t *s, ssize_t n, const uv_buf_t *b) {
  conn *c = s->data;
  lua_State *L = teia.L;
  if (n == 0 || c->closing) return;
  if (c->discarding && !teia.stopping) { on_discard(c, n); return; }
  if (n < 0 || teia.stopping) { drop(c); return; }
  if (c->tls) {
    long got = tls_receive(c->tls, b->base, (size_t)n, c->in + c->len, sizeof c->in - c->len);
    if (got < 0) uv_read_stop(s);
    flush_tls(c, got < 0); /* a step of the handshake, or why it failed */
    if (got <= 0 || c->closing) return;
    n = got;
  }
  c->len += (size_t)n;
  lua_rawgeti(L, LUA_REGISTRYINDEX, c->on->handler_ref);
  lua_pushlstring(L, c->in, c->len);
  if (lua_pcall(L, 1, 2, 0)) {
    fprintf(stderr, "teia: internal error: %s\n", lua_tostring(L, -1));
    lua_pop(L, 1);
    drop(c);
    teia_stop(70);
    return;
  }
  if (!c->closing) {
    if (lua_type(L, -2) == LUA_TSTRING) {
      size_t len;
      const char *res = lua_tolstring(L, -2, &len);
      if (lua_toboolean(L, -1)) c->discarding = 1;
      else uv_read_stop(s);
      send_answer(c, res, len);
    } else if (lua_type(L, -2) == LUA_TTABLE) {
      start_stream(c, L);
    } else if (c->len == sizeof c->in) {
      drop(c);
    }
  }
  lua_pop(L, 2);
}

/* 10/8, 172.16/12 and 192.168/16: a port opened on the router does not bring the internet in. */
static int is_private(const struct sockaddr *a) {
  if (a->sa_family != AF_INET) return 0;
  uint32_t ip = ntohl(((const struct sockaddr_in *)a)->sin_addr.s_addr);
  return ip >> 24 == 10 || ip >> 20 == (172 << 4 | 1) || ip >> 16 == (192 << 8 | 168);
}

static void on_connection(uv_stream_t *s, int status) {
  listener *l = s->data;
  if (status < 0) return;
  /* When full, the next ones wait for a slot. A proxy opens many at once. */
  conn *c = l->nconns < TEIA_MAX_CONNS ? calloc(1, sizeof *c) : NULL;
  if (!c) {
    l->waiting++;
    return;
  }
  c->on = l;
  uv_tcp_init(&teia.loop, &c->tcp);
  uv_timer_init(&teia.loop, &c->timer);
  c->tcp.data = c->timer.data = c;
  c->nhandles = 2;
  c->next = l->conns;
  if (l->conns) l->conns->prev = c;
  l->conns = c;
  l->nconns++;
  if (uv_accept(s, (uv_stream_t *)&c->tcp)) {
    drop(c);
    return;
  }
  if (l->tls) {
    struct sockaddr_storage peer;
    int size = sizeof peer;
    if (uv_tcp_getpeername(&c->tcp, (struct sockaddr *)&peer, &size) || !is_private((struct sockaddr *)&peer) ||
        !(c->tls = tls_conn_new(l->tls))) {
      drop(c);
      return;
    }
  }
  uv_timer_start(&c->timer, on_timeout, TEIA_REQUEST_MS, 0);
  uv_read_start((uv_stream_t *)&c->tcp, alloc, on_read);
}

static void on_listener_closed(uv_handle_t *h) { ((listener *)h->data)->closing = 0; }
static void close_tcp(listener *l) {
  l->closing = 1;
  uv_close((uv_handle_t *)&l->tcp, on_listener_closed);
}
static void close_listener(listener *l) {
  for (conn *c = l->conns; c; c = c->next) drop(c);
  if (l->serving) close_tcp(l);
  l->serving = l->waiting = 0;
}

/* Pushes the port, or nil and a message. The handler is at index. */
static int start(lua_State *L, listener *l, const struct sockaddr_in *addr, int index) {
  struct sockaddr_storage got;
  int size = sizeof got;
  if (l->closing) {
    lua_pushnil(L);
    lua_pushliteral(L, "server is closing");
    return 2;
  }
  uv_tcp_init(&teia.loop, &l->tcp);
  l->tcp.data = l;
  int rc = uv_tcp_bind(&l->tcp, (const struct sockaddr *)addr, 0);
  if (!rc) rc = uv_listen((uv_stream_t *)&l->tcp, 128, on_connection);
  if (!rc) rc = uv_tcp_getsockname(&l->tcp, (struct sockaddr *)&got, &size);
  if (rc) {
    close_tcp(l);
    lua_pushnil(L);
    lua_pushstring(L, uv_strerror(rc));
    return 2;
  }
  l->serving = 1;
  lua_pushvalue(L, index);
  l->handler_ref = luaL_ref(L, LUA_REGISTRYINDEX);
  lua_pushinteger(L, ntohs(((struct sockaddr_in *)&got)->sin_port));
  return 1;
}

/* core.serve(port, handler) -> port, or nil and a message. The address is not configurable. */
static int l_serve(lua_State *L) {
  int port = luaL_checkint(L, 1);
  luaL_checktype(L, 2, LUA_TFUNCTION);
  if (port < 0 || port > 65535) return luaL_error(L, "invalid port");
  if (loopback.serving) return luaL_error(L, "already serving");
  struct sockaddr_in addr;
  uv_ip4_addr("127.0.0.1", port, &addr);
  return start(L, &loopback, &addr, 2);
}

/* core.serve_lan(address, port, certificate, key, handler) -> port, or nil and a message. */
static int l_serve_lan(lua_State *L) {
  const char *address = luaL_checkstring(L, 1);
  int port = luaL_checkint(L, 2);
  const char *cert = luaL_checkstring(L, 3), *key = luaL_checkstring(L, 4);
  luaL_checktype(L, 5, LUA_TFUNCTION);
  struct sockaddr_in addr;
  if (port < 0 || port > 65535) return luaL_error(L, "invalid port");
  if (uv_ip4_addr(address, port, &addr) || !is_private((struct sockaddr *)&addr)) return luaL_error(L, "not an address of a private network");
  if (lan.serving) return luaL_error(L, "already serving");
  if (lan.conns || lan.closing) { /* those of the last time still use its certificate */
    lua_pushnil(L);
    lua_pushliteral(L, "server is closing");
    return 2;
  }
  tls_server_free(lan.tls);
  if (!(lan.tls = tls_server_new(cert, key))) {
    lua_pushnil(L);
    lua_pushliteral(L, "invalid certificate");
    return 2;
  }
  return start(L, &lan, &addr, 5);
}

static int l_serve_lan_close(lua_State *L) {
  if (lan.serving) luaL_unref(L, LUA_REGISTRYINDEX, lan.handler_ref);
  close_listener(&lan);
  return 0;
}

/* core.lan_address() -> the address of this computer in its private network, or nil. Connecting a UDP socket
   sends nothing: it only asks the system which address it would use to go out. */
static int l_lan_address(lua_State *L) {
  struct sockaddr_in out;
  struct sockaddr_storage mine;
  int size = sizeof mine;
  uv_udp_t *udp = malloc(sizeof *udp);
  char name[INET_ADDRSTRLEN];
  uv_ip4_addr("198.51.100.1", 9, &out);
  if (!udp || uv_udp_init(&teia.loop, udp)) { free(udp); return 0; }
  int ok = !uv_udp_connect(udp, (const struct sockaddr *)&out) && !uv_udp_getsockname(udp, (struct sockaddr *)&mine, &size) &&
           is_private((struct sockaddr *)&mine) && !uv_ip4_name((struct sockaddr_in *)&mine, name, sizeof name);
  if (ok) lua_pushstring(L, name);
  uv_close((uv_handle_t *)udp, (uv_close_cb)free);
  return ok;
}

void teia_serve_close(void) {
  close_listener(&loopback);
  close_listener(&lan);
  uv_run(&teia.loop, UV_RUN_NOWAIT);
  if (!lan.conns) tls_server_free(lan.tls);
}

void teia_serve_init(lua_State *L) {
  static const luaL_Reg fns[] = {{"serve", l_serve}, {"serve_lan", l_serve_lan}, {"serve_lan_close", l_serve_lan_close},
                                 {"lan_address", l_lan_address}, {NULL, NULL}};
  luaL_setfuncs(L, fns, 0);
  lua_pushinteger(L, TEIA_MAX_REQUEST);
  lua_setfield(L, -2, "max_request");
  lua_pushnumber(L, (lua_Number)TEIA_MAX_STREAM);
  lua_setfield(L, -2, "max_stream");
  teia_tls_init(L);
}
