#!/bin/sh
# Behavior only visible from outside: exit codes, signals, orphans and crashes.
set -u
T_BIN=$1; T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
export TEIA_DB="$T/t.db"
die() { echo "FAILED: $1" >&2; exit 1; }
alive() { kill -0 "$1" 2>/dev/null; }
waitfile() { i=0; while [ ! -s "$1" ]; do i=$((i+1)); [ $i -gt 50 ] && die "file $1"; sleep 0.1; done; }
REG='teia.agent.register("sh",{command=function(o) return {argv={"sh","-c",o.prompt}} end});'

"$T_BIN" --version | grep -q '^teia ' || die version
"$T_BIN" -e 'return 7'; [ $? -eq 7 ] || die "script exit code"
"$T_BIN" -e 'error("x")' 2>/dev/null; [ $? -eq 1 ] || die "script error"
"$T_BIN" -e 'local' 2>/dev/null; [ $? -eq 2 ] || die "syntax error"
"$T_BIN" -e 'coroutine.yield()' 2>/dev/null </dev/null; [ $? -eq 70 ] || die "stuck script"
TEIA_DEPTH=3 "$T_BIN" -e 'assert(teia.exec({"true"}).error:find("depth"))' || die "depth"

# require resolves from the script's directory, not the current one
mkdir "$T/s" "$T/evil"; echo 'return "good"' > "$T/s/dep.lua"; echo 'return "evil"' > "$T/evil/dep.lua"
echo 'assert(require("dep") == "good"); assert(arg[1] == "a b")' > "$T/s/main.lua"
(cd "$T/evil" && "$T_BIN" "$T/s/main.lua" "a b") || die "require"

# script ends with a worker running: nothing is orphaned
"$T_BIN" -e "$REG teia.spawn('sh',{prompt='echo \$\$ > $T/p1; exec sleep 60'}); teia.sleep(0.3)" || die "end with worker"
alive "$(cat "$T/p1")" && die "orphan at script end"

# SIGINT
"$T_BIN" -e "$REG teia.spawn('sh',{prompt='echo \$\$ > $T/p2; exec sleep 60'}):wait() print('NOPE')" > "$T/out" & pid=$!
waitfile "$T/p2"; kill -INT $pid; wait $pid; [ $? -eq 130 ] || die "exit code on SIGINT"
alive "$(cat "$T/p2")" && die "orphan on SIGINT"
grep -q NOPE "$T/out" && die "script went on after SIGINT"

# kill -9: the next run marks the task as interrupted
"$T_BIN" -e "$REG teia.spawn('sh',{prompt='echo \$\$ > $T/p3; exec sleep 5'}):wait()" & pid=$!
waitfile "$T/p3"; kill -9 $pid; wait $pid 2>/dev/null
"$T_BIN" tasks > "$T/tasks"; kill "$(cat "$T/p3")"
grep -q interrupted "$T/tasks" || die "interrupted task"
[ "$(grep -c cancelled "$T/tasks")" -eq 2 ] || die "cancelled tasks"
"$T_BIN" show 1 | grep -q 'cancelled' || die show
"$T_BIN" show 999 2>/dev/null && die "show of a missing task"

# The runtime tree on disk: the built-ins found in it, its files in both layouts, and who may plant one.
SRC=$(cd "$(dirname "$0")/.." && pwd)
mkdir "$T/empty"
names() { env -u TEIA_RUNTIME -u MICO_RUNTIME TEIA_CONFIG_DIR="$T/empty" "$T_BIN" "$1" | awk '{printf "%s ", $1}'; }
[ "$(names agents)" = "agy aranha claude codex hermes opencode pi " ] || die "built-in agents: $(names agents)"
[ "$(names providers)" = "cline deepseek gemini groq litellm lmstudio ollama openai openrouter " ] || die "built-in providers: $(names providers)"
FILES='local u = require("teia.util"); assert(#u.runtime_file("extensions.md") > 0 and #u.runtime_file("preact.js") > 0)'
env -u TEIA_RUNTIME -u MICO_RUNTIME "$T_BIN" -e "$FILES" || die "runtime files of the build"
TEIA_RUNTIME="$SRC/runtime" "$T_BIN" -e "$FILES" || die "runtime files of the source"
TEIA_RUNTIME="$T/empty" "$T_BIN" --version 2>/dev/null && die "a runtime without boot.lua"
if [ "$(id -u)" -ne 0 ] && command -v chmod >/dev/null; then
  mkdir "$T/shared"; cp "$T_BIN" "$T/shared/teia"; cp -R "$(dirname "$T_BIN")/runtime" "$T/shared/runtime"
  chmod 0755 "$T/shared/runtime"
  env -u TEIA_RUNTIME -u MICO_RUNTIME "$T/shared/teia" --version >/dev/null || die "runtime beside a copy"
  for mode in 0775 0757 0777; do
    chmod $mode "$T/shared/runtime"
    env -u TEIA_RUNTIME -u MICO_RUNTIME "$T/shared/teia" --version >/dev/null 2>"$T/refused" && die "runtime with mode $mode"
    grep -q 'refusing the runtime' "$T/refused" || die "refusal: $(cat "$T/refused")"
  done
