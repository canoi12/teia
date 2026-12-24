/* JSON <-> Lua on top of yyjson. */
#include "mico.h"
#include <math.h>
#include <stdlib.h>
#include <yyjson.h>

#define ARRAY_MT "mico.json.array"
#define MAX_NEST 128
static char null_key;

static void push_null(lua_State *L) { lua_pushlightuserdata(L, &null_key); }

static void push_val(lua_State *L, yyjson_val *v, int depth) {
  if (depth > MAX_NEST || !lua_checkstack(L, 6)) {
    lua_pushnil(L); /* the caller already rejected documents that are too deep */
    return;
  }
  switch (yyjson_get_type(v)) {
    case YYJSON_TYPE_BOOL: lua_pushboolean(L, yyjson_get_bool(v)); break;
    case YYJSON_TYPE_NUM: lua_pushnumber(L, yyjson_get_num(v)); break;
    case YYJSON_TYPE_STR: lua_pushlstring(L, yyjson_get_str(v), yyjson_get_len(v)); break;
    case YYJSON_TYPE_ARR: {
      size_t i, n; yyjson_val *x;
      lua_createtable(L, (int)yyjson_arr_size(v), 0);
      luaL_getmetatable(L, ARRAY_MT);
      lua_setmetatable(L, -2);
      yyjson_arr_foreach(v, i, n, x) { push_val(L, x, depth + 1); lua_rawseti(L, -2, (int)i + 1); }
      break;
    }
    case YYJSON_TYPE_OBJ: {
      size_t i, n; yyjson_val *k, *x;
      lua_createtable(L, 0, (int)yyjson_obj_size(v));
      yyjson_obj_foreach(v, i, n, k, x) {
        lua_pushlstring(L, yyjson_get_str(k), yyjson_get_len(k));
        push_val(L, x, depth + 1);
        lua_rawset(L, -3);
      }
      break;
    }
    default: push_null(L);
  }
}

static int nesting(yyjson_val *v, int d) {
  if (d > MAX_NEST) return d;
  int m = d; size_t i, n; yyjson_val *k, *x;
  if (yyjson_is_arr(v)) yyjson_arr_foreach(v, i, n, x) { int c = nesting(x, d + 1); if (c > m) m = c; }
  if (yyjson_is_obj(v)) yyjson_obj_foreach(v, i, n, k, x) { int c = nesting(x, d + 1); if (c > m) m = c; }
  return m;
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
  if (nesting(yyjson_doc_get_root(doc), 0) > MAX_NEST) {
    yyjson_doc_free(doc);
    lua_pushnil(L);
    lua_pushliteral(L, "JSON nested too deeply");
    return 2;
  }
  push_val(L, yyjson_doc_get_root(doc), 0);
  yyjson_doc_free(doc);
  return 1;
}

/* Returns NULL and sets *err on failure (no longjmp, so the doc does not leak). */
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
      yyjson_mut_val *o = yyjson_mut_obj(d);
      for (lua_pushnil(L); lua_next(L, idx); lua_pop(L, 1)) {
        if (lua_type(L, -2) != LUA_TSTRING) { *err = "object keys must be strings"; lua_pop(L, 2); return NULL; }
        s = lua_tolstring(L, -2, &len);
        yyjson_mut_val *x = to_val(L, -1, d, depth + 1, err);
        if (!x) { lua_pop(L, 2); return NULL; }
        yyjson_mut_obj_add(o, yyjson_mut_strn(d, s, len), x);
      }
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

void mico_json_init(lua_State *L) {
  luaL_newmetatable(L, ARRAY_MT);
  lua_pop(L, 1);
  lua_pushcfunction(L, l_encode); lua_setfield(L, -2, "json_encode");
  lua_pushcfunction(L, l_decode); lua_setfield(L, -2, "json_decode");
  lua_pushcfunction(L, l_array); lua_setfield(L, -2, "json_array");
  push_null(L); lua_setfield(L, -2, "null");
}
