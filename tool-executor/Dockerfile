# Multi-stage build for the Topology 2 async tool-executor service.
#
# Build from the repository root (cross-plane-topo2-poc/):
#   docker build -f tool-executor/Dockerfile \
#     -t us-central1-docker.pkg.dev/conliu-gke-dev/llm-d/topo2-tool-executor:v1 .
FROM golang:1.23-alpine AS builder

WORKDIR /src
COPY go.mod ./
COPY pkg ./pkg
COPY tool-executor ./tool-executor

RUN CGO_ENABLED=0 GOOS=linux GOARCH=amd64 go build -trimpath -ldflags="-s -w" \
    -o /out/tool-executor \
    ./tool-executor

FROM gcr.io/distroless/static-debian12:nonroot

COPY --from=builder /out/tool-executor /usr/local/bin/tool-executor

USER 10001:10001

ENV TOOL_EXECUTOR_ADDR=:8080 \
    ATESPACE=xplane-topo2 \
    ATENET_URL=https://atenet-router.ate-system.svc:443 \
    ROUTER_CERT_DIR=/run/router-client \
    STATELESS_POOL_URL=http://topo2-stateless-pool.xplane-topo2.svc.cluster.local:8080 \
    ATE_BRIDGE_URL=http://xplane.xplane-topo2.svc.cluster.local:8089 \
    ATE_TOKEN_FILE=/var/run/ate/token

EXPOSE 8080

ENTRYPOINT ["/usr/local/bin/tool-executor"]
