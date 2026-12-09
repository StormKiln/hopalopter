#!/usr/bin/env bash
# End-to-end sync against the local backend (make e2e-local).
#   1. start backend-local (CDN serving the UITestContent fixture), wait until it answers
#   2. family-create-local -> pairing link; UI test "device 1" pairs, plays a story from the CDN,
#      syncs
#   3. check the server's state (make local-dump) and the CDN log
#   4. new pairing code; UI test "device 2" (fresh fixture) pairs and must show the same family
# The backend is stopped on exit. Logs: $E2E_LOG_DIR (default: a temp dir, kept on failure).
set -euo pipefail

cd "$(dirname "$0")/.."
ROOT=$PWD
LOG_DIR=${E2E_LOG_DIR:-$(mktemp -d "${TMPDIR:-/tmp}/mwp-e2e.XXXXXX")}
BACKEND_LOG=$LOG_DIR/backend.log
API=http://127.0.0.1:8787
PORTS=(5005 8787 8788)
backend_pid=""
ok=0

port_open() { (exec 3<>/dev/tcp/127.0.0.1/"$1") 2>/dev/null; }

descendants() { # <pid>: all child processes, recursively
	local child
	for child in $(pgrep -P "$1" 2>/dev/null || true); do
		echo "$child"
		descendants "$child"
	done
}

# Only what this script started: the backend script and everything under it (never whatever
# else may own a port).
stop_backend() {
	[ -n "$backend_pid" ] || return 0
	local pids
	pids="$backend_pid $(descendants "$backend_pid" | tr '\n' ' ')"
	kill $pids 2>/dev/null || true
	wait "$backend_pid" 2>/dev/null || true
	backend_pid=""
}
cleanup() {
	trap - EXIT INT TERM
	stop_backend
	if [ "$ok" = 1 ]; then
		[ -n "${E2E_LOG_DIR:-}" ] || rm -rf "$LOG_DIR"
	else
		echo "e2e-local FAILED. Logs kept in $LOG_DIR" >&2
	fi
}

# Checked before the trap exists: a refusal here must not touch the port's owner.
for port in "${PORTS[@]}"; do
	if port_open "$port"; then
		echo "port $port is already in use (is 'make backend-local' running?)" >&2
		exit 2
	fi
done
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

echo "==> starting the local backend (log: $BACKEND_LOG)"
CDN_ROOT=$ROOT/App/Resources/UITestContent scripts/backend-local.sh >"$BACKEND_LOG" 2>&1 &
backend_pid=$!

# Healthy = every port accepts connections and an unauthenticated POST /sync answers 401.
healthy=0
for _ in $(seq 1 150); do
	kill -0 "$backend_pid" 2>/dev/null || { echo "backend exited:" >&2; cat "$BACKEND_LOG" >&2; exit 1; }
	if port_open 5005 && port_open 8787 && port_open 8788; then
		code=$(curl -s -o /dev/null -w '%{http_code}' -X POST -d '{}' "$API/sync" || true)
		if [ "$code" = 401 ]; then healthy=1; break; fi
	fi
	sleep 0.2
done
[ "$healthy" = 1 ] || { echo "backend did not become healthy" >&2; cat "$BACKEND_LOG" >&2; exit 1; }

json_field() { python3 -I -c 'import json,sys; print(json.loads([l for l in sys.stdin if l.startswith("{")][-1])[sys.argv[1]])' "$1"; }

echo "==> creating a family"
created=$(make -s family-create-local ARGS=--json)
FAMILY=$(json_field familyId <<<"$created")
LINK1=$(json_field url <<<"$created")

run_device() { # <test method> <pairing link>
	TEST_RUNNER_MWP_E2E=1 TEST_RUNNER_MWP_PAIR_LINK="$2" make app-test-e2e ONLY="$1" \
		>"$LOG_DIR/$1.log" 2>&1 || {
		echo "$1 FAILED:" >&2
		grep -E "error:|failed|Test Case.*(passed|failed)" "$LOG_DIR/$1.log" | tail -20 >&2
		return 1
	}
	# A skipped test (MWP_E2E not honoured) must not count as a pass.
	if ! grep -q "Executed 1 test, with 0 failures" "$LOG_DIR/$1.log" ||
		grep -qE "Test Case .* skipped|[0-9]+ tests? skipped|with [0-9]+ tests? skipped" "$LOG_DIR/$1.log"; then
		echo "$1 did not run to a pass (skipped or not executed); see $LOG_DIR/$1.log" >&2
		return 1
	fi
	echo "$1 passed"
}

echo "==> device 1: pair, play story 2 (streamed), sync"
run_device testDevice1PairsPlaysAndSyncs "$LINK1"

echo "==> checking the server"
make -s local-dump FAMILY="$FAMILY" >"$LOG_DIR/dump.json"
python3 -I "$ROOT/scripts/e2e_check.py" "$LOG_DIR/dump.json" "$BACKEND_LOG"

echo "==> device 2: a fresh device joins with a new code"
created=$(make -s family-pair-code-local FAMILY="$FAMILY" ARGS=--json)
LINK2=$(json_field url <<<"$created")
run_device testDevice2ConvergesOnTheSameFamily "$LINK2"

ok=1
echo "e2e-local: PASSED"
