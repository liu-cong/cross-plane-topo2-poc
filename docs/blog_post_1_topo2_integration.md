# Decoupling the Brain from the Hands: Building Topology 2 Coding Agents on Agent Substrate, llm-d, and xplane

**Series**: Cross-Plane Coding Agents on GKE (Part 1 of 2 - Integration & Reference Architecture)  
**Date**: 2026-12-15  
**Repository**: `https://github.com/liu-cong/cross-plane-topo2-poc`  
**Orchestrator**: `github.com/liu-cong/xplane` (`@5be6240`) [[1]](#ref-1)  
**Evidence Scope**: Every runtime number below is tagged `[LIVE-GKE]` (live cluster `llmd-substrate-poc`, `europe-west4-a`, zero mocks) [[2]](#ref-2) or `[CODE]` (verified source inspection) [[3]](#ref-3).

---

## TL;DR

**Conclusion**: Running an agent's reasoning loop ("Brain") outside its sandboxed tool container ("Hands") eliminates outbound-socket teardown across checkpoints and lets both GPU inference (`llm-d` / `llm-d-async:v1.1.0`) and sandbox compute (`Agent Substrate` gVisor actors) scale and suspend independently [[1]](#ref-1) [[4]](#ref-4).

- **Minimal glue**: Three small pure-Go stdlib services (`infer-gateway`, `tool-executor`, `exec-actor`) connect stock `ghcr.io/llm-d/llm-d-async:v1.1.0`, `agent-substrate-epp`, `Qwen/Qwen3-32B` (`8x A100`), `Agent Substrate` gVisor `WorkerPool`, and shared `xplane` (`@5be6240`) with zero harness forks `[CODE]` [[1]](#ref-1) [[3]](#ref-3).
- **Drop-in harness compatibility**: Unmodified synchronous harnesses (OpenCode, Codex) point their OpenAI base URL at `xplane` (`:8080`), which bridges `POST /v1/chat/completions` and `POST /v1/responses` onto the asynchronous inference plane automatically `[CODE]` [[1]](#ref-1).
- **Verified live on GKE**: In our end-to-end GCP Cloud Pub/Sub verification through live `ghcr.io/llm-d/llm-d-async:v1.1.0` and `8x A100 Qwen/Qwen3-32B`, **6/6 requests** completed with zero errors at **p50 = `2,819.47 ms`**, **p95 = `3,205.66 ms`**, and **`63.83 req/min`** sustained throughput `[LIVE-GKE]` [[2]](#ref-2).

---

## 1. Why Decouple the Brain from the Hands?

Coding agents alternate between two mutually exclusive execution phases on every turn:

1. **Inference wait (sandbox idle, GPU active)**: The LLM generates reasoning tokens and tool-call JSON over 3 to 15 seconds. Any sandbox holding `2 vCPU / 4 GiB RAM` sits completely idle waiting on HTTP bytes.
2. **Tool execution (GPU KV cache idle, sandbox active)**: The sandbox compiles code, runs `pytest`, or edits files over 1 to 10+ seconds while the session's multi-thousand-token KV cache sits pinned in GPU HBM.

In **Topology 1 (Co-Located)**, the agent harness runs *inside* the gVisor sandbox. Suspending the sandbox mid-LLM tears down its outbound `atunnel` TCP connection (`CheckpointWorkload` calls `s.tunnel.Deactivate()` before `runsc checkpoint`) [[5]](#ref-5). Topology 1 solves this cleanly using `xplane`'s `X-Agent-Call-Id` replay store plus an in-actor HTTP retry shim [[6]](#ref-6).

In **Topology 2 (Disaggregated Split-Plane)**, we remove the harness from the sandbox altogether:

- The **Brain** (external harness or orchestrator client) runs statelessly outside the sandbox and issues asynchronous inference requests and tool requests through `xplane`.
- The **Hands** (stateful gVisor actors for `Bash`, `Edit`, `Write`, `Read`, `Grep`, `Glob`) run strictly on demand inside Agent Substrate, while stateless tools (`WebSearch`, `WebFetch`, `TodoWrite`, `AskUserQuestion`, `update_plan`) bypass gVisor completely and execute on a lightweight Kubernetes pod pool `[CODE]` [[3]](#ref-3).
- Because the gVisor sandbox no longer owns any outbound LLM HTTP socket, `xplane` can suspend and resume the actor cleanly between turns without retry hooks, replay shims, or dropped sockets `[CODE]` [[1]](#ref-1).

---

## 2. Topology 2 Reference Architecture (Minimal Glue)

Our live GKE deployment (`namespace: xplane-topo2`) pairs off-the-shelf `xplane`, `llm-d-async:v1.1.0`, `llm-d` EPP + `vLLM`, and `Agent Substrate` with three thin Go stdlib adapters:

```mermaid
flowchart LR
    classDef client fill:#e0f2fe,stroke:#0284c7,stroke-width:2px,color:#0c4a6e
    classDef cpo fill:#ccfbf1,stroke:#0d9488,stroke-width:2px,color:#134e4a
    classDef infer fill:#fef3c7,stroke:#d97706,stroke-width:2px,color:#78350f
    classDef tool fill:#dbeafe,stroke:#1d4ed8,stroke-width:2px,color:#1e3a8a
    classDef gvisor fill:#ede9fe,stroke:#7c3aed,stroke-width:2px,color:#4c1d95

    H["Agent Harness / Client\n(OpenCode, Codex, or Native Async)"]:::client
    XP["xplane @5be6240\nData :8080 | Admin :9090\n+ ateapi-http-bridge :8089"]:::cpo

    IG["infer-gateway :8080\nPub/Sub + SSE Frame-1 + KV Prefetch"]:::infer
    PS["GCP Cloud Pub/Sub\ntopo2-llm-requests / results"]:::infer
    LA["ghcr.io/llm-d/llm-d-async:v1.1.0\nAsync Queue Worker"]:::infer
    EPP["agent-substrate-epp :80\n2x gpu-vllm-decode (8x A100 Qwen3-32B)"]:::infer

    TE["tool-executor :8080\nTraceLab Wait Est + Stateful/Stateless Router"]:::tool
    SP["topo2-stateless-pool :8080\n2x Stateless K8s Pods (WebSearch, TodoWrite)"]:::tool
    AR["atenet-router :443 (SPIFFE mTLS)\n-> topo2-gvisor-pool (4 Fixed Actor Slots)"]:::gvisor

    H -->|"POST /v1/inference/background\nor /v1/chat/completions"| XP
    H -->|"POST /v1/tools/execute"| XP

    XP -->|"202 + X-LLM-Wait-Estimate-Ms"| IG
    XP -.->|"POST /v1alpha/sessions/{id}/{archive,prefetch}"| IG
    IG -->|"PubSubRequest (Workload Identity)"| PS
    PS --> LA --> EPP
    LA -->|"ResultMessage"| PS
    PS -.->|"Pull + PubSubPushEnvelope"| IG
    IG -->|"Direct SSE Stream (Frame-1 O2)"| EPP
    IG -.->|"POST /v1/callbacks/frame1 & /infer"| XP

    XP -->|"202 + X-Tool-Wait-Estimate-Ms"| TE
    XP -.->|"POST /v1/actors/{id}/{suspend,prewarm}"| TE
    TE -->|"Stateless Tools (O3)"| SP
    TE -->|"Stateful Tools (mTLS)"| AR
    TE -.->|"POST /v1/callbacks/tool"| XP
```

### Component Breakdown: Off-the-Shelf vs. Thin Adapters

| Component | Status | Runtime Role | Implementation |
| :--- | :--- | :--- | :--- |
| **`xplane` (`@5be6240`)** | Existing (Shared) | Cross-plane state machine (`--infer-mode=async-gateway`, `--actor-backend=tool-executor`, `--kv-backend=session-control`, `--prewarm-mode=frame1`), SSRF-guarded callback routing, Sync-to-Async bridge, live `POST /v1alpha/config` `[CODE]` [[1]](#ref-1). | `us-central1-docker.pkg.dev/conliu-gke-dev/llm-d/xplane@sha256:074df1...` |
| **`ateapi-http-bridge`** | Existing (Shared) | Sidecar on `:8089` translating HTTP actor `suspend`/`resume` calls to `api.ate-system.svc:443` with projected K8s SA tokens `[CODE]` [[3]](#ref-3). | `us-central1-docker.pkg.dev/conliu-gke-dev/llm-d/ateapi-http-bridge@sha256:e00dbb...` |
| **`llm-d-async:v1.1.0`** | Existing (Upstream) | Pulls `PubSubRequest` jobs from `topo2-llm-requests-sub`, invokes `agent-substrate-epp:80/v1/chat/completions`, publishes `ResultMessage` to `topo2-llm-results` `[CODE]` [[4]](#ref-4). | `ghcr.io/llm-d/llm-d-async:v1.1.0` |
| **`agent-substrate-epp` + `vLLM`** | Existing (Upstream) | `llm-d` inference router + `2x gpu-vllm-decode` (`8x NVIDIA A100-SXM4-40GB`, `Qwen/Qwen3-32B`, `vLLM v0.31.0` `OffloadingConnector`) `[LIVE-GKE]` [[2]](#ref-2). | `namespace: llm-d-agent-substrate` |
| **`Agent Substrate` gVisor** | Existing (Upstream) | `ate-api-server`, `atenet-router` (SPIFFE mTLS), `topo2-gvisor-pool` (`2` workers x `4 vCPU / 8,448 MiB` = `4` fixed actor slots, golden memory snapshots) `[LIVE-GKE]` [[2]](#ref-2). | `ateworker-gvisor:v1.0.0` |
| **`infer-gateway/`** | New (Thin Go Adapter) | Pure Go stdlib `:8080` service bridging `xplane` to both GCP Pub/Sub (`llm-d-async:v1.1.0`) and direct SSE streaming (`Frame-1` detection + `max_tokens=1` vLLM KV prefetch) `[CODE]` [[3]](#ref-3). | `infer-gateway/{pubsub,stream,server,main}.go` |
| **`tool-executor/`** | New (Thin Go Adapter) | Pure Go stdlib `:8080` service classifying stateful vs. stateless tools, computing TraceLab wait estimates, routing via SPIFFE mTLS (`atenet-router`) or `topo2-stateless-pool`, and driving actor suspend/prewarm via `ateapi-http-bridge` `[CODE]` [[3]](#ref-3). | `tool-executor/{server,main}.go` |
| **`exec-actor/`** | New (Thin Go Binary) | Lightweight Go stdlib binary on `python:3.12-slim` serving `/ready` and `/exec` inside both `topo2-exec-actor` (`--mode=actor`) and `topo2-stateless-pool` (`--mode=stateless`) `[CODE]` [[3]](#ref-3). | `exec-actor/{server,main}.go` |

---

## 3. Dual-Mode Inference Adapter (`llm-d-async` Pub/Sub + Direct SSE)

`ghcr.io/llm-d/llm-d-async:v1.1.0` is a queue-driven worker rather than an HTTP API gateway: it pulls `api.PubSubRequest` messages from a GCP Cloud Pub/Sub subscription and publishes `api.ResultMessage` payloads to a results topic [[4]](#ref-4). `infer-gateway/` bridges `xplane` cleanly across two real dispatch paths:

1. **Queue-Decoupled Path (`llm-d-async:v1.1.0` + GCP Cloud Pub/Sub)**:
   - On `POST /v1/inference/background`, `infer-gateway` returns `202 Accepted` immediately with TraceLab-calibrated `X-LLM-Wait-Estimate-Ms` and live `X-LLM-Queue-Depth`.
   - It authenticates via GKE Workload Identity (`metadata.google.internal` OAuth2 bearer token bound to `topo2-pubsub-sa@conliu-gke-dev.iam.gserviceaccount.com`) and publishes an exact `llm-d-async:v1.1.0` `PubSubRequest` (`id`, `created`, `deadline`, `payload`, `headers`, `endpoint`, `model`) to `topo2-llm-requests` `[CODE]` [[3]](#ref-3).
   - Two background pull loops pull completed `ResultMessage` entries from `topo2-llm-results-sub`, wrap them in `PubSubPushEnvelope`, deliver to `xplane`'s authenticated `/v1/callbacks/infer` route, and acknowledge Pub/Sub only after `2xx` delivery `[CODE]` [[3]](#ref-3).
2. **Real-Time Streaming + Frame-1 Path (Direct SSE)**:
   - When `xplane` sets `frame1_callback_url` (`O2` enabled), `infer-gateway` streams `POST /v1/chat/completions` (`stream: true`) from `agent-substrate-epp:80`.
   - As `Qwen/Qwen3-32B` decodes tokens, the first SSE chunk containing `delta.tool_calls[].function.name` immediately triggers `POST frame1_callback_url` (`Frame1Notification{request_id, session_id, turn_index, tool_name, stateful}`) while the gateway finishes reassembling the full completion `[CODE]` [[3]](#ref-3).

---

## 4. Plugging In Unmodified Harnesses (OpenCode & Codex)

External harnesses do not need to speak `/v1/inference/background` to run on Topology 2. `xplane` exposes standard synchronous OpenAI endpoints (`POST /v1/chat/completions` and `POST /v1/responses`) on `:8080` and performs Sync-to-Async bridging transparently `[CODE]` [[1]](#ref-1):

```mermaid
sequenceDiagram
    participant C as Unmodified Harness (OpenCode / Codex)
    participant X as xplane (:8080)
    participant IG as infer-gateway (:8080)
    participant LA as llm-d-async + Qwen3-32B

    C->>X: POST /v1/chat/completions (X-Agent-Session-Id, Ate-Target-Actor)
    X->>IG: POST /v1/inference/background (rewritten callback_url)
    IG-->>X: 202 Accepted (X-LLM-Wait-Estimate-Ms, X-LLM-Queue-Depth)
    Note over X: O1 suspends idle gVisor actor while harness waits
    IG->>LA: GCP Pub/Sub PubSubRequest (or SSE stream)
    LA-->>IG: ResultMessage (200 OK chat.completion JSON)
    IG->>X: POST /internal/sync-complete/{req_id}?token=...
    X-->>C: 200 OK (JSON or buffered SSE stream)
```

- **Zero fork**: Set `OPENAI_BASE_URL=http://xplane.xplane-topo2.svc.cluster.local:8080/v1` and pass `X-Agent-Session-Id` + `Ate-Target-Actor: xplane-topo2/<actor>` `[CODE]` [[1]](#ref-1).
- **Security isolation**: `xplane` enforces DNS-1123 atespace allowlisting (`--atespaces=xplane-topo2`), dial-time callback CIDR/allowlist SSRF protection, and isolates admin controls (`/v1alpha/*`) on `:9090` `[CODE]` [[1]](#ref-1).

---

## 5. Live GKE Verification: `llm-d-async:v1.1.0` + GCP Cloud Pub/Sub E2E

Before running the 12-cell cross-plane sweep (covered in Part 2), we verified the real queue-decoupled inference path end-to-end inside `bench-driver` in `xplane-topo2` (`bench/results/live_gke_topo2_results.json`, `pubsub_e2e_verification`) `[LIVE-GKE]` [[2]](#ref-2):

| Metric | Live GKE Measurement `[LIVE-GKE]` | Notes |
| :--- | ---: | :--- |
| Requests Submitted / Succeeded | **6 / 6 (100%)** | `0` errors; concurrency `3` against `Qwen/Qwen3-32B` (`max_tokens=96`) |
| GCP Pub/Sub Published / Delivered | **6 / 6** | Verified via `infer-gateway` `/v1/metrics` counters |
| End-to-End Latency p50 | **2,819.47 ms** | Includes Pub/Sub publish, `llm-d-async:v1.1.0` pull, `Qwen3-32B` decode, result publish, pull, and `xplane` callback |
| End-to-End Latency p95 | **3,205.66 ms** | Tight tail across all 6 concurrent completions |
| Mean Latency | **2,709.59 ms** | `576` total real completion tokens generated |
| Sustained Throughput | **63.83 req/min** | Wall time `5.64 s` for 6 requests at concurrency 3 |

*Source: `bench/results/live_gke_topo2_results.json` (`pubsub_e2e_verification`, recorded `2026-12-15T01:05:15Z`) [[2]](#ref-2).*

---

## 6. Quickstart on GKE

One idempotent script builds and pushes the three Go images, provisions GCP Cloud Pub/Sub and Workload Identity IAM, patches `atenet-router`'s SPIFFE allowlist, registers the `xplane-topo2` atespace and golden-snapshot `ActorTemplate`, and deploys the full stack `[CODE]` [[3]](#ref-3):

```bash
git clone https://github.com/liu-cong/cross-plane-topo2-poc.git
cd cross-plane-topo2-poc

# Validate manifests and Go services locally
go vet ./... && go test -race -count=1 ./...
deploy/gke/deploy.sh --dry-run

# Deploy live to GKE (conliu-gke-dev / europe-west4-a / llmd-substrate-poc)
deploy/gke/deploy.sh
```

In **Part 2**, we turn on `O1` actor suspension, `O2` Frame-1 pre-warming, `O3` stateless tool routing, and `O4` proactive KV prefetch via `xplane`'s live `POST /v1alpha/config` endpoint and measure a full 12-cell fixed-capacity sweep (`N = 4, 8, 12`) on the 4-slot gVisor pool.

---

## References

- <a id="ref-1"></a>**[1]** Shared `xplane` Cross-Plane Orchestrator (`github.com/liu-cong/xplane`, commit `5be6240`): `cmd/xplane/main.go`, `pkg/cpo/orchestrator.go`, `pkg/cpo/planes.go`, `pkg/protocol/types.go`. `[CODE]`
- <a id="ref-2"></a>**[2]** Live GKE Topology 2 benchmark artifact: `bench/results/live_gke_topo2_results.json` (`2026-12-15T01:05:15Z`, cluster `gke_conliu-gke-dev_europe-west4-a_llmd-substrate-poc`, namespace `xplane-topo2`). `[LIVE-GKE]`
- <a id="ref-3"></a>**[3]** Topology 2 PoC repository (`https://github.com/liu-cong/cross-plane-topo2-poc`): `exec-actor/`, `tool-executor/`, `infer-gateway/`, `pkg/tracelab/`, `deploy/gke/`. `[CODE]`
- <a id="ref-4"></a>**[4]** `llm-d-async` (`github.com/llm-d/llm-d-async`, tag `v1.1.0`): `api/api.go`, `pkg/pubsub/options.go`, `pkg/pubsub/pubsubimpl.go`. `[CODE]`
- <a id="ref-5"></a>**[5]** Agent Substrate `ateworker-gvisor` checkpoint behavior (`CheckpointWorkload` calls `s.tunnel.Deactivate()` prior to `runsc checkpoint`), documented in `cross-plane-always-on-poc/docs/tech_report.md` Section 2. `[CODE]`
- <a id="ref-6"></a>**[6]** Topology 1 Always-On Agent PoC (`https://github.com/liu-cong/cross-plane-always-on-poc`): co-located `xplane` `--in-actor-replay=true` evaluation and `docs/tech_report.md`. `[DATA]`
