/* core.sha256: the SHA-256 digest of a string, binary-safe. */
#include "teia.h"
#include <psa/crypto.h>
#include <stdio.h>

static int l_sha256(lua_State *L) {
  size_t n;
  const char *s = luaL_checklstring(L, 1, &n);
  unsigned char digest[32];
  size_t len = 0;
  if (psa_crypto_init() != PSA_SUCCESS ||
      psa_hash_compute(PSA_ALG_SHA_256, (const uint8_t *)s, n, digest, sizeof digest, &len) != PSA_SUCCESS ||
      len != sizeof digest)
    return luaL_error(L, "sha256 failed");
  char hex[2 * sizeof digest + 1];
  for (size_t i = 0; i < sizeof digest; i++) snprintf(hex + i * 2, 3, "%02x", digest[i]);
  lua_pushlstring(L, hex, sizeof digest * 2);
  return 1;
}

void teia_hash_init(lua_State *L) {
  static const luaL_Reg fns[] = {{"sha256", l_sha256}, {NULL, NULL}};
  luaL_setfuncs(L, fns, 0);
}
