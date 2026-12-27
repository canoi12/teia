cmake_minimum_required(VERSION 3.20)
project(teia VERSION 0.1.0 LANGUAGES C)

if(NOT CMAKE_BUILD_TYPE)
  set(CMAKE_BUILD_TYPE Release CACHE STRING "" FORCE)
endif()
set(CMAKE_EXPORT_COMPILE_COMMANDS ON)

add_subdirectory(third_party)

file(GLOB_RECURSE TEIA_LUA RELATIVE "${CMAKE_SOURCE_DIR}/runtime" CONFIGURE_DEPENDS "runtime/*.lua")
list(TRANSFORM TEIA_LUA PREPEND "${CMAKE_SOURCE_DIR}/runtime/" OUTPUT_VARIABLE TEIA_LUA_ABS)
string(REPLACE ";" "|" TEIA_LUA_ARG "${TEIA_LUA}")
# Data files kept in the binary, as name=path relative to runtime/.
set(TEIA_ASSETS
  "preact.js=../third_party/htm/standalone.module.js"
  "pi_approval.js=teia/agents/pi_approval.js"
  "extensions.md=../docs/extensions.md")
set(TEIA_ASSET_ABS ${TEIA_ASSETS})
list(TRANSFORM TEIA_ASSET_ABS REPLACE "^[^=]*=" "${CMAKE_SOURCE_DIR}/runtime/")
string(REPLACE ";" "|" TEIA_ASSET_ARG "${TEIA_ASSETS}")
add_custom_command(
  OUTPUT "${CMAKE_BINARY_DIR}/embedded.c"
  COMMAND "${CMAKE_COMMAND}" "-DOUT=${CMAKE_BINARY_DIR}/embedded.c"
          "-DROOT=${CMAKE_SOURCE_DIR}/runtime" "-DFILES=${TEIA_LUA_ARG}" "-DASSETS=${TEIA_ASSET_ARG}"
          -P "${CMAKE_SOURCE_DIR}/cmake/embed.cmake"
  DEPENDS ${TEIA_LUA_ABS} ${TEIA_ASSET_ABS} cmake/embed.cmake
  COMMENT "Embedding Lua runtime" VERBATIM)

# The runtime tree goes beside the binary, where it looks for it. Kept in step on every build
# without removing it first: a running daemon reads it.
add_custom_target(teia_ui
  COMMAND "${CMAKE_COMMAND}" "-DSOURCE=${CMAKE_SOURCE_DIR}" "-DDEST=${CMAKE_BINARY_DIR}/runtime"
          -P "${CMAKE_SOURCE_DIR}/cmake/runtime.cmake"
  COMMENT "Copying the runtime tree" VERBATIM)

add_executable(teia src/main.c src/process.c src/json.c src/db.c src/http.c src/fs.c src/sandbox.c src/serve.c src/tls.c "${CMAKE_BINARY_DIR}/embedded.c")
target_include_directories(teia PRIVATE src)
target_compile_definitions(teia PRIVATE _GNU_SOURCE TEIA_VERSION="${PROJECT_VERSION}-alpha.1")
set_target_properties(teia PROPERTIES C_STANDARD 11 C_EXTENSIONS ON
  RUNTIME_OUTPUT_DIRECTORY "$<1:${CMAKE_BINARY_DIR}>") # beside runtime/, whatever the generator
target_compile_options(teia PRIVATE -Wall -Wextra -Wno-unused-parameter)
target_link_libraries(teia PRIVATE teia_luajit uv_a teia_yyjson teia_sqlite libcurl_static mbedtls mbedx509 tfpsacrypto)
if(WIN32)
  target_link_libraries(teia PRIVATE ws2_32 iphlpapi psapi userenv dbghelp crypt32 bcrypt advapi32)
  if(MSVC)
    target_sources(teia PRIVATE cmake/teia.manifest)
  else()
    target_sources(teia PRIVATE cmake/teia.rc)
  endif()
endif()
add_dependencies(teia luajit_build teia_ui)
if(CMAKE_C_COMPILER_ID STREQUAL "GNU")
  target_link_options(teia PRIVATE -static-libgcc)
endif()

# bin/teia and share/teia/runtime, where the binary also looks. The tree is the one of the build, kept in
# step in the same way: install(DIRECTORY) would leave behind what is gone, and it would be discovered later.
# A link to the build there would be left as it is, for looking the same as what it points to.
install(CODE "set(old \"\$ENV{DESTDIR}\${CMAKE_INSTALL_PREFIX}/bin/$<TARGET_FILE_NAME:teia>\")
  if(IS_SYMLINK \"\${old}\")
    file(REMOVE \"\${old}\")
  endif()")
install(PROGRAMS $<TARGET_FILE:teia> DESTINATION bin)
install(CODE "execute_process(COMMAND \"${CMAKE_COMMAND}\" \"-DTREE=${CMAKE_BINARY_DIR}/runtime\"
  \"-DDEST=\$ENV{DESTDIR}\${CMAKE_INSTALL_PREFIX}/share/teia/runtime\"
  -P \"${CMAKE_SOURCE_DIR}/cmake/runtime.cmake\" COMMAND_ERROR_IS_FATAL ANY)")

option(TEIA_SANITIZE "ASan + UBSan on teia's own code" OFF)
if(TEIA_SANITIZE)
  target_compile_options(teia PRIVATE -fsanitize=address,undefined -g -fno-omit-frame-pointer)
  target_link_options(teia PRIVATE -fsanitize=address,undefined)
endif()

enable_testing()
add_test(NAME runtime COMMAND "${CMAKE_COMMAND}" -E env "TEIA_DB=:memory:" $<TARGET_FILE:teia> "${CMAKE_SOURCE_DIR}/tests/run.lua")
if(NOT WIN32)
  add_test(NAME cli COMMAND sh "${CMAKE_SOURCE_DIR}/tests/cli.sh" $<TARGET_FILE:teia>)
endif()
find_package(Python3 COMPONENTS Interpreter QUIET)
if(Python3_FOUND)
  add_test(NAME layers COMMAND Python3::Interpreter "${CMAKE_SOURCE_DIR}/tests/layers.py" $<TARGET_FILE:teia>)
  add_test(NAME ui COMMAND Python3::Interpreter "${CMAKE_SOURCE_DIR}/tests/ui.py" $<TARGET_FILE:teia>)
  add_test(NAME webchat COMMAND Python3::Interpreter "${CMAKE_SOURCE_DIR}/tests/webchat.py" $<TARGET_FILE:teia>)
  if(NOT WIN32)
    add_test(NAME lan COMMAND Python3::Interpreter "${CMAKE_SOURCE_DIR}/tests/lan.py" $<TARGET_FILE:teia>)
    add_test(NAME daemon COMMAND Python3::Interpreter "${CMAKE_SOURCE_DIR}/tests/daemon.py" $<TARGET_FILE:teia>)
    add_test(NAME agent COMMAND Python3::Interpreter "${CMAKE_SOURCE_DIR}/tests/agent.py" $<TARGET_FILE:teia>)
  endif()
endif()
