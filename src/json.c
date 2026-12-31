/* JSON <-> Lua on top of yyjson. */
#include "teia.h"
#include <math.h>
#include <stdlib.h>
#include <string.h>
#include <yyjson.h>

#define ARRAY_MT "teia.json.array"
#define MAX_NEST 128
static char null_key;

static void push_null(lua_State *L) { lua_pushlightuserdata(L, &null_key); }

static int push_val(lua_State *L, yyjson_val *v, int depth) {
  if (depth > MAX_NEST || !lua_checkstack(L, 6)) return 0;
  switch (yyjson_get_type(v)) {
    case YYJSON_TYPE_BOOL: lua_pushboolean(L, yyjson_get_bool(v)); break;
    case YYJSON_TYPE_NUM: lua_pushnumber(L, yyjson_get_num(v)); break;
    case YYJSON_TYPE_STR: lua_pushlstring(L, yyjson_get_str(v), yyjson_get_len(v)); break;
    case YYJSON_TYPE_ARR: {
      size_t i, n; yyjson_val *x;
      lua_createtable(L, (int)yyjson_arr_size(v), 0);
      luaL_getmetatable(L, ARRAY_MT);
      lua_setmetatable(L, -2);
      yyjson_arr_foreach(v, i, n, x) {
        if (!push_val(L, x, depth + 1)) { lua_pop(L, 1); return 0; }
        lua_rawseti(L, -2, (int)i + 1);
      }
      break;
    }
    case YYJSON_TYPE_OBJ: {
      size_t i, n; yyjson_val *k, *x;
      lua_createtable(L, 0, (int)yyjson_obj_size(v));
      yyjson_obj_foreach(v, i, n, k, x) {
        lua_pushlstring(L, yyjson_get_str(k), yyjson_get_len(k));
        if (!push_val(L, x, depth + 1)) { lua_pop(L, 2); return 0; }
        lua_rawset(L, -3);
      }
      break;
    }
    default: push_null(L);
  }
  return 1;
}

static int l_decode(lua_State *L) {
  size_t len;
  const char *s = luaL_checklstring(L, 1, &len);
  yyjson_read_err e;
  yyjson_doc *doc = yyjson_read_opts((char *)s, len, 0, NULL, &e);
  if (!doc) {
    lua_pushnil(L);
    lua_pushfstring(L, "invalid JSON at position %d: %s", (int)e.pos, e.msg);
    return 2;
  }
  int ok = push_val(L, yyjson_doc_get_root(doc), 0);
  yyjson_doc_free(doc);
  if (!ok) {
    lua_pushnil(L);
    lua_pushliteral(L, "json nested too deeply");
    return 2;
  }
  return 1;
}

/* Returns NULL and sets *err on failure (no longjmp, so the doc does not leak). */
typedef struct {
  const char *key;
  size_t len;
} kv_key;

static int cmp_kv_key(const void *a, const void *b) {
  const kv_key *ka = (const kv_key *)a;
  const kv_key *kb = (const kv_key *)b;
  size_t min_len = ka->len < kb->len ? ka->len : kb->len;
  int c = min_len ? memcmp(ka->key, kb->key, min_len) : 0;
  if (c != 0) return c;
  return (ka->len > kb->len) - (ka->len < kb->len);
}

