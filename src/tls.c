/* TLS on the server side, and the certificates of the local network. Everything comes from mbedTLS. */
#include "tls.h"
#include "teia.h"
#include <mbedtls/oid.h>
#include <mbedtls/pk.h>
#include <mbedtls/ssl.h>
#include <mbedtls/x509_crt.h>
#include <psa/crypto.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

struct tls_server {
  mbedtls_ssl_config conf;
  mbedtls_x509_crt cert;
  mbedtls_pk_context key;
};
struct tls_conn {
  mbedtls_ssl_context ssl;
  const char *in; /* what tls_receive was given and mbedTLS did not read yet */
  size_t in_len;
  char *out;
  size_t out_len, out_cap;
};

tls_server *tls_server_new(const char *cert_pem, const char *key_pem) {
  tls_server *s = calloc(1, sizeof *s);
  if (!s) return NULL;
  mbedtls_ssl_config_init(&s->conf);
  mbedtls_x509_crt_init(&s->cert);
  mbedtls_pk_init(&s->key);
  if (psa_crypto_init() || mbedtls_x509_crt_parse(&s->cert, (const unsigned char *)cert_pem, strlen(cert_pem) + 1) ||
      mbedtls_pk_parse_key(&s->key, (const unsigned char *)key_pem, strlen(key_pem) + 1, NULL, 0) ||
      mbedtls_ssl_config_defaults(&s->conf, MBEDTLS_SSL_IS_SERVER, MBEDTLS_SSL_TRANSPORT_STREAM, MBEDTLS_SSL_PRESET_DEFAULT) ||
      mbedtls_ssl_conf_own_cert(&s->conf, &s->cert, &s->key)) {
    tls_server_free(s);
    return NULL;
  }
  return s;
}

void tls_server_free(tls_server *s) {
  if (!s) return;
  mbedtls_ssl_config_free(&s->conf);
  mbedtls_x509_crt_free(&s->cert);
  mbedtls_pk_free(&s->key);
  free(s);
}

static int on_recv(void *ctx, unsigned char *buf, size_t len) {
  tls_conn *c = ctx;
  if (!c->in_len) return MBEDTLS_ERR_SSL_WANT_READ;
  if (len > c->in_len) len = c->in_len;
  memcpy(buf, c->in, len);
  c->in += len;
  c->in_len -= len;
  return (int)len;
}

static int on_send(void *ctx, const unsigned char *buf, size_t len) {
  tls_conn *c = ctx;
  if (c->out_len + len > c->out_cap) {
    size_t cap = c->out_cap ? c->out_cap : 4096;
    while (cap < c->out_len + len) cap *= 2;
    char *out = realloc(c->out, cap);
    if (!out) return MBEDTLS_ERR_SSL_ALLOC_FAILED;
    c->out = out;
    c->out_cap = cap;
  }
  memcpy(c->out + c->out_len, buf, len);
  c->out_len += len;
  return (int)len;
}

tls_conn *tls_conn_new(tls_server *s) {
  tls_conn *c = calloc(1, sizeof *c);
  if (!c) return NULL;
  mbedtls_ssl_init(&c->ssl);
  if (mbedtls_ssl_setup(&c->ssl, &s->conf)) {
    tls_conn_free(c);
    return NULL;
  }
  mbedtls_ssl_set_bio(&c->ssl, c, on_send, on_recv, NULL);
  return c;
}

void tls_conn_free(tls_conn *c) {
  if (!c) return;
  mbedtls_ssl_free(&c->ssl);
  free(c->out);
  free(c);
}

long tls_receive(tls_conn *c, const char *data, size_t len, char *plain, size_t cap) {
  size_t got = 0;
  c->in = data;
  c->in_len = len;
  if (!mbedtls_ssl_is_handshake_over(&c->ssl)) {
    int rc = mbedtls_ssl_handshake(&c->ssl);
    if (rc) return rc == MBEDTLS_ERR_SSL_WANT_READ ? 0 : -1;
  }
  while (got < cap) {
    int rc = mbedtls_ssl_read(&c->ssl, (unsigned char *)plain + got, cap - got);
    if (rc == MBEDTLS_ERR_SSL_WANT_READ) break;
    if (rc <= 0) return -1; /* also a goodbye: nobody waits for the answer */
    got += (size_t)rc;
  }
  return (long)got;
}

