#!/bin/sh
# Steady synthetic traffic so dashboards have data in a local demo.
# Mostly GET /, some GET /health, and an occasional 404 to exercise the
# "unmatched" route label. Runs in the curl image (busybox sh).
set -eu
: "${TARGET:?TARGET is required}"
: "${RPS:=5}"
interval=$(awk "BEGIN { print 1 / $RPS }")
i=0
while true; do
  i=$((i + 1))
  path=/
  if [ $((i % 10)) -eq 0 ]; then path=/health; fi
  if [ $((i % 50)) -eq 0 ]; then path=/does-not-exist; fi
  curl -s -o /dev/null -A pulse-loadgen "$TARGET$path" || true
  sleep "$interval"
done
