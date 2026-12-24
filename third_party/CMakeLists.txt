# Dependencias de terceiros, todas estaticas e compiladas a partir dos fontes
# deste diretorio. Nada e baixado nem procurado no sistema.
set(BUILD_SHARED_LIBS OFF)
set(BUILD_TESTING OFF)

# As opcoes das libs sao lidas do cache; FORCE garante que valham sempre.
macro(lib_opt name value)
  set(${name} "${value}" CACHE STRING "" FORCE)
  mark_as_advanced(${name})
endmacro()

# --- LuaJIT (usa o proprio Makefile; compila em uma copia no build) ---
find_program(MICO_MAKE NAMES gmake make REQUIRED)
set(LJ_SRC "${CMAKE_CURRENT_SOURCE_DIR}/luajit")
set(LJ_BLD "${CMAKE_CURRENT_BINARY_DIR}/luajit")
set(LJ_LIB "${LJ_BLD}/src/libluajit.a")
file(GLOB_RECURSE LJ_DEPS CONFIGURE_DEPENDS "${LJ_SRC}/src/*.[chS]" "${LJ_SRC}/src/*.dasc" "${LJ_SRC}/src/*.lua")
add_custom_command(
  OUTPUT "${LJ_LIB}"
  COMMAND "${CMAKE_COMMAND}" -E rm -rf "${LJ_BLD}"
  COMMAND "${CMAKE_COMMAND}" -E copy_directory "${LJ_SRC}" "${LJ_BLD}"
  COMMAND "${MICO_MAKE}" -C "${LJ_BLD}/src" -j8 "CC=${CMAKE_C_COMPILER}"
          BUILDMODE=static XCFLAGS=-DLUAJIT_ENABLE_LUA52COMPAT libluajit.a
  DEPENDS ${LJ_DEPS}
  COMMENT "LuaJIT" VERBATIM)
add_custom_target(luajit_build DEPENDS "${LJ_LIB}")
add_library(mico_luajit INTERFACE)
add_dependencies(mico_luajit luajit_build)
# luajit.h e gerado no build, por isso o include aponta para a copia.
target_include_directories(mico_luajit SYSTEM INTERFACE "${LJ_BLD}/src")
target_link_libraries(mico_luajit INTERFACE "${LJ_LIB}" m ${CMAKE_DL_LIBS})

# --- libuv ---
lib_opt(LIBUV_BUILD_SHARED OFF)
lib_opt(LIBUV_BUILD_TESTS OFF)
lib_opt(LIBUV_BUILD_BENCH OFF)
add_subdirectory(libuv EXCLUDE_FROM_ALL)

# --- yyjson / SQLite ---
add_library(mico_yyjson STATIC yyjson/yyjson.c)
target_include_directories(mico_yyjson SYSTEM PUBLIC yyjson)

find_package(Threads REQUIRED)
add_library(mico_sqlite STATIC sqlite/sqlite3.c)
target_include_directories(mico_sqlite SYSTEM PUBLIC sqlite)
target_compile_definitions(mico_sqlite PRIVATE
  SQLITE_DQS=0 SQLITE_OMIT_LOAD_EXTENSION SQLITE_DEFAULT_FOREIGN_KEYS=1 SQLITE_ENABLE_FTS5)
target_link_libraries(mico_sqlite PUBLIC Threads::Threads m)

# --- mbedTLS + libcurl (HTTPS para os providers) ---
lib_opt(ENABLE_PROGRAMS OFF)
lib_opt(ENABLE_TESTING OFF)
lib_opt(GEN_FILES OFF)
lib_opt(MBEDTLS_FATAL_WARNINGS OFF)
lib_opt(TF_PSA_CRYPTO_FATAL_WARNINGS OFF)
lib_opt(USE_STATIC_MBEDTLS_LIBRARY ON)
lib_opt(USE_SHARED_MBEDTLS_LIBRARY OFF)
add_subdirectory(mbedtls EXCLUDE_FROM_ALL)

lib_opt(MBEDTLS_INCLUDE_DIR "${CMAKE_CURRENT_SOURCE_DIR}/mbedtls/include")
lib_opt(MBEDTLS_LIBRARY mbedtls)
lib_opt(MBEDX509_LIBRARY mbedx509)
lib_opt(MBEDCRYPTO_LIBRARY tfpsacrypto)
# Sem Perl o curl pula manpages e testes, que nao foram copiados.
set(CMAKE_DISABLE_FIND_PACKAGE_Perl ON)
lib_opt(BUILD_CURL_EXE OFF)
lib_opt(BUILD_STATIC_LIBS ON)
lib_opt(BUILD_LIBCURL_DOCS OFF)
lib_opt(BUILD_MISC_DOCS OFF)
lib_opt(BUILD_EXAMPLES OFF)
lib_opt(ENABLE_CURL_MANUAL OFF)
lib_opt(CURL_DISABLE_INSTALL ON)
lib_opt(CURL_USE_MBEDTLS ON)
lib_opt(CURL_USE_OPENSSL OFF)
lib_opt(CURL_USE_PKGCONFIG OFF)
foreach(proto DICT FILE FTP GOPHER IMAP IPFS LDAP LDAPS MQTT POP3 RTSP SMB SMTP TELNET TFTP WEBSOCKETS)
  lib_opt(CURL_DISABLE_${proto} ON)
endforeach()
# O caminho dos certificados muda por distro: quem decide e o mico, em runtime.
lib_opt(CURL_CA_BUNDLE none)
lib_opt(CURL_CA_PATH none)
foreach(opt CURL_USE_LIBPSL CURL_USE_LIBSSH2 CURL_USE_LIBSSH CURL_USE_GSSAPI
            CURL_ZLIB CURL_BROTLI CURL_ZSTD USE_NGHTTP2 USE_LIBIDN2)
  lib_opt(${opt} OFF)
endforeach()
add_subdirectory(curl EXCLUDE_FROM_ALL)