int tls_write(tls_conn *c, const char *data, size_t len) {
  while (len) {
    int rc = mbedtls_ssl_write(&c->ssl, (const unsigned char *)data, len);
    if (rc <= 0) return -1; /* on_send never asks to wait */
    data += rc;
    len -= (size_t)rc;
  }
  return 0;
}

int tls_finish(tls_conn *c) { return mbedtls_ssl_close_notify(&c->ssl) ? -1 : 0; }

int tls_send(tls_conn *c, const char *data, size_t len) {
  if (tls_write(c, data, len)) return -1;
  return tls_finish(c);
}

char *tls_take(tls_conn *c, size_t *len) {
  char *out = c->out_len ? c->out : NULL;
  *len = c->out_len;
  if (out) {
    c->out = NULL;
    c->out_len = c->out_cap = 0;
  }
  return out;
}

/* What the authority of teia may sign, in DER: addresses of private networks and names in .local, nothing
   else. Whoever steals its key cannot pretend to be a site of the internet to a phone that trusts it. */
static const unsigned char CONSTRAINTS[] = {
  0x30, 0x2f, 0xa0, 0x2d,
  0x30, 0x07, 0x82, 0x05, 'l', 'o', 'c', 'a', 'l',
  0x30, 0x0a, 0x87, 0x08, 10, 0, 0, 0, 255, 0, 0, 0,
  0x30, 0x0a, 0x87, 0x08, 172, 16, 0, 0, 255, 240, 0, 0,
  0x30, 0x0a, 0x87, 0x08, 192, 168, 0, 0, 255, 255, 0, 0,
};

static int new_key(mbedtls_pk_context *pk) {
  psa_key_attributes_t a = PSA_KEY_ATTRIBUTES_INIT;
  mbedtls_svc_key_id_t id;
  psa_set_key_type(&a, PSA_KEY_TYPE_ECC_KEY_PAIR(PSA_ECC_FAMILY_SECP_R1));
  psa_set_key_bits(&a, 256);
  psa_set_key_usage_flags(&a, PSA_KEY_USAGE_SIGN_HASH | PSA_KEY_USAGE_EXPORT);
  psa_set_key_algorithm(&a, PSA_ALG_ECDSA(PSA_ALG_ANY_HASH));
  if (psa_generate_key(&a, &id)) return -1;
  int rc = mbedtls_pk_copy_from_psa(id, pk);
  psa_destroy_key(id);
  return rc;
}

static void stamp(char out[16], time_t t) {
  struct tm tm;
#ifdef _WIN32
  gmtime_s(&tm, &t);
#else
  gmtime_r(&t, &tm);
#endif
  strftime(out, 16, "%Y%m%d%H%M%S", &tm);
}

/* core.tls_certificate(subject, days, {issuer, issuer_key, ip}) -> certificate, key (PEM), or nil and a message.
   With an ip, a server signed by the issuer. Without, an authority limited to the private networks. */
