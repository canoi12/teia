#ifndef MICO_EMBED_H
#define MICO_EMBED_H
#include <stddef.h>
typedef struct { const char *mod, *path; const unsigned char *data; size_t len; } mico_embed;
extern const mico_embed mico_embedded[]; /* ends at mod == NULL */
extern const mico_embed mico_assets[];   /* served files; mod is the name */
#endif
