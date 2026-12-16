# OpenCode Zig Backend

A standalone Zig rewrite of the OpenCode backend service for the native
OpenCode Rune frontend. No TypeScript service, Bun, or Node is involved:
provider discovery/inference, auth, sessions, MCP, tools, and the
goal/context-mode/decisions-governor plugins (compiled to WASM) are all
implemented natively in Zig.

## Requirements

- Zig 0.16
- System libraries: libevent, sqlite3, libcurl, libtsm
  (Fedora paths are baked into build.sh; adjust if yours differ)
- Wasmtime 48.0.11 C API is downloaded by build.sh on first build
  (sha256-checked) into out/runtime/

## Build

Memory-capped (recommended when other heavy processes are running):

    systemd-run --user --pipe --wait --same-dir -p MemoryMax=1050M -p MemorySwapMax=0 -p Nice=10 /bin/sh build.sh

Or plain:

    ./build.sh

Builds plugins/*.zig to WASM and links out/opencode-zig.

## Run

    ./run-rune.sh                      # Zig backend + Rune frontend pointed at it
    ./out/opencode-zig                 # backend only (env: ZIG_PORT, ZIG_DB, ZIG_SERVER_PASSWORD)
    ./out/opencode-zig serve --service # register as the local background service Rune adopts

serve --service writes the standard registration
($XDG_STATE_HOME/opencode/service.json) so a normal Rune launch adopts
this service instead of spawning the bundled TypeScript CLI.

## KDE desktop app

packaging/opencode-zig.desktop + packaging/opencode-zig.svg install a
distinct "OpenCode Zig" launcher entry. Adjust the absolute Exec path to
your checkout location, then copy them to ~/.local/share/applications/
and ~/.local/share/icons/hicolor/scalable/apps/.

## Configuration and state

Uses the same directories as OpenCode, so it can replace the default
binary seamlessly:

- config: $XDG_CONFIG_HOME/opencode/ (opencode.jsonc etc.)
- state: $XDG_STATE_HOME/opencode/sessions.db
- cache: $XDG_CACHE_HOME/opencode/

The original OpenCode database is attached read-only where applicable;
all writes go to the Zig overlay database. Thinking-effort variants are
generated per model (see variants.zig) and shown by the frontend.

## Updates

Rune updates replace the whole AppImage (frontend + bundled TS CLI).
Launching through run-rune.sh passes an explicit --server, which bypasses
the adoption version gate, so frontend updates do not disturb this
backend. After any Rune update, run ./check-rune-version.sh: on drift,
bump the pin in src/net/service.zig, rebuild, and re-run the suite (new
frontend builds may also need backend route deltas). To freeze the
frontend instead, turn off update checks in Rune settings
(app.checkForUpdates) and update manually on your own schedule.

## Tests

    sh test/run.sh            # full fixture suite (local providers only)
    sh test/run.sh mcp        # subset by name fragment
    python3 test/soak.py      # opt-in memory soak (3 x 200 turns)
