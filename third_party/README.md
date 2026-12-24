# third_party

Official sources with no code changes. Only tests, documentation and sample programs that the
build does not use were removed.

| Library | Version | Origin | Package SHA-256 | License |
|---|---|---|---|---|
| LuaJIT | v2.1 @ `b82d612fe6d4` | github.com/LuaJIT/LuaJIT | `f3d3ac2702e8fac5e7db30d8ac8092e5180113f769d6f5ae0ac88d1f79c2ae9e` | MIT |
| libuv | 1.53.0 | github.com/libuv/libuv | `279f3f67a24bb9921fe999ca6cd5e332fade8d515873ef9ba054b70e70a31d9e` | MIT |
| yyjson | 0.13.0 | github.com/ibireme/yyjson | `34e0f62a2bc11ab20d601e8ca1cc2b2079503aa45119a19133d89d19b94a0fae` | MIT |
| SQLite | 3.55.0 | sqlite.org (amalgamation) | `c3408626159420e3096ff78825648787eb92e3e1250ecbae1ea096cfeb1fd782` | public domain |
| htm + Preact | htm 3.1.1, `preact/standalone.module.js` | unpkg.com/htm@3.1.1 | `72284e8e9079c87817145df1110f74e8a2aa040b2fc384922e18dfcb46fc1fd7` (the file) | Apache-2.0 (htm, `LICENSE`), MIT (Preact, `LICENSE-preact`) |
| curl | 8.24.0 | github.com/curl/curl | `879678355aba249bff88332d297dae28c606dbd435720faa52d166c2abf15ef4` | curl (MIT-style) |
| Mbed TLS | 4.1.2 | github.com/Mbed-TLS/mbedtls | `392215e5e4846df04e2f4c4516079303bd73edde837d8f3e68fb4d4d7ddf0126` | Apache-2.0 or GPL-2.0+ |

The license texts are in each library's directory (SQLite's is at the top of `sqlite3.c`).
When you distribute the binary, distribute these notices too.

curl is built with HTTP and HTTPS only. Root certificates come from the system
(or from `$SSL_CERT_FILE`).
