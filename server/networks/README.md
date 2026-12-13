# Connect your own server

Choose one network per deployment. Tailscale and NetBird keep the sync listener inside your network. A Cloudflare Tunnel publishes an HTTPS address through Cloudflare. Anyone can reach that address, and Yank checks device authorization. Cloudflare account discovery by itself does not restrict incoming requests.

## Tailscale or NetBird

From the server directory, set `YANK_NETWORK` to `tailscale` or `netbird`. Give each deployment a separate Compose project name so it has its own private state.

```sh
export YANK_NETWORK=tailscale
export COMPOSE_FILE=compose.private.yml
export COMPOSE_PROJECT_NAME=yank-$YANK_NETWORK
docker compose up -d --build
docker compose exec yank-sync /yank-sync sign-in
```

Open the sign-in link and approve the server with your network account. If the server is already connected there is no pending link. Keep the state volume private. It contains the network identity and encrypted data. The firewall policy for your network must allow clients to reach the Yank peer on TCP 443.

## Cloudflare Tunnel

Use a Cloudflare-managed domain. The server asks for your consent to create a dedicated `yank-sync` tunnel and a proxied `yank-sync.<domain>` DNS record. It won't replace a conflicting route. The login callback must reach the server's loopback port 45793. For a remote machine, forward that port over your existing SSH connection before signing in.

```sh
export COMPOSE_FILE=compose.private.yml:compose.cloudflare.yml
export COMPOSE_PROJECT_NAME=yank-cloudflare
export YANK_CLOUDFLARE_DOMAIN=example.com
docker compose up -d --build
docker compose exec yank-sync /yank-sync sign-in
```

If you already have a dedicated remotely managed `yank-sync` tunnel, omit the domain. Its only hostname must forward to `http://127.0.0.1:8080`, followed by a catch-all `http_status:404`, with private routing disabled. Use that same configuration if Cloudflare created a tunnel but failed to save the route. The bundled cloudflared connector resumes from the state volume.

## Add your devices

After signing in, run `docker compose exec yank-sync /yank-sync invite`. Keep the resulting one-time link private. It expires in 24 hours. In Yank, open Devices, choose Add device and the server option, paste the link and check the selected network. New invitations identify the network automatically. Use the picker for older links with a custom domain. Sign in with the same provider account. On subsequent devices, use a pairing link from a connected device and compare the numbers. A provider login alone cannot decrypt a clipboard.

The native apps carry the network code. A web browser requires an already reachable HTTPS server. On a private network, Yank checks the peer against the identity in your link. Losing the server's network identity changes that address.

## Cloudflare sign-in

**Use Yank’s registration.** Sign in with the Cloudflare account that owns your server. [Yank by Istanoz](https://istanoz.com/open-source/yank/) uses two public Cloudflare apps. The publisher name identifies Yank on the sign-in screen. Your deployment stays in your account. **Yank Devices** looks for your server. **Yank Sync Server** sets up the tunnel only when you run your own connector. Your server keeps its own domain. A [Worker](../worker/README.md) only needs the device app.

**Use an invitation.** For a public HTTPS server, paste the invitation or pairing link and choose **Direct**. Yank skips Cloudflare sign-in. This works only when your server accepts direct connections.

**Use your own registration.** In the Cloudflare dashboard, [create an OAuth client](https://developers.cloudflare.com/fundamentals/oauth/create-an-oauth-client/) for each role you need. Private clients work for members of your Cloudflare account. Choose Authorization Code, PKCE, no client secret and the exact callback URL `http://127.0.0.1:45793/cloudflare/callback`. Enter only the 32-character public client ID in Yank.

| Role | Required scopes | Optional scopes |
| --- | --- | --- |
| Device | `account-settings.read`, `workers-scripts.metadata_read` | `argotunnel.read` for custom hostnames and tunnels, `workers-kv-storage.read` for the first Worker device |
| Tunnel server | `account-settings.read`, `argotunnel.write` | `zone.read`, `dns.write` for creating a hostname |

- On a device, choose **Cloudflare** in the connection picker. Open **Options** or **Advanced** and enter the device client ID. Save or continue to connect. The ID stays on this device. Clear the field to restore the default.
- On your tunnel server, export `YANK_CLOUDFLARE_OPERATOR_ID` before starting Compose. If the container already exists, run `docker compose up -d` with the same Compose files and project name. This changes future registration requests and keeps the existing connector. Unset the variable and repeat to restore the image’s default. Rebuild once if your image predates runtime overrides and includes an older custom ID.

First-device setup requests permission to read Workers KV across the selected account. Yank uses it to retrieve the **First device** invitation in the Worker’s **YANK_SETUP** storage. Ordinary pairing and tunnel discovery do not request KV access.

## Building the apps

XcodeGen and Gradle invoke the [mobile Makefile](mobile/Makefile). It builds the version of gomobile pinned in `go.mod`, the universal Apple framework and the Android arm64 library. The Windows x64 build packages its own helpers. For Linux see [the desktop packaging notes](../../linux/README.md).

Packagers can still set a device default with the Apple build setting or Windows and Linux environment variable `YANK_CLOUDFLARE_CLIENT_ID`, or the Android Gradle property `yankCloudflareClientId`. An ID chosen in the app takes precedence.
