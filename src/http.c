/* Asynchronous HTTP: libcurl (multi) on top of the libuv loop. */
#include "teia.h"
#include <curl/curl.h>
#include <stdlib.h>
#include <string.h>
#ifdef _WIN32
#include <io.h>
#include <windows.h>
#include <wincrypt.h>
#else
#include <unistd.h>
#endif

#define HTTP_MT "teia.http"

typedef struct req req;
struct req {
  CURL *e;
  struct curl_slist *headers;
  char *body;
  char err[CURL_ERROR_SIZE];
  char *buf; /* received but not yet delivered to Lua */
  size_t len, cap, total;
  int finished, too_big;
  CURLcode rc;
  req *prev, *next;
  int ref_data, ref_done, ref_ud;
};
typedef struct { req *r; } req_ud;
typedef struct { uv_poll_t poll; curl_socket_t fd; } sock_ctx;

static CURLM *multi;
static uv_timer_t timer;
static int timer_init;
static req *reqs;

static void drop(req *r) {
  lua_State *L = teia.L;
  if (r->prev) r->prev->next = r->next; else reqs = r->next;
  if (r->next) r->next->prev = r->prev;
  lua_rawgeti(L, LUA_REGISTRYINDEX, r->ref_ud);
  ((req_ud *)lua_touserdata(L, -1))->r = NULL;
  lua_pop(L, 1);
  luaL_unref(L, LUA_REGISTRYINDEX, r->ref_data);
  luaL_unref(L, LUA_REGISTRYINDEX, r->ref_done);
  luaL_unref(L, LUA_REGISTRYINDEX, r->ref_ud);
  curl_multi_remove_handle(multi, r->e);
  curl_easy_cleanup(r->e);
  curl_slist_free_all(r->headers);
  free(r->body);
  free(r->buf);
  free(r);
}

/* Lua only runs here, outside any curl callback, so it is free to open or
 * cancel requests. Each call may change the list, hence the restart. */
static void deliver(void) {
  static int active;
  if (active) return;
  active = 1;
  CURLMsg *m;
  int left;
  while ((m = curl_multi_info_read(multi, &left))) {
    if (m->msg != CURLMSG_DONE) continue;
    req *r;
    curl_easy_getinfo(m->easy_handle, CURLINFO_PRIVATE, &r);
    r->finished = 1;
    r->rc = m->data.result;
  }
  lua_State *L = teia.L;
  for (req *r = reqs; r && !teia.stopping;) {
    long status = 0;
    curl_easy_getinfo(r->e, CURLINFO_RESPONSE_CODE, &status);
    if (r->len) {
      lua_rawgeti(L, LUA_REGISTRYINDEX, r->ref_data);
      lua_pushlstring(L, r->buf, r->len);
      lua_pushinteger(L, status);
      r->len = 0;
      teia_call(L, 2);
      r = reqs;
    } else if (r->finished) {
      curl_off_t retry = 0;
      curl_easy_getinfo(r->e, CURLINFO_RETRY_AFTER, &retry);
      lua_rawgeti(L, LUA_REGISTRYINDEX, r->ref_done);
      lua_pushinteger(L, status);
      if (r->too_big) lua_pushliteral(L, "response too large");
      else if (r->rc) lua_pushstring(L, r->err[0] ? r->err : curl_easy_strerror(r->rc));
      else lua_pushnil(L);
      lua_pushnumber(L, (lua_Number)retry);
      drop(r);
      teia_call(L, 3);
      r = reqs;
    } else {
      r = r->next;
    }
  }
  active = 0;
}

static void on_timer(uv_timer_t *t) {
  int n;
  curl_multi_socket_action(multi, CURL_SOCKET_TIMEOUT, 0, &n);
  deliver();
}
static int timer_cb(CURLM *m, long ms, void *u) {
  if (ms < 0) uv_timer_stop(&timer);
  else uv_timer_start(&timer, on_timer, (uint64_t)ms, 0);
  return 0;
}

