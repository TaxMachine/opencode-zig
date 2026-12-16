#!/bin/sh
# Regression fixtures for the Zig server. Run from anywhere:
#
#   sh packages/server-zig/test/run.sh            build, then run every check
#   sh packages/server-zig/test/run.sh check_mcp  only checks whose name contains "mcp"
#
# Each check_* script builds on test/lib/harness.py: it starts its own server
# on a random port with an isolated profile, an in-memory database and local
# provider fixtures, asserts on real responses, and prints what it verified.
# None of them contacts a live model or the user's own OpenCode data.
#
# ZIG_TEST_TMP names the scratch directory (defaults to /tmp/opencode).
# ZIG_TEST_TIMEOUT is the per-check limit in seconds (default 40).
# test/soak.py is a longer opt-in memory soak; see its header.
set -eu
cd "$(dirname "$0")/.."
build=1
case "${1:-}" in
	--no-build) build=0; shift ;;
esac
[ "$build" -eq 0 ] || sh build.sh >/dev/null
mkdir -p "${ZIG_TEST_TMP:-/tmp/opencode}"
filter="${1:-}"
pass=0
fail=0
failed=""
for check in test/check_*.py; do
	case "$check" in *"$filter"*) ;; *) continue ;; esac
	log=$(mktemp)
	if timeout "${ZIG_TEST_TIMEOUT:-40}" python3 "$check" >"$log" 2>&1; then
		pass=$((pass + 1))
	else
		fail=$((fail + 1))
		failed="$failed $check"
		printf 'FAIL %s\n' "$check"
		tail -n 6 "$log" | cut -c1-200
	fi
	rm -f "$log"
done
printf '%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ] || {
	printf 'failed:%s\n' "$failed"
	exit 1
}
