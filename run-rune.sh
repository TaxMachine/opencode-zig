#!/bin/sh
set -eu
cd "$(dirname "$0")"
umask 077
state=${XDG_STATE_HOME:-$HOME/.local/state}/opencode
mkdir -p "$state"
if test ! -f "$state/sessions.db" && test -f "${state%opencode}opencode-zig/sessions.db"; then mv "${state%opencode}opencode-zig/sessions.db" "$state/sessions.db"; fi
export ZIG_DB=${ZIG_DB:-$state/sessions.db}
export ZIG_PORT=${ZIG_PORT:-4197}
export ZIG_SERVER_PASSWORD=$(od -An -N32 -tx1 /dev/urandom | tr -d ' \n')
url=http://127.0.0.1:$ZIG_PORT
out/opencode-zig &
server=$!
trap 'kill "$server" 2>/dev/null || :; wait "$server" || :' EXIT
trap 'exit 1' TERM INT
printf 'user = "opencode:%s"\n' "$ZIG_SERVER_PASSWORD" | curl --config - --fail --silent --show-error --retry 15 --retry-delay 1 --retry-connrefused "$url/api/info" >/dev/null
export OPENCODE_SERVER_PASSWORD=$ZIG_SERVER_PASSWORD
unset ZIG_CHAT_KEY ZIG_SERVER_PASSWORD
opencode-rune --server "$url"
