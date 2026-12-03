/// Installs the platform-appropriate sqflite implementation at startup.
///
/// ONE CODEBASE, PER-PLATFORM DRIVER (agents.md 3.2): [DatabaseHelper] always
/// talks to the same sqflite API — only the factory installed by
/// [installDatabaseFactory] differs:
///
/// ┌ Web               → sqflite_common_ffi_web (SQLite in WASM, files in
/// │                                     IndexedDB, run in a shared worker)
/// │ Windows / Linux   → sqflite_common_ffi    (the plugin has NO native
/// │                                     implementation on these OSes —
/// │                                     the exact "databaseFactory not
/// │                                     initialized" crash without it)
/// └ Android / iOS / macOS → sqflite plugin, auto-registered by the platform
///                           shell — no-op.
///
/// Call ONCE at the very top of main(), BEFORE any DatabaseHelper access.
///
/// The conditional export keeps dart:ffi (used by sqflite_common_ffi) out of
/// web builds and dart:io out of them entirely: web compiles only
/// database_factory_web.dart, native builds only database_factory_io.dart.
export 'database_factory_io.dart'
    if (dart.library.js_interop) 'database_factory_web.dart';
