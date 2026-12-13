# Packaging Yank for Linux

[Yank by Istanoz](https://istanoz.com/open-source/yank/) · [Design system](../docs/DESIGN-SYSTEM.md)

Build the Linux preview from source.

Build the desktop app and its private connection helpers from the same checkout for the package's target architecture. The Cloudflare build uses the public client ID for Yank's read-only server discovery app. Set `YANK_CLOUDFLARE_CLIENT_ID` only to override the included registration.

Run from the repository root on Linux with Rust, GTK4, libadwaita and Go installed.

```sh
repo="$PWD"
stage="$(mktemp -d)"
cargo build --release --manifest-path "$repo/linux/Cargo.toml"
install -m 0755 "${CARGO_TARGET_DIR:-$repo/linux/target}/release/yank" "$stage/yank"
go -C "$repo/server/networks/tailscale" build -o "$stage/yank-tailscale" ./cmd/yank-tailscale
go -C "$repo/server/networks/netbird" build -o "$stage/yank-netbird" ./cmd/yank-netbird
go -C "$repo/server/networks/cloudflare" build -ldflags "-X main.clientID=${YANK_CLOUDFLARE_CLIENT_ID:-}" -o "$stage/yank-cloudflare" ./cmd/yank-cloudflare
```

Install the four staged executables together in the package’s `bin` directory on the search path.
Yank looks for its helpers beside its executable. Install the desktop entry and all sizes
of the app and symbolic icons under the same prefix.

| Source | Package destination |
| --- | --- |
| [app.yank.Yank.desktop](data/app.yank.Yank.desktop) | `share/applications/app.yank.Yank.desktop` |
| [hicolor](data/icons/hicolor/) | `share/icons/hicolor/` with the same subdirectories |

Launch Yank from the desktop menu. Check the app icon and open Settings from the tray.
