# Multi-stage build for the Topology 2 Inference Gateway Adapter (bridging
# xplane to real llm-d-async:v1.1.0 + GCP Pub/Sub and Qwen3-32B SSE streaming).
#
# Build from the repository root (cross-plane-topo2-poc/):
#   docker build -f infer-gateway/Dockerfile \
#     -t us-central1-docker.pkg.dev/conliu-gke-dev/llm-d/topo2-infer-gateway:v1 .
FROM golang:1.23-alpine AS builder

WORKDIR /src
COPY go.mod ./
COPY pkg ./pkg
COPY infer-gateway ./infer-gateway

RUN CGO_ENABLED=0 GOOS=linux GOARCH=amd64 go build -trimpath -ldflags="-s -w" \
    -o /out/infer-gateway \
    ./infer-gateway

FROM gcr.io/distroless/static-debian12:nonroot

COPY --from=builder /out/infer-gateway /usr/local/bin/infer-gateway

USER 10001:10001

ENV INFER_GATEWAY_ADDR=:8080 \
    PUBSUB_PROJECT=conliu-gke-dev \
    PUBSUB_REQ_TOPIC=topo2-llm-requests \
    PUBSUB_RES_SUB=topo2-llm-results-sub \
    DIRECT_STREAM_URL=http://agent-substrate-epp.llm-d-agent-substrate.svc.cluster.local:80 \
    DEFAULT_MODEL=Qwen/Qwen3-32B

EXPOSE 8080

ENTRYPOINT ["/usr/local/bin/infer-gateway"]
