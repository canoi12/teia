# Building & Testing

## Prerequisites & Dependencies

All you need is CMake, `make`, and a C compiler. Third-party dependencies (LuaJIT, libuv, yyjson,
SQLite, curl, Mbed TLS, Preact + htm) live in [third_party/](../third_party/README.md) and are
linked statically.

Running the tests also needs Python 3 (building does not): without it `ctest` silently skips the Python suites.

## Linux (Primary)

```sh
cmake -S . -B build
cmake --build build --target teia -j
ctest --test-dir build --output-on-failure -j3
```

The `build/teia` binary depends only on libc. The rest of teia is the runtime tree (the Lua files, the
web page and what goes with them), which the build copies to `build/runtime/`. teia does not
start without it (`teia --version` says which one it uses, or what is wrong), so to move or distribute the binary, take the `runtime` directory along, beside it
(or in `../share/teia/runtime`). Found that way, it must belong to you or root and not be writable by
group or others (`chmod -R go-w runtime`). A link to `build/teia` is fine. The binary needs a glibc at least as new as the build machine's: to distribute it, build on an older distro.

### Installing

```sh
cmake --install build --prefix ~/.local
```

This puts `bin/teia` and `share/teia/runtime` there. Run it again after a build to update: files that are gone
from teia are removed from that `runtime` directory, so keep nothing of yours in it. An installed teia is not touched
by builds, so prefer it for the background service: run `~/.local/bin/teia daemon install` once, and
`teia reload` after each update. Without `--prefix` it goes to `/usr/local`, which needs root.

Both use the same database unless `TEIA_DB` says otherwise. A build whose database version is newer upgrades it, and
then the installed teia refuses to open it until it is updated too.

### Developer Tab & `teia dev install`

To do all of it in one step — configure, build, `cmake --install` into your prefix, and restart the daemon so
the new code is live — use **Settings → Developer** in the page, or run, on Linux:

```sh
teia dev install ~/Sources/teia          # the checkout to build
teia dev install ~/Sources/teia --prefix ~/.local
teia dev install ~/Sources/teia --no-reload  # build and install only
teia dev install ~/Sources/teia --now        # restart at once, stopping who is working
```

The repository defaults to the current directory when it is a teia checkout, else to the saved `dev.repo`. The
prefix is derived from where `teia` itself is installed (`<prefix>/bin/teia`), else `~/.local`, and can be saved in
`prefs.json` as `dev.prefix`. Only Linux, because the daemon that is restarted only exists there. The daemon must
run the binary that was installed; if it runs another one, teia installs and tells you to run
`<prefix>/bin/teia daemon install`.

### Sanitizers (ASan & UBSan)

Changes to C code should pass a clean build and test run with AddressSanitizer and
UndefinedBehaviorSanitizer enabled:

```sh
cmake -S . -B build-asan -DTEIA_SANITIZE=ON
cmake --build build-asan --target teia -j
ctest --test-dir build-asan --output-on-failure -j3
```

## macOS (Experimental)

macOS builds are tested via CI targeting macOS 11.0+:

```sh
MACOSX_DEPLOYMENT_TARGET=11.0 cmake -S . -B build
cmake --build build --target teia -j
./build/teia --version
ctest --test-dir build --output-on-failure -j3
```

## Windows (Experimental)

Windows builds use MSYS2 UCRT64 (MinGW-w64) and are tested via CI. In an **MSYS2 UCRT64** shell
with `mingw-w64-ucrt-x86_64-gcc`, `mingw-w64-ucrt-x86_64-cmake`, `mingw-w64-ucrt-x86_64-make`, and
`mingw-w64-ucrt-x86_64-python` installed:

```sh
cmake -S . -B build -G "MinGW Makefiles"
cmake --build build --target teia -j
./build/teia.exe --version
ctest --test-dir build --output-on-failure -j2
```

> **Note:** `run_lua` seccomp isolation and `teia daemon install` (systemd) are Linux-only.

## Development Workflow Tips

- **`TEIA_RUNTIME`:** Run `TEIA_RUNTIME=$PWD/runtime build/teia ...` to load Lua files and
  `runtime/teia/ui/` assets directly from disk without rebuilding. Rebuild before running `ctest`
  or finishing, as tests use the copy in `build/runtime`. A change to the page shows without restarting
  `teia ui`; one to a Lua file needs a restart. Restart (or `teia reload`) after every build or install: Lua files are read when
  first needed, so a teia left running could mix two versions.
- **`TEIA_DB`:** Set `TEIA_DB` to a scratch file (or `:memory:`) when testing by hand so you do not
  touch `~/.local/state/teia/teia.db`.
- **`TEIA_CONFIG_DIR`:** Point `TEIA_CONFIG_DIR` at an empty directory to test without relying on
  your personal `~/.config/teia` configuration.
