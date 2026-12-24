#!/bin/sh
# Behavior only visible from outside: exit codes, signals, orphans and crashes.
set -u
M=$1; T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
export MICO_DB="$T/m.db"
die() { echo "FAILED: $1" >&2; exit 1; }
alive() { kill -0 "$1" 2>/dev/null; }
waitfile() { i=0; while [ ! -s "$1" ]; do i=$((i+1)); [ $i -gt 50 ] && die "file $1"; sleep 0.1; done; }
REG='mico.agent.register("sh",{command=function(o) return {argv={"sh","-c",o.prompt}} end});'

"$M" --version | grep -q '^mico ' || die version
"$M" -e 'return 7'; [ $? -eq 7 ] || die "script exit code"
"$M" -e 'error("x")' 2>/dev/null; [ $? -eq 1 ] || die "script error"
"$M" -e 'local' 2>/dev/null; [ $? -eq 2 ] || die "syntax error"
"$M" -e 'coroutine.yield()' 2>/dev/null </dev/null; [ $? -eq 70 ] || die "stuck script"
MICO_DEPTH=3 "$M" -e 'assert(mico.exec({"true"}).error:find("depth"))' || die "depth"

# require resolves from the script's directory, not the current one
mkdir "$T/s" "$T/evil"; echo 'return "good"' > "$T/s/dep.lua"; echo 'return "evil"' > "$T/evil/dep.lua"
echo 'assert(require("dep") == "good"); assert(arg[1] == "a b")' > "$T/s/main.lua"
(cd "$T/evil" && "$M" "$T/s/main.lua" "a b") || die "require"

# script ends with a worker running: nothing is orphaned
"$M" -e "$REG mico.spawn('sh',{prompt='echo \$\$ > $T/p1; exec sleep 60'}); mico.sleep(0.3)" || die "end with worker"
alive "$(cat "$T/p1")" && die "orphan at script end"

# SIGINT
"$M" -e "$REG mico.spawn('sh',{prompt='echo \$\$ > $T/p2; exec sleep 60'}):wait() print('NOPE')" > "$T/out" & pid=$!
waitfile "$T/p2"; kill -INT $pid; wait $pid; [ $? -eq 130 ] || die "exit code on SIGINT"
alive "$(cat "$T/p2")" && die "orphan on SIGINT"
grep -q NOPE "$T/out" && die "script went on after SIGINT"

# kill -9: the next run marks the task as interrupted
"$M" -e "$REG mico.spawn('sh',{prompt='echo \$\$ > $T/p3; exec sleep 5'}):wait()" & pid=$!
waitfile "$T/p3"; kill -9 $pid; wait $pid 2>/dev/null
"$M" tasks > "$T/tasks"; kill "$(cat "$T/p3")"
grep -q interrupted "$T/tasks" || die "interrupted task"
[ "$(grep -c cancelled "$T/tasks")" -eq 2 ] || die "cancelled tasks"
"$M" show 1 | grep -q 'cancelled' || die show
"$M" show 999 2>/dev/null && die "show of a missing task"
echo "cli ok"
