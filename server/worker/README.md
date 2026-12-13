# Host a personal Yank server on Cloudflare

<p align="center">
  <a href="https://deploy.workers.cloudflare.com/?url=https://github.com/koksalmehmet/yank/tree/main/server"><img src="https://deploy.workers.cloudflare.com/button" alt="Deploy to Cloudflare" width="260"></a>
</p>

Cloudflare builds Yank and creates its storage in your account. You don’t need a separate server, domain or tunnel. This option is experimental and intended for one small personal library.

## Deploy and connect

1. Click **Deploy to Cloudflare** and sign in. Connect GitHub or GitLab so Cloudflare can save a copy of the server code.
2. Choose your Cloudflare account. Keep the Worker name **yank-sync** and select **Deploy**. If you already have a Worker with that name, stop unless you intend to update it.
3. Open the deployed address, such as `https://yank-sync.example.workers.dev`. This creates a private invitation. The public page never displays it.
4. Select **Open Workers KV**. In the namespace for **YANK_SETUP**, copy the value of **First device**. Anyone with this link can use it once, so keep it private.
5. In Yank, open **Devices → Add device**, choose your own server, select **Direct** and paste the link. Direct uses HTTPS. To add more devices, share a pairing link from Yank.

The invitation expires after 24 hours. If you haven’t connected a device yet, reopen the deployed address after expiry to create a new invitation. Reloading the page won’t replace a valid link.

## Limits

The Worker runs the Go sync server as WebAssembly. One SQLite-backed Durable Object stores encrypted records, files, device grants and invitation hashes. Each change is written to SQLite before the server acknowledges it.

A file can be up to 2 MiB and an account up to 8 MiB. Each request is limited to 3 MiB and a page holds up to four records. Push notifications are unavailable. The configuration uses free-tier resources. [Workers limits](https://developers.cloudflare.com/workers/platform/limits/) and [Durable Objects limits](https://developers.cloudflare.com/durable-objects/platform/pricing/) still apply. For larger libraries, [use your own server](../README.md).

## Optional command-line deployment

From the directory containing `cloudflare.config.ts` (`server/` in Yank), use a current Node.js LTS release, npm and Go 1.27.4 or newer.

```sh
npm ci
npx cf auth login
npx cf build && npx cf deploy --prebuilt
```

Open the deployed URL and follow steps 4 and 5 above. For local development, use `npx cf dev`. The build compiles WebAssembly automatically. Local state stays in the ignored `.cloudflare` directory.

To keep the initial invitation on your computer instead of in Workers KV, run the following **before** the first build, replacing `example` with your workers.dev subdomain.

```sh
export YANK_INVITE_DIGEST="$(node worker/invite.mjs https://yank-sync.example.workers.dev)"
```

The command saves a private link in a new `Yank-*.txt` file. Only its hash goes into the build. Paste the link from that file in step 5. It expires 24 hours after the server starts. Keep the same Worker name and Durable Object class for upgrades. Unset `YANK_INVITE_DIGEST` before rebuilding. Redeploying the same hash does not renew the link.
