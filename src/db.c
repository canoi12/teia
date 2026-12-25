/* Minimal SQLite: db:exec(sql) and db:query(sql, ...) -> rows. */
#include "teia.h"
#include <math.h>
#include <sqlite3.h>

#define DB_MT "teia.db"
typedef struct { sqlite3 *h; } db_ud;

static sqlite3 *check(lua_State *L) {
  db_ud *u = luaL_checkudata(L, 1, DB_MT);
  if (!u->h) luaL_error(L, "database is closed");
  return u->h;
}

static int l_open(lua_State *L) {
  const char *path = luaL_checkstring(L, 1);
  db_ud *u = lua_newuserdata(L, sizeof *u);
  u->h = NULL;
  luaL_getmetatable(L, DB_MT);
  lua_setmetatable(L, -2);
  if (sqlite3_open(path, &u->h) != SQLITE_OK) {
    lua_pushnil(L);
    lua_pushfstring(L, "%s: %s", path, sqlite3_errmsg(u->h));
    sqlite3_close(u->h);
    u->h = NULL;
    return 2;
  }
  sqlite3_busy_timeout(u->h, 5000);
  return 1;
}

static int l_exec(lua_State *L) {
  sqlite3 *h = check(L);
  if (sqlite3_exec(h, luaL_checkstring(L, 2), NULL, NULL, NULL) != SQLITE_OK)
    return luaL_error(L, "sqlite: %s", sqlite3_errmsg(h));
  return 0;
}

static int l_query(lua_State *L) {
  sqlite3 *h = check(L);
  size_t len;
  const char *sql = luaL_checklstring(L, 2, &len);
  int nargs = lua_gettop(L) - 2, rc;
  sqlite3_stmt *st;
  if (sqlite3_prepare_v2(h, sql, (int)len, &st, NULL) != SQLITE_OK)
    return luaL_error(L, "sqlite: %s", sqlite3_errmsg(h));
  if (!st) { lua_newtable(L); return 1; }
  if (sqlite3_bind_parameter_count(st) != nargs) {
    sqlite3_finalize(st);
    return luaL_error(L, "sqlite: wrong number of parameters");
  }
  for (int i = 1; i <= nargs; i++) {
    int a = i + 2;
    switch (lua_type(L, a)) {
      case LUA_TNUMBER: {
        double n = lua_tonumber(L, a);
        if (n == floor(n) && fabs(n) < 9007199254740992.0) sqlite3_bind_int64(st, i, (sqlite3_int64)n);
        else sqlite3_bind_double(st, i, n);
        break;
      }
      case LUA_TBOOLEAN: sqlite3_bind_int(st, i, lua_toboolean(L, a)); break;
      case LUA_TSTRING: {
        const char *s = lua_tolstring(L, a, &len);
        sqlite3_bind_text(st, i, s, (int)len, SQLITE_TRANSIENT);
        break;
      }
      default: sqlite3_bind_null(st, i);
    }
  }
  lua_newtable(L);
  for (int row = 1; (rc = sqlite3_step(st)) == SQLITE_ROW; row++) {
    int n = sqlite3_column_count(st);
    lua_createtable(L, 0, n);
    for (int c = 0; c < n; c++) {
      switch (sqlite3_column_type(st, c)) {
        case SQLITE_NULL: continue;
        case SQLITE_INTEGER:
        case SQLITE_FLOAT: lua_pushnumber(L, sqlite3_column_double(st, c)); break;
        default: {
          const char *s = sqlite3_column_blob(st, c);
          lua_pushlstring(L, s ? s : "", (size_t)sqlite3_column_bytes(st, c));
        }
      }
      lua_setfield(L, -2, sqlite3_column_name(st, c));
    }
    lua_rawseti(L, -2, row);
  }
  sqlite3_finalize(st);
  if (rc != SQLITE_DONE) return luaL_error(L, "sqlite: %s", sqlite3_errmsg(h));
  return 1;
}

static int l_last_id(lua_State *L) {
  lua_pushnumber(L, (lua_Number)sqlite3_last_insert_rowid(check(L)));
  return 1;
}

static int l_close(lua_State *L) {
  db_ud *u = luaL_checkudata(L, 1, DB_MT);
  sqlite3_close(u->h);
  u->h = NULL;
  return 0;
}

void teia_db_init(lua_State *L) {
  luaL_newmetatable(L, DB_MT);
  lua_pushvalue(L, -1); lua_setfield(L, -2, "__index");
  lua_pushcfunction(L, l_exec); lua_setfield(L, -2, "exec");
  lua_pushcfunction(L, l_query); lua_setfield(L, -2, "query");
  lua_pushcfunction(L, l_last_id); lua_setfield(L, -2, "last_id");
  lua_pushcfunction(L, l_close); lua_setfield(L, -2, "close");
  lua_pushcfunction(L, l_close); lua_setfield(L, -2, "__gc");
  lua_pop(L, 1);
  lua_pushcfunction(L, l_open); lua_setfield(L, -2, "db");
}