fi

# Installed: works away from the build, and installing again takes away what is gone.
if command -v cmake >/dev/null; then
  P="$T/pre fix"
  install_teia() { (umask 002; cmake --install "$(dirname "$T_BIN")" --prefix "$P") >"$T/install" 2>&1 || die "install: $(cat "$T/install")"; }
  mkdir -p "$P/bin"; ln -s "$T_BIN" "$P/bin/teia"
  install_teia
  [ -f "$P/bin/teia" ] && [ ! -L "$P/bin/teia" ] && [ -f "$T_BIN" ] || die "a link to the build survives an install"
  touch "$P/share/teia/runtime/teia/agents/gone.lua"
  install_teia
  [ ! -e "$P/share/teia/runtime/teia/agents/gone.lua" ] || die "a stale file survives an install"
  [ "$(ls "$P")" = "bin
share" ] && [ "$(ls "$P/bin")" = teia ] || die "installed more than teia: $(cat "$T/install")"
  env -u TEIA_RUNTIME -u MICO_RUNTIME "$P/bin/teia" -e "$FILES
    assert(require('teia.core').runtime:sub(-27) == '/pre fix/share/teia/runtime' or error(require('teia.core').runtime))" || die "installed teia"
fi

# MCP stdio server over pipes: CLI validation + real JSON-RPC 2.0 session
export TEIA_CONFIG_DIR="$T/cfg"
mkdir -p "$T/cfg" "$T/mcp_proj"
"$T_BIN" mcp --bogus 2>/dev/null && die "mcp unknown flag"
"$T_BIN" mcp --cwd "$T/missing_dir" 2>/dev/null && die "mcp missing cwd"
"$T_BIN" mcp --bot 999 2>/dev/null && die "mcp invalid bot"

cat > "$T/mcp_proj/hello.lua" <<'EOF'
local function greet_user(name)
  return "hello " .. name
end
return greet_user
EOF

cat <<'EOF' | "$T_BIN" mcp --cwd "$T/mcp_proj" --groups search,orchestration > "$T/mcp.out" 2> "$T/mcp.err"
{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2024-11-05","capabilities":{},"clientInfo":{"name":"test","version":"1.0"}}}
{"jsonrpc":"2.0","method":"notifications/initialized"}
{"jsonrpc":"2.0","id":2,"method":"tools/list"}
{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"list_dir","arguments":{}}}
{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"outline_file","arguments":{"path":"hello.lua"}}}
EOF
[ $? -eq 0 ] || die "mcp exit code"
[ ! -s "$T/mcp.err" ] || die "mcp unexpected stderr: $(cat "$T/mcp.err")"

"$T_BIN" -e '
local lines = {}
for line in io.lines("'"$T/mcp.out"'") do lines[#lines + 1] = line end
assert(#lines == 4, "expected 4 JSON-RPC responses, got " .. #lines)
local r1 = assert(teia.json.decode(lines[1]))
assert(r1.id == 1 and r1.result.protocolVersion == "2024-11-05" and r1.result.serverInfo.name == "teia")
local r2 = assert(teia.json.decode(lines[2]))
assert(r2.id == 2 and type(r2.result.tools) == "table")
local names = {}
for _, t in ipairs(r2.result.tools) do names[t.name] = true end
assert(names.list_dir and names.outline_file and names.delegate and not names.edit_file)
local r3 = assert(teia.json.decode(lines[3]))
assert(r3.id == 3 and r3.result.isError == false and r3.result.content[1].text:find("hello.lua", 1, true))
local r4 = assert(teia.json.decode(lines[4]))
assert(r4.id == 4 and r4.result.isError == false and r4.result.content[1].text:find("greet_user", 1, true))
' || die "mcp json-rpc verification"
echo "cli ok"
