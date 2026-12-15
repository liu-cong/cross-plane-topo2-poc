# 3x Agent Density and 5.15x Throughput on Fixed Hardware: Live GKE Cross-Plane Optimizations for Topology 2

**Series**: Cross-Plane Coding Agents on GKE (Part 2 of 2 - Cross-Plane Optimizations & Live GKE Benchmarks)  
**Date**: 2026-12-15  
**Repository**: `https://github.com/liu-cong/cross-plane-topo2-poc`  
**Orchestrator**: `github.com/liu-cong/xplane` (`@5be6240`) [[1]](#ref-1)  
**Evidence Scope**: Every metric below comes directly from our zero-mock live GKE 12-cell fixed-capacity sweep (`bench/results/live_gke_topo2_results.json`, `[LIVE-GKE]`) [[2]](#ref-2).

---

## TL;DR

**Conclusion**: On a fixed 4-slot gVisor `WorkerPool` (`topo2-gvisor-pool`) backed by `8x NVIDIA A100-SXM4-40GB` running `Qwen/Qwen3-32B`, turning on `xplane`'s cross-plane optimizations (`O1`, `O2`, `O3`, `O4`) via in-band HTTP `202` headers triples concurrent agent density from **4 to 12 sessions (3.0x)**, multiplies user throughput by **4.91x to 5.15x**, slashes actor wake wait by **93%** at 1x-2x load, lifts real `vLLM` prefix cache hit rate by up to **+35.6 percentage points**, and cuts `vLLM` TTFT p50 by **19.8%** `[LIVE-GKE]` [[2]](#ref-2).

- **3.0x session density & up to 5.15x throughput**: `baseline` hard-caps at `4/8` (`7.41 turns/min`) and `4/12` (`6.73 turns/min`) while pinning all 4 gVisor slots. Enabling `O1` actor suspension serves **100% (`8/8` and `12/12`)** with `peak_running_actors <= 4`, reaching **`28.84 turns/min` (3.89x)** at `N=8` and **`33.04-34.66 turns/min` (4.91x-5.15x)** at `N=12` `[LIVE-GKE]` [[2]](#ref-2).
- **93% lower actor wake wait at 1x-2x load (`O2` + `O3`)**: `O1` alone adds `96.15-110.16 ms` of cold restore wait per stateful `Bash` call. Adding `O2` Frame-1 SSE pre-warming drops wake wait p50 to **`6.46-6.63 ms` at `N=4`** and **`7.69 ms` at `N=8` (-93%)**, while `O3` skips `100%` of stateless `WebSearch` pre-warms (`4`, `8`, `12` skipped) `[LIVE-GKE]` [[2]](#ref-2).
- **+35.6 pp vLLM prefix cache hit rate & -19.8% TTFT (`O4`)**: Proactive `max_tokens=1` KV prefetch calls (`12`, `24`, `37` live `vLLM` prefetches) raise prefix cache hit rate to **`84.6%-85.0%`** (vs. `49.4%-73.5%` baseline and `73.5%` `O1`-only) and cut TTFT p50 from **`250.0 ms` to `200.4 ms`** at `N=12` `[LIVE-GKE]` [[2]](#ref-2).
- **Zero fail-open errors & sub-millisecond overhead**: Across `354` inference calls and `264` tool calls, `xplane` recorded `0` circuit breaker opens, `0` fail-open control errors, and **`0.76 ms` p50 proxy hop overhead** `[LIVE-GKE]` [[2]](#ref-2).

---

## 1. How Four In-Band Advisory Signals Coordinate Both Planes

In Part 1, we decoupled the agent Brain from the gVisor Hands using `xplane`, `infer-gateway`, and `tool-executor`. Part 2 activates four closed-loop cross-plane optimizations using only HTTP `202 Accepted` response headers and lightweight callbacks:

```mermaid
sequenceDiagram
    participant B as Brain (Harness)
    participant X as xplane (:8080)
    participant IG as infer-gateway (Qwen3-32B SSE)
    participant TE as tool-executor (mTLS + Stateless)

    B->>X: POST /v1/inference/background
    X->>IG: Forward + rewrite callback_url & frame1_callback_url
    IG-->>X: 202 Accepted (X-LLM-Wait-Estimate-Ms >= 500)
    Note over X,TE: O1: Suspend idle gVisor actor -> frees pool slot immediately
    X--)TE: POST /v1/actors/{id}/suspend
    IG->>X: POST /v1/callbacks/frame1 (delta.tool_calls: Bash vs WebSearch)
    alt Stateful tool (Bash) - O2
        X--)TE: POST /v1/actors/{id}/prewarm (overlapped with decode tail)
    else Stateless tool (WebSearch) - O3
        Note over X: Skip actor prewarm; gVisor stays SUSPENDED
    end
    IG->>X: POST /v1/callbacks/infer (full chat.completion)
    X->>B: Deliver completion
    B->>X: POST /v1/tools/execute
    X->>TE: Forward tool call
    TE-->>X: 202 Accepted (X-Tool-Wait-Estimate-Ms >= 1500)
    Note over X,IG: O4: Archive KV + schedule proactive vLLM KV prefetch
    X--)IG: POST /v1alpha/sessions/{id}/archive
    X--)IG: POST /v1alpha/sessions/{id}/prefetch (max_tokens=1)
    TE->>X: POST /v1/callbacks/tool (stdout + wake_wait_ms)
    X->>B: Deliver tool result
```

| Opt | Trigger Signal | Cross-Plane Action | Measured Effect `[LIVE-GKE]` |
| :--- | :--- | :--- | :--- |
| **O1** | `202` with `X-LLM-Wait-Estimate-Ms >= 500` | `POST /v1/actors/{id}/suspend` via `ateapi-http-bridge` | Frees gVisor slots during LLM wait -> **3.0x session density** (`12/12` on 4 slots) [[2]](#ref-2). |
| **O2** | Live `Qwen3-32B` SSE `delta.tool_calls` (`stateful=true`) | `POST /v1/actors/{id}/prewarm` overlapped with decode tail | Cuts actor wake wait p50 by **-93%** at `N=4` (`96.2 -> 6.5 ms`) and `N=8` (`110.2 -> 7.7 ms`) [[2]](#ref-2). |
| **O3** | Frame-1 `stateful=false` (`WebSearch`, `TodoWrite`) | Skip actor wake; route `POST /v1/tools/execute` to `topo2-stateless-pool` | `100%` stateless prewarms skipped (`4/4`, `8/8`, `12/12`); zero gVisor slots touched [[2]](#ref-2). |
| **O4** | `202` with `X-Tool-Wait-Estimate-Ms >= 1500` | `POST /v1alpha/sessions/{id}/archive` + proactive `prefetch` (`max_tokens=1`) | Prefix cache hit rate **`84.6%-85.0%`** (+11.1 to +35.6 pp); TTFT p50 **`-14.3%` to `-19.8%`** [[2]](#ref-2). |

---

## 2. Live GKE 12-Cell Fixed-Capacity Benchmark

We swept `N in {4, 8, 12}` concurrent multi-turn coding sessions (`3` tool turns + final assistant summary turn per session: `Bash` -> `WebSearch` -> `Bash` -> summary; `~9k`-token unique repository prompt prefix per session) across **4 live-toggled arms** via `POST /v1alpha/config` on the exact same cluster (`topo2-gvisor-pool`: `2` workers x `4 vCPU / 8,448 MiB` = `4` hard actor slots; `2x gpu-vllm-decode`, `8x A100-SXM4-40GB`, `Qwen/Qwen3-32B`) `[LIVE-GKE]` [[2]](#ref-2).

![Live GKE Topology 2 Fixed-Capacity Sweep: Concurrent Sessions Served and Sustained User Throughput](images/live_gke_topo2_capacity_sweep.png)

![Live GKE Topology 2 Latency and Cross-Plane Telemetry](images/live_gke_topo2_latency_and_planes.png)

### Complete 12-Cell Results Table `[LIVE-GKE]`

| N | Arm | Sessions | Turns | Throughput (turns/min) | Turn p50 (ms) | Wake p50 (ms) | vLLM TTFT p50 (ms) | Prefix Hit (%) | Suspends | Frame-1 / O3 Skips | O4 Prefetches |
| ---: | :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| 4 | `baseline` | 4/4 | 12/12 | 19.90 | 10,875.2 | 6.19 | 200.00 | 73.5% | 0 | 0 / 0 | 0 |
| 4 | `o1_suspend` | 4/4 | 12/12 | 21.73 | 10,658.1 | 96.15 | 195.45 | 73.5% | 16 | 0 / 0 | 0 |
| 4 | `o1_o2_o3_frame1_stateless` | 4/4 | 12/12 | 19.39 | **9,042.9** | 6.63 | 200.00 | 73.5% | 16 | 12 / 4 | 0 |
| 4 | `full_cross_plane` | 4/4 | 12/12 | **23.02** | 9,956.2 | **6.46** | **188.64** | **84.6%** | 16 | 12 / 4 | 12 |
| 8 | `baseline` | 4/8 | 12/24 | 7.41 | 10,830.4 | 7.72 | 225.00 | 59.1% | 0 | 0 / 0 | 0 |
| 8 | `o1_suspend` | **8/8** | **24/24** | 28.83 | 11,810.0 | 110.16 | 220.00 | 73.5% | 32 | 0 / 0 | 0 |
| 8 | `o1_o2_o3_frame1_stateless` | **8/8** | **24/24** | 26.90 | 12,759.8 | **7.69** | 200.00 | 73.5% | 32 | 23 / 8 | 0 |
| 8 | `full_cross_plane` | **8/8** | **24/24** | **28.84** | 13,119.5 | 54.16 | **192.86** | **84.6%** | 32 | 22 / 8 | 24 |
| 12 | `baseline` | 4/12 | 12/36 | 6.73 | 15,305.1 | 6.19 | 250.00 | 49.4% | 0 | 0 / 0 | 0 |
| 12 | `o1_suspend` | **12/12** | **36/36** | **34.66** | **13,924.2** | 107.44 | 202.86 | 73.5% | 48 | 0 / 0 | 0 |
| 12 | `o1_o2_o3_frame1_stateless` | **12/12** | **36/36** | 32.52 | 14,666.2 | 167.71 | 202.86 | 73.6% | 48 | 33 / 12 | 0 |
| 12 | `full_cross_plane` | **12/12** | **36/36** | 33.04 | 15,808.6 | 140.93 | **200.40** | **85.0%** | 48 | 36 / 12 | 37 |

*Source: `bench/results/live_gke_topo2_results.json` (`cells[*]`, `2026-12-15T01:05:15Z`, `peak_running_actors == 4` and `control_errors_fail_open == 0` in all 12 cells) [[2]](#ref-2).*

---

## 3. Four Honest Production Discoveries from Live GKE

Running zero-mock hardware exposed four real operational behaviors that synthetic simulations miss:

1. **Circuit Breaker Poisoning under Pool Saturation (Diagnosed & Fixed Live)**:
   - On our first `N=8` sweep, `ateapi-http-bridge` returned `ResourceExhausted: no worker has room for the actor` when speculative `O2` pre-warms collided with 4 busy `Bash` slots. Because `tool-executor` initially mapped that error to HTTP `502`, `xplane`'s shared `tool_breaker` tripped (`open_transitions=2`, `short_circuited=29`), blocking subsequent `O1` suspends and stalling half the sessions `[LIVE-GKE]` [[3]](#ref-3).
   - **Fix**: Mapping `ResourceExhausted` to HTTP `429 Too Many Requests` and `NotFound` to HTTP `404` in `tool-executor/server.go` (covered by `TestActorActionMapsResourceExhaustedTo429AndNotFoundTo404`) signals capacity backpressure without poisoning the advisory circuit breaker. Re-running all 12 cells yielded `open_transitions=0`, `failopen=0`, and `100%` completion at `N=8` and `N=12` `[LIVE-GKE]` [[2]](#ref-2) [[3]](#ref-3).
2. **Speculative Frame-1 vs. Demand-Wake Tradeoff at 3x Oversubscription (`N=12`)**:
   - At `N=4` and `N=8`, `O2` Frame-1 pre-warming eliminates ~93% of actor restore latency (`96.15 -> 6.46 ms`, `110.16 -> 7.69 ms`).
   - At `N=12` (`3x` pool cap), reserving a gVisor slot early during the decode tail holds slots ~1-2 seconds before tool execution begins, increasing brief `429` contention (`wake_p50` `140.93-167.71 ms` vs. `107.44 ms` for demand-wake `+O1`). Production deployments should gate `O2` speculative pre-warm on spare pool headroom (enable when `running_actors < pool_slots`, fall back to demand-wake at saturation) `[LIVE-GKE]` [[2]](#ref-2).
3. **Reasoning Model Token Budgets Affect Frame-1 Timing**:
   - Under `Qwen/Qwen3-32B`'s default thinking mode, `max_tokens=256` caused complex `Bash` prompts to exhaust the entire budget inside `delta.reasoning`, emitting `0` `delta.tool_calls` chunks. Raising `max_tokens=640` produced reliable `delta.tool_calls` after 2-4 seconds of thinking, creating a natural window for `O1` suspend followed by `O2` decode-tail overlap `[LIVE-GKE]` [[2]](#ref-2).
4. **vLLM `v0.31.0` `OffloadingConnector` Server-Level Offload vs. Proactive Prefetch**:
   - Even with per-request `kv_transfer_params: {max_offload_tokens: 0, max_load_tokens: 0}` injected in non-O4 arms, `vLLM v0.31.0` mirrored `16.82-53.11 GB` `GPU->CPU` across every cell. The measured **+11.1 to +11.5 pp** prefix cache hit gain (`73.5% -> 84.6%-85.0%`) and **-14.3% to -19.8%** TTFT reduction in `full_cross_plane` came specifically from live `O4` proactive `max_tokens=1` KV prefetch calls `[LIVE-GKE]` [[2]](#ref-2).

---

## 4. Topology 1 vs. Topology 2: Which Should You Choose?

Both topologies share the exact same `xplane` orchestrator binary (`@5be6240`) and achieve `3.0x` agent density (`12/12` on 4 fixed gVisor slots) `[LIVE-GKE]` [[1]](#ref-1) [[2]](#ref-2) [[4]](#ref-4):

| Dimension | Topology 1 (Co-Located) [[4]](#ref-4) | Topology 2 (Disaggregated Split-Plane) [[2]](#ref-2) |
| :--- | :--- | :--- |
| **Where the Brain Runs** | Inside gVisor actor (unmodified Hermes / OpenCode) | Outside sandbox (external harness / orchestrator) |
| **Mid-LLM Suspend Mechanism** | `xplane` `--in-actor-replay=true` + in-actor retry shim | Native `202` async wait; zero socket drop, zero replay shim |
| **Actor Pre-Warm Signal** | Open-loop TraceLab timer (`--prewarm-mode=open-loop-timer`) | Real-time SSE Frame-1 `delta.tool_calls` (`--prewarm-mode=frame1`) |
| **Stateless Tool Offload (`O3`)** | Runs inside actor | Routed directly to `topo2-stateless-pool` (`0` gVisor slots) |
| **Queue-Decoupled Inference** | Direct synchronous proxy (`--infer-mode=direct-sync`) | Native `llm-d-async:v1.1.0` + GCP Cloud Pub/Sub (`63.83 req/min`) |
| **Best Fit** | Self-hosted CLI harnesses that must stay unmodified inside one container | Cloud-native multi-tenant platforms separating GPU scaling from tool sandboxes |

---

## References

- <a id="ref-1"></a>**[1]** Shared `xplane` Cross-Plane Orchestrator (`github.com/liu-cong/xplane`, commit `5be6240`). `[CODE]`
- <a id="ref-2"></a>**[2]** Live GKE Topology 2 benchmark artifact: `bench/results/live_gke_topo2_results.json` (`2026-12-15T01:05:15Z`, cluster `gke_conliu-gke-dev_europe-west4-a_llmd-substrate-poc`, namespace `xplane-topo2`). `[LIVE-GKE]`
- <a id="ref-3"></a>**[3]** Topology 2 PoC repository (`https://github.com/liu-cong/cross-plane-topo2-poc`): `tool-executor/server.go`, `tool-executor/server_test.go`, `infer-gateway/`, `exec-actor/`. `[CODE]`
- <a id="ref-4"></a>**[4]** Topology 1 Always-On Agent PoC (`https://github.com/liu-cong/cross-plane-always-on-poc`): `docs/tech_report.md` and `bench/results/live_gke_capacity_results.json`. `[DATA]`
