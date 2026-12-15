# Cross-Plane Topology 2 User Guide

**Date**: 2026-12-15  
**Repository**: `https://github.com/liu-cong/cross-plane-topo2-poc`  
**Target Cluster**: GKE (`gke_conliu-gke-dev_europe-west4-a_llmd-substrate-poc`, `europe-west4-a`) with Agent Substrate + `llm-d` (`Qwen/Qwen3-32B`)

---

## 1. Prerequisites

- **CLI tools**: `go` (`>= 1.23`), `docker`, `gcloud`, `kubectl`, `kubectl-ate`, `envsubst`, `gzip`, `python3`, `uv` (optional, for chart generation).
- **Cluster components**:
  - `ate-system`: `ate-api-server`, `atenet-router`, `ate-controller`, `podcert` trust bundles.
  - `llm-d-agent-substrate`: `agent-substrate-epp` (`:80`) fronting `gpu-vllm-decode` (`Qwen/Qwen3-32B`, `vLLM v0.31.0` with `OffloadingConnector`).
  - GKE Workload Identity enabled (`conliu-gke-dev.svc.id.goog`) and Artifact Registry push access (`us-central1-docker.pkg.dev/conliu-gke-dev/llm-d`).
- **Docker authentication**:
  ```bash
  gcloud auth configure-docker us-central1-docker.pkg.dev --quiet
  ```

---

## 2. Local Build & Unit Verification

All Go services are pure stdlib with zero third-party Go module dependencies:

```bash
go vet ./...
go test -race -count=1 ./...
bash -n deploy/gke/setup-pubsub.sh deploy/gke/deploy.sh
python3 -m py_compile bench/run_live_gke_topo2_bench.py bench/generate_charts.py

# Render and validate all 19 Kubernetes manifests without mutating the cluster
deploy/gke/deploy.sh --dry-run
```

---

## 3. Deploying Live to GKE (`xplane-topo2`)

Run the idempotent deployment script from the repository root:

```bash
deploy/gke/deploy.sh
```

What `deploy/gke/deploy.sh` executes:
1. Builds and pushes `topo2-exec-actor:v1`, `topo2-tool-executor:v1`, and `topo2-infer-gateway:v1` to `us-central1-docker.pkg.dev/conliu-gke-dev/llm-d`.
2. Runs `deploy/gke/setup-pubsub.sh` to create GCP Pub/Sub topics/subscriptions (`topo2-llm-requests`, `topo2-llm-requests-sub`, `topo2-llm-results`, `topo2-llm-results-sub`) and bind GKE Workload Identity for `xplane-topo2/{llm-d-async,infer-gateway}` to `topo2-pubsub-sa@conliu-gke-dev.iam.gserviceaccount.com`.
3. Applies `00-namespace-and-pool.yaml` (`xplane-topo2` namespace with `ate.dev/api-access=true`, ServiceAccounts, fixed 4-slot `topo2-gvisor-pool` `WorkerPool`, `topo2-stateless-pool`, and `bench-driver` + `:18080` callback Service) and syncs the gzipped TraceLab `tracelab-replay-dataset` ConfigMap.
4. Patches `ate-system/atenet-router` `--ingress-allowed-spiffe-ids` to admit `xplane-topo2/sa/{tool-executor,bench-driver}`, creates the `xplane-topo2` atespace, grants `editor` `AccessPolicy`, and creates the `topo2-exec-actor` `ActorTemplate` (`SNAPSHOT_FIDELITY_MEMORY` + `GOLDEN_SNAPSHOT_MODE_ENABLED`).
5. Applies `01-llmd-async-and-gateway.yaml` (`ghcr.io/llm-d/llm-d-async:v1.1.0` + `infer-gateway`) and `02-tool-executor-and-xplane.yaml` (`tool-executor` + `xplane@5be6240` + `ateapi-http-bridge` sidecar) and waits for all rollouts.

Supported flags: `--dry-run`, `--skip-build`, `--skip-pubsub`.

Verify all pods and the golden snapshot:

```bash
CTX=gke_conliu-gke-dev_europe-west4-a_llmd-substrate-poc
kubectl --context="$CTX" -n xplane-topo2 get pods,svc,workerpool
kubectl-ate --context="$CTX" get actor-template -a xplane-topo2
```

---

## 4. Reproducing the Live GKE Benchmarks & Charts

Stage `kubectl-ate` and the benchmark driver inside `bench-driver`:

```bash
CTX=gke_conliu-gke-dev_europe-west4-a_llmd-substrate-poc
POD=$(kubectl --context="$CTX" -n xplane-topo2 get pod -l app=bench-driver -o jsonpath='{.items[0].metadata.name}')

kubectl --context="$CTX" -n xplane-topo2 cp ~/projects/substrate/bin/kubectl-ate "$POD:/tmp/kubectl-ate"
kubectl --context="$CTX" -n xplane-topo2 cp bench/run_live_gke_topo2_bench.py "$POD:/tmp/run_live_gke_topo2_bench.py"
kubectl --context="$CTX" -n xplane-topo2 exec "$POD" -- chmod +x /tmp/kubectl-ate /tmp/run_live_gke_topo2_bench.py
```

