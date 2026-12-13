# Packaging Yank for Linux

Build the desktop app and its private connection helpers from the same checkout for the package's target architecture. The Cloudflare build uses the public client ID for Yank's read-only server discovery app. Set `YANK_CLOUDFLARE_CLIENT_ID` to that ID before building.

Run from the repository root on Linux with Rust, GTK4, libadwaita and Go installed.

```sh
repo="$PWD"
stage="$(mktemp -d)"
: "${YANK_CLOUDFLARE_CLIENT_ID:?Set the public Cloudflare OAuth client ID}"
cargo build --release --manifest-path "$repo/linux/Cargo.toml"
install -m 0755 "${CARGO_TARGET_DIR:-$repo/linux/target}/release/yank" "$stage/yank"
go -C "$repo/server/networks/tailscale" build -o "$stage/yank-tailscale" ./cmd/yank-tailscale
go -C "$repo/server/networks/netbird" build -o "$stage/yank-netbird" ./cmd/yank-netbird
go -C "$repo/server/networks/cloudflare" build -ldflags "-X main.clientID=$YANK_CLOUDFLARE_CLIENT_ID" -o "$stage/yank-cloudflare" ./cmd/yank-cloudflare
```

Install the four staged executables as siblings in the same package-owned directory. Yank looks for the helpers beside its executable.
