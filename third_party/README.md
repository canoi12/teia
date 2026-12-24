# third_party

Fontes oficiais, sem modificação de código. Só foram removidos testes, documentação e
programas de exemplo que não entram no build.

| Lib | Versão | Origem | SHA-256 do pacote | Licença |
|---|---|---|---|---|
| LuaJIT | v2.1 @ `b82d612fe6d4` | github.com/LuaJIT/LuaJIT | `f3d3ac2702e8fac5e7db30d8ac8092e5180113f769d6f5ae0ac88d1f79c2ae9e` | MIT |
| libuv | 1.53.0 | github.com/libuv/libuv | `279f3f67a24bb9921fe999ca6cd5e332fade8d515873ef9ba054b70e70a31d9e` | MIT |
| yyjson | 0.13.0 | github.com/ibireme/yyjson | `34e0f62a2bc11ab20d601e8ca1cc2b2079503aa45119a19133d89d19b94a0fae` | MIT |
| SQLite | 3.55.0 | sqlite.org (amalgamation) | `c3408626159420e3096ff78825648787eb92e3e1250ecbae1ea096cfeb1fd782` | domínio público |
| curl | 8.24.0 | github.com/curl/curl | `879678355aba249bff88332d297dae28c606dbd435720faa52d166c2abf15ef4` | curl (estilo MIT) |
| Mbed TLS | 4.1.2 | github.com/Mbed-TLS/mbedtls | `392215e5e4846df04e2f4c4516079303bd73edde837d8f3e68fb4d4d7ddf0126` | Apache-2.0 ou GPL-2.0+ |

Os textos das licenças estão no diretório de cada lib (o do SQLite, no topo de `sqlite3.c`).
Ao distribuir o binário, distribua também esses avisos.

O curl é compilado só com HTTP e HTTPS. Os certificados raiz são os do sistema
(ou os de `$SSL_CERT_FILE`).
