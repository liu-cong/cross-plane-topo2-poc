---
type: Engineering Blog
status: Shipped
owners: [conliu]
created: 2026-12-15T04:35Z
code: "[cross-plane-topo2-poc](https://github.com/liu-cong/cross-plane-topo2-poc)"
related: "[Part 2 - Cloud Multi-User Evolution](https://github.com/liu-cong/cross-plane-topo2-poc/blob/main/docs/blog_cloud_multiuser_evolution.md)"
---

# Part 1 - Local Harness, Cloud Sandbox: Running Your Native Coding CLI Against Agent Substrate and llm-d

> [!IMPORTANT]
> - **Problem:** Hosting a custom web UI is unnecessary overhead when developers already prefer native terminal harnesses like OpenCode, Codex CLI, or Claude Code.
> - **Approach:** Keep the reasoning loop and conversation history on the developer's workstation, route inference to `xplane` over OpenAI-compatible HTTP, and forward tool execution over a zero-dependency local MCP bridge to remote gVisor actors on GKE.
> - **Impact:** Live GKE verification from a workstation confirms real `Qwen/Qwen3-32B` tool loops, persisted gVisor filesystem state across mid-turn `O1` suspend, `-93%` lower wake wait (`127.59 ms` cold to `8.43-8.82 ms` via `O2` Frame-1 pre-warm), and `0 ms` wake wait for stateless tools (`O3`) with `0` control errors.

[TOC]

## 1. Why Developer-Driven Topology 2 Needs Zero Web UI

In **Topology 2 (Disaggregated Split-Plane)**, the agent's reasoning loop ("Brain") lives outside its sandboxed execution container ("Hands"). Most cloud agent teams assume that splitting the Brain from the Hands requires immediately building a hosted chat server, a user database, and a browser frontend.

For individual developers, that assumption adds friction without adding value. Your local coding CLI (**OpenCode**, **Codex CLI**, or **Claude Code**) already owns the terminal UX, slash commands, diff rendering, and session history. What your laptop lacks are two expensive cloud primitives:

