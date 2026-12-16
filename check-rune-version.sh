#!/bin/sh
# Compare the Zig service's pinned protocol version against the CLI bundled
# inside the installed Rune AppImage. Run after any Rune update: on drift,
# bump pub const version in src/net/service.zig to the bundled version,
# rebuild, and re-run the test suite. The explicit --server launch path
# (run-rune.sh / the KDE entry) does not gate on this version; the pin only
# matters when Rune adopts the service as its background service.
set -eu
cd "$(dirname "$0")"
appimage=${OPENCODE_RUNE_APPIMAGE:-$HOME/.local/opt/opencode-rune/Rune.AppImage}
if ! test -x "$appimage"; then
    echo "Rune AppImage not found at $appimage" >&2
    exit 2
fi
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
(cd "$tmp" && "$appimage" --appimage-extract 'usr/share/opencode-rune/opencode-cli.version' >/dev/null 2>&1)
bundled=$(cat "$tmp/squashfs-root/usr/share/opencode-rune/opencode-cli.version")
pin=$(sed -n 's/.*pub const version = "\([^"]*\)".*/\1/p' src/net/service.zig | head -1)
echo "bundled CLI version: $bundled"
echo "zig service pin:     $pin"
if test "$bundled" = "$pin"; then
    echo "MATCH: background-service adoption will accept this backend"
else
    echo "DRIFT: bump the pin in src/net/service.zig to $bundled, rebuild, re-run tests" >&2
    exit 1
fi
