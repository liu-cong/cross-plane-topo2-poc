#!/usr/bin/env bash
# End-to-end GKE deployment script for the real, zero-mock Topology 2 PoC
# (`xplane-topo2`) on `gke_conliu-gke-dev_europe-west4-a_llmd-substrate-poc`.
#
# Steps:
#   1. Build & push topo2-exec-actor, topo2-tool-executor, topo2-infer-gateway
#      to us-central1-docker.pkg.dev/conliu-gke-dev/llm-d.
#   2. Provision GCP Cloud Pub/Sub topics/subscriptions & Workload Identity IAM.
#   3. Apply namespace, ServiceAccounts, 4-slot WorkerPool, stateless pool,
#      and bench-driver; sync TraceLab replay dataset ConfigMap.
#   4. Register Agent Substrate atespace `xplane-topo2`, AccessPolicy, and
#      `topo2-exec-actor` ActorTemplate (golden memory snapshot).
#   5. Deploy llm-d-async:v1.1.0, infer-gateway, tool-executor, and xplane.
#
# Flags: --dry-run, --skip-build, --skip-pubsub
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"

KUBE_CONTEXT="${KUBE_CONTEXT:-gke_conliu-gke-dev_europe-west4-a_llmd-substrate-poc}"
PROJECT_ID="${PROJECT_ID:-conliu-gke-dev}"
NAMESPACE="${NAMESPACE:-xplane-topo2}"
ATESPACE="${ATESPACE:-xplane-topo2}"
ACTOR_TEMPLATE="${ACTOR_TEMPLATE:-topo2-exec-actor}"
MODEL_NAME="${MODEL_NAME:-Qwen/Qwen3-32B}"
EPP_URL="${EPP_URL:-http://agent-substrate-epp.llm-d-agent-substrate.svc.cluster.local:80}"

REQ_TOPIC="${REQ_TOPIC:-topo2-llm-requests}"
REQ_SUB="${REQ_SUB:-topo2-llm-requests-sub}"
RES_TOPIC="${RES_TOPIC:-topo2-llm-results}"
RES_SUB="${RES_SUB:-topo2-llm-results-sub}"
PUBSUB_GSA_EMAIL="${PUBSUB_GSA_EMAIL:-topo2-pubsub-sa@${PROJECT_ID}.iam.gserviceaccount.com}"

IMAGE_REPO="${IMAGE_REPO:-us-central1-docker.pkg.dev/${PROJECT_ID}/llm-d}"
IMAGE_TAG="${IMAGE_TAG:-v1}"
EXEC_ACTOR_IMAGE="${EXEC_ACTOR_IMAGE:-${IMAGE_REPO}/topo2-exec-actor:${IMAGE_TAG}}"
TOOL_EXECUTOR_IMAGE="${TOOL_EXECUTOR_IMAGE:-${IMAGE_REPO}/topo2-tool-executor:${IMAGE_TAG}}"
INFER_GATEWAY_IMAGE="${INFER_GATEWAY_IMAGE:-${IMAGE_REPO}/topo2-infer-gateway:${IMAGE_TAG}}"
XPLANE_IMAGE="${XPLANE_IMAGE:-${IMAGE_REPO}/xplane@sha256:074df1ed6046013483827c40ab7565246cc64fe52494c667ae5e1c3d5da2666f}"
ATEAPI_BRIDGE_IMAGE="${ATEAPI_BRIDGE_IMAGE:-${IMAGE_REPO}/ateapi-http-bridge@sha256:e00dbb745986debe4645e259fad7448e918b993216a93ed1b105b0dad69f4a55}"

TRACELAB_DATASET_FILE="${TRACELAB_DATASET_FILE:-$HOME/projects/benchmarks/run-20261208-kv-demotion-poc/data/replay_sessions.jsonl}"
KUBECTL_ATE="${KUBECTL_ATE:-$(command -v kubectl-ate || echo "$HOME/projects/substrate/bin/kubectl-ate")}"

