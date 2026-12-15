# Multi-stage build for topo2-chat-gateway (OpenAI-compatible + A2A Topology 2
# External Brain loop over xplane + kubectl-ate actor auto-provisioning).
#
# Build from the repository root (cross-plane-topo2-poc/):
#   docker build -f chat-gateway/Dockerfile \
#     -t us-central1-docker.pkg.dev/conliu-gke-dev/llm-d/topo2-chat-gateway:v1 .
FROM golang:1.23-alpine AS builder

WORKDIR /src
COPY go.mod ./
COPY chat-gateway ./chat-gateway

RUN CGO_ENABLED=0 GOOS=linux GOARCH=amd64 go build -trimpath -ldflags="-s -w" \
    -o /out/topo2-chat-gateway \
    ./chat-gateway

FROM us-central1-docker.pkg.dev/conliu-gke-dev/llm-d/session-gateway@sha256:0580890b509a4ff312dec6aa404421b707f4c32d3787af4fea4e056d2a2f6c77 AS ate-tools

FROM debian:bookworm-slim

RUN apt-get update && apt-get install -y --no-install-recommends ca-certificates \
    && rm -rf /var/lib/apt/lists/* \
    && groupadd -g 10001 nonroot \
    && useradd -u 10001 -g 10001 -M -s /sbin/nologin nonroot

COPY --from=builder /out/topo2-chat-gateway /usr/local/bin/topo2-chat-gateway
COPY --from=ate-tools /usr/local/bin/kubectl-ate /usr/local/bin/kubectl-ate

USER 10001:10001

ENV CHAT_GATEWAY_ADDR=:8080 \
    XPLANE_URL=http://xplane.xplane-topo2.svc.cluster.local:8080 \
    ATE_BRIDGE_URL=http://xplane.xplane-topo2.svc.cluster.local:8089 \
    ATE_API_ENDPOINT=api.ate-system.svc:443 \
    ATE_TOKEN_FILE=/var/run/ate/token \
    KUBECTL_ATE_BIN=/usr/local/bin/kubectl-ate \
    ATESPACE=xplane-topo2 \
    ACTOR_TEMPLATE=topo2-exec-actor \
    SELF_CALLBACK_URL=http://topo2-chat-gateway.xplane-topo2.svc.cluster.local:8080 \
    PUBLIC_URL=http://topo2-chat-gateway.xplane-topo2.svc:8080 \
    UPSTREAM_MODEL=Qwen/Qwen3-32B

EXPOSE 8080

ENTRYPOINT ["/usr/local/bin/topo2-chat-gateway"]
