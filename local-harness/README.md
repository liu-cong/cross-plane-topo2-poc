# Version 1: Local Native CLI Harness -> Remote GKE Cloud Sandbox (`xplane-topo2`)

Run any unmodified local coding CLI (**OpenCode**, **Codex CLI**, **Claude Code**, or `local_agent_cli.py`) on your developer workstation with **zero web UI** while offloading:

- **LLM inference** straight to `xplane.xplane-topo2.svc:8080/v1/chat/completions` (Sync-to-Async bridge -> `infer-gateway` -> `8x A100 Qwen/Qwen3-32B` + `O1` suspend + `O2` Frame-1 pre-warm + `O3` stateless skip).
- **Tool execution** over standard MCP JSON-RPC 2.0 (`mcp_bridge.py`) to `topo2-chat-gateway:8080/v1/tools/execute` -> `xplane.xplane-topo2.svc:8080/v1/tools/execute` -> `tool-executor` -> real gVisor `topo2-exec-actor` (SPIFFE mTLS) or `topo2-stateless-pool` (`O3` bypass) + `O4` KV archive/prefetch.

## Files

- `mcp_bridge.py`: Zero-dependency Python 3 MCP JSON-RPC 2.0 server (stdio + `--http` modes) exposing `run_sandbox_shell`, `read_sandbox_file`, `web_search_stateless` (or canonical `Bash`, `Read`, `WebSearch` with `--canonical-names` for `O2` Frame-1 classification).
- `opencode.json`: Drop-in OpenCode config pointing at `http://127.0.0.1:18080/v1` + local stdio `mcp_bridge.py`.
- `codex-config.toml`: Drop-in Codex CLI config pointing at `http://127.0.0.1:18080/v1` + local stdio `mcp_bridge.py`.
- `local_agent_cli.py`: Zero-dependency real multi-turn OpenAI + MCP stdio client verifying live `O1`/`O2`/`O3`/`O4` metrics deltas.
- `run_local_harness_e2e.sh`: Opens `kubectl port-forward` tunnels, runs `local_agent_cli.py` live against GKE, and writes `live_e2e_output.txt`.

## Quickstart

```bash
# Run the full live GKE E2E verification from your workstation
./local-harness/run_local_harness_e2e.sh

# Or keep tunnels open for OpenCode / Codex CLI
kubectl --context=gke_conliu-gke-dev_europe-west4-a_llmd-substrate-poc -n xplane-topo2 \
  port-forward --address 127.0.0.1 svc/xplane 18080:8080 18090:9090 &
kubectl --context=gke_conliu-gke-dev_europe-west4-a_llmd-substrate-poc -n xplane-topo2 \
  port-forward --address 127.0.0.1 svc/topo2-chat-gateway 18081:8080 &
```
