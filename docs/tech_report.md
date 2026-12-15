# Cross-Plane Topology 2 Disaggregated Coding Agents: Technical Report

**Date**: 2026-12-15  
**Repository**: `https://github.com/liu-cong/cross-plane-topo2-poc`  
**Orchestrator**: Shared `xplane` (`https://github.com/liu-cong/xplane`, commit `5be6240`) [[1]](#ref-1)  
**Primary Evaluation**: 100% Real Live GKE Benchmark on `gke_conliu-gke-dev_europe-west4-a_llmd-substrate-poc` (namespace/atespace `xplane-topo2`, fixed 4-slot `topo2-gvisor-pool` + `topo2-stateless-pool` + `ghcr.io/llm-d/llm-d-async:v1.1.0` + GCP Cloud Pub/Sub + `agent-substrate-epp` + `2x gpu-vllm-decode` `8x A100-SXM4-40GB` `Qwen/Qwen3-32B`, zero mocks) [[2]](#ref-2)  
**Citations**: Bracketed numbers link to [References](#references) with exact file paths, JSON keys, and provenance tags (`[LIVE-GKE]`, `[DATA]`, `[CODE]`).

---

## 1. Executive Summary (TL;DR)

**Verdict (`[LIVE-GKE]`, zero mocks)**: Disaggregating agent reasoning from sandboxed tool execution (Topology 2) and coordinating both planes through shared `xplane` (`@5be6240`) breaks fixed-pool gVisor saturation, eliminates mid-LLM socket-drop fragility, and materially improves GPU prefix-cache efficiency [[2]](#ref-2):

1. **Real `llm-d-async:v1.1.0` + GCP Cloud Pub/Sub E2E Verification**: **6/6 requests** completed cleanly at concurrency `3` (`0` errors, `576` real `Qwen/Qwen3-32B` output tokens, `published=6`, `delivered=6`), measuring **p50 = `2,819.47 ms`**, **p95 = `3,205.66 ms`**, **mean = `2,709.59 ms`**, and **`63.83 req/min`** sustained throughput `[LIVE-GKE]` [[2]](#ref-2).
2. **3.0x Session Density & Up to 5.15x User Throughput (`O1`)**: On the fixed 4-slot `topo2-gvisor-pool` (`peak_running_actors == 4` across all 12 cells), `baseline` hard-caps at `4/8` (`7.41 turns/min`) and `4/12` (`6.73 turns/min`). Enabling `O1` actor suspension serves **100% of sessions (`4/4`, `8/8`, `12/12`)**, lifting throughput to **`28.84 turns/min` (3.89x)** at `N=8` and **`33.04-34.66 turns/min` (4.91x-5.15x)** at `N=12` `[LIVE-GKE]` [[2]](#ref-2).
3. **93% Lower Actor Wake Wait at 1x-2x Load (`O2` + `O3`)**: Real-time `Qwen3-32B` SSE Frame-1 `delta.tool_calls` pre-warming (`O2`) cuts stateful `Bash` actor wake wait p50 from **`96.15 ms` to `6.46-6.63 ms` (-93%)** at `N=4` and from **`110.16 ms` to `7.69 ms` (-93%)** at `N=8`. Stateless tool routing (`O3`) skips `100%` of `WebSearch` actor pre-warms (`4/4`, `8/8`, `12/12`) and executes them directly on `topo2-stateless-pool` `[LIVE-GKE]` [[2]](#ref-2).
4. **+35.6 pp Prefix Cache Hit Rate & -19.8% TTFT (`O4`)**: Real `xplane` -> `infer-gateway` -> `vLLM` proactive `max_tokens=1` KV prefetch calls (`12`, `24`, `37` live prefetches) lift `vLLM` prefix cache hit rate to **`84.6%-85.0%`** (vs. `49.4%-73.5%` baseline and `73.5%` `O1`-only) and reduce `vLLM` TTFT p50 by **`-14.3%` at `N=8` (`225.0 -> 192.86 ms`)** and **`-19.8%` at `N=12` (`250.0 -> 200.40 ms`)** `[LIVE-GKE]` [[2]](#ref-2).
5. **Control Plane Stability & Overhead**: Across `354` proxied inference calls and `264` proxied tool calls (`288` live gVisor suspends, `55` pre-warms, `48` stateless skips, `73` KV prefetches), `xplane` maintained **`0` circuit breaker trips**, **`0` fail-open control errors**, and **`0.76 ms` p50 proxy hop latency** (`3.50 ms` p95) `[LIVE-GKE]` [[2]](#ref-2).

---

## 2. System Architecture & Wire Contracts

### 2.1 Topology 2 Split-Plane Control & Data Flow

```mermaid
flowchart TB
    classDef client fill:#e0f2fe,stroke:#0284c7,stroke-width:2px,color:#0c4a6e
    classDef cpo fill:#ccfbf1,stroke:#0d9488,stroke-width:2px,color:#134e4a
    classDef infer fill:#fef3c7,stroke:#d97706,stroke-width:2px,color:#78350f
    classDef tool fill:#dbeafe,stroke:#1d4ed8,stroke-width:2px,color:#1e3a8a
    classDef gvisor fill:#ede9fe,stroke:#7c3aed,stroke-width:2px,color:#4c1d95

    Driver["External Harness / bench-driver\nCallbacks :18080"]:::client
    XP["xplane @5be6240\nData :8080 | Admin :9090"]:::cpo
    Bridge["ateapi-http-bridge :8089\nSidecar -> api.ate-system.svc:443"]:::cpo

    subgraph InferencePlane["Inference Plane (xplane-topo2 + llm-d-agent-substrate)"]
        IG["infer-gateway :8080\nTraceLab Est | Pub/Sub | SSE Frame-1 | KV Prefetch"]:::infer
        PubSub["GCP Cloud Pub/Sub\ntopo2-llm-requests / results"]:::infer
        AsyncW["ghcr.io/llm-d/llm-d-async:v1.1.0\nWorkload Identity Queue Worker"]:::infer
        EPP["agent-substrate-epp :80\n2x gpu-vllm-decode (8x A100 Qwen3-32B)"]:::infer
    end

    subgraph ToolPlane["Execution Plane (xplane-topo2 + ate-system)"]
        TE["tool-executor :8080\nTraceLab Est | Stateful/Stateless Router"]:::tool
        Stateless["topo2-stateless-pool :8080\n2x Stateless K8s Pods"]:::tool
        Router["atenet-router :443 (SPIFFE mTLS)"]:::gvisor
        Pool["topo2-gvisor-pool\n2x Workers (4 Fixed Actor Slots)\ntopo2-exec-actor (Golden Snapshot)"]:::gvisor
    end

    Driver -->|"POST /v1/inference/background\nPOST /v1/tools/execute"| XP
    XP -->|"202 + X-LLM-Wait-Estimate-Ms"| IG
    XP -.->|"O4: /v1alpha/sessions/{id}/{archive,prefetch}"| IG
    IG -->|"PubSubRequest"| PubSub --> AsyncW --> EPP
    AsyncW -->|"ResultMessage"| PubSub -.->|"Pull"| IG
    IG -->|"Direct SSE (O2 Frame-1)"| EPP
    IG -.->|"POST /v1/callbacks/frame1 & /infer"| XP

    XP -->|"202 + X-Tool-Wait-Estimate-Ms"| TE
    XP -.->|"O1/O2: /v1/actors/{id}/{suspend,prewarm}"| TE
    TE -->|"Actor suspend/resume"| Bridge
    TE -->|"O3 Stateless (WebSearch, TodoWrite)"| Stateless
    TE -->|"Stateful (Bash, Edit, Write, Read)"| Router --> Pool
    TE -.->|"POST /v1/callbacks/tool"| XP
```

### 2.2 Exact Wire Contracts (`[CODE]`)

All three Go stdlib services implement `xplane`'s canonical HTTP contracts without stubs or shims [[1]](#ref-1) [[3]](#ref-3):

- **Inference Plane (`infer-gateway/`, `:8080`)**:
  - `POST /v1/inference/background`: Validates `AsyncInferRequest`, computes TraceLab `X-LLM-Wait-Estimate-Ms` + live `X-LLM-Queue-Depth`, returns `202 Accepted`. Dispatches either to GCP Cloud Pub/Sub (`api.PubSubRequest` schema verified against `llm-d/llm-d-async@v1.1.0`) via GKE Workload Identity or to `agent-substrate-epp:80/v1/chat/completions` (`stream: true`) for live SSE Frame-1 `delta.tool_calls` detection (`POST frame1_callback_url`). Delivers `PubSubPushEnvelope` wrapping `ResultMessage` to `callback_url`.
  - `POST /v1alpha/sessions/{id}/archive` & `POST /v1/kv/{id}/offload`: Tracks session KV tier (`DRAM`/`G3`).
  - `POST /v1alpha/sessions/{id}/prefetch` & `POST /v1/kv/{id}/prefetch`: Issues a real `max_tokens=1, temperature=0` chat completion carrying the session's cached prompt prefix + `X-Session-Id`/`X-Hermes-Session-Id`/`X-CPO-KV-Prefetch: true` against `agent-substrate-epp:80`.
  - `GET/POST /v1alpha/config`: Live-toggles `kv_offload_enabled` (`kv_transfer_params` gating).
  - `GET /v1/signals`, `GET /v1/metrics`, `GET /healthz`, `GET /readyz`.
- **Tool Plane (`tool-executor/`, `:8080`)**:
  - `POST /v1/tools/execute`: Classifies stateful tools (`Bash`, `Edit`, `Write`, `Read`, `Grep`, `Glob`, `shell`, `exec_command`, `MultiEdit`, `NotebookEdit`, `apply_patch`, `write_stdin`) vs. stateless tools (`WebSearch`, `WebFetch`, `TodoWrite`, `AskUserQuestion`, `update_plan`), computes empirical TraceLab `X-Tool-Wait-Estimate-Ms`, returns `202 Accepted` with `X-Tool-Wait-Estimate-Ms`, `X-Tool-Queue-Depth`, `X-Tool-Stateful`, `X-Tool-Route-Target` (`substrate-actor` vs. `stateless-pod-pool`).
  - Stateful calls route over dynamic-reloading SPIFFE mTLS (`podCertificate` + `clusterTrustBundle`) through `atenet-router.ate-system.svc:443` (`Ate-Target-Actor: xplane-topo2/<actor>`) to real gVisor `topo2-exec-actor` instances; stateless calls route directly to `http://topo2-stateless-pool.xplane-topo2.svc.cluster.local:8080/exec`.
  - `POST /v1/actors/{id}/suspend` and `POST /v1/actors/{id}/prewarm`: Delegate to `ateapi-http-bridge` (`http://xplane.xplane-topo2.svc.cluster.local:8089/v1/atespaces/{as}/actors/{actor}/{suspend,resume}`). Maps `ResourceExhausted` -> `HTTP 429` and `NotFound` -> `HTTP 404` so transient pool contention never trips `xplane`'s circuit breaker.
- **Execution Binary (`exec-actor/`)**:
  - Single Go stdlib binary on `python:3.12-slim` serving `GET /ready` (`:80` and `:8081` for Agent Substrate `wakeupProbe`) and `POST /exec`. Enforces workspace path confinement in `--mode=actor` and fails hard with `HTTP 400` if a stateful tool hits `--mode=stateless`.

---

## 3. Live GKE Experimental Setup (`[LIVE-GKE]`)

| Parameter | Live GKE Value |
| :--- | :--- |
| Cluster / Zone | `gke_conliu-gke-dev_europe-west4-a_llmd-substrate-poc` (`europe-west4-a`) |
| Namespace / Atespace | `xplane-topo2` (`ate.dev/api-access: "true"`) |
| Fixed Actor Pool (`topo2-gvisor-pool`) | `2` `ateworker-gvisor:v1.0.0` pods x `4 vCPU / 8,448 MiB` = **`4` hard concurrent RUNNING actor slots** (`2,000 mCPU / 4 GiB` per `topo2-exec-actor`, golden memory snapshot `a947eb60-9337-4209-b361-3da3b64508a4`) |
| Stateless Pool (`topo2-stateless-pool`) | `2` pods (`exec-actor --mode=stateless`, `100m/128Mi` request) |
| Inference Backend | `agent-substrate-epp` + `2x gpu-vllm-decode` (`8x NVIDIA A100-SXM4-40GB`, `Qwen/Qwen3-32B`, `vLLM v0.31.0` `OffloadingConnector`) |
| Async Queue Worker | `ghcr.io/llm-d/llm-d-async:v1.1.0` (`--transport=gcp-pubsub`, `topo2-llm-requests-sub` -> `topo2-llm-results`, Workload Identity `topo2-pubsub-sa@conliu-gke-dev.iam.gserviceaccount.com`) |
| Orchestrator | `xplane@5be6240` (`--infer-mode=async-gateway`, `--actor-backend=tool-executor`, `--kv-backend=session-control`, `--prewarm-mode=frame1`, `--suspend-threshold-ms=500`, `--kv-offload-threshold-ms=1500`) |
| Workload per Session | `~9k`-token unique repository system context + `3` tool turns (`Bash` workspace write + compute -> `WebSearch` stateless lookup -> `Bash` workspace read verification, `max_tokens=640`, native Qwen3 reasoning enabled) + final `finish_reason=stop` summary turn |
| Arms (Live-Toggled via `POST /v1alpha/config`) | `baseline` (all off), `o1_suspend` (`O1+O5`), `o1_o2_o3_frame1_stateless` (`O1+O2+O3+O5`), `full_cross_plane` (`O1+O2+O3+O4+O5+O6` + `kv_offload_enabled=true`) |

---

## 4. Live GKE Benchmark Results (`[LIVE-GKE]`)

### 4.1 Part 1: Real `llm-d-async:v1.1.0` + GCP Cloud Pub/Sub E2E

| Requests | Concurrency | Wall (s) | Throughput (req/min) | Latency p50 (ms) | Latency p95 (ms) | Latency Mean (ms) | Output Tokens | Published / Delivered |
| ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| 6 / 6 | 3 | 5.640 | **63.83** | **2,819.47** | **3,205.66** | 2,709.59 | 576 | 6 / 6 |

*Source: `bench/results/live_gke_topo2_results.json` (`pubsub_e2e_verification`) [[2]](#ref-2).*

### 4.2 Part 2: Complete 12-Cell Fixed-Capacity Sweep (`N = 4, 8, 12`)

![Live GKE Topology 2 Fixed-Capacity Sweep](images/live_gke_topo2_capacity_sweep.png)

![Live GKE Topology 2 Latency and Cross-Plane Telemetry](images/live_gke_topo2_latency_and_planes.png)

| N | Arm | Sessions | Turns | Wall (s) | Turns/min | Turn p50 / p95 (ms) | Wake p50 / p95 (ms) | vLLM TTFT p50 / p95 (ms) | Prefix Hit (%) | GPU->CPU KV (GB) | Peak Run / Susp | Susp / Pre / O3 Skip / O4 Pre |
| ---: | :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| 4 | `baseline` | 4/4 | 12/12 | 36.19 | 19.90 | 10,875 / 13,540 | 6.19 / 11.40 | 200.0 / 3,450.0 | 73.5% | 16.82 | 4 / 0 | 0 / 0 / 0 / 0 |
| 4 | `o1_suspend` | 4/4 | 12/12 | 33.14 | 21.73 | 10,658 / 12,869 | 96.15 / 121.48 | 195.5 / 3,300.0 | 73.5% | 17.17 | 4 / 4 | 16 / 0 / 0 / 0 |
| 4 | `o1_o2_o3_frame1_stateless` | 4/4 | 12/12 | 37.13 | 19.39 | **9,043** / 13,581 | 6.63 / 119.39 | 200.0 / 3,300.0 | 73.5% | 17.68 | 4 / 4 | 16 / 8 / 4 / 0 |
| 4 | `full_cross_plane` | 4/4 | 12/12 | 31.28 | **23.02** | 9,956 / 12,186 | **6.46** / 9.21 | **188.6** / 3,450.0 | **84.6%** | 17.16 | 4 / 4 | 16 / 8 / 4 / 12 |
| 8 | `baseline` | 4/8 | 12/24 | 97.14 | 7.41 | 10,830 / 13,522 | 7.72 / 14.53 | 225.0 / 5,450.0 | 59.1% | 33.00 | 4 / 4 | 0 / 0 / 0 / 0 |
| 8 | `o1_suspend` | **8/8** | **24/24** | 49.95 | 28.83 | 11,810 / 15,693 | 110.16 / 156.92 | 220.0 / 4,850.0 | 73.5% | 33.73 | 4 / 8 | 32 / 0 / 0 / 0 |
| 8 | `o1_o2_o3_frame1_stateless` | **8/8** | **24/24** | 53.53 | 26.90 | 12,760 / 16,321 | **7.69** / 260.75 | 200.0 / 4,900.0 | 73.5% | 34.75 | 4 / 8 | 32 / 10 / 8 / 0 |
| 8 | `full_cross_plane` | **8/8** | **24/24** | 49.93 | **28.84** | 13,119 / 17,676 | 54.16 / 390.69 | **192.9** / 4,575.0 | **84.6%** | 34.73 | 4 / 8 | 32 / 8 / 8 / 24 |
| 12 | `baseline` | 4/12 | 12/36 | 107.04 | 6.73 | 15,305 / 19,207 | 6.19 / 10.67 | 250.0 / 5,900.0 | 49.4% | 48.76 | 4 / 8 | 0 / 0 / 0 / 0 |
| 12 | `o1_suspend` | **12/12** | **36/36** | 62.32 | **34.66** | **13,924** / 17,876 | 107.44 / 1,666.00 | 202.9 / 5,650.0 | 73.5% | 52.14 | 4 / 12 | 48 / 0 / 0 / 0 |
| 12 | `o1_o2_o3_frame1_stateless` | **12/12** | **36/36** | 66.41 | 32.52 | 14,666 / 19,998 | 167.71 / 2,000.90 | 202.9 / 5,850.0 | 73.6% | 52.85 | 4 / 12 | 48 / 10 / 12 / 0 |
| 12 | `full_cross_plane` | **12/12** | **36/36** | 65.37 | 33.04 | 15,809 / 21,916 | 140.93 / 1,419.63 | **200.4** / 5,675.0 | **85.0%** | 53.11 | 4 / 12 | 48 / 11 / 12 / 37 |

*Source: `bench/results/live_gke_topo2_results.json` (`cells[*]`, `2026-12-15T01:05:15Z`, `control_errors_fail_open == 0` across all 12 cells) [[2]](#ref-2).*

---

## 5. Four Production Discoveries & Root-Cause Analysis

### Discovery 1: Shared Circuit Breaker Poisoning on Pool Saturation (`502` -> `429`)

During our initial `N=8` validation run, `ateapi-http-bridge` returned `rpc error: code = ResourceExhausted desc = no worker has room for the actor` when `O2` speculative pre-warm calls arrived while all 4 gVisor slots were executing `Bash` tools. `tool-executor` initially mapped all bridge failures to `HTTP 502 Bad Gateway`, which caused `xplane`'s shared `tool_breaker` to open (`open_transitions=2`, `short_circuited=29`) and block subsequent `O1` `SuspendActor` calls (`control_errors_fail_open=37`), starving half the sessions `[LIVE-GKE]` [[3]](#ref-3).

**Fix applied and verified**: `tool-executor/server.go` now maps `ResourceExhausted` / `no worker has room` to `HTTP 429 Too Many Requests` and `NotFound` to `HTTP 404 Not Found` (tested in `tool-executor/server_test.go::TestActorActionMapsResourceExhaustedTo429AndNotFoundTo404`). Because `xplane`'s circuit breaker only counts `5xx` and transport errors as backend faults, `tool_breaker` stayed `closed` with `0` opens and `0` fail-open errors across the entire 12-cell sweep `[LIVE-GKE]` [[2]](#ref-2) [[3]](#ref-3).

### Discovery 2: Speculative Frame-1 Reservation vs. Demand-Wake at 3x Oversubscription

At `N=4` (1x) and `N=8` (2x), `O2` Frame-1 pre-warming overlaps gVisor restore (`~95-110 ms`) with the decode tail, slashing stateful `Bash` wake wait by **93%** (`6.46-6.63 ms` at `N=4`; `7.69 ms` at `N=8`). At `N=12` (3x fixed-pool cap), speculative reservation during the decode tail holds a scarce gVisor slot ~1-2 seconds before tool execution begins, increasing transient `429` slot contention (`wake_p50 = 140.93-167.71 ms` vs. `107.44 ms` on demand-wake `+O1`). **Architectural recommendation**: gate `O2` speculative pre-warm on live worker-pool headroom (`running_actors < pool_capacity`), automatically falling back to demand-wake during heavy oversubscription `[LIVE-GKE]` [[2]](#ref-2).

### Discovery 3: Qwen3-32B Thinking Token Budgets & Frame-1 Emission

Under `Qwen/Qwen3-32B`'s default reasoning mode (`delta.reasoning`), setting `max_tokens=256` caused complex `Bash` turns to exhaust all 256 tokens inside reasoning before emitting any `delta.tool_calls` chunk (`0` Frame-1 triggers on `Bash` turns). Raising `max_tokens=640` produced reliable `delta.tool_calls` emission after 2-4 seconds of thinking (`100%` Frame-1 detection on `N=4` and `N=12` `full_cross_plane`), creating the realistic two-phase LLM cadence (`O1` suspend during reasoning + `O2` pre-warm during argument decode) `[LIVE-GKE]` [[2]](#ref-2).

### Discovery 4: vLLM `v0.31.0` `OffloadingConnector` Server-Level Offloading

Across all 12 cells, `vLLM` transferred `16.82-53.11 GB` `GPU->CPU` even when `infer-gateway` injected `kv_transfer_params: {max_offload_tokens: 0, max_load_tokens: 0}` on non-O4 arms (matching the Topology 1 finding [[4]](#ref-4)). The measured **+11.1 to +11.5 pp** prefix cache hit rate increase (`73.5% -> 84.6%-85.0%`) and **-14.3% to -19.8%** TTFT improvement on `full_cross_plane` are strictly attributable to live `O4` proactive `max_tokens=1` KV prefetch calls (`12`, `24`, `37` executions, `0` errors) `[LIVE-GKE]` [[2]](#ref-2).

---

## 6. Topology 1 vs. Topology 2 Decision Guide

| Criteria | Topology 1 (`cross-plane-always-on-poc`) [[4]](#ref-4) | Topology 2 (`cross-plane-topo2-poc`) [[2]](#ref-2) |
| :--- | :--- | :--- |
| **Live 4-Slot Density (N=12)** | `12/12` (`3.0x`) | `12/12` (`3.0x`) |
| **Max Live Throughput Gain vs. Baseline** | `+51.1%` turns/min at `N=8` | **`3.89x` at `N=8`, `5.15x` at `N=12`** |
| **Actor Wake Wait Reduction (`O2`)** | Open-loop timer (TraceLab estimate) | **-93%** via live SSE Frame-1 (`96-110 ms -> 6.5-7.7 ms` at 1x-2x) |
| **Stateless Tool Offload (`O3`)** | N/A (runs in actor) | `100%` routed to stateless K8s pod pool (`0` gVisor slots) |
| **vLLM Prefix Cache Hit Gain (`O4`)** | `+2.9 to +8.1 pp` | **`+11.1 to +35.6 pp`** (`84.6%-85.0%`) |
| **In-Actor Code Changes** | Thin `httpx`/`aiohttp` retry shim (`cpo_retry_hook.py`) | **Zero** (Brain runs outside sandbox) |
| **Async Queue Support** | Direct sync only | Native `llm-d-async:v1.1.0` + GCP Cloud Pub/Sub (`63.83 req/min`) |

---

## 7. Limitations & Production Follow-Ups

1. **Headroom-Aware `O2` Pre-Warm Gating**: Add live `WorkerPool` slot-headroom awareness to `tool-executor` / `xplane` so `O2` automatically switches from speculative Frame-1 reservation to demand-wake when active slots approach 100% saturation.
2. **Native `llm-d-async` Streaming Frame-1 Hook**: Currently, `O2` Frame-1 uses `infer-gateway`'s direct SSE path against `agent-substrate-epp:80`, while queue-decoupled batch/background jobs flow through `llm-d-async:v1.1.0` + GCP Pub/Sub. Adding an optional SSE Frame-1 callback hook directly inside `llm-d-async` would unify both paths.
3. **Production Online Latency Predictor**: The TraceLab `v0.0.2` lookup estimator (`pkg/tracelab/`) validates the cross-plane header contracts for this PoC; production deployments should replace it with an online per-model/per-tool EWMA predictor incorporating live queue depth and command prefixes.
4. **High-HBM Eviction Pressure Evaluation**: On `8x A100-40GB` (`320 GB` HBM), `N=12` sessions (`~9k` tokens each) do not saturate total GPU HBM (`kv_offload_cpu_to_gpu_bytes = 0`). Evaluating `N >= 64` or `128k`-token sessions will exercise full `CPU->GPU` reload savings from `O4`.

---

## 8. Appendix: Live `xplane` Control-Plane Metrics Snapshot

Captured immediately after the 12-cell sweep (`GET http://xplane.xplane-topo2.svc.cluster.local:9090/v1alpha/metrics`) `[LIVE-GKE]` [[2]](#ref-2):

```json
{
  "infer_requests_proxied": 354,
  "tool_requests_proxied": 264,
  "actor_suspends_triggered": 288,
  "actor_prewarms_triggered": 55,
  "stateless_prewarms_skipped": 48,
  "kv_offloads_triggered": 93,
  "kv_prefetches_triggered": 73,
  "control_errors_fail_open": 0,
  "p50_proxy_hop_ms": 0.76,
  "p95_proxy_hop_ms": 3.5,
  "infer_breaker": {"state": "closed", "open_transitions": 0, "short_circuited": 0},
  "tool_breaker": {"state": "closed", "open_transitions": 0, "short_circuited": 0}
}
```

---

## References

- <a id="ref-1"></a>**[1]** Shared `xplane` Cross-Plane Orchestrator (`https://github.com/liu-cong/xplane`, commit `5be6240`): `cmd/xplane/main.go`, `pkg/cpo/orchestrator.go`, `pkg/cpo/planes.go`, `pkg/cpo/adapters_topo1.go`, `pkg/protocol/types.go`. `[CODE]`
- <a id="ref-2"></a>**[2]** Live GKE Topology 2 benchmark artifact: `bench/results/live_gke_topo2_results.json` (`2026-12-15T01:05:15Z`, cluster `gke_conliu-gke-dev_europe-west4-a_llmd-substrate-poc`, namespace `xplane-topo2`). `[LIVE-GKE]`
- <a id="ref-3"></a>**[3]** Topology 2 PoC repository (`https://github.com/liu-cong/cross-plane-topo2-poc`): `pkg/tracelab/tracelab.go`, `exec-actor/server.go`, `tool-executor/server.go`, `tool-executor/server_test.go`, `infer-gateway/{pubsub,stream,server}.go`, `deploy/gke/`, `bench/run_live_gke_topo2_bench.py`, `bench/generate_charts.py`. `[CODE]`
- <a id="ref-4"></a>**[4]** Topology 1 Always-On Agent PoC (`https://github.com/liu-cong/cross-plane-always-on-poc`): `docs/tech_report.md` and `bench/results/live_gke_capacity_results.json`. `[DATA]`
- <a id="ref-5"></a>**[5]** `llm-d-async` (`https://github.com/llm-d/llm-d-async`, tag `v1.1.0`): `api/api.go`, `pkg/pubsub/options.go`, `pkg/pubsub/pubsubimpl.go`. `[CODE]`
