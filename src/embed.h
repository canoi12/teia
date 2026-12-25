#ifndef TEIA_EMBED_H
#define TEIA_EMBED_H
#include <stddef.h>
typedef struct { const char *mod, *path; const unsigned char *data; size_t len; } teia_embed;
extern const teia_embed teia_embedded[]; /* ends at mod == NULL */
extern const teia_embed teia_assets[];   /* served files; mod is the name */
#endif
