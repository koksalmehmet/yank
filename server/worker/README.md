# Host a personal Yank server on Cloudflare

<p align="center">
  <a href="https://deploy.workers.cloudflare.com/?url=https://github.com/koksalmehmet/yank/tree/preview/server"><img src="https://deploy.workers.cloudflare.com/button" alt="Deploy to Cloudflare" width="260"></a>
</p>

Cloudflare builds Yank and creates its storage in your account. You don’t need a separate server, domain or tunnel. This option is experimental and intended for one small personal library.

For [Yank by Istanoz](https://istanoz.com/open-source/yank/), use a [preview client](../../README.md) with server sync. The Worker address
belongs to your Cloudflare account.

## Deploy and connect

1. Click **Deploy to Cloudflare** and sign in. Connect GitHub or GitLab so Cloudflare can save a copy of the server code.
2. Choose your Cloudflare account. Set **Project name** to `yank-sync`, replacing `server`. Yank looks for that exact name. If a Worker already uses it, stop unless you intend to update it. Otherwise select **Deploy**.
3. In Yank, open **Devices → Add device**. Sign in with the account that hosts the Worker.
   - On Mac, choose **Through your Yank server** and click **Continue**. Select **Cloudflare**, leave the link blank and choose **Continue with Cloudflare**.
   - On iPhone or iPad, choose **Set up with Cloudflare** on the scan screen.
   - On other native clients, select **Cloudflare** and sign in without an invitation link.
4. Approve read access to Workers KV for that account. Yank finds the Worker and retrieves its private first-device invitation. To add more devices, use a pairing link from Yank.

### Use your own Cloudflare app

Yank uses its public device registration by default. To use a private one, select **Cloudflare** and enter your [device client ID](../networks/README.md#cloudflare-sign-in) under **Options** or **Advanced**. A Worker needs no server registration.

### Use a link instead

To skip Cloudflare sign-in in Yank, open the deployed address, such as `https://yank-sync.example.workers.dev`. Select **Open Workers KV** and copy the **First device** value from **YANK_SETUP**. In Yank, paste the link, then choose **Direct** if Yank selected Cloudflare. Anyone with this link can use it once, so keep it private.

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

Follow steps 3 and 4 above or use the link option. For local development, use `npx cf dev`. The build compiles WebAssembly automatically. Local state stays in the ignored `.cloudflare` directory.

To keep the initial invitation on your computer instead of in Workers KV, run the following **before** the first build, replacing `example` with your workers.dev subdomain.

```sh
export YANK_INVITE_DIGEST="$(node worker/invite.mjs https://yank-sync.example.workers.dev)"
```

The command saves a private link in a new `Yank-*.txt` file. Only its hash goes into the build. Paste the link from that file using Direct. It expires 24 hours after the server starts. Keep the same Worker name and Durable Object class for upgrades. Unset `YANK_INVITE_DIGEST` before rebuilding. Redeploying the same hash does not renew the link.