static yyjson_mut_val *to_val(lua_State *L, int idx, yyjson_mut_doc *d, int depth, const char **err) {
  size_t len; const char *s;
  if (idx < 0) idx = lua_gettop(L) + idx + 1;
  if (depth > MAX_NEST || !lua_checkstack(L, 6)) { *err = "table is cyclic or nested too deeply"; return NULL; }
  switch (lua_type(L, idx)) {
    case LUA_TNIL: return yyjson_mut_null(d);
    case LUA_TBOOLEAN: return yyjson_mut_bool(d, lua_toboolean(L, idx));
    case LUA_TNUMBER: {
      double n = lua_tonumber(L, idx);
      if (!isfinite(n)) { *err = "non-finite number"; return NULL; }
      if (n == floor(n) && fabs(n) < 9007199254740992.0) return yyjson_mut_sint(d, (int64_t)n);
      return yyjson_mut_real(d, n);
    }
    case LUA_TSTRING:
      s = lua_tolstring(L, idx, &len);
      return yyjson_mut_strn(d, s, len); /* the string stays alive in the source table */
    case LUA_TLIGHTUSERDATA:
      if (lua_touserdata(L, idx) == &null_key) return yyjson_mut_null(d);
      break;
    case LUA_TTABLE: {
      size_t n = lua_objlen(L, idx);
      int is_array = n > 0;
      if (!is_array && lua_getmetatable(L, idx)) {
        luaL_getmetatable(L, ARRAY_MT);
        is_array = lua_rawequal(L, -1, -2);
        lua_pop(L, 2);
      }
      if (is_array) {
        size_t total = 0;
        for (lua_pushnil(L); lua_next(L, idx); lua_pop(L, 1)) total++;
        if (total != n) { *err = "table mixes list and object"; return NULL; }
        yyjson_mut_val *a = yyjson_mut_arr(d);
        for (size_t i = 1; i <= n; i++) {
          lua_rawgeti(L, idx, (int)i);
          yyjson_mut_val *x = to_val(L, -1, d, depth + 1, err);
          lua_pop(L, 1);
          if (!x) return NULL;
          yyjson_mut_arr_append(a, x);
        }
        return a;
      }
      kv_key stack_keys[32];
      kv_key *keys = stack_keys;
      size_t cap = 32;
      size_t count = 0;
      for (lua_pushnil(L); lua_next(L, idx); lua_pop(L, 1)) {
        if (lua_type(L, -2) != LUA_TSTRING) {
          *err = "object keys must be strings";
          lua_pop(L, 2);
          if (keys != stack_keys) free(keys);
          return NULL;
        }
        s = lua_tolstring(L, -2, &len);
        if (count == cap) {
          size_t new_cap = cap * 2;
          kv_key *tmp = (kv_key *)(keys == stack_keys ? malloc(new_cap * sizeof(kv_key)) : realloc(keys, new_cap * sizeof(kv_key)));
          if (!tmp) {
            *err = "out of memory";
            lua_pop(L, 2);
            if (keys != stack_keys) free(keys);
            return NULL;
          }
          if (keys == stack_keys) memcpy(tmp, stack_keys, count * sizeof(kv_key));
          keys = tmp;
          cap = new_cap;
        }
        keys[count].key = s;
        keys[count].len = len;
        count++;
      }
      if (count > 1) qsort(keys, count, sizeof(kv_key), cmp_kv_key);
      yyjson_mut_val *o = yyjson_mut_obj(d);
      if (!o) {
        *err = "out of memory";
        if (keys != stack_keys) free(keys);
        return NULL;
      }
      for (size_t i = 0; i < count; i++) {
        lua_pushlstring(L, keys[i].key, keys[i].len);
        lua_rawget(L, idx);
        yyjson_mut_val *x = to_val(L, -1, d, depth + 1, err);
        lua_pop(L, 1);
        if (!x) {
          if (keys != stack_keys) free(keys);
          return NULL;
        }
        yyjson_mut_obj_add(o, yyjson_mut_strn(d, keys[i].key, keys[i].len), x);
      }
      if (keys != stack_keys) free(keys);
      return o;
    }
    default: break;
  }
  *err = "type has no JSON representation";
  return NULL;
}

static int l_encode(lua_State *L) {
  luaL_checkany(L, 1);
  const char *err = NULL;
  yyjson_mut_doc *d = yyjson_mut_doc_new(NULL);
  if (!d) return luaL_error(L, "out of memory");
  yyjson_mut_val *v = to_val(L, 1, d, 0, &err);
  size_t len = 0;
  char *out = NULL;
  if (v) {
    yyjson_write_err e = {0};
    yyjson_mut_doc_set_root(d, v);
    out = yyjson_mut_write_opts(d, lua_toboolean(L, 2) ? YYJSON_WRITE_PRETTY_TWO_SPACES : 0, NULL, &len, &e);
    if (!out) err = e.msg ? e.msg : "failed to write JSON";
  }
  yyjson_mut_doc_free(d);
  if (!out) {
    lua_pushnil(L);
    lua_pushstring(L, err);
    return 2;
  }
  lua_pushlstring(L, out, len);
  free(out);
  return 1;
}

