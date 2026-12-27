/* teia --sandbox: runs untrusted Lua code.
 *
 * The security boundary is the process, not the Lua environment: before reading the code, the
 * child gives up everything except computing and talking over pipes 0, 1 and 2. Whoever
 * escapes Lua is still trapped here, and the core validates every request it receives. */
#include "teia.h"
#include <stdio.h>

#ifdef _WIN32
int teia_sandbox_main(void) {
  fputs("isolation unavailable: unsupported system or architecture\n", stderr);
  return 1;
}
#else
#include <errno.h>
#include <stdlib.h>
#include <string.h>
#include <sys/resource.h>
#include <unistd.h>
#include <luajit.h>

#if defined(__SANITIZE_ADDRESS__)
#define TEIA_ASAN 1 /* reserves terabytes of address space, so RLIMIT_AS is not an option */
#endif

#ifdef __linux__
#include <linux/audit.h>
#include <linux/filter.h>
#include <linux/seccomp.h>
#include <stddef.h>
#include <sys/mman.h>
#include <sys/prctl.h>
#include <sys/syscall.h>

#if defined(__x86_64__)
#define ARCH_OK AUDIT_ARCH_X86_64
#elif defined(__aarch64__)
#define ARCH_OK AUDIT_ARCH_AARCH64
#endif

#ifdef ARCH_OK
#define LD(field) BPF_STMT(BPF_LD | BPF_W | BPF_ABS, offsetof(struct seccomp_data, field))
#define RET(v) BPF_STMT(BPF_RET | BPF_K, v)
#define DENY RET(SECCOMP_RET_ERRNO | EPERM)
#define ALLOW(nr) BPF_JUMP(BPF_JMP | BPF_JEQ | BPF_K, nr, 0, 1), RET(SECCOMP_RET_ALLOW)
/* low 32 bits of args[n] (both architectures are little-endian) */
#define ARG(n) BPF_STMT(BPF_LD | BPF_W | BPF_ABS, offsetof(struct seccomp_data, args[n]))

static const char *lock_syscalls(void) {
  static struct sock_filter f[] = {
    LD(arch),
    BPF_JUMP(BPF_JMP | BPF_JEQ | BPF_K, ARCH_OK, 1, 0),
    RET(SECCOMP_RET_KILL_PROCESS),
    LD(nr),
    /* read only from the input pipe */
    BPF_JUMP(BPF_JMP | BPF_JEQ | BPF_K, __NR_read, 0, 4),
    ARG(0), BPF_JUMP(BPF_JMP | BPF_JEQ | BPF_K, 0, 0, 1), RET(SECCOMP_RET_ALLOW), DENY,
    /* write only to 1 and 2 */
    BPF_JUMP(BPF_JMP | BPF_JEQ | BPF_K, __NR_write, 0, 5),
    ARG(0), BPF_JUMP(BPF_JMP | BPF_JEQ | BPF_K, 1, 1, 0),
    BPF_JUMP(BPF_JMP | BPF_JEQ | BPF_K, 2, 0, 1), RET(SECCOMP_RET_ALLOW), DENY,
    /* memory yes, executable memory no */
    BPF_JUMP(BPF_JMP | BPF_JEQ | BPF_K, __NR_mmap, 1, 0),
    BPF_JUMP(BPF_JMP | BPF_JEQ | BPF_K, __NR_mprotect, 0, 4),
    ARG(2), BPF_JUMP(BPF_JMP | BPF_JSET | BPF_K, PROT_EXEC, 0, 1), DENY, RET(SECCOMP_RET_ALLOW),
    ALLOW(__NR_munmap), ALLOW(__NR_mremap), ALLOW(__NR_madvise), ALLOW(__NR_brk),
    ALLOW(__NR_futex), ALLOW(__NR_clock_gettime), ALLOW(__NR_gettimeofday), ALLOW(__NR_getrandom),
#ifdef __NR_time
    ALLOW(__NR_time),
#endif
#ifdef TEIA_ASAN
    ALLOW(__NR_sigaltstack),
#endif
    ALLOW(__NR_rt_sigreturn), ALLOW(__NR_rt_sigprocmask), ALLOW(__NR_exit), ALLOW(__NR_exit_group),
    DENY,
  };
  struct sock_fprog p = {sizeof f / sizeof *f, f};
  if (prctl(PR_SET_NO_NEW_PRIVS, 1, 0, 0, 0)) return "no_new_privs";
  if (prctl(PR_SET_SECCOMP, SECCOMP_MODE_FILTER, &p)) return "seccomp";
  return NULL;
}
#endif
#endif

static void limit(int what, rlim_t n) {
  struct rlimit r;
  if (getrlimit(what, &r)) return;
  if (r.rlim_max == RLIM_INFINITY || r.rlim_max > n) r.rlim_max = n;
  r.rlim_cur = r.rlim_max;
  setrlimit(what, &r);
}