static void on_poll(uv_poll_t *p, int status, int events) {
  sock_ctx *c = p->data;
  int flags = 0, n;
  if (status < 0) flags = CURL_CSELECT_ERR;
  if (events & UV_READABLE) flags |= CURL_CSELECT_IN;
  if (events & UV_WRITABLE) flags |= CURL_CSELECT_OUT;
  curl_multi_socket_action(multi, c->fd, flags, &n);
  deliver();
}
static void free_ctx(uv_handle_t *h) { free(h->data); }
static int socket_cb(CURL *e, curl_socket_t fd, int what, void *u, void *sp) {
  sock_ctx *c = sp;
  if (what == CURL_POLL_REMOVE) {
    if (c) {
      uv_poll_stop(&c->poll);
      uv_close((uv_handle_t *)&c->poll, free_ctx);
      curl_multi_assign(multi, fd, NULL);
    }
    return 0;
  }
  if (!c) {
    if (!(c = calloc(1, sizeof *c))) return -1;
    c->fd = fd;
    if (uv_poll_init_socket(&teia.loop, &c->poll, fd)) { free(c); return -1; }
    c->poll.data = c;
    curl_multi_assign(multi, fd, c);
  }
  uv_poll_start(&c->poll, (what & CURL_POLL_IN ? UV_READABLE : 0) | (what & CURL_POLL_OUT ? UV_WRITABLE : 0), on_poll);
  return 0;
}

static size_t on_write(char *p, size_t s, size_t n, void *u) {
  req *r = u;
  n *= s;
  if (r->total + n > TEIA_MAX_OUTPUT) { r->too_big = 1; return 0; }
  if (r->len + n > r->cap) {
    size_t cap = (r->len + n) * 2;
    char *b = realloc(r->buf, cap);
    if (!b) return 0;
    r->buf = b;
    r->cap = cap;
  }
  memcpy(r->buf + r->len, p, n);
  r->len += n;
  r->total += n;
  return n;
}

/* Every distro keeps certificates somewhere else; the binary must work on all of them. */
static const char *ca_bundle(void) {
  static const char *const paths[] = {
    "/etc/ssl/certs/ca-certificates.crt",                /* Debian, Ubuntu, Arch, Alpine */
    "/etc/pki/tls/certs/ca-bundle.crt",                  /* Fedora, RHEL */
    "/etc/pki/ca-trust/extracted/pem/tls-ca-bundle.pem",
    "/etc/ssl/ca-bundle.pem",                            /* openSUSE */
    "/etc/ssl/cert.pem", NULL};                          /* macOS, BSD */
  const char *env = getenv("SSL_CERT_FILE");
  if (env && *env) return env;
  static const char *cached;
  static int probed;
  if (!probed) {
    probed = 1;
    for (int i = 0; paths[i]; i++)
#ifdef _WIN32
      if (_access(paths[i], 4) == 0) { cached = paths[i]; break; }
#else
      if (access(paths[i], R_OK) == 0) { cached = paths[i]; break; }
#endif
  }
  return cached;
}

#ifdef _WIN32
static char *win_ca_pem;
static struct curl_blob win_ca;
static int win_ca_probed;