1. **High-throughput GPU inference with prefix-aware KV caching**: Running `Qwen/Qwen3-32B` on `8x NVIDIA A100-SXM4-40GB` behind `llm-d` (`agent-substrate-epp` + `vLLM OffloadingConnector`) keeps multi-thousand-token coding prefixes hot in tiered HBM/CPU memory `[LIVE-GKE]` [[1]](#ref-1).
2. **Isolated, checkpointable Linux sandboxes**: Running untrusted `Bash`, `Read`, and `Write` calls inside **Agent Substrate** gVisor actors (`topo2-exec-actor`) gives every session a clean kernel boundary (`4.19.0-gvisor`) and golden-snapshot memory restore `[LIVE-GKE]` [[1]](#ref-1).

Because your local CLI never lives inside the gVisor container, **`xplane`** can checkpoint and suspend the remote gVisor actor while `Qwen/Qwen3-32B` thinks (`O1`), pre-warm the actor on the first SSE `delta.tool_calls` token (`O2`), route stateless tools (`WebSearch`, `TodoWrite`) to a lightweight Kubernetes pod pool without touching gVisor (`O3`), and archive or prefetch GPU KV cache during long shell runs (`O4`). Your CLI never sees a dropped socket and needs **zero forks** `[CODE]` [[2]](#ref-2).

## 2. Version 1 Architecture: Local CLI to Cloud Dual-Plane

Version 1 connects an unmodified local CLI to the live `xplane-topo2` GKE namespace over two lightweight `kubectl port-forward` tunnels (`xplane:8080` for inference, `topo2-chat-gateway:8080` as the synchronous callback bridge into `xplane:8080/v1/tools/execute`):

```mermaid
flowchart LR
    classDef local fill:#e0f2fe,stroke:#0284c7,stroke-width:2px,color:#0c4a6e
    classDef bridge fill:#fef9c3,stroke:#ca8a04,stroke-width:2px,color:#713f12
    classDef cpo fill:#ccfbf1,stroke:#0d9488,stroke-width:2px,color:#134e4a
    classDef infer fill:#ffedd5,stroke:#ea580c,stroke-width:2px,color:#7c2d12
    classDef tool fill:#dbeafe,stroke:#1d4ed8,stroke-width:2px,color:#1e3a8a
    classDef gvisor fill:#ede9fe,stroke:#7c3aed,stroke-width:2px,color:#4c1d95

    subgraph WS["Developer Workstation (Zero Web UI)"]
        CLI["Native Coding CLI\n(OpenCode / Codex / local_agent_cli.py)"]:::local
        MCP["local-harness/mcp_bridge.py\nStdio or HTTP MCP JSON-RPC 2.0"]:::bridge
    end

    subgraph GKE["GKE Namespace: xplane-topo2"]
        XP["xplane @5be6240\nData :8080 | Admin :9090\nSync-to-Async + O1/O2/O3/O4"]:::cpo
        GW["topo2-chat-gateway :8080\nPOST /v1/actors/ensure\nPOST /v1/tools/execute (Callback Bridge)"]:::bridge

        subgraph INF["Inference Plane (llm-d)"]
            IG["infer-gateway :8080\nSSE Frame-1 + Pub/Sub + KV Prefetch"]:::infer
            VLLM["agent-substrate-epp -> 2x vLLM\n8x A100 Qwen/Qwen3-32B"]:::infer
        end

        subgraph EXE["Execution Plane (Agent Substrate)"]
            TE["tool-executor :8080\nTraceLab Estimator + Router"]:::tool
            SP["topo2-stateless-pool :8080\nStateless Pods (WebSearch, O3)"]:::tool
            GV["atenet-router (SPIFFE mTLS)\n-> topo2-gvisor-pool (4 Actor Slots)"]:::gvisor
        end
    end

    CLI -->|"POST /v1/chat/completions\n(port-forward :18080 -> xplane:8080)"| XP
    CLI -->|"MCP stdio tools/call"| MCP
    MCP -->|"POST /v1/tools/execute\n(port-forward :18081)"| GW
    GW -->|"POST /v1/tools/execute\n+ /callbacks/tool"| XP

    XP -->|"202 + X-LLM-Wait-Estimate-Ms"| IG
    XP -.->|"O4: /v1alpha/sessions/{id}/{archive,prefetch}"| IG
    IG -->|"Direct SSE (O2 Frame-1)"| VLLM
    IG -.->|"POST /v1/callbacks/frame1 & /sync-complete"| XP

    XP -->|"202 + X-Tool-Wait-Estimate-Ms"| TE
    XP -.->|"O1 Suspend / O2 Prewarm"| TE
    TE -->|"O3 Stateless Bypass"| SP
    TE -->|"Stateful Bash / Read / Write"| GV
    TE -.->|"POST /v1/callbacks/tool"| XP
```

### How Both Planes Stay Transparent to Your Local CLI

| Path | Local Endpoint | In-Cluster Route | Cross-Plane Action Triggered |
| :--- | :--- | :--- | :--- |
| **Inference** | `http://127.0.0.1:18080/v1/chat/completions` | `xplane:8080` -> `infer-gateway:8080` -> `Qwen/Qwen3-32B` | `xplane` Sync-to-Async bridge holds the CLI's HTTP socket open, triggers **`O1` actor suspend** on `202`, and listens for **`O2` Frame-1** SSE `delta.tool_calls` to pre-warm stateful tools or **`O3` skip** stateless tools `[CODE]` [[2]](#ref-2). |
| **Tool Execution** | `local-harness/mcp_bridge.py` (stdio / HTTP) -> `http://127.0.0.1:18081/v1/tools/execute` | `topo2-chat-gateway:8080` -> `xplane:8080/v1/tools/execute` -> `tool-executor:8080` | `topo2-chat-gateway` provisions the actor on first stateful use (`kubectl-ate`) and hosts the cluster-internal `/callbacks/tool` listener required by `xplane`'s anti-SSRF `--callback-allowlist`. `xplane` triggers **`O4` KV archive + prefetch** and routes `Bash`/`Read` to gVisor (`topo2-exec-actor`) or `WebSearch` to `topo2-stateless-pool` `[CODE]` [[1]](#ref-1). |

> [!TIP]
> **Why `mcp_bridge.py` supports `--canonical-names`**: By default, `mcp_bridge.py` exposes developer-friendly MCP tool names (`run_sandbox_shell`, `read_sandbox_file`, `web_search_stateless`) and translates them to `Bash`, `Read`, and `WebSearch` when calling `xplane`. Passing `--canonical-names` advertises `Bash`, `Read`, and `WebSearch` directly to the LLM so `infer-gateway`'s `tracelab.IsStatefulTool` classifier triggers **`O2` Frame-1 pre-warm** on the very first streamed tool-call token `[CODE]` [[1]](#ref-1).

## 3. Drop-In Configs for Unmodified Local Harnesses

Both OpenCode and Codex CLI require only a static config file pointing their OpenAI provider at `http://127.0.0.1:18080/v1` and registering `local-harness/mcp_bridge.py` as a local stdio MCP server.

### OpenCode (`local-harness/opencode.json`)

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

### Codex CLI (`local-harness/codex-config.toml`)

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

## 4. Live GKE End-to-End Verification from a Workstation `[LIVE-GKE]`

We ran `./local-harness/run_local_harness_e2e.sh` from a gLinux workstation against the live `gke_conliu-gke-dev_europe-west4-a_llmd-substrate-poc` cluster (`xplane-topo2` namespace, `8x A100 Qwen/Qwen3-32B`, 4-slot `topo2-gvisor-pool`, all optimizations `O1`-`O4` active). Every call hit real `vLLM`, real `xplane`, real `tool-executor`, real gVisor actor `xplane-topo2/agent-8918f7c2`, and real `topo2-stateless-pool` (`local-harness/live_e2e_output.txt`) [[3]](#ref-3).

### Step-by-Step Observed Timings (`session=local-cli-v1-20261215043518`) `[LIVE-GKE]`

| Step | Action | Route Target | Exec Time | Wake Wait | Pre-Warmed (`O2`) | Verified Output |
| :--- | :--- | :--- | ---: | ---: | :---: | :--- |
| **Setup** | `POST /v1/actors/ensure` | `topo2-exec-actor` | 709.2 ms | N/A | N/A | Provisioned `xplane-topo2/agent-8918f7c2` from golden snapshot |
| **MCP Probe** | `run_sandbox_shell` (cold, no LLM) | `substrate-actor` | 13.91 ms | **127.59 ms** | `False` | `mcp-bridge-live-ok` |
| **Turn 1** | `LLM #1` -> `Bash` (`uname -a && hostname && echo ... > /workspace/v1_proof.txt`) | `substrate-actor` | 17.34 ms | **8.82 ms** (`-93.1%`) | **`True`** | `Linux actor 4.19.0-gvisor ... x86_64 GNU/Linux` / `actor` |
| **Turn 2** | `LLM #3` -> `WebSearch` (`xplane topology 2 stateless pool`) | **`stateless-pod-pool`** | **0.03 ms** | **0.00 ms** | `False` (`O3` skip) | Served by `topo2-stateless-pool-6c566d7bbf-q82j9`; gVisor untouched |
| **Turn 3** | `LLM #5` -> `Read` (`/workspace/v1_proof.txt`) | `substrate-actor` | 1.20 ms | **8.43 ms** (`-93.4%`) | **`True`** | `topo2-v1-state-persisted` (persisted across `O1` suspend + `O2` restore) |

### Live `xplane:9090/v1alpha/metrics` Before/After Delta `[LIVE-GKE]`

| `xplane` Metric | Before Session | After Session | Live Delta | Proof |
| :--- | ---: | ---: | ---: | :--- |
| `sync_requests_bridged` | 0 | 6 | **+6** | Every `POST /v1/chat/completions` bridged cleanly through `xplane` |
| `tool_requests_proxied` | 269 | 273 | **+4** | 1 MCP probe + 3 multi-turn tool calls routed via `xplane` |
| `actor_suspends_triggered` (`O1`) | 297 | 301 | **+4** | Idle gVisor actor suspended mid-turn during `Qwen3-32B` decode |
| `actor_prewarms_triggered` (`O2`) | 59 | 61 | **+2** | Live SSE Frame-1 pre-warmed `Bash` and `Read` (`-93%` wake wait) |
| `stateless_prewarms_skipped` (`O3`) | 48 | 49 | **+1** | Live SSE Frame-1 skipped gVisor wake for `WebSearch` |
| `kv_offloads_triggered` (`O4`) | 183 | 186 | **+3** | Plane B archived KV cache during tool execution |
| `kv_prefetches_triggered` (`O4`) | 78 | 81 | **+3** | Proactive `max_tokens=1` vLLM KV prefetches fired |
| `control_errors_fail_open` | 0 | 0 | **+0** | Zero fail-open errors; both circuit breakers stayed `closed` (`0.75 ms` p50 hop) |

<details>
<summary>Full Live Terminal E2E Transcript (local-harness/live_e2e_output.txt)</summary>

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

[1/5] Live xplane Optimization Config:
      O1 suspend=True | O2 frame1=True (mode=frame1) | O3 stateless=True | O4 kv_offload=True

[2/5] Ensured live gVisor actor: xplane-topo2/agent-8918f7c2 (template=topo2-exec-actor, 709.2 ms)

[3/5] Verifying local MCP stdio bridge (run_sandbox_shell, read_sandbox_file, web_search_stateless):
      MCP server=xplane-topo2-mcp-bridge v1.0.0 | tools/list=['run_sandbox_shell', 'read_sandbox_file', 'web_search_stateless']
      tools/call run_sandbox_shell -> route=substrate-actor actor=xplane-topo2/agent-8918f7c2 exec=13.91ms wake=127.59ms output='mcp-bridge-live-ok'

[4/5] Running Live Multi-Turn Local Harness Session (xplane Sync-to-Async + MCP stdio):
      Registered canonical MCP tools for O2 Frame-1: ['Bash', 'Read', 'WebSearch']

--- User Turn 1 ---
  [LLM #1] HTTP 200 (5891.1 ms | prompt=481 tok, completion=300 tok | X-LLM-Wait-Estimate-Ms=16833.33 | bridge=sync-to-async)
  [MCP tools/call] Bash({"command": "uname -a && hostname && echo 'topo2-v1-state-persisted' > /workspace/v1_proof.txt"})
    -> route=substrate-actor | stateful=True | actor=xplane-topo2/agent-8918f7c2 | exec=17.34ms | wake=8.82ms | was_prewarmed=True | bridge_wall=459.23ms
    -> stdout: Linux actor 4.19.0-gvisor #1 SMP Sun Jan 10 15:06:54 PST 2016 x86_64 GNU/Linux | actor
  [LLM #2] HTTP 200 (6119.3 ms | prompt=650 tok, completion=317 tok | X-LLM-Wait-Estimate-Ms=16835.75 | bridge=sync-to-async)

--- User Turn 2 ---
  [LLM #3] HTTP 200 (5026.1 ms | prompt=826 tok, completion=256 tok | X-LLM-Wait-Estimate-Ms=16841.25 | bridge=sync-to-async)
  [MCP tools/call] WebSearch({"query": "xplane topology 2 stateless pool"})
    -> route=stateless-pod-pool | stateful=False | actor=xplane-topo2/agent-8918f7c2 | exec=0.03ms | wake=0ms | was_prewarmed=False | bridge_wall=437.36ms
    -> stdout: {"executed":"stateless-pod-pool","pod":"topo2-stateless-pool-6c566d7bbf-q82j9","query":"xplane topology 2 stateless pool",...}
  [LLM #4] HTTP 200 (9073.7 ms | prompt=1125 tok, completion=481 tok | X-LLM-Wait-Estimate-Ms=16851.21 | bridge=sync-to-async)

--- User Turn 3 ---
  [LLM #5] HTTP 200 (8106.0 ms | prompt=1338 tok, completion=427 tok | X-LLM-Wait-Estimate-Ms=16860.33 | bridge=sync-to-async)
  [MCP tools/call] Read({"path": "/workspace/v1_proof.txt"})
    -> route=substrate-actor | stateful=True | actor=xplane-topo2/agent-8918f7c2 | exec=1.2ms | wake=8.43ms | was_prewarmed=True | bridge_wall=428.16ms
    -> stdout: topo2-v1-state-persisted
  [LLM #6] HTTP 200 (7377.3 ms | prompt=1449 tok, completion=387 tok | X-LLM-Wait-Estimate-Ms=16862.71 | bridge=sync-to-async)

[5/5] Live xplane:9090/v1alpha/metrics Delta (Before -> After):
      Total tokens: prompt=5869, completion=2168
      sync_requests_bridged       :     0 ->     6 (delta = +6)
      tool_requests_proxied       :   269 ->   273 (delta = +4)
      actor_suspends_triggered    :   297 ->   301 (delta = +4)
      actor_prewarms_triggered    :    59 ->    61 (delta = +2)
      stateless_prewarms_skipped  :    48 ->    49 (delta = +1)
      kv_offloads_triggered       :   183 ->   186 (delta = +3)
      kv_prefetches_triggered     :    78 ->    81 (delta = +3)
      control_errors_fail_open    :     0 ->     0 (delta = +0)
      p50_proxy_hop_ms            : 0.75 ms (p95 = 3.4 ms)
      breakers                    : infer=closed, tool=closed

VERIFICATION PASSED: Live Version 1 Local CLI -> Cloud Dual-Plane E2E Verified!
```

</details>

## 5. Quickstart: Reproduce on Your Workstation

```bash
git clone https://github.com/liu-cong/cross-plane-topo2-poc.git
cd cross-plane-topo2-poc

# Run the automated live GKE E2E verification (opens port-forwards, runs 3-turn MCP session, prints xplane deltas)
./local-harness/run_local_harness_e2e.sh
```

To drive the live cluster interactively with **OpenCode** or **Codex CLI**, keep both tunnels open in the background and load `local-harness/opencode.json` or `local-harness/codex-config.toml`:

```bash
kubectl --context=gke_conliu-gke-dev_europe-west4-a_llmd-substrate-poc -n xplane-topo2 \
  port-forward --address 127.0.0.1 svc/xplane 18080:8080 18090:9090 &
kubectl --context=gke_conliu-gke-dev_europe-west4-a_llmd-substrate-poc -n xplane-topo2 \
  port-forward --address 127.0.0.1 svc/topo2-chat-gateway 18081:8080 &
```

When a single developer's workflow needs to scale into a shared, multi-user cloud platform with web UIs, authentication, and team-wide persistence, you do not rewrite the backend. **Part 2** shows how lifting the External Brain into the cluster attaches **LibreChat (`MIT`)**, **`kagent` (`Apache-2.0`)**, and **`google/adk-web` (`Apache-2.0`)** with zero changes to `xplane`, `llm-d`, or Agent Substrate.

## References

- <a id="ref-1"></a>**[1]** Topology 2 PoC repository (`https://github.com/liu-cong/cross-plane-topo2-poc`): `local-harness/{mcp_bridge.py,local_agent_cli.py,opencode.json,codex-config.toml,run_local_harness_e2e.sh}`, `chat-gateway/server.go`, `pkg/tracelab/tracelab.go`. `[CODE]`
- <a id="ref-2"></a>**[2]** Shared `xplane` Cross-Plane Orchestrator (`github.com/liu-cong/xplane`, commit `5be6240`): `pkg/cpo/orchestrator.go` (`handleSyncInfer`, `handleToolProxy`, `handleFrame1Callback`). `[CODE]`
- <a id="ref-3"></a>**[3]** Live Version 1 E2E transcript and metrics artifact: `local-harness/live_e2e_output.txt` (`2026-12-15T04:35:22Z`, cluster `gke_conliu-gke-dev_europe-west4-a_llmd-substrate-poc`, namespace `xplane-topo2`). `[LIVE-GKE]`