DRY_RUN="false"
SKIP_BUILD="false"
SKIP_PUBSUB="false"
for arg in "$@"; do
  case "${arg}" in
    --dry-run) DRY_RUN="true" ;;
    --skip-build) SKIP_BUILD="true" ;;
    --skip-pubsub) SKIP_PUBSUB="true" ;;
    *)
      echo "ERROR: unknown argument '${arg}' (supported: --dry-run, --skip-build, --skip-pubsub)" >&2
      exit 1
      ;;
  esac
done

for cmd in kubectl envsubst gzip; do
  if ! command -v "${cmd}" >/dev/null 2>&1; then
    echo "ERROR: required command '${cmd}' not found in PATH" >&2
    exit 1
  fi
done

export PROJECT_ID REQ_TOPIC REQ_SUB RES_TOPIC RES_SUB EPP_URL MODEL_NAME PUBSUB_GSA_EMAIL
export EXEC_ACTOR_IMAGE TOOL_EXECUTOR_IMAGE INFER_GATEWAY_IMAGE XPLANE_IMAGE ATEAPI_BRIDGE_IMAGE

VARS='${PROJECT_ID} ${REQ_TOPIC} ${REQ_SUB} ${RES_TOPIC} ${RES_SUB} ${EPP_URL} ${MODEL_NAME} ${PUBSUB_GSA_EMAIL} ${EXEC_ACTOR_IMAGE} ${TOOL_EXECUTOR_IMAGE} ${INFER_GATEWAY_IMAGE} ${XPLANE_IMAGE} ${ATEAPI_BRIDGE_IMAGE}'

MANIFESTS=(
  "${SCRIPT_DIR}/00-namespace-and-pool.yaml"
  "${SCRIPT_DIR}/01-llmd-async-and-gateway.yaml"
  "${SCRIPT_DIR}/02-tool-executor-and-xplane.yaml"
)

if [[ "${DRY_RUN}" == "true" ]]; then
  for m in "${MANIFESTS[@]}"; do
    printf '%s\n' "---" "# Rendered: $(basename "${m}")"
    rendered="$(envsubst "${VARS}" < "${m}")"
    if grep -qE '\$\{[A-Za-z_][A-Za-z0-9_]*\}' <<< "${rendered}"; then
      echo "ERROR: unresolved template variable(s) in $(basename "${m}"):" >&2
      grep -nE '\$\{[A-Za-z_][A-Za-z0-9_]*\}' <<< "${rendered}" >&2
      exit 1
    fi
    printf '%s\n' "${rendered}"
  done
  exit 0
fi

KCTL=(kubectl --context="${KUBE_CONTEXT}")

if [[ "${SKIP_BUILD}" != "true" ]]; then
  echo "==> [1/5] Building and pushing Topology 2 images to ${IMAGE_REPO} (tag=${IMAGE_TAG})"
  if ! command -v docker >/dev/null 2>&1; then
    echo "ERROR: docker not found in PATH (pass --skip-build if images already exist)" >&2
    exit 1
  fi
  (
    cd "${REPO_ROOT}"
    docker build -f exec-actor/Dockerfile -t "${EXEC_ACTOR_IMAGE}" .
    docker build -f tool-executor/Dockerfile -t "${TOOL_EXECUTOR_IMAGE}" .
    docker build -f infer-gateway/Dockerfile -t "${INFER_GATEWAY_IMAGE}" .
    docker push "${EXEC_ACTOR_IMAGE}"
    docker push "${TOOL_EXECUTOR_IMAGE}"
    docker push "${INFER_GATEWAY_IMAGE}"
  )
else
  echo "==> [1/5] Skipping Docker build/push (--skip-build)"
fi

if [[ "${SKIP_PUBSUB}" != "true" ]]; then
  echo "==> [2/5] Setting up GCP Cloud Pub/Sub & Workload Identity IAM"
  PROJECT_ID="${PROJECT_ID}" NAMESPACE="${NAMESPACE}" \
    REQ_TOPIC="${REQ_TOPIC}" REQ_SUB="${REQ_SUB}" \
    RES_TOPIC="${RES_TOPIC}" RES_SUB="${RES_SUB}" \
    bash "${SCRIPT_DIR}/setup-pubsub.sh"
else
  echo "==> [2/5] Skipping Pub/Sub setup (--skip-pubsub)"
fi

