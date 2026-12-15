#!/usr/bin/env bash
set -euo pipefail

CONTEXT="${KUBE_CONTEXT:-gke_conliu-gke-dev_europe-west4-a_llmd-substrate-poc}"
NAMESPACE="${KAGENT_NAMESPACE:-kagent}"
CHART_VERSION="${KAGENT_VERSION:-0.10.7}"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

if ! kubectl --context "${CONTEXT}" get crd agents.kagent.dev >/dev/null 2>&1; then
  echo "Installing kagent-crds ${CHART_VERSION} into ${NAMESPACE} (context: ${CONTEXT})..."
  helm --kube-context "${CONTEXT}" upgrade --install kagent-crds \
    oci://ghcr.io/kagent-dev/kagent/helm/kagent-crds \
    --version "${CHART_VERSION}" \
    --namespace "${NAMESPACE}" \
    --create-namespace
else
  echo "kagent CRDs already installed on cluster; skipping kagent-crds install."
  kubectl --context "${CONTEXT}" create namespace "${NAMESPACE}" --dry-run=client -o yaml \
    | kubectl --context "${CONTEXT}" apply -f -
fi

echo "Installing kagent ${CHART_VERSION} into ${NAMESPACE}..."
helm --kube-context "${CONTEXT}" upgrade --install kagent \
  oci://ghcr.io/kagent-dev/kagent/helm/kagent \
  --version "${CHART_VERSION}" \
  --namespace "${NAMESPACE}" \
  -f "${SCRIPT_DIR}/values.yaml" \
  --wait --timeout 5m

echo "Applying Topology 2 Agent CRD and LoadBalancer Service..."
kubectl --context "${CONTEXT}" apply -f "${SCRIPT_DIR}/kagent-topo2-agent.yaml"

echo "Waiting for kagent-topo2-lb External IP..."
for _ in $(seq 1 60); do
  IP="$(kubectl --context "${CONTEXT}" -n "${NAMESPACE}" get svc kagent-topo2-lb -o jsonpath='{.status.loadBalancer.ingress[0].ip}' 2>/dev/null || true)"
  if [[ -n "${IP}" ]]; then
    echo "kagent UI LoadBalancer ready: http://${IP}:8080"
    break
  fi
  sleep 5
done
