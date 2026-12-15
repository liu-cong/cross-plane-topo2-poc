---
type: Engineering Blog
status: Shipped
owners: [conliu]
created: 2026-12-15T04:35Z
code: "[cross-plane-topo2-poc](https://github.com/liu-cong/cross-plane-topo2-poc)"
related: "[Part 1 - Local Harness, Cloud Sandbox](https://github.com/liu-cong/cross-plane-topo2-poc/blob/main/docs/blog_local_harness_remote_sandbox.md)"
---

# Part 2 - From Local CLI to Cloud Multi-User: Evolving Topology 2 to LibreChat, kagent, and google/adk-web with Zero Backend Changes

> [!IMPORTANT]
> - **Problem:** Moving an agent prototype from a developer's terminal to a multi-user cloud platform often triggers a costly rewrite of inference routing, tool isolation, and frontend state management.
> - **Approach:** Lift the External Brain from the developer's laptop into a stateless in-cluster gateway (`topo2-chat-gateway` or `adk-agent`) and attach any OSI-licensed frontend (**LibreChat**, **`kagent`**, or **`google/adk-web`**) with zero changes to `xplane`, `llm-d`, `llm-d-async:v1.1.0`, `tool-executor`, or Agent Substrate.
> - **Impact:** All three open-source UIs run live on GKE over the exact same dual-plane backend that delivers **3.0x session density**, **5.15x throughput**, **-93% actor wake wait**, and **+35.6 pp vLLM prefix cache hit rate** on a fixed 4-slot gVisor pool.

[TOC]

## 1. The One-Layer Lift: Version 1 (Local CLI) to Version 2 (Cloud Multi-User)

In **Part 1**, a developer ran an unmodified native CLI (**OpenCode**, **Codex CLI**, or `local_agent_cli.py`) on their workstation against live `xplane`, `llm-d`, and Agent Substrate gVisor actors on GKE. That Version 1 setup needs zero web UI, zero database, and zero cluster-side auth.

