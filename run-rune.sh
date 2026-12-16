#!/bin/sh
set -eu
cd "$(dirname "$0")"
umask 077
state=${XDG_STATE_HOME:-$HOME/.local/state}/opencode
mkdir -p "$state"
if test ! -f "$state/sessions.db" && test -f "${state%opencode}opencode-zig/sessions.db"; then mv "${state%opencode}opencode-zig/sessions.db" "$state/sessions.db"; fi
export ZIG_DB=${ZIG_DB:-$state/sessions.db}
port=${ZIG_PORT:-4197}
export ZIG_PORT=$port
url=http://127.0.0.1:$port
log="$state/run-rune.log"
say() { printf '[%s] %s\n' "$(date '+%F %T')" "$*" >>"$log"; printf '%s\n' "$*" >&2; }
# Stable per-user password so an already-running backend can be reused
# (and so Rune can authenticate to it) across launches.
pwfile="$state/server-password"
if test -n "${ZIG_SERVER_PASSWORD:-}"; then
    pw=$ZIG_SERVER_PASSWORD
elif test -f "$pwfile"; then
    pw=$(cat "$pwfile")
else
    pw=$(od -An -N32 -tx1 /dev/urandom | tr -d ' \n')
    printf %s "$pw" >"$pwfile"
    chmod 600 "$pwfile"
fi
export ZIG_SERVER_PASSWORD=$pw
probe() { curl -fs --max-time 2 -u "opencode:$pw" "$url/api/info" >/dev/null 2>&1; }
# Resolve the frontend by absolute path: desktop sessions often have a
# minimal PATH without ~/.local/bin, where the bare name is lost.
rune_bin=
for cand in "${OPENCODE_RUNE_BIN:-}" "$(command -v opencode-rune 2>/dev/null || true)" "$HOME/.local/bin/opencode-rune" "$HOME/.local/opt/opencode-rune/Rune.AppImage" /usr/local/bin/opencode-rune /usr/bin/opencode-rune; do
    if test -n "$cand" && test -x "$cand"; then rune_bin=$cand; break; fi
done
if test -z "$rune_bin"; then
    say "opencode-rune not found (looked in PATH, ~/.local/bin, ~/.local/opt/opencode-rune/Rune.AppImage)"
    exit 1
fi
started=0
server=
cleanup() {
    if test "$started" = 1 && test -n "$server"; then
        kill "$server" 2>/dev/null || true
        wait "$server" 2>/dev/null || true
    fi
}
trap cleanup EXIT
trap 'exit 1' TERM INT
if probe; then
    say "reusing backend already listening on $url"
else
    if curl -s --max-time 2 -o /dev/null "$url/api/info"; then
        pid=$(ss -ltnp "sport = :$port" 2>/dev/null | grep -oE 'pid=[0-9]+' | head -1 | cut -d= -f2 || true)
        if test -n "$pid" && test "$(cat /proc/$pid/comm 2>/dev/null)" = "opencode-zig"; then
            say "stopping stale backend pid $pid on :$port (password mismatch)"
            kill "$pid" 2>/dev/null || true
            i=0
            while test $i -lt 50 && kill -0 "$pid" 2>/dev/null; do sleep 0.1; i=$((i + 1)); done
        else
            say "port $port is occupied by another process; leaving it alone"
            exit 1
        fi
    fi
    say "starting backend on $url (log $state/backend.log)"
    out/opencode-zig >>"$state/backend.log" 2>&1 &
    server=$!
    started=1
    i=0
    while test $i -lt 45; do
        if probe; then break; fi
        if ! kill -0 "$server" 2>/dev/null; then
            say "backend exited during startup; see $state/backend.log"
            exit 1
        fi
        sleep 1
        i=$((i + 1))
    done
    if ! probe; then
        say "backend did not become ready within 45s; see $state/backend.log"
        exit 1
    fi
fi
export OPENCODE_SERVER_PASSWORD=$pw
unset ZIG_SERVER_PASSWORD
# Own Rune instance: a stock Rune already running holds the single-instance
# lock keyed on its data folder, so a plain launch hands off to it and exits
# without applying --server. RUNE_DIRS_ROOT gives this entry its own data
# root (hence its own instance), and --app-id (honoured only for rooted
# runs) matches the desktop entry id, so the window groups under it.
export RUNE_DIRS_ROOT=${RUNE_DIRS_ROOT:-$state/rune-dirs}
mkdir -p "$RUNE_DIRS_ROOT"
say "launching $rune_bin --app-id=opencode-zig --server $url"
"$rune_bin" --app-id=opencode-zig --server "$url"