/* Returns NULL or what failed. Without isolation, nothing runs. */
static const char *lockdown(void) {
  limit(RLIMIT_CPU, TEIA_SANDBOX_CPU_S);
  limit(RLIMIT_CORE, 0);
  limit(RLIMIT_FSIZE, 0);
#ifndef TEIA_ASAN
  limit(RLIMIT_AS, TEIA_SANDBOX_MEM);
#endif
#if defined(__linux__) && defined(ARCH_OK)
  if (syscall(__NR_close_range, 3u, ~0u, 0u)) {
    long maxfd = sysconf(_SC_OPEN_MAX);
    if (maxfd <= 0 || maxfd > 65536) maxfd = 65536;
    for (int fd = 3; fd < (int)maxfd; fd++) close(fd);
  }
  return lock_syscalls();
#else
  return "unsupported system or architecture";
#endif
}

static int l_lockdown(lua_State *L) {
  const char *e = lockdown();
  if (e) return luaL_error(L, "isolation unavailable: %s", e);
  return 0;
}

static int l_read_line(lua_State *L) { /* without the \n; nil at the end */
  static char buf[65536];
  static size_t pos, len;
  luaL_Buffer b;
  luaL_buffinit(L, &b);
  int has_bytes = 0;
  for (;;) {
    if (pos == len) {
      ssize_t n = read(0, buf, sizeof buf);
      if (n < 0 && errno == EINTR) continue;
      if (n <= 0) {
        if (!has_bytes) return 0;
        luaL_pushresult(&b);
        return 1;
      }
      pos = 0;
      len = (size_t)n;
    }
    char *nl = memchr(buf + pos, '\n', len - pos);
    size_t n = nl ? (size_t)(nl - buf) - pos : len - pos;
    if (n) {
      luaL_addlstring(&b, buf + pos, n);
      has_bytes = 1;
    }
    pos += n;
    if (nl) { pos++; luaL_pushresult(&b); return 1; }
  }
}

static int l_write_line(lua_State *L) {
  size_t n;
  lua_settop(L, 1);
  luaL_checkstring(L, 1);
  lua_pushliteral(L, "\n");
  lua_concat(L, 2);
  const char *s = lua_tolstring(L, 1, &n);
  while (n) {
    ssize_t w = write(1, s, n);
    if (w < 0 && errno == EINTR) continue;
    if (w <= 0) _exit(1); /* the core is gone */
    s += w;
    n -= (size_t)w;
  }
  return 0;
}

static int open_core(lua_State *L) {
  static const luaL_Reg fns[] = {{"lockdown", l_lockdown}, {"read_line", l_read_line},
                                 {"write_line", l_write_line}, {"hrtime", teia_hrtime}, {NULL, NULL}};
  lua_newtable(L);
  luaL_setfuncs(L, fns, 0);
  teia_json_init(L);
  teia_push_runtime(L);
  return 1;
}

static int run(lua_State *L) {
  static const luaL_Reg libs[] = {{"", luaopen_base}, {"package", luaopen_package}, {"table", luaopen_table},
    {"string", luaopen_string}, {"math", luaopen_math}, {"bit", luaopen_bit}, {"os", luaopen_os},
    {"debug", luaopen_debug}, {NULL, NULL}}; /* no io, ffi or jit */
  for (const luaL_Reg *l = libs; l->func; l++) {
    lua_pushcfunction(L, l->func);
    lua_pushstring(L, l->name);
    lua_call(L, 1, 0);
  }
  teia_preload(L, open_core);
  lua_getglobal(L, "require");
  lua_pushliteral(L, "teia.sandbox");
  lua_call(L, 1, 0);
  return 0;
}

#ifdef TEIA_ASAN
/* Same memory limit as RLIMIT_AS gives the normal build. */
static void *capped_alloc(void *ud, void *p, size_t old, size_t n) {
  static size_t used;
  if (!n) {
    free(p);
    used -= old;
    return NULL;
  }
  if (n > TEIA_SANDBOX_MEM || (used - old) > TEIA_SANDBOX_MEM - n) return NULL;
  void *q = realloc(p, n);
  if (q) used = used - old + n;
  return q;
}
#define new_state() lua_newstate(capped_alloc, NULL)
#else
#define new_state() luaL_newstate()
#endif

int teia_sandbox_main(void) {
  lua_State *L = new_state();
  if (!L) return 70;
  luaJIT_setmode(L, 0, LUAJIT_MODE_ENGINE | LUAJIT_MODE_OFF); /* no machine code generation */
  if (lua_cpcall(L, run, NULL)) {
    const char *e = lua_tostring(L, -1);
    if (!e) e = "unknown error";
    if (write(2, e, strlen(e)) < 0) _exit(70);
    _exit(70);
  }
  _exit(0); /* no atexit: nothing here needs cleanup */
}
#endif