echo "==> [3/5] Applying namespace, WorkerPool, stateless pool, bench-driver & TraceLab ConfigMap"
envsubst "${VARS}" < "${SCRIPT_DIR}/00-namespace-and-pool.yaml" | "${KCTL[@]}" apply -f -

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "${TMP_DIR}"' EXIT

if [[ -f "${TRACELAB_DATASET_FILE}" ]]; then
  GZ_FILE="${TMP_DIR}/replay_sessions.jsonl.gz"
  if [[ "${TRACELAB_DATASET_FILE}" == *.gz ]]; then
    cp "${TRACELAB_DATASET_FILE}" "${GZ_FILE}"
  else
    gzip -c -9 "${TRACELAB_DATASET_FILE}" > "${GZ_FILE}"
  fi
  echo "    Syncing ConfigMap tracelab-replay-dataset ($(wc -c < "${GZ_FILE}") bytes)"
  "${KCTL[@]}" -n "${NAMESPACE}" create configmap tracelab-replay-dataset \
    --from-file=replay_sessions.jsonl.gz="${GZ_FILE}" \
    --dry-run=client -o yaml | "${KCTL[@]}" apply -f -
else
  echo "    WARNING: ${TRACELAB_DATASET_FILE} not found; cloning tracelab-replay-dataset from xplane-bench if present" >&2
  "${KCTL[@]}" -n xplane-bench get configmap tracelab-replay-dataset -o yaml \
    | sed "s/namespace: xplane-bench/namespace: ${NAMESPACE}/" \
    | "${KCTL[@]}" apply -f -
fi

echo "==> [4/5] Registering Agent Substrate atespace '${ATESPACE}', AccessPolicy, SPIFFE ingress allowlist, and ActorTemplate '${ACTOR_TEMPLATE}'"
# Idempotently add xplane-topo2 tool-executor & bench-driver SPIFFE IDs to atenet-router.
python3 - "${KUBE_CONTEXT}" "${NAMESPACE}" <<'PY'
import json, subprocess, sys

ctx, ns = sys.argv[1], sys.argv[2]
needed = [
    f"spiffe://cluster.local/ns/{ns}/sa/tool-executor",
    f"spiffe://cluster.local/ns/{ns}/sa/bench-driver",
]
raw = subprocess.check_output(
    ["kubectl", f"--context={ctx}", "-n", "ate-system", "get", "deploy", "atenet-router", "-o", "json"],
    text=True,
)
dep = json.loads(raw)
args = dep["spec"]["template"]["spec"]["containers"][0]["args"]
changed = False
for i, a in enumerate(args):
    if a.startswith("--ingress-allowed-spiffe-ids="):
        cur = [x.strip() for x in a.split("=", 1)[1].split(",") if x.strip()]
        for spiffe in needed:
            if spiffe not in cur:
                cur.append(spiffe)
                changed = True
        args[i] = "--ingress-allowed-spiffe-ids=" + ",".join(cur)
        break
if changed:
    patch = json.dumps([{"op": "replace", "path": "/spec/template/spec/containers/0/args", "value": args}])
    subprocess.check_call([
        "kubectl", f"--context={ctx}", "-n", "ate-system",
        "patch", "deploy", "atenet-router", "--type=json", "-p", patch,
    ])
    subprocess.check_call([
        "kubectl", f"--context={ctx}", "-n", "ate-system",
        "rollout", "status", "deploy/atenet-router", "--timeout=120s",
    ])
    print(f"    [ok] updated atenet-router --ingress-allowed-spiffe-ids with {needed}")
else:
    print(f"    [ok] atenet-router already allows {needed}")
PY

if [[ ! -x "${KUBECTL_ATE}" ]]; then
  echo "ERROR: kubectl-ate not found at ${KUBECTL_ATE}" >&2
  exit 1
fi

"${KUBECTL_ATE}" --context="${KUBE_CONTEXT}" get atespace "${ATESPACE}" >/dev/null 2>&1 || \
  "${KUBECTL_ATE}" --context="${KUBE_CONTEXT}" create atespace "${ATESPACE}"

cat > "${TMP_DIR}/access-policy.yaml" <<EOF
metadata:
  name: default
