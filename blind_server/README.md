# blind_server

Minimal **"Blind Relay"** sync backend for the knowledge app
(agents.md §4.1) — built with [Dart Frog](https://dartfrog.vgv.dev/).

## What it does (and deliberately does NOT do)

- ✅ Stores **opaque** base64 blobs per `(user_id, timestamp)` in a local
  SQLite database (`sync_data.db`, created on first request in the project
  root).
- ✅ Serves blobs newer than a `since` cursor, oldest first, per user.
- ❌ **Never** parses, decrypts, validates or indexes blob content.
- ❌ No business logic: no merging, no ordering, no CRDT knowledge.
- 🔐 Auth is an MVP placeholder: one static dev token (`dev-token`), or
  whatever the `BLIND_RELAY_TOKEN` environment variable is set to.

If the server or its database were seized, an attacker would learn only
*how many* blobs each user stored, and *when* — nothing else. The
decryption and CRDT merge both happen on the client.

## Run locally

```bash
# one-time: install the Dart Frog CLI
dart pub global activate dart_frog_cli
export PATH="$PATH":"$HOME/.pub-cache/bin"

# from this directory
dart_frog dev
# → serving on http://localhost:8080 (hot-reloads on file changes)
```

Optional: pick another token and/or port.

```bash
BLIND_RELAY_TOKEN=my-secret PORT=8090 dart_frog dev
```

Note: `sqlite3` needs the system SQLite library
(`sudo apt install libsqlite3-dev` on Debian/Ubuntu if it is missing).

## Test with curl

```bash
TOKEN=dev-token   # or $BLIND_RELAY_TOKEN

# 1. POST — store one opaque blob ("Hello" in base64)
curl -i -X POST http://localhost:8080/sync/alice \
  -H "Authorization: Bearer $TOKEN" \
  -H "Content-Type: application/json" \
  -d '{"timestamp": 1690000000, "blob": "SGVsbG8="}'
# → 200 {"status":"received"}

# 2. GET — everything for alice (no cursor)
curl -i "http://localhost:8080/sync/alice?since=0" \
  -H "Authorization: Bearer $TOKEN"
# → 200 [{"timestamp":1690000000,"blob":"SGVsbG8="}]

# 3. GET — incremental: only records STRICTLY newer than the cursor
curl -i "http://localhost:8080/sync/alice?since=1690000000" \
  -H "Authorization: Bearer $TOKEN"
# → 200 []

# 4. GET — a different user sees nothing of alice's data
curl -i "http://localhost:8080/sync/bob?since=0" \
  -H "Authorization: Bearer $TOKEN"
# → 200 []

# 5. No / wrong token → 401
curl -i "http://localhost:8080/sync/alice?since=0"
# → 401 {"error":"unauthorized"}

# 6. Malformed envelope → 400 (blob must be a non-empty string)
curl -i -X POST http://localhost:8080/sync/alice \
  -H "Authorization: Bearer $TOKEN" \
  -H "Content-Type: application/json" \
  -d '{"timestamp": 1690000000}'
# → 400 {"error":"\"blob\" must be a non-empty string"}
```

## Tests

```bash
dart test          # storage layer (ordering, isolation, blind roundtrip)
dart_frog test     # route tests
```

## Production build

```bash
dart_frog build                     # generates build/ (a standalone Dart project)

# JIT run — hooks resolve the SQLite library fresh on every start:
cd build && dart run bin/server.dart

# AOT binary (what the generated Dockerfile does):
cd build && dart compile exe bin/server.dart -o bin/server && ./bin/server
```

Note on SQLite: this project deliberately pins `sqlite3` to **2.x**.
3.x ships SQLite as a Dart build hook (native assets) which
`dart compile exe` rejects; 2.x loads the system `libsqlite3` via plain
FFI instead (with a `libsqlite3.so.0` fallback in `lib/db.dart`). If you
dockerize, give the runtime image that library — replace the generated
`FROM scratch` stage with:

```dockerfile
FROM debian:stable-slim
RUN apt-get update \
  && apt-get install -y --no-install-recommends libsqlite3-0 \
  && rm -rf /var/lib/apt/lists/*
COPY --from=build /app/bin/server /app/bin/
WORKDIR /app
CMD ["/app/bin/server"]
```

## Notes

- CORS is not configured yet — fine for the native/mobile Flutter
  client and curl; the Flutter *web* build will need it later.
- One POST = one immutable record; there is no update/delete by design.
