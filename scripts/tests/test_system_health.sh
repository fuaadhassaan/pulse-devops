#!/usr/bin/env bash
# Behavioural tests for system_health.sh. Run on Linux: bash scripts/tests/test_system_health.sh
set -euo pipefail

SCRIPT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/system_health.sh"
WORK="$(mktemp -d)"
trap 'rm -rf "${WORK}"' EXIT
LOG="${WORK}/health_log.txt"
pass=0
fail=0

ok() { printf '  ok   %s\n' "$1"; pass=$((pass + 1)); }
bad() { printf '  FAIL %s\n' "$1"; fail=$((fail + 1)); }

# assert DESCRIPTION COMMAND [ARGS...] -> passes when the command succeeds
assert() {
  local desc="$1"
  shift
  if "$@" >/dev/null; then ok "${desc}"; else bad "${desc}"; fi
}

rotation_ok() { [[ -f "${LOG}.1.gz" && -f "${LOG}.2.gz" && ! -e "${LOG}.3.gz" ]]; }
one_line() { [[ "$(wc -l <"${LOG}")" -eq 1 ]]; }

# expect_exit CODE DESCRIPTION -- ARGS...
expect_exit() {
  local want="$1" desc="$2"
  shift 3
  local got=0
  "${SCRIPT}" "$@" >"${WORK}/out" 2>"${WORK}/err" || got=$?
  if [[ "${got}" == "${want}" ]]; then ok "${desc} (exit ${got})"; else bad "${desc}: want exit ${want}, got ${got}"; cat "${WORK}/out" "${WORK}/err"; fi
}

echo "system_health.sh tests"

expect_exit 0 "--help exits 0" -- --help
assert "--help documents --disk" grep -q -- "--disk N" "${WORK}/out"

expect_exit 3 "unknown option is UNKNOWN" -- --bogus
expect_exit 3 "non-numeric threshold is rejected" -- --cpu abc
expect_exit 3 "threshold above 100 is rejected" -- --mem 101
expect_exit 3 "warn above crit is rejected" -- --disk 95 --disk-crit 90
expect_exit 3 "missing option value is rejected" -- --disk

expect_exit 0 "healthy with thresholds at 100%" -- --cpu 100 --mem 100 --disk 100 --log-file "${LOG}"
assert "log line written with status=OK" grep -q "status=OK" "${LOG}"
assert "log line is timestamped" grep -Eq '^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:]{8}' "${LOG}"

# Root filesystem is never 0% used, so --disk 1 must warn; crit stays at 100.
expect_exit 1 "disk over warning threshold returns WARNING" -- --disk 1 --disk-crit 100 --cpu 100 --mem 100 --no-log
assert "[WARNING] line printed" grep -q '^\[WARNING\] Disk usage on /' "${WORK}/out"

expect_exit 2 "memory over critical threshold returns CRITICAL" -- --mem 1 --mem-crit 1 --cpu 100 --disk 100 --no-log
assert "[CRITICAL] line printed" grep -q '^\[CRITICAL\] Memory usage' "${WORK}/out"

expect_exit 0 "--json output" -- --json --cpu 100 --mem 100 --disk 100 --log-file "${WORK}/json.log"
if command -v jq >/dev/null; then
  assert "JSON is valid and complete" jq -e '.status == "OK" and (.disks | length) > 0 and (.top_processes_by_memory | length) == 5 and .cpu.used_percent >= 0' "${WORK}/out"
  assert "JSON line appended to log" jq -e '.status' "${WORK}/json.log"
fi

# Rotation: a tiny max size forces a rotation on every run.
rm -f "${LOG}"*
for _ in 1 2 3 4; do "${SCRIPT}" --cpu 100 --mem 100 --disk 100 --sample 1 --max-log-size 10 --keep 2 --log-file "${LOG}" >/dev/null; done
assert "log rotated and capped at --keep 2" rotation_ok
assert "current log holds only the newest entry" one_line

# Webhook: point it at a local listener and check the payload arrives.
if command -v python3 >/dev/null; then
  python3 - "${WORK}/hook" <<'PY' &
import http.server, sys
out = sys.argv[1]
class H(http.server.BaseHTTPRequestHandler):
    def do_POST(self):
        body = self.rfile.read(int(self.headers["Content-Length"]))
        open(out, "wb").write(body)
        self.send_response(204); self.end_headers()
    def log_message(self, *a): pass
http.server.HTTPServer(("127.0.0.1", 18999), H).handle_request()
PY
  sleep 1
  HEALTH_WEBHOOK_URL=http://127.0.0.1:18999/ "${SCRIPT}" --disk 1 --disk-crit 100 --cpu 100 --mem 100 --no-log >/dev/null || true
  wait
  assert "webhook notified on WARNING" grep -q '"content":"WARNING on' "${WORK}/hook"
fi

printf '\n%d passed, %d failed\n' "${pass}" "${fail}"
((fail == 0))
