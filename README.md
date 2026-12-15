# Cross-Plane Topology 2 GKE PoC (`xplane-topo2`)

Real, zero-mock **Topology 2 (disaggregated split-plane)** coding agent PoC and
live GKE benchmark suite coordinating **Agent Substrate** (gVisor actors),
**`llm-d` + `ghcr.io/llm-d/llm-d-async:v1.1.0`** (GCP Cloud Pub/Sub + `8x A100`
`Qwen/Qwen3-32B`), and shared **`xplane`** (`github.com/liu-cong/xplane`
`@5be6240`).

## Live GKE Headline Results (`[LIVE-GKE]`, Zero Mocks)

Evaluated live on `gke_conliu-gke-dev_europe-west4-a_llmd-substrate-poc`
(`xplane-topo2`, fixed **4-slot `topo2-gvisor-pool`**, **`8x A100-SXM4-40GB`
`Qwen/Qwen3-32B`**):

- **Real `llm-d-async:v1.1.0` + GCP Cloud Pub/Sub E2E**: **6/6 succeeded** at
  concurrency `3` (`0` errors, **p50 = `2,819.47 ms`**, **p95 = `3,205.66 ms`**,
  **`63.83 req/min`**).
- **3.0x Session Density & Up to 5.15x User Throughput (`O1`)**: `baseline`
  hard-caps at `4/8` (`7.41 turns/min`) and `4/12` (`6.73 turns/min`) on the
  4-slot gVisor pool. Enabling `O1` serves **100% (`8/8` and `12/12`)** while
  keeping `peak_running_actors == 4`, reaching **`28.84 turns/min` (3.89x)** at
  `N=8` and **`33.04-34.66 turns/min` (4.91x-5.15x)** at `N=12`.
- **-93% Actor Wake Wait at 1x-2x Load (`O2` + `O3`)**: Live `Qwen3-32B` SSE
  Frame-1 `delta.tool_calls` pre-warming drops stateful `Bash` wake wait p50
  from `96.15 ms -> 6.46 ms` (`N=4`) and `110.16 ms -> 7.69 ms` (`N=8`), while
  `O3` skips `100%` of stateless `WebSearch` actor wakes (`4`, `8`, `12`
  routed directly to `topo2-stateless-pool`).
- **+35.6 pp vLLM Prefix Cache Hit Rate & -19.8% TTFT (`O4`)**: Proactive
  `max_tokens=1` vLLM KV prefetches (`12`, `24`, `37` live calls) lift prefix
  cache hit rate to **`84.6%-85.0%`** (vs. `49.4%-73.5%` baseline) and cut TTFT
  p50 from `250.0 ms -> 200.40 ms` at `N=12` with **`0` circuit breaker opens**
  and **`0.76 ms` p50 `xplane` proxy overhead**.

![Live GKE Topology 2 Fixed-Capacity Sweep](docs/images/live_gke_topo2_capacity_sweep.png)

![Live GKE Topology 2 Latency and Cross-Plane Telemetry](docs/images/live_gke_topo2_latency_and_planes.png)

## Live Open-Source Frontends (LibreChat, google/adk-web, kagent)

Three open-source agent UIs run live on GKE (`xplane-topo2` and `kagent`) backed
by `Qwen/Qwen3-32B` (`8x A100`), `xplane`, real gVisor `topo2-exec-actor`
sandboxes, and `topo2-stateless-pool`:

| Frontend | License | Wiring & Manifests |
| --- | --- | --- |
| **LibreChat** | `MIT` | OpenAI custom endpoint via `chat-gateway/` (`topo2-chat-gateway`, models `topo2-qwen3-32b-gvisor` & `topo2-qwen3-32b-async`) in [`deploy/gke/03-chat-gateway-and-frontends.yaml`](deploy/gke/03-chat-gateway-and-frontends.yaml) |
| **`google/adk-web`** | `Apache-2.0` | Native ADK `LlmAgent` (`adk-agent/topo2_agent/`) calling `Qwen/Qwen3-32B` via LiteLLM + real async `xplane` tools (`run_sandbox_shell`, `read_sandbox_file`, `web_search_stateless`) in [`deploy/gke/03-chat-gateway-and-frontends.yaml`](deploy/gke/03-chat-gateway-and-frontends.yaml) |
| **kagent** | `Apache-2.0` | CNCF Sandbox `kagent` `v0.10.7` (`Agent` CRD `topo2-coding-agent` wired to `topo2-chat-gateway` OpenAI/A2A) in [`deploy/gke/04-kagent/`](deploy/gke/04-kagent/) |

![LibreChat Live GKE Topology 2 E2E](docs/images/e2e_topo2_librechat.png)

![google/adk-web Live GKE Topology 2 E2E](docs/images/e2e_topo2_adk_web.png)

![kagent Live GKE Topology 2 E2E](docs/images/e2e_topo2_kagent.png)

## Documentation

- [Evolution Part 1 - Local Harness, Cloud Sandbox (Version 1 CLI + MCP Bridge)](docs/blog_local_harness_remote_sandbox.md)
- [Evolution Part 2 - From Local CLI to Cloud Multi-User (LibreChat, kagent, google/adk-web)](docs/blog_cloud_multiuser_evolution.md)
- [Blog Post 1 - Integration & Reference Architecture](docs/blog_post_1_topo2_integration.md)
- [Blog Post 2 - Cross-Plane Optimizations & Live GKE Benchmarks](docs/blog_post_2_topo2_optimizations.md)
- [Technical Report](docs/tech_report.md)
- [User Guide & Troubleshooting](docs/user_guide.md)
- [Local CLI Harness & MCP Bridge (`local-harness/`)](local-harness/README.md)
- [Raw Live GKE Benchmark JSON](bench/results/live_gke_topo2_results.json)

## Repository Layout

```text
cross-plane-topo2-poc/
├── go.mod
├── pkg/tracelab/              # Shared TraceLab v0.0.2 latency estimator & tool classifier
├── exec-actor/                # Real gVisor actor + stateless pool binary & Dockerfile
├── tool-executor/             # Real async tool_executor service & Dockerfile
├── infer-gateway/             # Real Pub/Sub + SSE Frame-1 + KV prefetch adapter & Dockerfile
├── chat-gateway/              # Real OpenAI + A2A External Brain gateway over xplane
├── adk-agent/                 # Real google/adk-web LlmAgent + async xplane tool callbacks
├── deploy/gke/
│   ├── setup-pubsub.sh        # Provision GCP Pub/Sub topics/subs + Workload Identity IAM
│   ├── 00-namespace-and-pool.yaml
│   ├── 01-llmd-async-and-gateway.yaml
│   ├── 02-tool-executor-and-xplane.yaml
│   ├── 03-chat-gateway-and-frontends.yaml
│   ├── 04-kagent/             # kagent Helm values, Agent CRD, and install.sh
│   └── deploy.sh              # Build, push, register ATE resources, and deploy stack
├── bench/
│   ├── run_live_gke_topo2_bench.py  # Live Pub/Sub E2E check + 12-cell capacity sweep
│   ├── generate_charts.py           # Data-driven matplotlib charts from benchmark JSON
│   └── results/live_gke_topo2_results.json
└── docs/
    ├── blog_post_1_topo2_integration.md
    ├── blog_post_2_topo2_optimizations.md
    ├── tech_report.md
    ├── user_guide.md
    └── images/
```

## Quickstart

```bash
# Verify locally
go vet ./... && go test -race -count=1 ./...
deploy/gke/deploy.sh --dry-run

# Deploy live to GKE
deploy/gke/deploy.sh
```
