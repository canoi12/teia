# Gera um .c com os arquivos Lua do runtime embutidos.
# Uso: cmake -DOUT=x.c -DROOT=runtime -DFILES="a.lua|b.lua" -P embed.cmake
string(REPLACE "|" ";" FILES "${FILES}")
set(body "/* Gerado por cmake/embed.cmake. Nao edite. */\n#include \"embed.h\"\n")
set(table "")
set(i 0)
foreach(f IN LISTS FILES)
  file(READ "${ROOT}/${f}" hex HEX)
  string(REGEX REPLACE "([0-9a-f][0-9a-f])" "0x\\1," hex "${hex}")
  # "mico/init.lua" -> "mico"; "mico/sched.lua" -> "mico.sched"
  string(REGEX REPLACE "\\.lua$" "" mod "${f}")
  string(REGEX REPLACE "/init$" "" mod "${mod}")
  string(REPLACE "/" "." mod "${mod}")
  string(APPEND body "static const unsigned char f${i}[] = {${hex}0};\n")
  string(APPEND table "  {\"${mod}\", \"${f}\", f${i}, sizeof f${i} - 1},\n")
  math(EXPR i "${i}+1")
endforeach()
file(WRITE "${OUT}" "${body}const mico_embed mico_embedded[] = {\n${table}  {0, 0, 0, 0}\n};\n")
