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
# Files served by `teia ui`, as name=path relative to runtime/.
set(TEIA_ASSETS
  "index.html=teia/ui/index.html"
  "app.js=teia/ui/app.js"
  "app.css=teia/ui/app.css"
  "api.js=teia/ui/api.js"
  "chat.js=teia/ui/chat.js"
  "canvas.js=teia/ui/canvas.js"
  "graph.js=teia/ui/graph.js"
  "physics.js=teia/ui/physics.js"
  "fx.js=teia/ui/fx.js"
  "overlay.js=teia/ui/overlay.js"
  "layout.js=teia/ui/layout.js"
  "sidebar.js=teia/ui/sidebar.js"
  "focus.js=teia/ui/focus.js"
  "palette.js=teia/ui/palette.js"
  "bot.js=teia/ui/bot.js"
  "task.js=teia/ui/task.js"
  "usage.js=teia/ui/usage.js"
  "skills_panel.js=teia/ui/skills_panel.js"
  "settings_panel.js=teia/ui/settings_panel.js"
  "picker.js=teia/ui/picker.js"
  "plan.js=teia/ui/plan.js"
  "sketch.js=teia/ui/sketch.js"
  "widget.js=teia/ui/widget.js"
  "botdoc.js=teia/ui/botdoc.js"
  "filetree.js=teia/ui/filetree.js"
  "filegrid.js=teia/ui/filegrid.js"
  "explorer.js=teia/ui/explorer.js"
  "highlight.js=teia/ui/highlight.js"
  "markdown.js=teia/ui/markdown.js"
  "voice.js=teia/ui/voice.js"
  "preact.js=../third_party/htm/standalone.module.js"
  "pi_approval.js=teia/agents/pi_approval.js")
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

add_executable(teia src/main.c src/process.c src/json.c src/db.c src/http.c src/fs.c src/sandbox.c src/serve.c "${CMAKE_BINARY_DIR}/embedded.c")
target_include_directories(teia PRIVATE src)
target_compile_definitions(teia PRIVATE _GNU_SOURCE TEIA_VERSION="${PROJECT_VERSION}-alpha.1")
set_target_properties(teia PROPERTIES C_STANDARD 11 C_EXTENSIONS ON)
target_compile_options(teia PRIVATE -Wall -Wextra -Wno-unused-parameter)
target_link_libraries(teia PRIVATE teia_luajit uv_a teia_yyjson teia_sqlite libcurl_static)
if(WIN32)
  target_link_libraries(teia PRIVATE ws2_32 iphlpapi psapi userenv dbghelp crypt32 bcrypt advapi32)
  if(MSVC)
    target_sources(teia PRIVATE cmake/teia.manifest)
  else()
    target_sources(teia PRIVATE cmake/teia.rc)
  endif()
endif()
add_dependencies(teia luajit_build)
if(CMAKE_C_COMPILER_ID STREQUAL "GNU")
  target_link_options(teia PRIVATE -static-libgcc)
endif()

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
  add_test(NAME ui COMMAND Python3::Interpreter "${CMAKE_SOURCE_DIR}/tests/ui.py" $<TARGET_FILE:teia>)
  add_test(NAME webchat COMMAND Python3::Interpreter "${CMAKE_SOURCE_DIR}/tests/webchat.py" $<TARGET_FILE:teia>)
  if(NOT WIN32)
    add_test(NAME daemon COMMAND Python3::Interpreter "${CMAKE_SOURCE_DIR}/tests/daemon.py" $<TARGET_FILE:teia>)
    add_test(NAME agent COMMAND Python3::Interpreter "${CMAKE_SOURCE_DIR}/tests/agent.py" $<TARGET_FILE:teia>)
  endif()
endif()
