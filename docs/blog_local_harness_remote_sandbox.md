---
type: Engineering Blog
status: Shipped
owners: [conliu]
created: 2026-12-15T04:35Z
code: "[cross-plane-topo2-poc](https://github.com/liu-cong/cross-plane-topo2-poc)"
related: "[Part 2 - Cross-Plane Optimizations & Benchmarks](https://artifacts.corp.google.com/b5OeabWmhz)"
---

# Part 1 - Topology 2 Integration: From Local Coding CLI to Cloud Multi-User Frontends on Agent Substrate and llm-d

> [!IMPORTANT]
> - **Problem:** Teams often assume that splitting an agent's reasoning loop from its sandboxed execution forces an immediate rewrite into a custom web stack, or that graduating from a developer terminal to a shared cloud UI requires re-architecting inference and sandbox backends.
> - **Approach:** Decouple the **External Brain** from the **Sandboxed Hands** behind a single shared `xplane` + `tool-executor` + `infer-gateway` dual-plane backend on GKE (`llm-d` + `Qwen/Qwen3-32B` and `Agent Substrate` gVisor actors). Start in **Stage 1** with an unmodified local coding CLI (**OpenCode** or **Codex CLI**) over `mcp_bridge.py`, then graduate in **Stage 2** by lifting only the External Brain into `topo2-chat-gateway` or `adk-agent` to attach **LibreChat (`MIT`)**, **`google/adk-web` (`Apache-2.0`)**, or **`kagent` (`Apache-2.0`, CNCF Sandbox)**.
> - **Verification:** Live zero-mock GKE verification confirms end-to-end `Qwen/Qwen3-32B` tool loops, `4.19.0-gvisor` command execution, stateless pod routing (`topo2-stateless-pool`), persistent `/workspace` state across turns from a local workstation, and live Playwright E2E execution across all three open-source web frontends with zero backend changes.

[TOC]

## 1. Why Topology 2 (External Brain + Sandboxed Hands)

Coding agents alternate between two distinct workloads on every turn: GPU-bound LLM decoding and Linux-bound tool execution.

In **Topology 1 (Co-Located)**, the agent harness runs *inside* the gVisor sandbox. Whenever the sandbox suspends or migrates, its outbound TCP connections tear down unless an in-actor HTTP retry shim and replay store mask the drop.

In **Topology 2 (Disaggregated Split-Plane)**, we remove the agent harness from the sandbox altogether:

- **External Brain (Reasoning & UX)**: The LLM client loop, conversation history, and user interface stay outside the sandbox, either on a developer's workstation (Stage 1) or in a stateless Kubernetes gateway (Stage 2).
- **Sandboxed Hands (Execution Plane)**: Stateful tools (`Bash`, `Read`, `Write`, `Edit`, `Grep`, `Glob`) run inside isolated **Agent Substrate** gVisor actors (`topo2-exec-actor`, `4.19.0-gvisor`) over SPIFFE mTLS (`atenet-router`), while stateless tools (`WebSearch`, `WebFetch`, `TodoWrite`) route directly to a lightweight Kubernetes pod pool (`topo2-stateless-pool`).
- **Shared Inference Plane (`llm-d`)**: Inference runs on `8x NVIDIA A100-SXM4-40GB` serving `Qwen/Qwen3-32B` (`vLLM` behind `agent-substrate-epp`, `infer-gateway`, and `ghcr.io/llm-d/llm-d-async:v1.1.0` with GCP Cloud Pub/Sub).

### Core Reference Architecture

`xplane` (`@5be6240`) sits at the split point as the shared dual-plane proxy and coordinator (`--infer-mode=async-gateway`, `--actor-backend=tool-executor`), exposing standard OpenAI-compatible HTTP (`POST /v1/chat/completions`, `POST /v1/responses`, `POST /v1/inference/background`) and tool execution (`POST /v1/tools/execute`) endpoints.

