#!/usr/bin/env bash
# ---------------------------------------------------------------------------
# Small load test to prove SERVICE autoscaling (1 -> 2 tasks) works.
#
# WHERE TO RUN THIS (the client): from OUTSIDE the VPC, against the public
# HTTPS URL served by the ALB. Best options, in order:
#   1. AWS CloudShell (same region ap-southeast-1) — free, no install, low latency.
#   2. A small EC2 instance in ap-southeast-1 — for higher sustained throughput.
#   3. Your laptop — fine for a light test (your home bandwidth is the limit).
# Do NOT run it from inside the private subnets (the ALB is internet-facing).
# Only load test infrastructure you own.
#
# Requires: `hey` (https://github.com/rakyll/hey). Install:
#   - Linux/CloudShell: go install github.com/rakyll/hey@latest  (or download binary)
#   - macOS: brew install hey
#   - Windows: choco install hey  (or use the k6 example in load-test.md)
#
# Usage:
#   ./loadtest.sh https://api.your-email.com/up 60 50
#     arg1 = target URL (pick a CPU-doing endpoint; see load-test.md)
#     arg2 = duration seconds (default 120)
#     arg3 = concurrency    (default 50)
# ---------------------------------------------------------------------------
set -euo pipefail

URL="${1:?Usage: loadtest.sh <url> [duration_seconds] [concurrency]}"
DURATION="${2:-120}"
CONCURRENCY="${3:-50}"

if ! command -v hey >/dev/null 2>&1; then
  echo "ERROR: 'hey' not found. See scripts/loadtest.sh header for install steps." >&2
  exit 1
fi

echo "Load testing: $URL"
echo "  duration=${DURATION}s  concurrency=${CONCURRENCY}"
echo "  Watch scaling in another terminal: scripts/watch-scaling.sh"
echo

# -z = run for a duration; -c = concurrent workers; -disable-keepalive spreads
# connections so PHP-FPM/Node workers actually get busy (raises CPU).
hey -z "${DURATION}s" -c "${CONCURRENCY}" -disable-keepalive "$URL"