static int l_certificate(lua_State *L) {
  const char *subject = luaL_checkstring(L, 1);
  lua_Integer days = luaL_checkinteger(L, 2);
  luaL_checktype(L, 3, LUA_TTABLE);
  lua_getfield(L, 3, "issuer");
  lua_getfield(L, 3, "issuer_key");
  lua_getfield(L, 3, "ip");
  const char *issuer = lua_tostring(L, 4), *issuer_key = lua_tostring(L, 5), *ip = lua_tostring(L, 6);
  if (ip && !(issuer && issuer_key)) return luaL_error(L, "issuer and issuer_key are required");
  unsigned char addr[4], serial[16], pem[4096], key_pem[1024];
  if (ip && uv_inet_pton(AF_INET, ip, addr)) return luaL_error(L, "invalid ip");
  if (days < 1 || days > 3660) return luaL_error(L, "invalid days");

  mbedtls_pk_context own, ca;
  mbedtls_x509write_cert crt;
  char from[16], to[16];
  time_t now = time(NULL);
  stamp(from, now - 86400); /* the clock of the phone may be behind */
  stamp(to, now + (time_t)days * 86400);
  mbedtls_pk_init(&own);
  mbedtls_pk_init(&ca);
  mbedtls_x509write_crt_init(&crt);
  int rc = psa_crypto_init();
  if (!rc) rc = new_key(&own);
  if (!rc && ip) rc = mbedtls_pk_parse_key(&ca, (const unsigned char *)issuer_key, strlen(issuer_key) + 1, NULL, 0);
  if (!rc) rc = psa_generate_random(serial, sizeof serial);
  serial[0] = (serial[0] & 0x7f) | 0x40; /* positive, and always 16 bytes */
  mbedtls_x509write_crt_set_version(&crt, MBEDTLS_X509_CRT_VERSION_3);
  mbedtls_x509write_crt_set_md_alg(&crt, MBEDTLS_MD_SHA256);
  mbedtls_x509write_crt_set_subject_key(&crt, &own);
  mbedtls_x509write_crt_set_issuer_key(&crt, ip ? &ca : &own);
  if (!rc) rc = mbedtls_x509write_crt_set_serial_raw(&crt, serial, sizeof serial);
  if (!rc) rc = mbedtls_x509write_crt_set_validity(&crt, from, to);
  if (!rc) rc = mbedtls_x509write_crt_set_subject_name(&crt, subject);
  if (!rc) rc = mbedtls_x509write_crt_set_issuer_name(&crt, ip ? issuer : subject);
  if (!rc) rc = mbedtls_x509write_crt_set_basic_constraints(&crt, !ip, ip ? -1 : 0);
  if (!rc) rc = mbedtls_x509write_crt_set_subject_key_identifier(&crt);
  if (!rc) rc = mbedtls_x509write_crt_set_authority_key_identifier(&crt);
  if (!rc) rc = mbedtls_x509write_crt_set_key_usage(&crt, ip ? MBEDTLS_X509_KU_DIGITAL_SIGNATURE : MBEDTLS_X509_KU_KEY_CERT_SIGN);
  if (!rc && ip) {
    mbedtls_x509_san_list san = {0};
    mbedtls_asn1_sequence usage = {0};
    san.node.type = MBEDTLS_X509_SAN_IP_ADDRESS;
    san.node.san.unstructured_name.p = addr;
    san.node.san.unstructured_name.len = sizeof addr;
    rc = mbedtls_x509write_crt_set_subject_alternative_name(&crt, &san);
    usage.buf.tag = MBEDTLS_ASN1_OID;
    usage.buf.p = (unsigned char *)MBEDTLS_OID_SERVER_AUTH;
    usage.buf.len = MBEDTLS_OID_SIZE(MBEDTLS_OID_SERVER_AUTH);
    if (!rc) rc = mbedtls_x509write_crt_set_ext_key_usage(&crt, &usage);
  } else if (!rc) {
    rc = mbedtls_x509write_crt_set_extension(&crt, MBEDTLS_OID_NAME_CONSTRAINTS, MBEDTLS_OID_SIZE(MBEDTLS_OID_NAME_CONSTRAINTS),
                                             1, CONSTRAINTS, sizeof CONSTRAINTS);
  }
  if (!rc) rc = mbedtls_x509write_crt_pem(&crt, pem, sizeof pem);
  if (!rc) rc = mbedtls_pk_write_key_pem(&own, key_pem, sizeof key_pem);
  mbedtls_x509write_crt_free(&crt);
  mbedtls_pk_free(&own);
  mbedtls_pk_free(&ca);
  if (rc) {
    lua_pushnil(L);
    lua_pushfstring(L, "could not make the certificate (%d)", rc);
    return 2;
  }
  lua_pushstring(L, (char *)pem);
  lua_pushstring(L, (char *)key_pem);
  return 2;
}

void teia_tls_init(lua_State *L) {
  lua_pushcfunction(L, l_certificate);
  lua_setfield(L, -2, "tls_certificate");
}
