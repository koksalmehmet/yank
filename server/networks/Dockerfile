# syntax=docker/dockerfile:1
ARG NETWORK=tailscale
FROM golang:1.27.4-alpine AS build
ARG NETWORK
ARG YANK_CLOUDFLARE_OPERATOR_ID
WORKDIR /src
COPY go.mod go.sum ./
COPY internal/syncserver ./internal/syncserver
COPY internal/syncapp ./internal/syncapp
COPY internal/mesh ./internal/mesh
COPY networks/${NETWORK}/ ./networks/${NETWORK}/
RUN if [ "$NETWORK" = cloudflare ] && [ -z "$YANK_CLOUDFLARE_OPERATOR_ID" ]; then echo "Set the public Cloudflare operator application ID" >&2; exit 1; fi \
    && CGO_ENABLED=0 go -C networks/${NETWORK} build -mod=readonly -trimpath \
      -ldflags "-s -w -X main.operatorID=$YANK_CLOUDFLARE_OPERATOR_ID" -o /yank-sync ./cmd/yank-${NETWORK} \
    && mkdir -m 0700 /state

FROM scratch AS private
COPY --from=build /etc/ssl/certs/ca-certificates.crt /etc/ssl/certs/ca-certificates.crt
COPY --from=build /yank-sync /yank-sync
COPY --from=build --chown=65532:65532 /state /state
USER 65532:65532
ENV HOME=/state YANK_SYNC_DATA_DIR=/state TS_NO_LOGS_NO_SUPPORT=true
ENTRYPOINT ["/yank-sync"]

FROM private AS with-tailscale
FROM private AS with-netbird
FROM private AS with-cloudflare
COPY --from=cloudflare/cloudflared:2026.12.0 /usr/local/bin/cloudflared /cloudflared
ENV YANK_CONTAINER_CALLBACK=1
FROM with-${NETWORK} AS yank