static int l_array(lua_State *L) {
  if (lua_isnoneornil(L, 1)) { lua_settop(L, 0); lua_newtable(L); }
  luaL_checktype(L, 1, LUA_TTABLE);
  luaL_getmetatable(L, ARRAY_MT);
  lua_setmetatable(L, 1);
  lua_settop(L, 1);
  return 1;
}

static size_t utf8_seq_len(const unsigned char *p, size_t rem) {
  unsigned char b0 = p[0];
  if (b0 < 0x80) return 1;
  if (b0 >= 0xC2 && b0 <= 0xDF) {
    if (rem >= 2 && (p[1] & 0xC0) == 0x80) return 2;
    return 0;
  }
  if (b0 == 0xE0) {
    if (rem >= 3 && p[1] >= 0xA0 && p[1] <= 0xBF && (p[2] & 0xC0) == 0x80) return 3;
    return 0;
  }
  if ((b0 >= 0xE1 && b0 <= 0xEC) || (b0 >= 0xEE && b0 <= 0xEF)) {
    if (rem >= 3 && (p[1] & 0xC0) == 0x80 && (p[2] & 0xC0) == 0x80) return 3;
    return 0;
  }
  if (b0 == 0xED) {
    if (rem >= 3 && p[1] >= 0x80 && p[1] <= 0x9F && (p[2] & 0xC0) == 0x80) return 3;
    return 0;
  }
  if (b0 == 0xF0) {
    if (rem >= 4 && p[1] >= 0x90 && p[1] <= 0xBF && (p[2] & 0xC0) == 0x80 && (p[3] & 0xC0) == 0x80) return 4;
    return 0;
  }
  if (b0 >= 0xF1 && b0 <= 0xF3) {
    if (rem >= 4 && (p[1] & 0xC0) == 0x80 && (p[2] & 0xC0) == 0x80 && (p[3] & 0xC0) == 0x80) return 4;
    return 0;
  }
  if (b0 == 0xF4) {
    if (rem >= 4 && p[1] >= 0x80 && p[1] <= 0x8F && (p[2] & 0xC0) == 0x80 && (p[3] & 0xC0) == 0x80) return 4;
    return 0;
  }
  return 0;
}

static int l_utf8(lua_State *L) {
  size_t len;
  const char *s = luaL_checklstring(L, 1, &len);
  const unsigned char *p = (const unsigned char *)s;
  size_t i = 0;
  while (i < len) {
    size_t n = utf8_seq_len(p + i, len - i);
    if (n == 0) break;
    i += n;
  }
  if (i == len) {
    lua_pushvalue(L, 1);
    return 1;
  }
  luaL_Buffer b;
  luaL_buffinit(L, &b);
  if (i > 0) luaL_addlstring(&b, s, i);
  while (i < len) {
    size_t run_start = i;
    while (i < len) {
      size_t n = utf8_seq_len(p + i, len - i);
      if (n == 0) break;
      i += n;
    }
    if (i > run_start) luaL_addlstring(&b, s + run_start, i - run_start);
    if (i < len) {
      luaL_addlstring(&b, "\xef\xbf\xbd", 3);
      i++;
    }
  }
  luaL_pushresult(&b);
  return 1;
}

void teia_json_init(lua_State *L) {
  luaL_newmetatable(L, ARRAY_MT);
  lua_pop(L, 1);
  lua_pushcfunction(L, l_encode); lua_setfield(L, -2, "json_encode");
  lua_pushcfunction(L, l_decode); lua_setfield(L, -2, "json_decode");
  lua_pushcfunction(L, l_array); lua_setfield(L, -2, "json_array");
  lua_pushcfunction(L, l_utf8); lua_setfield(L, -2, "utf8");
  push_null(L); lua_setfield(L, -2, "null");
}
