FROM golang:1.27.4-alpine AS build
WORKDIR /src
COPY go.mod go.sum ./
RUN go mod download
COPY cmd/yank-sync ./cmd/yank-sync
COPY cmd/yank-send ./cmd/yank-send
COPY internal/syncserver ./internal/syncserver
COPY internal/syncapp ./internal/syncapp
RUN CGO_ENABLED=0 go build -trimpath -o /yank-sync ./cmd/yank-sync \
    && CGO_ENABLED=0 go build -trimpath -o /yank-send ./cmd/yank-send \
    && mkdir -p /var/lib/yank-sync \
    && chmod 0700 /var/lib/yank-sync

FROM scratch
COPY --from=build /etc/ssl/certs/ca-certificates.crt /etc/ssl/certs/ca-certificates.crt
COPY --from=build /yank-sync /yank-sync
COPY --from=build /yank-send /yank-send
COPY --from=build --chown=65532:65532 /var/lib/yank-sync /var/lib/yank-sync
USER 65532:65532
ENV YANK_SYNC_DATA_DIR=/var/lib/yank-sync
ENV YANK_SYNC_ADDR=:8080
EXPOSE 8080
ENTRYPOINT ["/yank-sync"]
