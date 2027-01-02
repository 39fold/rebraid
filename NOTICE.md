# Licence notices

Rebraid is licensed under the [MIT licence](LICENSE). The build also includes:

- Odin's standard library and official WebAssembly JavaScript runtime:
  [Zlib licence and copyright notice](licenses/Odin.Zlib.txt).
- Compiler-runtime components:
  [applicable licences and notices](licenses/Odin.compiler-rt.txt).
- Material derived from Synthesis:
  [MIT licence and copyright notice](licenses/Synthesis.MIT.txt).
- [SQLite Wasm 3.55.0](https://sqlite.org/2026/sqlite-wasm-3550000.zip)
  is in the public domain. Its JavaScript header and the
  [Emscripten and musl notices](licenses/SQLite-runtime.txt) cover the runtime.
  The bundled `jswasm/sqlite3.wasm` is unmodified. The ES module has trailing
  whitespace removed. The upstream ZIP's SHA3-256 is
  `68eef3b3770c4ef772997ebd304d1a2eb0e9a6076118f290675c233877013b6a`.

The optional yt-dlp executable and its local JavaScript runtime are installed
separately and are not bundled with Rebraid.
