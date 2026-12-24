#!/bin/sh
# Comportamentos que so aparecem de fora: codigos de saida, sinais, orfaos e queda.
set -u
M=$1; T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
export MICO_DB="$T/m.db"
die() { echo "FALHOU: $1" >&2; exit 1; }
alive() { kill -0 "$1" 2>/dev/null; }
waitfile() { i=0; while [ ! -s "$1" ]; do i=$((i+1)); [ $i -gt 50 ] && die "arquivo $1"; sleep 0.1; done; }
REG='mico.agent.register("sh",{command=function(o) return {argv={"sh","-c",o.prompt}} end});'

"$M" --version | grep -q '^mico ' || die version
"$M" -e 'return 7'; [ $? -eq 7 ] || die "codigo de saida do script"
"$M" -e 'error("x")' 2>/dev/null; [ $? -eq 1 ] || die "erro do script"
"$M" -e 'local' 2>/dev/null; [ $? -eq 2 ] || die "erro de sintaxe"
"$M" -e 'coroutine.yield()' 2>/dev/null </dev/null; [ $? -eq 70 ] || die "script preso"
MICO_DEPTH=3 "$M" -e 'assert(mico.exec({"true"}).error:find("profundidade"))' || die "profundidade"

# require vem do diretorio do script, nao do diretorio atual
mkdir "$T/s" "$T/evil"; echo 'return "bom"' > "$T/s/dep.lua"; echo 'return "mau"' > "$T/evil/dep.lua"
echo 'assert(require("dep") == "bom"); assert(arg[1] == "a b")' > "$T/s/main.lua"
(cd "$T/evil" && "$M" "$T/s/main.lua" "a b") || die "require"

# script termina com worker rodando: nada fica orfao
"$M" -e "$REG mico.spawn('sh',{prompt='echo \$\$ > $T/p1; exec sleep 60'}); mico.sleep(0.3)" || die "fim com worker"
alive "$(cat "$T/p1")" && die "orfao no fim do script"

# SIGINT
"$M" -e "$REG mico.spawn('sh',{prompt='echo \$\$ > $T/p2; exec sleep 60'}):wait() print('NAO')" > "$T/out" & pid=$!
waitfile "$T/p2"; kill -INT $pid; wait $pid; [ $? -eq 130 ] || die "codigo no SIGINT"
alive "$(cat "$T/p2")" && die "orfao no SIGINT"
grep -q NAO "$T/out" && die "script seguiu depois do SIGINT"

# kill -9: a proxima execucao marca a tarefa como interrompida
"$M" -e "$REG mico.spawn('sh',{prompt='echo \$\$ > $T/p3; exec sleep 5'}):wait()" & pid=$!
waitfile "$T/p3"; kill -9 $pid; wait $pid 2>/dev/null
"$M" tasks > "$T/tasks"; kill "$(cat "$T/p3")"
grep -q interrupted "$T/tasks" || die "tarefa interrompida"
[ "$(grep -c cancelled "$T/tasks")" -eq 2 ] || die "tarefas canceladas"
"$M" show 1 | grep -q 'cancelled' || die show
"$M" show 999 2>/dev/null && die "show inexistente"
echo "cli ok"