/* libcurl's mbedTLS backend ignores CURLSSLOPT_NATIVE_CA; feed it the system Root CAs as PEM. */
static const struct curl_blob *win_ca_blob(void) {
  if (win_ca_probed) return win_ca_pem ? &win_ca : NULL;
  win_ca_probed = 1;
  HCERTSTORE store = CertOpenSystemStoreA(0, "ROOT");
  if (!store) return NULL;
  char *buf = NULL;
  size_t len = 0, cap = 0;
  for (PCCERT_CONTEXT c = CertEnumCertificatesInStore(store, NULL); c;
       c = CertEnumCertificatesInStore(store, c)) {
    if (!(c->dwCertEncodingType & X509_ASN_ENCODING) || !c->pbCertEncoded || !c->cbCertEncoded)
      continue;
    DWORD need = 0;
    if (!CryptBinaryToStringA(c->pbCertEncoded, c->cbCertEncoded,
                              CRYPT_STRING_BASE64HEADER | CRYPT_STRING_NOCR, NULL, &need) || !need)
      continue;
    if (len + need + 1 > cap) {
      size_t ncap = cap ? cap * 2 : 65536;
      while (ncap < len + need + 1) ncap *= 2;
      char *nb = realloc(buf, ncap);
      if (!nb) {
        CertFreeCertificateContext(c);
        free(buf);
        CertCloseStore(store, 0);
        return NULL;
      }
      buf = nb;
      cap = ncap;
    }
    DWORD wrote = need;
    if (!CryptBinaryToStringA(c->pbCertEncoded, c->cbCertEncoded,
                              CRYPT_STRING_BASE64HEADER | CRYPT_STRING_NOCR, buf + len, &wrote))
      continue;
    if (wrote > 0) len += wrote;
  }
  CertCloseStore(store, 0);
  if (!len) { free(buf); return NULL; }
  buf[len] = '\0';
  win_ca_pem = buf;
  win_ca.data = win_ca_pem;
  win_ca.len = len + 1; /* include trailing NUL for curl's mbedtls_x509_crt_parse */
  win_ca.flags = CURL_BLOB_NOCOPY;
  return &win_ca;
}
#endif

static int l_cancel(lua_State *L) {
  req_ud *u = luaL_checkudata(L, 1, HTTP_MT);
  if (u->r) drop(u->r);
  return 0;
}

