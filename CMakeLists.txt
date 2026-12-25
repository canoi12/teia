cmake_minimum_required(VERSION 3.20)
project(mico VERSION 0.1.0 LANGUAGES C)

if(NOT CMAKE_BUILD_TYPE)
  set(CMAKE_BUILD_TYPE Release CACHE STRING "" FORCE)
endif()
set(CMAKE_EXPORT_COMPILE_COMMANDS ON)

add_subdirectory(third_party)

file(GLOB_RECURSE MICO_LUA RELATIVE "${CMAKE_SOURCE_DIR}/runtime" CONFIGURE_DEPENDS "runtime/*.lua")
list(TRANSFORM MICO_LUA PREPEND "${CMAKE_SOURCE_DIR}/runtime/" OUTPUT_VARIABLE MICO_LUA_ABS)
string(REPLACE ";" "|" MICO_LUA_ARG "${MICO_LUA}")
# Files served by `mico ui`, as name=path relative to runtime/.
set(MICO_ASSETS
  "index.html=mico/ui/index.html"
  "app.js=mico/ui/app.js"
  "app.css=mico/ui/app.css"
  "api.js=mico/ui/api.js"
  "chat.js=mico/ui/chat.js"
  "canvas.js=mico/ui/canvas.js"
  "graph.js=mico/ui/graph.js"
  "physics.js=mico/ui/physics.js"
  "fx.js=mico/ui/fx.js"
  "overlay.js=mico/ui/overlay.js"
  "layout.js=mico/ui/layout.js"
  "sidebar.js=mico/ui/sidebar.js"
  "focus.js=mico/ui/focus.js"
  "palette.js=mico/ui/palette.js"
  "bot.js=mico/ui/bot.js"
  "task.js=mico/ui/task.js"
  "usage.js=mico/ui/usage.js"
  "skills_panel.js=mico/ui/skills_panel.js"
  "settings_panel.js=mico/ui/settings_panel.js"
  "picker.js=mico/ui/picker.js"
  "plan.js=mico/ui/plan.js"
  "sketch.js=mico/ui/sketch.js"
  "botdoc.js=mico/ui/botdoc.js"
  "filetree.js=mico/ui/filetree.js"
  "filegrid.js=mico/ui/filegrid.js"
  "explorer.js=mico/ui/explorer.js"
  "highlight.js=mico/ui/highlight.js"
  "markdown.js=mico/ui/markdown.js"
  "voice.js=mico/ui/voice.js"
  "preact.js=../third_party/htm/standalone.module.js")
set(MICO_ASSET_ABS ${MICO_ASSETS})
list(TRANSFORM MICO_ASSET_ABS REPLACE "^[^=]*=" "${CMAKE_SOURCE_DIR}/runtime/")
string(REPLACE ";" "|" MICO_ASSET_ARG "${MICO_ASSETS}")
add_custom_command(
  OUTPUT "${CMAKE_BINARY_DIR}/embedded.c"
  COMMAND "${CMAKE_COMMAND}" "-DOUT=${CMAKE_BINARY_DIR}/embedded.c"
          "-DROOT=${CMAKE_SOURCE_DIR}/runtime" "-DFILES=${MICO_LUA_ARG}" "-DASSETS=${MICO_ASSET_ARG}"
          -P "${CMAKE_SOURCE_DIR}/cmake/embed.cmake"
  DEPENDS ${MICO_LUA_ABS} ${MICO_ASSET_ABS} cmake/embed.cmake
  COMMENT "Embedding Lua runtime" VERBATIM)

add_executable(mico src/main.c src/process.c src/json.c src/db.c src/http.c src/fs.c src/sandbox.c src/serve.c "${CMAKE_BINARY_DIR}/embedded.c")
target_include_directories(mico PRIVATE src)
target_compile_definitions(mico PRIVATE _GNU_SOURCE MICO_VERSION="${PROJECT_VERSION}")
set_target_properties(mico PROPERTIES C_STANDARD 11 C_EXTENSIONS ON)
target_compile_options(mico PRIVATE -Wall -Wextra -Wno-unused-parameter)
target_link_libraries(mico PRIVATE mico_luajit uv_a mico_yyjson mico_sqlite libcurl_static)
add_dependencies(mico luajit_build)
if(CMAKE_C_COMPILER_ID STREQUAL "GNU")
  target_link_options(mico PRIVATE -static-libgcc)
endif()

option(MICO_SANITIZE "ASan + UBSan on mico's own code" OFF)
if(MICO_SANITIZE)
  target_compile_options(mico PRIVATE -fsanitize=address,undefined -g -fno-omit-frame-pointer)
  target_link_options(mico PRIVATE -fsanitize=address,undefined)
endif()

enable_testing()
add_test(NAME runtime COMMAND "${CMAKE_COMMAND}" -E env "MICO_DB=:memory:" $<TARGET_FILE:mico> "${CMAKE_SOURCE_DIR}/tests/run.lua")
add_test(NAME cli COMMAND sh "${CMAKE_SOURCE_DIR}/tests/cli.sh" $<TARGET_FILE:mico>)
find_package(Python3 COMPONENTS Interpreter QUIET)
if(Python3_FOUND)
  add_test(NAME ui COMMAND Python3::Interpreter "${CMAKE_SOURCE_DIR}/tests/ui.py" $<TARGET_FILE:mico>)
  add_test(NAME webchat COMMAND Python3::Interpreter "${CMAKE_SOURCE_DIR}/tests/webchat.py" $<TARGET_FILE:mico>)
  add_test(NAME daemon COMMAND Python3::Interpreter "${CMAKE_SOURCE_DIR}/tests/daemon.py" $<TARGET_FILE:mico>)
  add_test(NAME agent COMMAND Python3::Interpreter "${CMAKE_SOURCE_DIR}/tests/agent.py" $<TARGET_FILE:mico>)
endif()