bindings:
  - role: editor
    members:
      - user:system:serviceaccount:${NAMESPACE}:xplane
      - user:system:serviceaccount:${NAMESPACE}:tool-executor
      - user:system:serviceaccount:${NAMESPACE}:bench-driver
EOF

if "${KUBECTL_ATE}" --context="${KUBE_CONTEXT}" get access-policy -a "${ATESPACE}" -o yaml 2>/dev/null | grep -q "serviceaccount:${NAMESPACE}:tool-executor"; then
  echo "    [ok] AccessPolicy already includes ${NAMESPACE}:tool-executor"
else
  "${KUBECTL_ATE}" --context="${KUBE_CONTEXT}" delete access-policy default -a "${ATESPACE}" >/dev/null 2>&1 || true
  "${KUBECTL_ATE}" --context="${KUBE_CONTEXT}" create access-policy -a "${ATESPACE}" -f "${TMP_DIR}/access-policy.yaml"
fi

# Resolve pushed digest if available so Agent Substrate pins an immutable image ref.
RESOLVED_EXEC_IMAGE="${EXEC_ACTOR_IMAGE}"
if command -v docker >/dev/null 2>&1; then
  digest="$(docker inspect --format='{{index .RepoDigests 0}}' "${EXEC_ACTOR_IMAGE}" 2>/dev/null || true)"
  if [[ -n "${digest}" ]]; then
    RESOLVED_EXEC_IMAGE="${digest}"
  fi
fi

cat > "${TMP_DIR}/actor-template.json" <<EOF
{
  "metadata": {"atespace": "${ATESPACE}", "name": "${ACTOR_TEMPLATE}"},
  "workerSelector": {"matchLabels": {"workload": "xplane-topo2"}},
  "containers": [{
    "name": "exec-actor",
    "image": "${RESOLVED_EXEC_IMAGE}",
    "env": [
      {"name": "EXEC_ACTOR_ADDR", "value": ":80"},
      {"name": "EXEC_ACTOR_READY_ADDR", "value": ":8081"},
      {"name": "EXEC_ACTOR_MODE", "value": "actor"},
      {"name": "WORKSPACE_DIR", "value": "/workspace"}
    ],
    "wakeupProbe": {
      "httpGet": {"path": "/ready", "port": 8081},
      "timeoutSeconds": 30
    }
  }],
  "resources": {"limits": {"cpuMillicores": 2000, "memoryBytes": 4294967296}},
  "snapshotConfig": {
    "preferredFidelity": "SNAPSHOT_FIDELITY_MEMORY",
    "goldenSnapshotConfig": {"mode": "GOLDEN_SNAPSHOT_MODE_ENABLED"}
  }
}
EOF

if "${KUBECTL_ATE}" --context="${KUBE_CONTEXT}" get actor-template -a "${ATESPACE}" "${ACTOR_TEMPLATE}" >/dev/null 2>&1; then
  "${KUBECTL_ATE}" --context="${KUBE_CONTEXT}" delete actor-template -a "${ATESPACE}" "${ACTOR_TEMPLATE}"
fi
"${KUBECTL_ATE}" --context="${KUBE_CONTEXT}" create actor-template -f "${TMP_DIR}/actor-template.json"

echo "==> [5/5] Deploying llm-d-async:v1.1.0, infer-gateway, tool-executor, and xplane"
envsubst "${VARS}" < "${SCRIPT_DIR}/01-llmd-async-and-gateway.yaml" | "${KCTL[@]}" apply -f -
envsubst "${VARS}" < "${SCRIPT_DIR}/02-tool-executor-and-xplane.yaml" | "${KCTL[@]}" apply -f -

echo "==> Waiting for rollouts in namespace ${NAMESPACE}..."
for dep in topo2-stateless-pool bench-driver llm-d-async infer-gateway tool-executor xplane; do
  "${KCTL[@]}" -n "${NAMESPACE}" rollout status "deployment/${dep}" --timeout=180s
done

echo "==> Topology 2 deployment ready in namespace ${NAMESPACE}!"
"${KCTL[@]}" -n "${NAMESPACE}" get pods,svc,workerpool