/* core.http{ url, method, headers = {"K: V"}, body, connect_ms, idle_s, on_data, on_done } */
static int l_http(lua_State *L) {
  luaL_checktype(L, 1, LUA_TTABLE);
  lua_settop(L, 1);
  lua_getfield(L, 1, "url");       /* 2 */
  lua_getfield(L, 1, "method");    /* 3 */
  lua_getfield(L, 1, "body");      /* 4 */
  lua_getfield(L, 1, "headers");   /* 5 */
  lua_getfield(L, 1, "on_data");   /* 6 */
  lua_getfield(L, 1, "on_done");   /* 7 */
  lua_getfield(L, 1, "connect_ms");/* 8 */
  lua_getfield(L, 1, "idle_s");    /* 9 */
  const char *url = luaL_checkstring(L, 2);
  const char *method = lua_isstring(L, 3) ? lua_tostring(L, 3) : NULL;
  size_t blen = 0;
  const char *body = lua_tolstring(L, 4, &blen);
  luaL_checktype(L, 6, LUA_TFUNCTION);
  luaL_checktype(L, 7, LUA_TFUNCTION);
  long connect_ms = (long)luaL_optinteger(L, 8, 10000);
  long idle_s = (long)luaL_optinteger(L, 9, 300);

  if (!multi) {
    curl_global_init(CURL_GLOBAL_DEFAULT);
    multi = curl_multi_init();
    if (!multi) { curl_global_cleanup(); return luaL_error(L, "out of memory"); }
    uv_timer_init(&teia.loop, &timer);
    timer_init = 1;
    curl_multi_setopt(multi, CURLMOPT_SOCKETFUNCTION, socket_cb);
    curl_multi_setopt(multi, CURLMOPT_TIMERFUNCTION, timer_cb);
  }

  req *r = calloc(1, sizeof *r);
  if (!r || !(r->e = curl_easy_init())) { free(r); return luaL_error(L, "out of memory"); }
  if (body) {
    if (!(r->body = malloc(blen + 1))) { curl_easy_cleanup(r->e); free(r); return luaL_error(L, "out of memory"); }
    memcpy(r->body, body, blen + 1);
    curl_easy_setopt(r->e, CURLOPT_POSTFIELDS, r->body);
    curl_easy_setopt(r->e, CURLOPT_POSTFIELDSIZE_LARGE, (curl_off_t)blen);
  }
  if (lua_istable(L, 5))
    for (int i = 1; i <= (int)lua_objlen(L, 5); i++) {
      lua_rawgeti(L, 5, i);
      if (lua_isstring(L, -1)) {
        struct curl_slist *next = curl_slist_append(r->headers, lua_tostring(L, -1));
        if (!next) {
          curl_slist_free_all(r->headers);
          free(r->body);
          curl_easy_cleanup(r->e);
          free(r);
          return luaL_error(L, "out of memory");
        }
        r->headers = next;
      }
      lua_pop(L, 1);
    }
  curl_easy_setopt(r->e, CURLOPT_URL, url);
  curl_easy_setopt(r->e, CURLOPT_PROTOCOLS_STR, "http,https");
  /* This machine is never reached through http_proxy: the token of the daemon would go with it. */
  if (!strncmp(url, "http://127.0.0.1:", 17) || !strncmp(url, "http://localhost:", 17) ||
      !strncmp(url, "http://[::1]:", 13))
    curl_easy_setopt(r->e, CURLOPT_PROXY, "");
  if (method) curl_easy_setopt(r->e, CURLOPT_CUSTOMREQUEST, method);
  curl_easy_setopt(r->e, CURLOPT_HTTPHEADER, r->headers);
  curl_easy_setopt(r->e, CURLOPT_USERAGENT, "teia/" TEIA_VERSION);
  curl_easy_setopt(r->e, CURLOPT_WRITEFUNCTION, on_write);
  curl_easy_setopt(r->e, CURLOPT_WRITEDATA, r);
  curl_easy_setopt(r->e, CURLOPT_PRIVATE, r);
  curl_easy_setopt(r->e, CURLOPT_ERRORBUFFER, r->err);
  curl_easy_setopt(r->e, CURLOPT_NOSIGNAL, 1L);
  curl_easy_setopt(r->e, CURLOPT_CONNECTTIMEOUT_MS, connect_ms);
  curl_easy_setopt(r->e, CURLOPT_LOW_SPEED_LIMIT, 1L);
  curl_easy_setopt(r->e, CURLOPT_LOW_SPEED_TIME, idle_s);
  /* No redirects: the API key never follows to another host. */
  const char *ca = ca_bundle();
  if (ca) curl_easy_setopt(r->e, CURLOPT_CAINFO, ca);
#ifdef _WIN32
  else {
    const struct curl_blob *blob = win_ca_blob();
    if (blob) curl_easy_setopt(r->e, CURLOPT_CAINFO_BLOB, blob);
  }
#endif

  req_ud *u = lua_newuserdata(L, sizeof *u); /* 10 */
  u->r = r;
  luaL_getmetatable(L, HTTP_MT);
  lua_setmetatable(L, -2);
  lua_pushvalue(L, 6); r->ref_data = luaL_ref(L, LUA_REGISTRYINDEX);
  lua_pushvalue(L, 7); r->ref_done = luaL_ref(L, LUA_REGISTRYINDEX);
  lua_pushvalue(L, 10); r->ref_ud = luaL_ref(L, LUA_REGISTRYINDEX);
  r->next = reqs;
  if (reqs) reqs->prev = r;
  reqs = r;
  curl_multi_add_handle(multi, r->e);
  return 1;
}

void teia_http_init(lua_State *L) {
  luaL_newmetatable(L, HTTP_MT);
  lua_pushvalue(L, -1); lua_setfield(L, -2, "__index");
  lua_pushcfunction(L, l_cancel); lua_setfield(L, -2, "cancel");
  lua_pop(L, 1);
  lua_pushcfunction(L, l_http); lua_setfield(L, -2, "http");
}

void teia_http_close(void) {
  while (reqs) drop(reqs);
  if (timer_init) {
    uv_timer_stop(&timer);
    if (!uv_is_closing((uv_handle_t *)&timer))
      uv_close((uv_handle_t *)&timer, NULL);
    timer_init = 0;
  }
  if (multi) { curl_multi_cleanup(multi); curl_global_cleanup(); }
  multi = NULL;
#ifdef _WIN32
  free(win_ca_pem);
  win_ca_pem = NULL;
  memset(&win_ca, 0, sizeof win_ca);
  win_ca_probed = 0;
#endif
}