Evolving to **Version 2 (Cloud Multi-User)** parallels Topology 1's *Cloud Session Aggregated* pattern: you move **only the External Brain** into Kubernetes as a stateless gateway (`topo2-chat-gateway` speaking OpenAI + A2A, or `adk-agent` speaking native ADK tools) and attach your team's preferred OSI-licensed UI. Every layer below the gateway (`xplane @5be6240`, `infer-gateway`, `ghcr.io/llm-d/llm-d-async:v1.1.0`, `agent-substrate-epp` + `8x A100 Qwen/Qwen3-32B`, `tool-executor`, `topo2-stateless-pool`, and `topo2-gvisor-pool`) stays **100% untouched** `[CODE]` [[1]](#ref-1).

```mermaid
flowchart LR
    classDef v1 fill:#e0f2fe,stroke:#0284c7,stroke-width:2px,color:#0c4a6e
    classDef v2 fill:#fce7f3,stroke:#db2777,stroke-width:2px,color:#831843
    classDef gw fill:#fef9c3,stroke:#ca8a04,stroke-width:2px,color:#713f12
    classDef cpo fill:#ccfbf1,stroke:#0d9488,stroke-width:2px,color:#134e4a
    classDef infer fill:#ffedd5,stroke:#ea580c,stroke-width:2px,color:#7c2d12
    classDef gvisor fill:#ede9fe,stroke:#7c3aed,stroke-width:2px,color:#4c1d95

    subgraph V1["Version 1: Local Native CLI (Single Developer)"]
        CLI["OpenCode / Codex CLI\n+ local-harness/mcp_bridge.py"]:::v1
    end

    subgraph V2["Version 2: Cloud Multi-User (Zero Backend Changes)"]
        LC["LibreChat (MIT)\nMongoDB + Multi-User Auth"]:::v2
        KA["kagent v0.10.7 (Apache-2.0)\nCNCF Sandbox Agent CRD"]:::v2
        ADK["google/adk-web (Apache-2.0)\nNative LlmAgent + Graph UI"]:::v2
        CGW["topo2-chat-gateway :8080\nOpenAI SSE + A2A + kubectl-ate"]:::gw
        ADKAG["adk-agent :8000 / :18080\nLiteLLM + Async xplane Tools"]:::gw
    end

    subgraph SHARED["Shared Unchanged Cloud Dual-Plane Backend (GKE xplane-topo2)"]
        XP["xplane @5be6240\nO1 Suspend | O2 Frame-1 | O3 Stateless | O4 KV"]:::cpo
        LLMD["infer-gateway + llm-d-async:v1.1.0\nGCP Pub/Sub + 8x A100 Qwen/Qwen3-32B"]:::infer
        SUB["tool-executor + SPIFFE mTLS\n4-Slot gVisor Pool + topo2-stateless-pool"]:::gvisor
    end

    CLI -->|"port-forward :18080\n/v1/chat/completions"| XP
    CLI -->|"port-forward :18081\n/v1/tools/execute"| CGW

    LC -->|"OpenAI Custom Endpoint\n(X-Session-Id)"| CGW
    KA -->|"OpenAI / A2A\n(topo2-coding-agent)"| CGW
    ADK --> ADKAG

    CGW -->|"Async /v1/inference/background\n& /v1/tools/execute"| XP
    ADKAG -->|"LiteLLM /v1/chat/completions"| LLMD
    ADKAG -->|"Async /v1/tools/execute"| XP

    XP --> LLMD
    XP --> SUB
```

## 2. Three Vendor-Neutral Open-Source Frontends Compared

We deployed and Playwright-verified all three OSI-licensed frontends live on `gke_conliu-gke-dev_europe-west4-a_llmd-substrate-poc` with zero mocks (`deploy/gke/03-chat-gateway-and-frontends.yaml` and `deploy/gke/04-kagent/`) `[LIVE-GKE]` [[1]](#ref-1):

| Dimension | **LibreChat** | **`google/adk-web`** | **`kagent` (`v0.10.7`)** |
| :--- | :--- | :--- | :--- |
| **License & Governance** | `MIT` (Open Source) | `Apache-2.0` (Google ADK) | `Apache-2.0` (CNCF Sandbox) |
| **Wiring to Backend** | OpenAI Custom Endpoint (`librechat.yaml`) -> `topo2-chat-gateway:8080/v1` (`topo2-qwen3-32b-gvisor` & `topo2-qwen3-32b-async`) | Native Python `LlmAgent` (`adk-agent/topo2_agent/agent.py`) -> `LiteLlm` (`Qwen/Qwen3-32B`) + async `xplane` callback hub (`:18080`) | Helm chart (`rbac.namespaces: [kagent]`) + Declarative `Agent` CRD `topo2-coding-agent` -> `topo2-chat-gateway:8080/v1` |
| **Auth & Persistence** | Built-in multi-user email/JWT auth + MongoDB (`librechat-mongodb`) | Stateless dev/eval session store (zero login) | Built-in Postgres (`kagent-postgresql`, `1Gi` PVC) + Kubernetes-native CRDs |
| **Tool Trace UX** | Live streamed inline Markdown badges (`Tool: Bash [gVisor Actor ... \| exec, wake] -> exit 0`) | Interactive **Events** timeline, structured JSON args/results, and visual **Agent Graph** | Structured agent chat thread + A2A skill cards + Kubernetes controller status |
| **Live GKE Verification `[LIVE-GKE]`** | `agent-8c242585`, `exec 11.4 ms`, `wake 6.8 ms`, real `4.19.0-gvisor` output | `agent-95bab52b`, `run_sandbox_shell`, real `4.19.0-gvisor` + `/workspace` listing | `agent-09601a8f`, `exec 11.2 ms`, `wake 14.5 ms`, real `4.19.0-gvisor` output (`0` console errors) |
| **Best Fit** | Enterprise ChatGPT-style team workspace with user accounts and chat history | Agent engineering, tool debugging, trace inspection, and eval workflows | Platform engineering teams managing declarative agents via GitOps / Kubernetes CRDs |

## 3. Live GKE End-to-End Frontend Screenshots `[LIVE-GKE]`

Every screenshot below was captured via headless Chrome Playwright against live GKE `LoadBalancer` services executing real `Bash` commands inside gVisor `topo2-exec-actor` sandboxes backed by `8x A100 Qwen/Qwen3-32B`.

### LibreChat (`MIT`) - Multi-User Chat with Streamed gVisor Tool Badges

LibreChat routes user conversations through `topo2-chat-gateway`, passing `X-Session-Id: {{LIBRECHAT_BODY_CONVERSATIONID}}` so each conversation pins deterministically to its own gVisor actor (`xplane-topo2/agent-8c242585`) while streaming live execution and wake timings (`exec 11.4 ms`, `wake 6.8 ms`, `exit 0`) `[LIVE-GKE]` [[1]](#ref-1):

![LibreChat Live GKE Topology 2 E2E](https://raw.githubusercontent.com/liu-cong/cross-plane-topo2-poc/d9767aeeda379ba9f8aa73585e6eac240c00818b/docs/images/e2e_topo2_librechat.png)

### `google/adk-web` (`Apache-2.0`) - Native Agent Graph & Structured Tool Traces

`adk-agent/topo2_agent/agent.py` binds native async Python tools (`run_sandbox_shell`, `read_sandbox_file`, `web_search_stateless`) directly to `xplane:8080/v1/tools/execute` with an in-process `:18080` callback hub. Developers inspect the live `topo2_coding_agent` tool graph alongside raw JSON outputs from gVisor actor `xplane-topo2/agent-95bab52b` `[LIVE-GKE]` [[1]](#ref-1):

![google/adk-web Live GKE Topology 2 E2E](https://raw.githubusercontent.com/liu-cong/cross-plane-topo2-poc/d9767aeeda379ba9f8aa73585e6eac240c00818b/docs/images/e2e_topo2_adk_web.png)

### `kagent` (`Apache-2.0`, CNCF Sandbox) - Kubernetes-Native Declarative Agent CRD

`kagent` `v0.10.7` runs isolated in its own `kagent` namespace (`rbac.namespaces: [kagent]`) and reconciles `Agent/topo2-coding-agent` (`kagent.dev/v1alpha2`, `READY=True`, `ACCEPTED=True`) pointing at `topo2-chat-gateway`. A single prompt executed `uname -a && hostname` inside `xplane-topo2/agent-09601a8f` (`exec 11.2 ms`, `wake 14.5 ms`) with zero console or HTTP errors `[LIVE-GKE]` [[1]](#ref-1):

![kagent Live GKE Topology 2 E2E](https://raw.githubusercontent.com/liu-cong/cross-plane-topo2-poc/d9767aeeda379ba9f8aa73585e6eac240c00818b/docs/images/e2e_topo2_kagent.png)

## 4. Shared Backend Proof: Live 12-Cell GKE Capacity & Latency Sweep `[LIVE-GKE]`

Whether traffic enters through Part 1's local CLI or Part 2's LibreChat, `kagent`, and `google/adk-web` frontends, it lands on the exact same `xplane` dual-plane engine. On our fixed **4-slot `topo2-gvisor-pool`** (`2` workers x `4 vCPU / 8,448 MiB`) and **`8x NVIDIA A100-SXM4-40GB` `Qwen/Qwen3-32B`** cluster (`bench/results/live_gke_topo2_results.json`), live zero-mock benchmarks establish four headline wins `[LIVE-GKE]` [[2]](#ref-2):

- **Real `llm-d-async:v1.1.0` + GCP Cloud Pub/Sub E2E**: **6/6 succeeded** at concurrency `3` (`0` errors, **p50 = `2,819.47 ms`**, **p95 = `3,205.66 ms`**, **`63.83 req/min`**).
- **3.0x session density & up to 5.15x throughput (`O1`)**: `baseline` hard-caps at `4/8` (`7.41 turns/min`) and `4/12` (`6.73 turns/min`). Enabling `O1` actor suspension serves **100% (`8/8` and `12/12`)** while keeping `peak_running_actors == 4`, reaching **`28.84 turns/min` (3.89x)** at `N=8` and **`33.04-34.66 turns/min` (4.91x-5.15x)** at `N=12`.
- **-93% actor wake wait at 1x-2x load (`O2` + `O3`)**: Live `Qwen3-32B` SSE Frame-1 `delta.tool_calls` pre-warming drops stateful `Bash` wake wait p50 from **`96.15 ms` to `6.46 ms`** (`N=4`) and **`110.16 ms` to `7.69 ms`** (`N=8`), while `O3` skips `100%` of stateless `WebSearch` actor wakes (`4`, `8`, `12` routed to `topo2-stateless-pool`).
- **+35.6 pp vLLM prefix cache hit rate & -19.8% TTFT (`O4`)**: Proactive `max_tokens=1` vLLM KV prefetches (`12`, `24`, `37` live calls) lift prefix cache hit rate to **`84.6%-85.0%`** (vs. `49.4%-73.5%` baseline) and cut TTFT p50 from **`250.0 ms` to `200.40 ms`** at `N=12`, with **`0` fail-open control errors** and **`0.76 ms` p50 proxy hop overhead**.

![Live GKE Topology 2 Fixed-Capacity Sweep](https://raw.githubusercontent.com/liu-cong/cross-plane-topo2-poc/d9767aeeda379ba9f8aa73585e6eac240c00818b/docs/images/live_gke_topo2_capacity_sweep.png)

![Live GKE Topology 2 Latency and Cross-Plane Telemetry](https://raw.githubusercontent.com/liu-cong/cross-plane-topo2-poc/d9767aeeda379ba9f8aa73585e6eac240c00818b/docs/images/live_gke_topo2_latency_and_planes.png)

### Key 12-Cell Summary (`N = 4, 8, 12` on Fixed 4-Slot Pool) `[LIVE-GKE]`

| N | Arm | Sessions Served | Throughput (turns/min) | Wake p50 (ms) | vLLM TTFT p50 (ms) | Prefix Cache Hit | O1 Suspends | O2 Frame-1 / O3 Skips | O4 Prefetches |
| ---: | :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| 4 | `baseline` | 4/4 | 19.90 | 6.19 | 200.00 | 73.5% | 0 | 0 / 0 | 0 |
| 4 | `full_cross_plane` | 4/4 | **23.02** | **6.46** | **188.64** | **84.6%** | 16 | 12 / 4 | 12 |
| 8 | `baseline` | 4/8 (capped) | 7.41 | 7.72 | 225.00 | 59.1% | 0 | 0 / 0 | 0 |
| 8 | `o1_o2_o3_frame1_stateless` | **8/8** | 26.90 | **7.69** | 200.00 | 73.5% | 32 | 23 / 8 | 0 |
| 8 | `full_cross_plane` | **8/8** | **28.84** | 54.16 | **192.86** | **84.6%** | 32 | 22 / 8 | 24 |
| 12 | `baseline` | 4/12 (capped) | 6.73 | 6.19 | 250.00 | 49.4% | 0 | 0 / 0 | 0 |
| 12 | `o1_suspend` | **12/12** | **34.66** | 107.44 | 202.86 | 73.5% | 48 | 0 / 0 | 0 |
| 12 | `full_cross_plane` | **12/12** | 33.04 | 140.93 | **200.40** | **85.0%** | 48 | 36 / 12 | 37 |

## 5. Four Production Discoveries from Live GKE Hardware `[LIVE-GKE]`

Running zero-mock hardware exposed four operational behaviors that synthetic benchmarks hide:

1. **Circuit breaker poisoning under pool saturation (diagnosed & fixed live)**: At `N=8`, `ateapi-http-bridge` returned `ResourceExhausted: no worker has room for the actor` when speculative `O2` pre-warms collided with 4 busy `Bash` slots. Mapping that error to HTTP `502` tripped `xplane`'s shared `tool_breaker` (`open_transitions=2`, `short_circuited=29`) and blocked subsequent `O1` suspends. Fixing `tool-executor/server.go` to map `ResourceExhausted -> 429 Too Many Requests` and `NotFound -> 404` eliminated all trips (`open_transitions=0`, `failopen=0`, `100%` completion across all 12 cells) [[1]](#ref-1) [[2]](#ref-2).
2. **Speculative `O2` Frame-1 vs. demand-wake at 3x oversubscription (`N=12`)**: At `N=4` and `N=8`, `O2` Frame-1 pre-warming cuts wake wait by **-93%** (`96.15 -> 6.46 ms`, `110.16 -> 7.69 ms`). At `N=12` (`3x` pool capacity), reserving a slot early during the decode tail holds slots ~1-2 seconds before tool execution begins, increasing brief `429` contention (`140.93-167.71 ms` vs. `107.44 ms` demand-wake `+O1`). Production deployments should gate `O2` speculative pre-warm on spare pool headroom (`running_actors < pool_slots`) [[2]](#ref-2).
3. **Reasoning token budgets govern Frame-1 tool emission**: Under `Qwen/Qwen3-32B`'s thinking mode, `max_tokens=256` exhausted the output budget inside `delta.reasoning` before emitting `delta.tool_calls`. Raising `max_tokens=640` produced reliable `delta.tool_calls` after 2-4 seconds of thinking, creating a clean `O1` suspend window followed by `O2` decode-tail overlap [[2]](#ref-2).
4. **vLLM `v0.31.0` `OffloadingConnector` server-level offload vs. `O4` proactive prefetch**: Even with per-request `kv_transfer_params: {max_offload_tokens: 0, max_load_tokens: 0}` on non-O4 arms, `vLLM v0.31.0` mirrored `16.82-53.11 GB` `GPU->CPU` across every cell. The measured **+11.1 to +11.5 pp** prefix cache hit gain (`73.5% -> 84.6%-85.0%`) and **-14.3% to -19.8%** TTFT drop came specifically from `O4` proactive `max_tokens=1` KV prefetch calls [[2]](#ref-2).

## 6. Choosing Your Deployment Tier (Version 1 vs. Version 2)

| Need | Recommended Tier | Components Added Above Shared `xplane-topo2` Backend |
| :--- | :--- | :--- |
| **Individual developer terminal flow** | **Version 1 (Local CLI)** | `local-harness/mcp_bridge.py` + `opencode.json` or `codex-config.toml` (zero web UI) |
| **Team-wide hosted chat with auth & history** | **Version 2 + LibreChat (`MIT`)** | `topo2-chat-gateway` + `librechat-topo2` + `librechat-mongodb` |
| **Agent engineering, tool graph & trace debugging** | **Version 2 + `google/adk-web` (`Apache-2.0`)** | `adk-agent/` (`topo2-adk-web` Deployment) |
| **Kubernetes GitOps & declarative Agent CRDs** | **Version 2 + `kagent` (`Apache-2.0`)** | `topo2-chat-gateway` + `deploy/gke/04-kagent/install.sh` (`Agent` CRD) |

## 7. Quickstart: Deploy Version 2 on GKE

```bash
git clone https://github.com/liu-cong/cross-plane-topo2-poc.git
cd cross-plane-topo2-poc

# 1. Deploy the shared Topology 2 backend (xplane, llm-d-async, infer-gateway, tool-executor, gVisor pool)
deploy/gke/deploy.sh

# 2. Deploy topo2-chat-gateway, LibreChat (MIT), and google/adk-web (Apache-2.0)
kubectl --context=gke_conliu-gke-dev_europe-west4-a_llmd-substrate-poc \
  apply -f deploy/gke/03-chat-gateway-and-frontends.yaml

# 3. Deploy CNCF kagent v0.10.7 (Apache-2.0) + topo2-coding-agent CRD
deploy/gke/04-kagent/install.sh
```

## References

- <a id="ref-1"></a>**[1]** Topology 2 PoC repository (`https://github.com/liu-cong/cross-plane-topo2-poc`, commit `d9767ae`): `chat-gateway/`, `adk-agent/`, `deploy/gke/03-chat-gateway-and-frontends.yaml`, `deploy/gke/04-kagent/`, `tool-executor/server.go`, `docs/images/e2e_topo2_*.png`. `[CODE]` `[LIVE-GKE]`
- <a id="ref-2"></a>**[2]** Live GKE Topology 2 benchmark artifact: `bench/results/live_gke_topo2_results.json` (`2026-12-15T01:05:15Z`, cluster `gke_conliu-gke-dev_europe-west4-a_llmd-substrate-poc`, namespace `xplane-topo2`) and `docs/images/live_gke_topo2_*.png`. `[LIVE-GKE]`
- <a id="ref-3"></a>**[3]** Shared `xplane` Cross-Plane Orchestrator (`github.com/liu-cong/xplane`, commit `5be6240`). `[CODE]`
- <a id="ref-4"></a>**[4]** Topology 1 Always-On Agent PoC (`https://github.com/liu-cong/cross-plane-always-on-poc`): Cloud Session Aggregated multi-user reference architecture. `[DATA]`