Run Part 1 (live `llm-d-async:v1.1.0` + GCP Cloud Pub/Sub E2E) and Part 2 (12-cell fixed-capacity sweep):

```bash
kubectl --context="$CTX" -n xplane-topo2 exec "$POD" -- python3 -u /tmp/run_live_gke_topo2_bench.py \
  --pubsub-requests=6 --pubsub-concurrency=3 \
  --concurrencies=4,8,12 \
  --arms=baseline,o1_suspend,o1_o2_o3_frame1_stateless,full_cross_plane \
  --turns=3 \
  --turn-timeout-s=75 \
  --output=/tmp/live_gke_topo2_results.json
```

Copy raw results locally and regenerate charts:

```bash
kubectl --context="$CTX" -n xplane-topo2 cp "$POD:/tmp/live_gke_topo2_results.json" bench/results/live_gke_topo2_results.json
uv run --with matplotlib --with numpy python3 bench/generate_charts.py \
  --input bench/results/live_gke_topo2_results.json --output-dir docs/images
```

---

## 5. API & Advisory Header Reference

### `xplane` Endpoints (`xplane.xplane-topo2.svc.cluster.local`)

| Plane | Port | Endpoint | Purpose |
| :--- | ---: | :--- | :--- |
| Data | `8080` | `POST /v1/inference/background` | Topology 2 async LLM submit (`202` + `X-LLM-Wait-Estimate-Ms`, `X-LLM-Queue-Depth`) |
| Data | `8080` | `POST /v1/chat/completions`, `/v1/responses` | Sync-to-Async bridge for unmodified OpenAI clients (OpenCode, Codex) |
| Data | `8080` | `POST /v1/tools/execute` | Topology 2 async tool submit (`202` + `X-Tool-Wait-Estimate-Ms`, `X-Tool-Stateful`, `X-Tool-Route-Target`) |
| Data | `8080` | `POST /v1/sessions/{id}/state` | Session lifecycle state (`open`, `idle`, `archive`) |
| Admin | `9090` | `GET / POST /v1alpha/config` | Live-toggle `O1`-`O6` flags and thresholds without pod restart |
| Admin | `9090` | `GET /v1alpha/metrics`, `/v1alpha/events`, `/v1alpha/signals` | Counters, live SSE decision stream, merged autoscaler queue signals |
| Bridge | `8089` | `POST /v1/atespaces/{as}/actors/{name}/{suspend,resume}` | `ateapi-http-bridge` sidecar called by `tool-executor` |

### Canonical Cross-Plane Headers

- `X-Agent-Session-Id`: Stable session identifier used to bind actor state and vLLM prefix cache.
- `Ate-Target-Actor`: Target actor reference `<atespace>/<actor>` (e.g., `xplane-topo2/agent-01`).
- `X-Actor-Role`: `tool-executor` (eligible for `O1` mid-LLM suspend) or `in-actor-agent`.
- `X-LLM-Wait-Estimate-Ms` / `X-LLM-Queue-Depth`: Returned on `202` by `infer-gateway`; triggers `O1` when `>= 500 ms`.
- `X-Tool-Wait-Estimate-Ms` / `X-Tool-Queue-Depth` / `X-Tool-Stateful` / `X-Tool-Route-Target`: Returned on `202` by `tool-executor`; triggers `O4` KV offload/prefetch when `>= 1500 ms` and distinguishes `substrate-actor` from `stateless-pod-pool`.

---

## 6. Troubleshooting

- **`llm-d-async` logs `403 Permission 'iam.serviceAccounts.getAccessToken' denied` on first deploy**: GKE Workload Identity IAM bindings take 45-60 seconds to propagate after `setup-pubsub.sh` creates `topo2-pubsub-sa`. Wait 60 seconds and check `kubectl -n xplane-topo2 logs deploy/llm-d-async --tail=10`; errors stop automatically and `PubSub MaxOutstandingMessages` logs appear.
- **`atenet-router` rejects `tool-executor` mTLS handshake**: Verify `spiffe://cluster.local/ns/xplane-topo2/sa/tool-executor` is listed in `ate-system/deploy/atenet-router` `--ingress-allowed-spiffe-ids` (`deploy/gke/deploy.sh` Step 4 patches this automatically).
- **`xplane` rejects callback URL with `403 callback target is denied`**: Ensure the callback hostname matches `--callback-allowlist` (`*.xplane-topo2.svc.cluster.local,*.xplane-topo2.svc`) and its ClusterIP/PodIP falls within `--callback-allow-cidr` (`10.0.0.0/8,172.16.0.0/12,192.168.0.0/16,34.118.0.0/16`).
- **`bench-driver` fails with `Errno 98 address already in use` on `:18080`**: Kill any leftover benchmark process inside the pod before re-running (`kubectl -n xplane-topo2 exec "$POD" -- pkill -f run_live_gke_topo2_bench.py || true`).
