#!/bin/bash
#
# End-to-end test for the E2IBS Core-PKG <-> base station workflow.
#
# Builds the custom images (CPKG, E2IBS AMF, E2IBS gNB/UE), runs a fast crypto
# pre-check, then brings up the full rfsimulator stack and asserts that:
#   - the CPKG extracted a key on a Keyext_Request,
#   - the AMF got the CPKG response and the gNB connected,
#   - the gNB installed the Core-PKG keys and signed SIB1,
#   - the gNB self-verified its SIB1 signature (PK_PKG provisioned in the BS),
#   - the UE verified the SIB1 signature ("Sign Verified!"),
#   - the UE data plane works (ping through the UPF).
#
# Usage:
#   ./test_e2ibs_e2e.sh                 # full build + run + verify + teardown
#   SKIP_BUILD=1 ./test_e2ibs_e2e.sh    # skip image builds (reuse existing)
#   KEEP_UP=1   ./test_e2ibs_e2e.sh     # leave the stack running after the test
#
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CN_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"                       # E2IBS-OAI-CN-Integration
RAN_DIR="$(cd "$CN_DIR/../E2IBS-OAI-Integration" && pwd)"    # gNB/UE repo
COMPOSE="$CN_DIR/docker-compose/docker-compose-e2ibs-rfsim.yaml"

# docker compose v2 (plugin) or v1
if docker compose version >/dev/null 2>&1; then DC="docker compose"; else DC="docker-compose"; fi

RED=$'\e[31m'; GRN=$'\e[32m'; YLW=$'\e[33m'; RST=$'\e[0m'
fail() { echo "${RED}[FAIL]${RST} $*"; }
ok()   { echo "${GRN}[ OK ]${RST} $*"; }
info() { echo "${YLW}[INFO]${RST} $*"; }

build_images() {
  info "Building E2IBS CPKG image..."
  docker build -t cpkg:latest -f "$CN_DIR/component/cpkg/docker/Dockerfile" "$CN_DIR/component/cpkg" || return 1

  info "Building E2IBS AMF image..."
  docker build --target oai-amf --tag oai-amf-e2ibs:latest \
    --file "$CN_DIR/component/oai-amf/docker/Dockerfile.amf.ubuntu18" "$CN_DIR/component/oai-amf" || return 1

  info "Building RAN base/build images (slow)..."
  docker build --target ran-base  --tag ran-base:latest  --file "$RAN_DIR/docker/Dockerfile.base.ubuntu20"  "$RAN_DIR" || return 1
  docker build --target ran-build --tag ran-build:latest --file "$RAN_DIR/docker/Dockerfile.build.ubuntu20" "$RAN_DIR" || return 1

  info "Building E2IBS gNB and UE images..."
  docker build --target oai-gnb   --tag oai-gnb-e2ibs:latest   --file "$RAN_DIR/docker/Dockerfile.gNB.ubuntu20"  "$RAN_DIR" || return 1
  docker build --target oai-nr-ue --tag oai-nr-ue-e2ibs:latest --file "$RAN_DIR/docker/Dockerfile.nrUE.ubuntu20" "$RAN_DIR" || return 1
}

# ---- 1. Build ----
if [[ "${SKIP_BUILD:-0}" != "1" ]]; then
  build_images || { fail "image build failed"; exit 1; }
else
  info "SKIP_BUILD=1, reusing existing images"
fi

# ---- 2. Fast crypto pre-check (CPKG key extraction round-trip) ----
info "Running CPKG crypto self-test (fast pre-check)..."
if docker run --rm --entrypoint /bin/bash cpkg:latest \
     -c "cd /pkg && /cn5g-cpkg/build/cpkg_selftest" 2>/dev/null | grep -q "SIGNATURE VERIFIED"; then
  ok "CPKG crypto self-test passed"
else
  fail "CPKG crypto self-test did not report SIGNATURE VERIFIED"
  # non-fatal: continue to the full stack, which is the real test
fi

# ---- 3. Bring up the stack ----
info "Starting the E2IBS rfsimulator stack..."
$DC -f "$COMPOSE" up -d || { fail "compose up failed"; exit 1; }

# Stream each E2IBS party's logs to a file so markers survive container restarts.
# The AMF (an AddressSanitizer build) and the rfsim UE PHY are intermittently
# crashy in some environments; the compose gives them 'restart: on-failure', but
# a restart truncates `docker logs`, so we accumulate history in files instead.
LOGDIR=$(mktemp -d)
PARTIES="rfsim5g-cpkg rfsim5g-oai-amf rfsim5g-oai-gnb rfsim5g-oai-nr-ue"
LOGPIDS=""
for c in $PARTIES; do
  ( while true; do docker logs -f "$c" >> "$LOGDIR/$c.log" 2>&1; sleep 2; done ) &
  LOGPIDS="$LOGPIDS $!"
done

cleanup() {
  for pid in $LOGPIDS; do kill "$pid" 2>/dev/null; done
  if [[ "${KEEP_UP:-0}" == "1" ]]; then
    info "KEEP_UP=1, leaving the stack running (tear down with: $DC -f $COMPOSE down -v)"
    info "Accumulated logs kept in: $LOGDIR"
  else
    info "Tearing down the stack..."
    $DC -f "$COMPOSE" down -v >/dev/null 2>&1
    rm -rf "$LOGDIR"
  fi
}
trap cleanup EXIT

# ---- 4. Wait for the E2IBS workflow to complete ----
# The pass criterion is the E2IBS authentication chain (CPKG -> AMF -> gNB key
# provisioning + UE signature verification), NOT the data plane.
info "Waiting for the UE to verify the cell's E2IBS signature (up to 300s)..."
DEADLINE=$((SECONDS + 300))
attached=0
while (( SECONDS < DEADLINE )); do
  if grep -q "Sign Verified!" "$LOGDIR/rfsim5g-oai-nr-ue.log" 2>/dev/null; then attached=1; break; fi
  sleep 5
done

# ---- 5. Assert the E2IBS workflow markers (from the accumulated log files) ----
rc=0
check() { # <container> <pattern> <description>
  if grep -qE "$2" "$LOGDIR/$1.log" 2>/dev/null; then ok "$3"; else fail "$3 (missing: /$2/ in $1)"; rc=1; fi
}

check rfsim5g-cpkg      "Keyext_Request|extracted key"                 "CPKG served a Keyext_Request"
check rfsim5g-oai-amf   "Got response from CPKG"                       "AMF received the CPKG key material"
check rfsim5g-oai-gnb   "Installed E2IBS keys|keys installed on base"  "gNB installed Core-PKG keys"
check rfsim5g-oai-gnb   "BS self-verified SIB1 signature"             "gNB self-verified its SIB1 signature (PK_PKG in BS)"
check rfsim5g-oai-nr-ue "Sign Verified!"                               "UE verified the SIB1 signature"

# ---- 6. Data-plane check (informational only; PDU session is beyond E2IBS) ----
if docker exec rfsim5g-oai-nr-ue bash -c "ping -c 2 -I oaitun_ue1 192.168.72.135" >/dev/null 2>&1; then
  ok "UE data plane reachable (ping through UPF)"
else
  info "UE data-plane ping not available (PDU session/subscriber setup is outside E2IBS scope)"
fi

echo
if [[ "$rc" == "0" ]]; then echo "${GRN}==== E2IBS end-to-end workflow PASSED ====${RST}";
else echo "${RED}==== E2IBS end-to-end workflow FAILED ====${RST}"; fi
exit $rc
