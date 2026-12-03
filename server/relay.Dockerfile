FROM golang:1.27.4-alpine AS build
WORKDIR /src
COPY go.mod ./
COPY cmd/yank-relay ./cmd/yank-relay
COPY internal/relay ./internal/relay
RUN CGO_ENABLED=0 go build -trimpath -o /yank-relay ./cmd/yank-relay \
    && mkdir -p /var/lib/yank-relay \
    && chmod 0700 /var/lib/yank-relay

FROM scratch
COPY --from=build /etc/ssl/certs/ca-certificates.crt /etc/ssl/certs/ca-certificates.crt
COPY --from=build /yank-relay /yank-relay
COPY --from=build --chown=65532:65532 /var/lib/yank-relay /var/lib/yank-relay
USER 65532:65532
ENV YANK_RELAY_DATA_DIR=/var/lib/yank-relay
ENV YANK_RELAY_LISTEN_ADDR=:8080
EXPOSE 8080
ENTRYPOINT ["/yank-relay"]