```mermaid
flowchart LR
    classDef client fill:#e0f2fe,stroke:#0284c7,stroke-width:2px,color:#0c4a6e
    classDef cpo fill:#ccfbf1,stroke:#0d9488,stroke-width:2px,color:#134e4a
    classDef infer fill:#ffedd5,stroke:#ea580c,stroke-width:2px,color:#7c2d12
    classDef tool fill:#dbeafe,stroke:#1d4ed8,stroke-width:2px,color:#1e3a8a
    classDef gvisor fill:#ede9fe,stroke:#7c3aed,stroke-width:2px,color:#4c1d95

    H["External Brain\n(Local CLI or Cloud Gateway)"]:::client
    XP["xplane @5be6240\nData :8080 | Admin :9090\n+ ateapi-http-bridge :8089"]:::cpo

    subgraph INF["Inference Plane (llm-d)"]
        IG["infer-gateway :8080\nPub/Sub + SSE Adapter"]:::infer
        PS["GCP Cloud Pub/Sub\ntopo2-llm-requests / results"]:::infer
        LA["llm-d-async:v1.1.0\nAsync Queue Worker"]:::infer
        EPP["agent-substrate-epp :80\n2x vLLM (8x A100 Qwen/Qwen3-32B)"]:::infer
    end

    subgraph EXE["Execution Plane (Agent Substrate)"]
        TE["tool-executor :8080\nStateful / Stateless Tool Router"]:::tool
        SP["topo2-stateless-pool :8080\nStateless Pods (WebSearch, TodoWrite)"]:::tool
        AR["atenet-router :443 (SPIFFE mTLS)\n-> topo2-gvisor-pool (4 Actor Slots)"]:::gvisor
    end

    H -->|"POST /v1/chat/completions\nor /v1/inference/background"| XP
    H -->|"POST /v1/tools/execute"| XP

    XP --> IG
    IG --> PS --> LA --> EPP
    LA --> PS
    PS -.-> IG
    IG -->|"Direct SSE Stream"| EPP
    IG -.->|"POST /v1/callbacks/infer"| XP

    XP --> TE
    TE -->|"Stateless Tools"| SP
    TE -->|"Stateful Bash / Read / Write"| AR
    TE -.->|"POST /v1/callbacks/tool"| XP
```

### Off-the-Shelf Stack vs. Thin Integration Adapters

| Component | Role in Integration | Implementation |
| :--- | :--- | :--- |
| **`xplane` (`@5be6240`)** | Shared dual-plane proxy, Sync-to-Async OpenAI bridge, SSRF-guarded callback routing (`--callback-allowlist`). | `github.com/liu-cong/xplane` `[CODE]` |
| **`llm-d` + `vLLM`** | `agent-substrate-epp`, `ghcr.io/llm-d/llm-d-async:v1.1.0` (GCP Cloud Pub/Sub worker), and `2x gpu-vllm-decode` (`8x A100 Qwen/Qwen3-32B`). | Upstream `llm-d` + `namespace: llm-d-agent-substrate` `[LIVE-GKE]` |
| **`Agent Substrate` gVisor** | `ate-api-server`, `atenet-router` (SPIFFE mTLS), `topo2-gvisor-pool` (`4` actor slots, golden snapshot restore, `4.19.0-gvisor`). | Upstream `ateworker-gvisor:v1.0.0` `[LIVE-GKE]` |
| **`infer-gateway/`** | Thin pure-Go stdlib `:8080` adapter bridging `xplane` to GCP Cloud Pub/Sub (`llm-d-async:v1.1.0`) and direct SSE streaming. | `infer-gateway/{pubsub,stream,server,main}.go` `[CODE]` |
| **`tool-executor/` & `exec-actor/`** | Pure-Go stdlib router classifying stateful vs. stateless tools and executing `/exec` inside gVisor actors or `topo2-stateless-pool`. | `tool-executor/server.go`, `exec-actor/server.go` `[CODE]` |

---

