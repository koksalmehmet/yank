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

## Building the apps

XcodeGen and Gradle invoke the [mobile Makefile](mobile/Makefile). It builds the version of gomobile pinned in `go.mod`, the universal Apple framework and the Android arm64 library. The Windows x64 build packages its own helpers. For Linux see [the desktop packaging notes](../../linux/README.md).

Yank includes two [Cloudflare OAuth registrations](https://developers.cloudflare.com/fundamentals/oauth/create-an-oauth-client/), **Yank Devices** and **Yank Sync Server**. Both use Authorization Code with PKCE, no client secret, and the redirect URL `http://127.0.0.1:45793/cloudflare/callback`. Their IDs are public identifiers. While visibility is private, only members of the registering account can authorize them. External distribution requires domain verification and public visibility for each registration.

To use your own registrations, override the IDs at build time.

- The operator registration uses `account-settings.read argotunnel.write`. Add `zone.read dns.write` as optional permissions to create DNS routes. Set `YANK_CLOUDFLARE_OPERATOR_ID` before building with Compose.
- The device registration requires `account-settings.read workers-scripts.metadata_read`. Add `argotunnel.read` for discovery and `workers-kv-storage.read` for first-device setup as optional permissions. Automatic setup requests `account-settings.read workers-scripts.metadata_read workers-kv-storage.read` and reads only the `First device` value from the Worker’s `YANK_SETUP` binding. This permission covers KV storage across the selected account. Ordinary pairing and tunnel discovery do not request it. Supply its public ID through the Apple build setting or Windows and Linux environment variable `YANK_CLOUDFLARE_CLIENT_ID`, or the Android Gradle property `yankCloudflareClientId`. For public HTTPS addresses you can also choose Direct and paste a link.
