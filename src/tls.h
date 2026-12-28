#ifndef TEIA_TLS_H
#define TEIA_TLS_H
/* TLS for the listener of the local network (serve.c), over buffers: the caller moves the bytes. */
#include <stddef.h>
#include <lua.h>

typedef struct tls_server tls_server;
typedef struct tls_conn tls_conn;

tls_server *tls_server_new(const char *cert_pem, const char *key_pem); /* NULL: bad pair or no memory */
void tls_server_free(tls_server *s);

tls_conn *tls_conn_new(tls_server *s);
void tls_conn_free(tls_conn *c);
/* Bytes from the network. Decrypts at most cap bytes into plain. Returns how many, or -1 to close. */
long tls_receive(tls_conn *c, const char *data, size_t len, char *plain, size_t cap);
/* Encrypts one piece of the answer into the buffer tls_take reads. Returns 0, or -1 to close. */
int tls_write(tls_conn *c, const char *data, size_t len);
/* Says goodbye: appends the close_notify to the same buffer. Returns 0, or -1 to close. */
int tls_finish(tls_conn *c);
/* The whole answer and the goodbye, in one call. Returns 0, or -1 to close. */
int tls_send(tls_conn *c, const char *data, size_t len);
/* Takes what has to go to the network: malloc'ed, or NULL when there is nothing. */
char *tls_take(tls_conn *c, size_t *len);

void teia_tls_init(lua_State *L); /* core.tls_certificate */
#endif