## 2. Stage 1: Local Native Harness, Cloud Sandbox (Zero Web UI)

For individual developers, hosting a browser UI, auth layer, and database just to reach remote GPUs and gVisor sandboxes adds friction without value. Your local coding CLI (**OpenCode**, **Codex CLI**, or **Claude Code**) already owns terminal UX, diff views, and local session state.

Stage 1 connects an unmodified local CLI to the live `xplane-topo2` GKE namespace over two `kubectl port-forward` tunnels (`127.0.0.1:18080 -> xplane:8080` for OpenAI inference, `127.0.0.1:18081 -> topo2-chat-gateway:8080` as the synchronous tool bridge into `xplane:8080/v1/tools/execute`):

| Path | Local Endpoint | In-Cluster Route | Why It Works Without Forks |
| :--- | :--- | :--- | :--- |
| **Inference** | `http://127.0.0.1:18080/v1/chat/completions` | `xplane:8080` -> `infer-gateway:8080` -> `Qwen/Qwen3-32B` | `xplane`'s Sync-to-Async bridge accepts standard OpenAI HTTP calls from the local CLI and dispatches them asynchronously on the cluster `[CODE]` [[1]](#ref-1). |
| **Tool Execution** | `local-harness/mcp_bridge.py` -> `http://127.0.0.1:18081/v1/tools/execute` | `topo2-chat-gateway:8080` -> `xplane:8080/v1/tools/execute` -> `tool-executor:8080` | `topo2-chat-gateway` provisions the actor on first use (`POST /v1/actors/ensure`) and hosts the cluster-internal `/callbacks/tool` listener required by `xplane`'s anti-SSRF allowlist `[CODE]` [[1]](#ref-1). |

