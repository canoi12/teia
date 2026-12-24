#ifndef MICO_EMBED_H
#define MICO_EMBED_H
#include <stddef.h>
typedef struct { const char *mod, *path; const unsigned char *data; size_t len; } mico_embed;
extern const mico_embed mico_embedded[]; /* termina em mod == NULL */
#endif
