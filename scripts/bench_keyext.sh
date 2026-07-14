#!/bin/bash
#
# E2IBS key-extraction benchmark: the gNB sends N Keyext requests to the Core-PKG
# over the real NGAP + REST path (gNB -> AMF -> CPKG -> AMF -> gNB), sequentially,
# and reports the end-to-end delay (total, average per request, min, max).
#
# Usage:
#   ./bench_keyext.sh            # 1000 requests
#   KEYEXT_N=5000 ./bench_keyext.sh
#   KEEP_UP=1 ./bench_keyext.sh  # leave the stack running afterwards
#
# The UE is not needed for this benchmark, so it is not started.
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CN_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
BASE="$CN_DIR/docker-compose/docker-compose-e2ibs-rfsim.yaml"
OVERRIDE="$CN_DIR/docker-compose/docker-compose-e2ibs-bench.override.yaml"
export KEYEXT_N="${KEYEXT_N:-1000}"

if docker compose version >/dev/null 2>&1; then DC="docker compose"; else DC="docker-compose"; fi
RED=$'\e[31m'; GRN=$'\e[32m'; YLW=$'\e[33m'; RST=$'\e[0m'
info() { echo "${YLW}[INFO]${RST} $*"; }

DC_FILES=(-f "$BASE" -f "$OVERRIDE")

info "Starting core + CPKG + gNB (no UE) for a ${KEYEXT_N}-request keyext benchmark..."
$DC "${DC_FILES[@]}" up -d \
    mysql oai-nrf cpkg oai-amf oai-smf oai-spgwu oai-ext-dn oai-gnb \
    > /dev/null 2>&1 || { echo "${RED}compose up failed${RST}"; exit 1; }

LOG=$(mktemp)
( while true; do docker logs -f rfsim5g-oai-gnb >> "$LOG" 2>&1; sleep 2; done ) &
LOGPID=$!

cleanup() {
  kill "$LOGPID" 2>/dev/null
  rm -f "$LOG"
  if [[ "${KEEP_UP:-0}" == "1" ]]; then
    info "KEEP_UP=1, leaving the stack running (tear down: $DC ${DC_FILES[*]} down -v)"
  else
    info "Tearing down..."
    $DC "${DC_FILES[@]}" down -v >/dev/null 2>&1
  fi
}
trap cleanup EXIT

info "Waiting for the benchmark to finish (up to 900s)..."
DEADLINE=$((SECONDS + 900))
result=""
while (( SECONDS < DEADLINE )); do
  result=$(grep -a "E2IBS KEYEXT BENCH RESULT" "$LOG" 2>/dev/null | tail -1)
  [ -n "$result" ] && break
  sleep 5
done

echo
if [[ -n "$result" ]]; then
  echo "${GRN}==== E2IBS keyext benchmark ====${RST}"
  echo "  ${result#*] }"
  exit 0
else
  echo "${RED}==== benchmark did not complete within the timeout ====${RST}"
  echo "Last gNB signing-related log lines:"
  grep -aE "KEYEXT BENCH|Keyext_Request|Installed E2IBS|signing" "$LOG" 2>/dev/null | tail -5
  exit 1
fi
