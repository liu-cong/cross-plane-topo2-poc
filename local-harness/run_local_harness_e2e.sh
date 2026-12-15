#!/usr/bin/env bash
set -euo pipefail

# Live Version 1 E2E runner: Local Native CLI -> Remote GKE Cloud Sandbox.
# Opens kubectl port-forwards to xplane (:8080, :9090) and topo2-chat-gateway
# (:8080) in namespace xplane-topo2, executes a real multi-turn coding session
# via local-harness/local_agent_cli.py + local-harness/mcp_bridge.py, and saves
# the real terminal transcript & metrics delta to local-harness/live_e2e_output.txt.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CONTEXT="${KUBE_CONTEXT:-gke_conliu-gke-dev_europe-west4-a_llmd-substrate-poc}"
NAMESPACE="${KUBE_NAMESPACE:-xplane-topo2}"
OUTPUT_FILE="${OUTPUT_FILE:-${SCRIPT_DIR}/live_e2e_output.txt}"
SESSION_ID="${TOPO2_SESSION_ID:-local-cli-v1-$(date -u +%Y%m%d%H%M%S)}"
XPLANE_DATA_PORT="${XPLANE_DATA_PORT:-18080}"
XPLANE_ADMIN_PORT="${XPLANE_ADMIN_PORT:-18090}"
GATEWAY_PORT="${GATEWAY_PORT:-18081}"

PF_XPLANE_PID=""
PF_GATEWAY_PID=""

cleanup() {
  if [[ -n "${PF_XPLANE_PID}" ]]; then
    kill "${PF_XPLANE_PID}" 2>/dev/null || true
    wait "${PF_XPLANE_PID}" 2>/dev/null || true
  fi
  if [[ -n "${PF_GATEWAY_PID}" ]]; then
    kill "${PF_GATEWAY_PID}" 2>/dev/null || true
    wait "${PF_GATEWAY_PID}" 2>/dev/null || true
  fi
}
trap cleanup EXIT

wait_for_http() {
  local url="$1"
  local label="$2"
  for _ in $(seq 1 40); do
    if curl -fsS "${url}" >/dev/null 2>&1; then
      return 0
    fi
    sleep 0.5
  done
  echo "ERROR: timed out waiting for ${label} at ${url}" >&2
  return 1
}

echo "Starting kubectl port-forwards to ${CONTEXT} (namespace: ${NAMESPACE})..."
kubectl --context="${CONTEXT}" -n "${NAMESPACE}" \
  port-forward --address 127.0.0.1 svc/xplane "${XPLANE_DATA_PORT}:8080" "${XPLANE_ADMIN_PORT}:9090" >/tmp/pf-xplane.log 2>&1 &
PF_XPLANE_PID=$!

kubectl --context="${CONTEXT}" -n "${NAMESPACE}" \
  port-forward --address 127.0.0.1 svc/topo2-chat-gateway "${GATEWAY_PORT}:8080" >/tmp/pf-gateway.log 2>&1 &
PF_GATEWAY_PID=$!

wait_for_http "http://127.0.0.1:${XPLANE_ADMIN_PORT}/readyz" "xplane admin (:${XPLANE_ADMIN_PORT})"
wait_for_http "http://127.0.0.1:${GATEWAY_PORT}/healthz" "topo2-chat-gateway (:${GATEWAY_PORT})"

echo "Port-forwards ready. Running live Version 1 local harness E2E (session=${SESSION_ID})..."
python3 -u "${SCRIPT_DIR}/local_agent_cli.py" \
  --xplane-url "http://127.0.0.1:${XPLANE_DATA_PORT}" \
  --xplane-admin-url "http://127.0.0.1:${XPLANE_ADMIN_PORT}" \
  --tool-gateway-url "http://127.0.0.1:${GATEWAY_PORT}" \
  --session-id "${SESSION_ID}" \
  2>&1 | tee "${OUTPUT_FILE}"

echo ""
echo "Saved live Version 1 E2E output to ${OUTPUT_FILE}"
