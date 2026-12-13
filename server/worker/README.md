# Host a personal Yank server on Cloudflare

This experimental target runs the Go sync handlers as WebAssembly on a Worker. One SQLite-backed Durable Object stores the encrypted records, files, device grants and single-use invitations. A public HTTPS endpoint on workers.dev replaces the need for a separate machine, domain or tunnel. Device approval and encryption still apply.

Use a fresh Cloudflare account or an unused Worker name `yank-sync`. Deploying with this name updates that account's existing Worker if it has one. The configuration uses no paid-only binding. A local build does not establish that your workload fits [Workers Free limits](https://developers.cloudflare.com/workers/platform/limits/) or [Durable Objects Free limits](https://developers.cloudflare.com/durable-objects/platform/pricing/). The free tier can refuse requests after a limit is reached. Use a self-hosted instance for larger libraries.

## Deploy

Use a current Node.js LTS release, npm, Go 1.27.4 or newer and a Cloudflare account with a workers.dev subdomain. From this directory, install dependencies and sign in to your own account.

```sh
npm ci
npx cf auth login
```

Replace `example` below with your workers.dev subdomain. The invite command writes a private link to a new text file in this directory and passes just its hash into the build. Keep the file private.

```sh
cp "$(go env GOROOT)/lib/wasm/wasm_exec.js" .
GOOS=js GOARCH=wasm go build -trimpath -ldflags="-s -w" -o yank.wasm .
export YANK_INVITE_DIGEST="$(node invite.mjs https://yank-sync.example.workers.dev)"
npx cf build && npx cf deploy
```

Confirm that the deployed address matches the link. In Yank, open Devices, choose Add device, select your server, then paste the link. Use Cloudflare to verify account ownership when your build includes [Cloudflare sign-in](../networks/README.md). Direct also works over HTTPS. The link is valid for one account and expires 24 hours after the first request starts the server. Add later devices from the first one.

For upgrades use the same Worker and Durable Object class. Omit the invite command and unset `YANK_INVITE_DIGEST` unless you want another account. Redeploying the same digest does not renew the link.

## Limits and local use

The working set is held in memory and written to SQLite in chunks before acknowledging a change. This target limits a file to 2 MiB, an account to 8 MiB, a page to four records and a request to 3 MiB. It has no push relay. Keep to one personal account per deployment. Local development uses `npx cf dev` after building the WebAssembly module. Local state stays in the ignored `.cloudflare` directory.