> [!TIP]
> **Canonical tool names in `mcp_bridge.py`**: By default, `local-harness/mcp_bridge.py` exposes `run_sandbox_shell`, `read_sandbox_file`, and `web_search_stateless` over MCP JSON-RPC 2.0 (`stdio` or `--http`). Passing `--canonical-names` advertises `Bash`, `Read`, and `WebSearch` directly so `tool-executor` classifies stateful vs. stateless calls consistently across local CLIs and cloud frontends `[CODE]` [[1]](#ref-1).

### Drop-In Configs for Unmodified Local CLIs

Both **OpenCode** and **Codex CLI** connect to the remote GKE stack with static configuration files.

#### OpenCode (`local-harness/opencode.json`)

```json
{
  "$schema": "https://opencode.ai/config.json",
  "provider": {
    "xplane-topo2": {
      "npm": "@ai-sdk/openai-compatible",
      "name": "xplane Topology 2 (GKE Qwen3-32B)",
      "options": {
        "baseURL": "http://127.0.0.1:18080/v1",
        "apiKey": "topo2-local-dev",
        "headers": {
          "X-Agent-Session-Id": "local-opencode-dev-01",
          "Ate-Target-Actor": "xplane-topo2/agent-opencode-01",
          "X-Actor-Role": "tool-executor"
        }
      },
      "models": {
        "Qwen/Qwen3-32B": {
          "name": "Qwen/Qwen3-32B (8x A100 llm-d via xplane)",
          "tool_call": true,
          "reasoning": true,
          "limit": { "context": 32768, "output": 4096 }
        }
      }
    }
  },
  "model": "xplane-topo2/Qwen/Qwen3-32B",
  "mcp": {
    "topo2-sandbox": {
      "type": "local",
      "command": [
        "python3", "local-harness/mcp_bridge.py", "--canonical-names",
        "--tool-gateway-url", "http://127.0.0.1:18081",
        "--session-id", "local-opencode-dev-01",
        "--actor-id", "xplane-topo2/agent-opencode-01"
      ],
      "enabled": true
    }
  }
}
```

#### Codex CLI (`local-harness/codex-config.toml`)

```toml
model = "Qwen/Qwen3-32B"
model_provider = "xplane_topo2"

[model_providers.xplane_topo2]
name = "xplane Topology 2 (GKE llm-d Qwen/Qwen3-32B)"
base_url = "http://127.0.0.1:18080/v1"
env_key = "XPLANE_API_KEY"
wire_api = "chat"

[model_providers.xplane_topo2.http_headers]
X-Agent-Session-Id = "local-codex-dev-01"
Ate-Target-Actor = "xplane-topo2/agent-codex-01"
X-Actor-Role = "tool-executor"

[mcp_servers.topo2_sandbox]
command = "python3"
args = [
  "local-harness/mcp_bridge.py",
  "--canonical-names",
  "--tool-gateway-url", "http://127.0.0.1:18081",
  "--session-id", "local-codex-dev-01",
  "--actor-id", "xplane-topo2/agent-codex-01",
]
```

### Live GKE Local-CLI Integration Verification `[LIVE-GKE]`

We ran `./local-harness/run_local_harness_e2e.sh` from a gLinux workstation against `gke_conliu-gke-dev_europe-west4-a_llmd-substrate-poc` (`xplane-topo2` namespace, `8x A100 Qwen/Qwen3-32B`). Every call executed against live `vLLM`, `xplane`, `tool-executor`, gVisor actor `xplane-topo2/agent-8918f7c2`, and `topo2-stateless-pool` (`local-harness/live_e2e_output.txt`) [[2]](#ref-2):

| Step | Action | Route Target | Exec Time | Verified Integration Result |
| :--- | :--- | :--- | ---: | :--- |
| **Setup** | `POST /v1/actors/ensure` | `topo2-exec-actor` | 709.2 ms | Provisioned `xplane-topo2/agent-8918f7c2` from golden snapshot |
| **MCP Probe** | `run_sandbox_shell` (stdio JSON-RPC) | `substrate-actor` | 13.91 ms | `mcp-bridge-live-ok` |
| **Turn 1** | `LLM #1` -> `Bash` (`uname -a && hostname && echo ... > /workspace/v1_proof.txt`) | `substrate-actor` | 17.34 ms | `Linux actor 4.19.0-gvisor #1 SMP ... x86_64 GNU/Linux` / `actor` |
| **Turn 2** | `LLM #3` -> `WebSearch` (`xplane topology 2 stateless pool`) | `stateless-pod-pool` | 0.03 ms | Served by pod `topo2-stateless-pool-6c566d7bbf-q82j9`; gVisor untouched |
| **Turn 3** | `LLM #5` -> `Read` (`/workspace/v1_proof.txt`) | `substrate-actor` | 1.20 ms | Returned `topo2-v1-state-persisted` (persisted across turns) |

<details>
<summary>Live Local-CLI Integration Transcript (local-harness/live_e2e_output.txt)</summary>

```text
==============================================================================
Topology 2 Version 1: Local Native CLI -> Remote GKE Cloud Sandbox [LIVE-GKE]
==============================================================================
Timestamp (UTC) : 2026-12-15T04:35:22Z
Session ID      : local-cli-v1-20261215043518
Target Actor    : xplane-topo2/agent-8918f7c2
xplane Data URL : http://127.0.0.1:18080 (port-forwarded to xplane.xplane-topo2.svc:8080)
xplane Admin URL: http://127.0.0.1:18090 (port-forwarded to xplane.xplane-topo2.svc:9090)
Tool Bridge URL : http://127.0.0.1:18081 (port-forwarded to topo2-chat-gateway:8080)
Upstream Model  : Qwen/Qwen3-32B

[2/5] Ensured live gVisor actor: xplane-topo2/agent-8918f7c2 (template=topo2-exec-actor, 709.2 ms)

[3/5] Verifying local MCP stdio bridge (run_sandbox_shell, read_sandbox_file, web_search_stateless):
      MCP server=xplane-topo2-mcp-bridge v1.0.0 | tools/list=['run_sandbox_shell', 'read_sandbox_file', 'web_search_stateless']
      tools/call run_sandbox_shell -> route=substrate-actor actor=xplane-topo2/agent-8918f7c2 exec=13.91ms output='mcp-bridge-live-ok'

[4/5] Running Live Multi-Turn Local Harness Session (xplane Sync-to-Async + MCP stdio):
      Registered canonical MCP tools: ['Bash', 'Read', 'WebSearch']

--- User Turn 1 ---
  [LLM #1] HTTP 200 (5891.1 ms | prompt=481 tok, completion=300 tok | bridge=sync-to-async)
  [MCP tools/call] Bash({"command": "uname -a && hostname && echo 'topo2-v1-state-persisted' > /workspace/v1_proof.txt"})
    -> route=substrate-actor | stateful=True | actor=xplane-topo2/agent-8918f7c2 | exec=17.34ms | bridge_wall=459.23ms
    -> stdout: Linux actor 4.19.0-gvisor #1 SMP Sun Jan 10 15:06:54 PST 2016 x86_64 GNU/Linux | actor
  [LLM #2] HTTP 200 (6119.3 ms | prompt=650 tok, completion=317 tok | bridge=sync-to-async)

--- User Turn 2 ---
  [LLM #3] HTTP 200 (5026.1 ms | prompt=826 tok, completion=256 tok | bridge=sync-to-async)
  [MCP tools/call] WebSearch({"query": "xplane topology 2 stateless pool"})
    -> route=stateless-pod-pool | stateful=False | actor=xplane-topo2/agent-8918f7c2 | exec=0.03ms | bridge_wall=437.36ms
    -> stdout: {"executed":"stateless-pod-pool","pod":"topo2-stateless-pool-6c566d7bbf-q82j9","query":"xplane topology 2 stateless pool",...}
  [LLM #4] HTTP 200 (9073.7 ms | prompt=1125 tok, completion=481 tok | bridge=sync-to-async)

--- User Turn 3 ---
  [LLM #5] HTTP 200 (8106.0 ms | prompt=1338 tok, completion=427 tok | bridge=sync-to-async)
  [MCP tools/call] Read({"path": "/workspace/v1_proof.txt"})
    -> route=substrate-actor | stateful=True | actor=xplane-topo2/agent-8918f7c2 | exec=1.2ms | bridge_wall=428.16ms
    -> stdout: topo2-v1-state-persisted
  [LLM #6] HTTP 200 (7377.3 ms | prompt=1449 tok, completion=387 tok | bridge=sync-to-async)

[5/5] Live xplane:9090/v1alpha/metrics Integration Counters (co-design O1-O4 telemetry omitted; see Part 2):
      Total tokens: prompt=5869, completion=2168
      sync_requests_bridged       :     0 ->     6 (delta = +6)
      tool_requests_proxied       :   269 ->   273 (delta = +4)
      control_errors_fail_open    :     0 ->     0 (delta = +0)
      p50_proxy_hop_ms            : 0.75 ms (p95 = 3.4 ms)
      breakers                    : infer=closed, tool=closed

VERIFICATION PASSED: Live Version 1 Local CLI -> Cloud Dual-Plane E2E Verified!
```

</details>

---

## 3. Stage 2: Evolving to Cloud-Hosted Multi-User Frontends (Zero Backend Changes)

When an individual developer workflow grows into a shared team platform with web UIs, authentication, and multi-user persistence, you do not rewrite the inference or sandbox layers.

Because Topology 2 already separates the Brain from the Hands, evolving to **Stage 2 (Cloud Multi-User)** requires lifting **only the External Brain** into Kubernetes as a stateless gateway (`topo2-chat-gateway` speaking OpenAI SSE + A2A, or `adk-agent` speaking native ADK tools). Every backend component (`xplane @5be6240`, `infer-gateway`, `llm-d-async:v1.1.0`, `agent-substrate-epp` + `8x A100 Qwen/Qwen3-32B`, `tool-executor`, `topo2-stateless-pool`, and `topo2-gvisor-pool`) stays **100% unchanged** `[CODE]` [[1]](#ref-1).

```mermaid
flowchart LR
    classDef v1 fill:#e0f2fe,stroke:#0284c7,stroke-width:2px,color:#0c4a6e
    classDef v2 fill:#fce7f3,stroke:#db2777,stroke-width:2px,color:#831843
    classDef gw fill:#fef9c3,stroke:#ca8a04,stroke-width:2px,color:#713f12
    classDef cpo fill:#ccfbf1,stroke:#0d9488,stroke-width:2px,color:#134e4a
    classDef infer fill:#ffedd5,stroke:#ea580c,stroke-width:2px,color:#7c2d12
    classDef gvisor fill:#ede9fe,stroke:#7c3aed,stroke-width:2px,color:#4c1d95

    subgraph V1["Stage 1: Local Native CLI (Single Developer)"]
        CLI["OpenCode / Codex CLI\n+ local-harness/mcp_bridge.py"]:::v1
    end

    subgraph V2["Stage 2: Cloud Multi-User Frontends (Zero Backend Changes)"]
        LC["LibreChat (MIT)\nMongoDB + Multi-User Auth"]:::v2
        KA["kagent v0.10.7 (Apache-2.0)\nCNCF Sandbox Agent CRD"]:::v2
        ADK["google/adk-web (Apache-2.0)\nNative LlmAgent + Graph UI"]:::v2
        CGW["topo2-chat-gateway :8080\nOpenAI SSE + A2A + kubectl-ate"]:::gw
        ADKAG["adk-agent :8000 / :18080\nLiteLLM + Async xplane Tools"]:::gw
    end

    subgraph SHARED["Shared Unchanged Cloud Dual-Plane Backend (GKE xplane-topo2)"]
        XP["xplane @5be6240\nData :8080 | Dual-Plane Routing"]:::cpo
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

### Three Vendor-Neutral Open-Source Frontends Compared

We deployed and Playwright-verified three OSI-licensed frontends live on `gke_conliu-gke-dev_europe-west4-a_llmd-substrate-poc` (`deploy/gke/03-chat-gateway-and-frontends.yaml` and `deploy/gke/04-kagent/`) with zero mocks `[LIVE-GKE]` [[1]](#ref-1):

| Dimension | **LibreChat** | **`google/adk-web`** | **`kagent` (`v0.10.7`)** |
| :--- | :--- | :--- | :--- |
| **License & Governance** | `MIT` (Open Source) | `Apache-2.0` (Google ADK) | `Apache-2.0` (CNCF Sandbox) |
| **Wiring to Backend** | OpenAI Custom Endpoint (`librechat.yaml`) -> `topo2-chat-gateway:8080/v1` (`topo2-qwen3-32b-gvisor` & `topo2-qwen3-32b-async`) | Native Python `LlmAgent` (`adk-agent/topo2_agent/agent.py`) -> `LiteLlm` (`Qwen/Qwen3-32B`) + async `xplane` callback hub (`:18080`) | Helm chart (`rbac.namespaces: [kagent]`) + Declarative `Agent` CRD `topo2-coding-agent` -> `topo2-chat-gateway:8080/v1` |
| **Auth & Persistence** | Built-in multi-user email/JWT auth + MongoDB (`librechat-mongodb`) | Stateless dev/eval session store (zero login) | Built-in Postgres (`kagent-postgresql`, `1Gi` PVC) + Kubernetes-native CRDs |
| **Tool Trace UX** | Live streamed inline Markdown badges (`Tool: Bash [gVisor Actor ...] -> exit 0`) | Interactive **Events** timeline, structured JSON args/results, and visual **Agent Graph** | Structured agent chat thread + A2A skill cards + Kubernetes controller status |
| **Live GKE Verification `[LIVE-GKE]`** | `agent-8c242585`, real `4.19.0-gvisor` output (`0` errors) | `agent-95bab52b`, `run_sandbox_shell`, real `4.19.0-gvisor` + `/workspace` listing | `agent-09601a8f`, real `4.19.0-gvisor` output (`0` console/HTTP errors) |
| **Best Fit** | Team ChatGPT-style workspace with user accounts and chat history | Agent engineering, tool debugging, trace inspection, and eval workflows | Platform engineering teams managing declarative agents via GitOps / CRDs |

### Live GKE End-to-End Frontend Screenshots `[LIVE-GKE]`

Every screenshot below was captured via headless Chrome Playwright against live GKE `LoadBalancer` services executing real `Bash` commands inside gVisor `topo2-exec-actor` sandboxes backed by `8x A100 Qwen/Qwen3-32B`.

#### LibreChat (`MIT`) - Multi-User Chat with Streamed gVisor Tool Badges

LibreChat routes user conversations through `topo2-chat-gateway`, passing `X-Session-Id: {{LIBRECHAT_BODY_CONVERSATIONID}}` so each conversation pins deterministically to its own gVisor actor (`xplane-topo2/agent-8c242585`) while streaming live execution badges (`exit 0`) `[LIVE-GKE]` [[1]](#ref-1):

![LibreChat Live GKE Topology 2 E2E](https://raw.githubusercontent.com/liu-cong/cross-plane-topo2-poc/d9767aeeda379ba9f8aa73585e6eac240c00818b/docs/images/e2e_topo2_librechat.png)

#### `google/adk-web` (`Apache-2.0`) - Native Agent Graph & Structured Tool Traces

`adk-agent/topo2_agent/agent.py` binds native async Python tools (`run_sandbox_shell`, `read_sandbox_file`, `web_search_stateless`) directly to `xplane:8080/v1/tools/execute` with an in-process `:18080` callback hub. Developers inspect the live `topo2_coding_agent` tool graph alongside raw JSON outputs from gVisor actor `xplane-topo2/agent-95bab52b` `[LIVE-GKE]` [[1]](#ref-1):

![google/adk-web Live GKE Topology 2 E2E](https://raw.githubusercontent.com/liu-cong/cross-plane-topo2-poc/d9767aeeda379ba9f8aa73585e6eac240c00818b/docs/images/e2e_topo2_adk_web.png)

#### `kagent` (`Apache-2.0`, CNCF Sandbox) - Kubernetes-Native Declarative Agent CRD

`kagent` `v0.10.7` runs isolated in its own `kagent` namespace (`rbac.namespaces: [kagent]`) and reconciles `Agent/topo2-coding-agent` (`kagent.dev/v1alpha2`, `READY=True`, `ACCEPTED=True`) pointing at `topo2-chat-gateway`. A single prompt executed `uname -a && hostname` inside `xplane-topo2/agent-09601a8f` with zero console or HTTP errors `[LIVE-GKE]` [[1]](#ref-1):

![kagent Live GKE Topology 2 E2E](https://raw.githubusercontent.com/liu-cong/cross-plane-topo2-poc/d9767aeeda379ba9f8aa73585e6eac240c00818b/docs/images/e2e_topo2_kagent.png)

### Choosing Your Integration Tier

| Need | Recommended Stage | Components Added Above Shared `xplane-topo2` Backend |
| :--- | :--- | :--- |
| **Individual developer terminal flow** | **Stage 1 (Local CLI)** | `local-harness/mcp_bridge.py` + `opencode.json` or `codex-config.toml` (zero web UI) |
| **Team-wide hosted chat with auth & history** | **Stage 2 + LibreChat (`MIT`)** | `topo2-chat-gateway` + `librechat-topo2` + `librechat-mongodb` |
| **Agent engineering, tool graph & trace debugging** | **Stage 2 + `google/adk-web` (`Apache-2.0`)** | `adk-agent/` (`topo2-adk-web` Deployment) |
| **Kubernetes GitOps & declarative Agent CRDs** | **Stage 2 + `kagent` (`Apache-2.0`)** | `topo2-chat-gateway` + `deploy/gke/04-kagent/install.sh` (`Agent` CRD) |

---

## 4. Quickstart & What's Next

### Quickstart: Reproduce Stage 1 or Deploy Stage 2 on GKE

```bash
git clone https://github.com/liu-cong/cross-plane-topo2-poc.git
cd cross-plane-topo2-poc

# Stage 1: Verify local CLI -> GKE dual-plane E2E (port-forwards + 3-turn MCP session)
./local-harness/run_local_harness_e2e.sh

# Or keep tunnels open for interactive OpenCode / Codex CLI sessions
kubectl --context=gke_conliu-gke-dev_europe-west4-a_llmd-substrate-poc -n xplane-topo2 \
  port-forward --address 127.0.0.1 svc/xplane 18080:8080 18090:9090 &
kubectl --context=gke_conliu-gke-dev_europe-west4-a_llmd-substrate-poc -n xplane-topo2 \
  port-forward --address 127.0.0.1 svc/topo2-chat-gateway 18081:8080 &
```

To deploy the shared Topology 2 backend and all three Stage 2 multi-user frontends on GKE:

```bash
# 1. Deploy the shared Topology 2 backend (xplane, llm-d-async, infer-gateway, tool-executor, gVisor pool)
deploy/gke/deploy.sh

# 2. Deploy topo2-chat-gateway, LibreChat (MIT), and google/adk-web (Apache-2.0)
kubectl --context=gke_conliu-gke-dev_europe-west4-a_llmd-substrate-poc \
  apply -f deploy/gke/03-chat-gateway-and-frontends.yaml

# 3. Deploy CNCF kagent v0.10.7 (Apache-2.0) + topo2-coding-agent CRD
deploy/gke/04-kagent/install.sh
```

### What's Next: Cross-Plane Co-Design Optimizations & Benchmarks

This post covered **Topology 2 integration** from a workstation CLI to three cloud multi-user UIs over one shared backend. To see how `xplane` coordinates both planes using in-band HTTP `202` headers (`O1` actor suspend, `O2` SSE Frame-1 pre-warm, `O3` stateless bypass, and `O4` proactive vLLM KV prefetch) along with our live 12-cell GKE fixed-capacity benchmarks, read **Part 2: Cross-Plane Optimizations & Live GKE Benchmarks** (`https://artifacts.corp.google.com/b5OeabWmhz`) [[4]](#ref-4).

## References

- <a id="ref-1"></a>**[1]** Topology 2 PoC repository (`https://github.com/liu-cong/cross-plane-topo2-poc`, commit `d9767ae` / `3e02d9b`): `local-harness/`, `chat-gateway/`, `adk-agent/`, `infer-gateway/`, `tool-executor/`, `exec-actor/`, `deploy/gke/03-chat-gateway-and-frontends.yaml`, `deploy/gke/04-kagent/`, `docs/images/e2e_topo2_*.png`. `[CODE]` `[LIVE-GKE]`
- <a id="ref-2"></a>**[2]** Live Stage 1 Local-CLI E2E verification artifact: `local-harness/live_e2e_output.txt` (`2026-12-15T04:35:22Z`, cluster `gke_conliu-gke-dev_europe-west4-a_llmd-substrate-poc`, namespace `xplane-topo2`). `[LIVE-GKE]`
- <a id="ref-3"></a>**[3]** Shared `xplane` Cross-Plane Orchestrator (`github.com/liu-cong/xplane`, commit `5be6240`). `[CODE]`
- <a id="ref-4"></a>**[4]** Part 2 Follow-up Blog: *Cross-Plane Optimizations & Live GKE Benchmarks* (`https://artifacts.corp.google.com/b5OeabWmhz` and `docs/blog_post_2_topo2_optimizations.md`). `[LIVE-GKE]`
