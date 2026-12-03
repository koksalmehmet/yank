# Yank sync server and push relay

Three programs share a Go 1.27 module. `cmd/yank-sync` uses `github.com/go-webauthn/webauthn` for
passkeys and `github.com/coreos/go-oidc/v3` for the optional OIDC gate.
`cmd/yank-send` seals inbox items with that same server package.
`cmd/yank-relay` uses only the standard library.

- `cmd/yank-sync` is an API-only server that stores encrypted records and files for Yank on Mac,
  iPhone, iPad, Windows, Android, Linux and the separate static web client.
- `cmd/yank-relay` forwards optional Apple push notifications. See the [relay guide](RELAY.md).
- `cmd/yank-send` seals text and posts it to an inbox. `yank-send mcp` is a local agent tool on the same machine. See [Send to the inbox](#send-to-the-inbox).

## Run the sync server

From this directory, build and start the binary. The example generates a new enrolment token.
Save the token in your secret store and supply the same value on later starts.

```sh
export YANK_SYNC_ENROL_TOKEN="$(openssl rand -hex 32)"
export YANK_SYNC_ADDR=127.0.0.1:8080
export YANK_SYNC_DATA_DIR="${XDG_DATA_HOME:-$HOME/.local/share}/yank-sync"
go build -o yank-sync ./cmd/yank-sync
./yank-sync
```

Or, with the token already supplied in the environment, start
`docker compose -f compose.example.yml up --build -d`. The image runs as UID and GID 65532
and also contains `/yank-send`. The container starts `/yank-sync` by default.
Compose publishes port 8080 on loopback and keeps data in the `yank-sync-data` named volume.
To use a JSON config or serve TLS in the container, mount the required files read-only and set
the corresponding paths in the service environment. Ensure UID 65532 can read them.

Check the plain HTTP listener with `curl http://127.0.0.1:8080/v1/info`. Yank clients
require HTTPS except on loopback addresses. Enter the server origin without a path.
Provide both TLS files to serve HTTPS directly, or use an HTTPS reverse proxy and keep the
plain HTTP listener private. Set the proxy's response timeout above the configured
poll duration and allow uploads up to the configured ciphertext limit. Keep account IDs,
authorization headers, enrolment tokens, and request bodies out of proxy logs.

## Connect your devices

In Yank's Sync settings, choose **Your server**. On your first device, choose **New account**,
enter the server address and enrolment token, and choose **Create Account**. Save the recovery
key before continuing. The enrolment token creates an account on the server. The recovery key
lets you recover an existing account and decrypt its contents.

To pair another device, choose **Add a Device** on a connected device and **Join with a code**
on the new one. Type the pairing code or scan it on iPhone or iPad. Confirm the code shown on
the new device from the connected device. If you have no connected device, choose
**Use recovery key** and enter the saved key.

The server can sync without a relay. For Apple push, the iOS build needs a relay address in
`YANK_PUSH_RELAY_URL` and the sync server must forward to that relay through
`YANK_SYNC_RELAY_URL`. The checked-in iOS build settings leave the relay address empty.
Push delivery through Apple's live service is unverified.

## Send to the inbox

Create a webhook or agent token in Yank, or on the web client's Devices page. The device shows a
send key once. A `yank-send-key-1:` key carries the server address, the account id, the token, the
token's name and kind, and the X25519 inbox public key. A `yank-send-key-2:` key carries those
same fields and the full inbox key record in place of that public key. `yank-send` seals a
version-1 key, and a version-2 record with no X-Wing key, with classical HPKE. It seals a
version-2 record that contains an X-Wing key with X-Wing (MLKEM768-X25519, HKDF-SHA256,
AES-256-GCM) and does not fall back. The sender gets the keys from the send key. An email token
is used with the email endpoint.

`yank-send` reads the key from `YANK_SEND_KEY` or from `--key-file`. Do not put the key on the
command line. Text comes from the argument or from standard input, and `--title` is optional.
Custom headers for the sync server, such as a gateway's access token, come from `YANK_SEND_HEADERS`
or from `--header-file`, one `Name: value` per line; `yank-send mcp` reads them the same way. Do not
put them on the command line either. A webhook or agent key may post. Success prints `accepted`.

```sh
export YANK_SEND_KEY='yank-send-key-1:...'
yank-send --title "Note" "text to send"
printf '%s' "text to send" | yank-send
```

`yank-send mcp` is a local MCP server on standard input and output, and it accepts only an agent
send key of either version. It offers one tool, `put_on_clipboard`, with `text` and an optional
`title`. It seals the text the same way `yank-send` does and posts it to `POST /v1/inbox`. It does
not print the text. The sync server has no
agent endpoint. The container image includes `/yank-send`; pass the key in the environment or in
a file you mount.

## Email into the inbox

Create an inbox token of kind **Email** in Yank Settings › Sync (or on the web under Devices).
Forward incoming mail to `POST /v1/inbox/email` with `Authorization: Bearer <token>` and
`Content-Type: message/rfc822` carrying the raw RFC 822 message. The server extracts the subject,
sender, plain-text body (converting HTML to plain text when needed) and attachments within
`maxFileBytes`, seals them immediately to the account's inbox key record (X-Wing when that record
contains an X-Wing key, and classical HPKE when it does not), and keeps nothing in plain text.

### Example Cloudflare Email Worker

Bind a Worker to an address in Cloudflare Email Routing and set the `YANK_SERVER` (for example
`https://sync.example.com`) and `YANK_EMAIL_TOKEN` secrets on the Worker:

```js
export default {
  async email(message, env) {
    const raw = await new Response(message.raw).arrayBuffer();
    const res = await fetch(`${env.YANK_SERVER}/v1/inbox/email`, {
      method: "POST",
      headers: {
        "Authorization": `Bearer ${env.YANK_EMAIL_TOKEN}`,
        "Content-Type": "message/rfc822",
      },
      body: raw,
    });
    if (!res.ok) {
      message.setReject(`Yank inbox rejected message (${res.status})`);
    }
  },
};
```

## Settings

The server starts with the defaults below, applies the JSON object at `YANK_SYNC_CONFIG` if set,
then applies environment overrides. The config file is limited to 64 KiB and accepts only the
fields below. Relative file paths resolve from the process working directory.

| Environment variable | JSON field | Default or meaning |
| --- | --- | --- |
| `YANK_SYNC_ADDR` | `addr` | `127.0.0.1:8080`, or `:8080` inside the container |
| `YANK_SYNC_DATA_DIR` | `dataDir` | `./data`, or `/var/lib/yank-sync` in the container |
| `YANK_SYNC_ENROL_TOKEN` | `enrolToken` | Required. Visible ASCII without spaces, up to 4096 bytes |
| `YANK_SYNC_TLS_CERT_FILE` | `tlsCertFile` | Server certificate in PEM format |
| `YANK_SYNC_TLS_KEY_FILE` | `tlsKeyFile` | Server private key in PEM format. Supply both TLS settings together |
| `YANK_SYNC_RELAY_URL` | `relayURL` | Optional relay base URL. Prefer HTTPS. The server appends `/v1/push` |
| `YANK_SYNC_RELAY_TIMEOUT_SECONDS` | `relayTimeoutSeconds` | 5 seconds, from 1 to 300 |
| `YANK_SYNC_MAX_RECORD_BYTES` | `maxRecordBytes` | 1048576 bytes (1 MiB) per encrypted record |
| `YANK_SYNC_MAX_FILE_BYTES` | `maxFileBytes` | 268435456 bytes (256 MiB) per encrypted file |
| `YANK_SYNC_ACCOUNT_QUOTA_BYTES` | `accountQuotaBytes` | 2147483648 bytes (2 GiB) per account, counting sealed records with their 56-byte headers, sealed files, inbox items with a header of 100 bytes plus the encapsulated key (32 bytes, or 1120 bytes for an X-Wing seal; 130 bytes for v2 headers, 48 bytes for v1 headers), and shares with their 17-byte headers |
| `YANK_SYNC_MAX_JSON_BYTES` | `maxJSONBytes` | 65536 bytes (64 KiB) per JSON request |
| `YANK_SYNC_PAIRING_BYTES` | `pairingBytes` | 8388608 bytes (8 MiB) of decoded pairing messages across the server |
| `YANK_SYNC_PAIRING_IDS` | `pairingIDs` | 1024 outstanding pairing IDs |
| `YANK_SYNC_MAX_WAIT_SECONDS` | `maxWaitSeconds` | 30 seconds per changes poll, from 0 to 300 |
| `YANK_SYNC_MAX_PAGE_SIZE` | `maxPageSize` | 100 records per page |
| `YANK_SYNC_IP_RATE` and `YANK_SYNC_IP_BURST` | `ipRate`, `ipBurst` | 20 requests per second and a burst of 60 per IP |
| `YANK_SYNC_ACCOUNT_RATE` and `YANK_SYNC_ACCOUNT_BURST` | `accountRate`, `accountBurst` | 10 requests per second and a burst of 40 per account |
| `YANK_SYNC_TRUSTED_PROXIES` | `trustedProxies` | Empty. Trusted proxy IPs or CIDR ranges, comma-separated in the environment or a JSON array |
| `YANK_SYNC_PUBLIC_ADDRESS` | `publicAddress` | Empty. Canonical `http` or `https` origin with host and port, and no path, query or fragment. DPoP proofs are checked against this address. When empty, the server uses its listen address; a wildcard listen address then refuses every proof |
| `YANK_SYNC_WEB_ORIGINS` | `webOrigins` | Empty. Allowed browser web client origins (HTTPS, or loopback HTTP for local testing), without path, query or fragment, comma-separated in the environment or a JSON array. Controls CORS (credentials off) and which origins may use a browser DPoP grant or a passkey. When empty, browser access is off while native apps, inbox posts, email intake and the share-link API keep working |
| `YANK_SYNC_OIDC_ISSUER` | `oidcIssuer` | Empty. Optional OpenID Connect issuer URL (HTTPS, or loopback HTTP for local testing) gating web access |
| `YANK_SYNC_OIDC_CLIENT_ID` | `oidcClientID` | Required when OIDC is enabled. Public PKCE OIDC client identifier; use a distinct client ID per sync server trust boundary |
| `YANK_SYNC_OIDC_ALLOWED` | `oidcAllowed` | Required when OIDC is enabled. Typed allow-list entries using a single claim kind across the whole list: either all `sub:<subject>` or all `email:<address>` (verified email), comma-separated in the environment or a JSON array |
| `YANK_SYNC_OIDC_GATE_APPS` | `oidcGateApps` | false. When OIDC is enabled, also require an unbound native OIDC grant for the native authority grant. Refresh, account creation, inbox posts and email stay ungated |

The relay URL accepts an optional path prefix and must be HTTP or HTTPS without credentials,
a query, or a fragment. If the relay URL is empty, clients see push as disabled in `/v1/info`.
List only your reverse proxies as trusted. For other peers the server uses the connection IP for
rate limits. Configure the trusted proxies to reject unrecognised `Host` headers and supply the
connecting client's address in `X-Forwarded-For`.

## Web client hosting

The sync server never serves the web app or HTML share pages. Delivering the browser code from a
separate origin keeps a compromised sync server from altering the web client to capture your
account seed or WebAuthn PRF output.

Choose one of three setups:

1. **Use a published client.** Set `YANK_SYNC_WEB_ORIGINS` on `yank-sync` to the published client's
   origin (for example `https://yank.example.com`) and enter that same address under **Web client
   address** in each Yank app's Sync settings so share links open there. Verify the published files
   against the release's `SHA256SUMS` and provenance attestation (see [`web/README.md`](../web/README.md)).
2. **Host your own copy on a separate hostname.** Run the static container built from
   [`web/Dockerfile`](../web/Dockerfile) on its own dedicated hostname (for example
   `web.example.com`), while `yank-sync` stays on a separate API hostname (for example
   `sync.example.com`). Set `YANK_SYNC_WEB_ORIGINS=https://web.example.com`. Never serve the sync
   API on the web client's hostname (on any port) or under a subdomain of the web client's hostname
   (for example `api.web.example.com`), because WebAuthn allows a host under the client's RP ID to
   exercise its credentials; both the web client and native apps reject that layout. Running both
   services on the same machine behind two hostnames protects against a compromised sync server
   process or data store, but not against a compromised machine.
3. **No web access.** Leave `YANK_SYNC_WEB_ORIGINS` unset. The server refuses browser origins and
   disables WebAuthn ceremonies, while native apps, inbox posts, email intake and direct
   share-link API calls keep working.

Passkeys belong to the web client's exact hostname (its client-pinned WebAuthn RP ID). If you switch
from one web client hostname to another, register a passkey on the new address and confirm your sync
server address there. The web client keeps your account seed only in tab memory, deletes any legacy
`yank-web-vault` IndexedDB database on startup without migrating it, and asks for your passkey again
after a reload. If any browser profile previously visited an older combined sync-server origin,
clear site data for that old origin in browser settings (or serve `Clear-Site-Data: "storage"` from
the old origin during cutover), replace legacy `<sync-server>/s/...` links, and rotate the account
seed if the old origin may have been compromised.

### Docker Compose example (sync server + static web client behind Caddy)

Run `yank-sync` and the static client container as two services on two hostnames behind one Caddy
reverse proxy:

```yaml
services:
  caddy:
    image: caddy:2-alpine@sha256:003a97808e781aa9f7e75cc2f43d34d461099031faf5e20faefb9f61126836f0
    ports:
      - "80:80"
      - "443:443"
    volumes:
      - ./Caddyfile:/etc/caddy/Caddyfile:ro
      - caddy-data:/data
      - caddy-config:/config
    depends_on:
      - yank-sync
      - yank-web
    restart: unless-stopped

  yank-sync:
    build:
      context: ./server
    environment:
      - YANK_SYNC_ENROL_TOKEN=${YANK_SYNC_ENROL_TOKEN:?set YANK_SYNC_ENROL_TOKEN before starting}
      - YANK_SYNC_PUBLIC_ADDRESS=https://sync.example.com
      - YANK_SYNC_WEB_ORIGINS=https://web.example.com
      - YANK_SYNC_TRUSTED_PROXIES=172.16.0.0/12
    volumes:
      - yank-sync-data:/var/lib/yank-sync
    read_only: true
    cap_drop:
      - ALL
    security_opt:
      - no-new-privileges:true
    stop_grace_period: 25s
    restart: unless-stopped

  yank-web:
    build:
      context: ./web
    read_only: true
    tmpfs:
      - /tmp
    cap_drop:
      - ALL
    security_opt:
      - no-new-privileges:true
    restart: unless-stopped

volumes:
  caddy-data:
  caddy-config:
  yank-sync-data:
```

With a matching `Caddyfile`:

```caddyfile
sync.example.com {
	reverse_proxy yank-sync:8080
}

web.example.com {
	reverse_proxy yank-web:8080
}
```

## Optional OIDC gate for web access

You can put Pocket ID or any standard OpenID Connect provider in front of Yank's web API access.
The web client runs a public-client Authorization Code flow with PKCE directly against the
provider. It posts the ID token once to `POST /v1/web/oidc/exchange`. Later requests carry the
opaque grant from that exchange in the `Yank-OIDC` header. `yank-sync` checks the grant by its
hash, its expiry, its origin when the request has one, and its scope. At exchange it checks the
token's signature, issuer, audience, expiry, `azp` when present, nonce, and allow-list membership
(one claim kind: all `sub:` or all `email:` with `email_verified: true`). The grant lasts until
the ID token expires, or one hour, whichever is sooner.

OIDC never replaces Yank's passkey, pairing code or authority grant. With `oidcGateApps` off it does not
gate native apps. Inbox posts, email intake, public share-link API reads, refresh and account
creation stay ungated either way. `oidcGateApps` gates only the native authority grant: the app
obtains the OIDC grant through the same challenge and exchange, with `{"redirect":"<address>"}`
and no `Origin`. The redirect is `http://127.0.0.1` or `http://[::1]` with a port, or an HTTPS
address whose origin is in `webOrigins`.

### Pocket ID example

1. In Pocket ID, create a **public** OIDC client (PKCE enabled, no client secret) for Yank and set
   its callback URL to `<client origin>/` (for example `https://web.example.com/`).
2. Ensure Pocket ID allows CORS requests from `<client origin>` to its discovery and token
   endpoints (standard for SPA / public PKCE clients).
3. Configure `yank-sync` using environment variables:

```sh
export YANK_SYNC_WEB_ORIGINS=https://web.example.com
export YANK_SYNC_OIDC_ISSUER=https://id.example.com
export YANK_SYNC_OIDC_CLIENT_ID=your-pocket-id-client-id
export YANK_SYNC_OIDC_ALLOWED=email:you@example.com
```

Or in the JSON file pointed to by `YANK_SYNC_CONFIG`:

```json
{
  "webOrigins": ["https://web.example.com"],
  "oidcIssuer": "https://id.example.com",
  "oidcClientID": "your-pocket-id-client-id",
  "oidcAllowed": ["email:you@example.com"]
}
```

All entries in `oidcAllowed` must share the same claim kind (`sub:` or `email:`); mixing `sub:` and
`email:` entries is rejected at startup.

## Behind a forward-auth proxy

Because the web client and sync server run on separate origins and the browser talks to `yank-sync`
with cross-origin DPoP tokens (and no cookies), do **not** put cookie-based forward-auth in front
of `yank-sync`. Instead, either:

- use the built-in cross-origin OIDC gate above (recommended), or
- place forward-auth only on your self-hosted **web client hostname** (`web.example.com`) and leave
  the sync server hostname (`sync.example.com`) directly reachable by Yank apps, inbox posts, email
  intake and share-link API calls. Note that gating the web client hostname with
  forward-auth prevents people without a proxy login from opening share links hosted on that
  hostname unless `/index.html` and hashed static assets (`/*.js`, `/*.css`) bypass forward-auth.

Forward-auth only gates access to the client page; users still unlock their clips with a passkey or
a pairing code.

## Back up and restore

Use a data directory dedicated to one server process. Each account directory holds `account.json`
with the authority public key, highest reserved position, freeze deadline, the freeze's key
thumbprint and named successors, account move details, and
the inbox key record when one is registered. A raw 32-byte X25519 public key is treated as an
inbox key record with no X-Wing key. The `records/<collection>_<id>` files store the
version, position, ciphertext length, salt and sealed bytes. The `files/<id>` files hold the
original sealed chunks. `inbox/<id>` stores a version, the arrival time, the HPKE encapsulated key
(32 bytes, or 1120 bytes for an X-Wing seal),
the token name and kind, and the ciphertext. Version 1 inbox files have no stored token name or kind.
`tokens/<id>` stores a name and the SHA-256 of the inbox token. `grants/<id>` stores the device
grant: its name, kind, scope, key thumbprint, passkey association, the SHA-256 of its refresh
token, and the SHA-256 of each live access token. `passkeys/<id>` stores the passkey name, bounded WebAuthn
credential fields (without raw attestation blobs, within 16 KiB) and counter, and (for PRF-capable
authenticators) the random PRF salt and AES-256-GCM wrapped seed; revoking a passkey deletes that
file and ends every grant bound to it. An account key change deletes every predecessor
passkey file, including its seed wrap. `shares/<id>` stores a version, the expiry, a one-view flag and the ciphertext the
device sent. A share may be a clip or one tool.

Format 2 shared snippet libraries live under `libraries/<id>/`. The `library.json` file holds the
owner, members, accept-time inbox records and tags, encrypted metadata, and the committed epoch,
checkpoint and snippet generation. The server publishes the new snippet generation and rotation
file before committing that state file. The `rotations/` directory holds each committed rotation's
original response, sealed boxes and activations. A current member can fetch their own box and
activation history starting after the epoch they joined. The `invites/` directory holds the
one-time invite metadata. Preview returns the owner's account ID. The invite secret and library
key stay on devices. Accept rejects a malformed inbox key record with 400 and leaves the invite
available. A successful accept commits the membership, record, tag and invite consumption
together. After deletion of the invite row, the member who used it gets 409 `exists` while
they remain a member. Other callers get 404. Clients authenticate the tags, boxes and activations.

Both `session` and `account` grants can read their account's registered record with
`GET /v1/inbox/key`. `PUT /v1/inbox/key` needs a native `account` grant. Members read their
history at `GET /v1/libraries/{id}/history`. Both box and activation entries include
`parentR`. The owner sees each invited member's `inviteId` alongside their record and tag.
Library summaries and changes pages include `r` and `parentR` from the current committed rotation.
At epoch 1 both fields are omitted. A closed library rejects a rotation with 409 `library-closed`
before the server checks its ID. On an open library, a committed ID returns the original summary.
A new rotation that names its own ID as its parent returns 400. If the expected epoch is greater
than 1, a parent other than the current checkpoint returns 412 `conflict`. The server then
returns 409 `rotation` if a different rotation already used that parent. Members can look up a
committed rotation at `GET /v1/libraries/{id}/rotations/{rotationId}`. The owner posts activations
at `POST /v1/libraries/{id}/activations`. A malformed seal or a recipient outside that rotation's
survivors results in 400 and rejects the whole batch. A successful request returns 204, adding
missing activations and keeping previously stored bytes.

The server refuses format 1 libraries and invites. Older library directories are left on disk and
excluded from the API.

When a relay is used, `.wake/` holds recent wake attempt times under SHA-256 digests
of the handles. Pairing messages, isolated WebAuthn login and registration challenges, and request
rate counters live in memory. An account may hold 32 inbox tokens, 64 live grants,
32 passkeys, 256 shares and 1024 waiting inbox items. Inbox posts are limited to one a
second per token, with a burst of ten. Public share reads are limited to five a second per address,
with a burst of twenty. Failed sign-ins are limited to a burst of ten and then one every five
seconds per address. Passkey login starts enforce a burst of six and then
one every five seconds per address, plus at most eight outstanding starts per address. Those limits
are fixed.

Each record position is saved before the record becomes visible. A restart discards unfinished
`.tmp-*` writes and finishes deleting `.purge-*` moved accounts. An interrupted write can leave
a gap in positions. The server refuses to start if a committed record has a truncated header or
body, so an incomplete backup cannot silently replace a record or roll its position back.

Stop the server cleanly before copying the entire data directory or taking a filesystem snapshot.
Restore the entire directory while the server is stopped and preserve its ownership and permissions.
Give the process's user read and write access. Treat backups as sensitive since they retain prior
account state and encrypted data, including data already removed from the live server. Back up the
configuration, enrolment token and TLS material through your secret store.

## Wire details

The server implements Appendix A of the [sync protocol](../docs/SYNC-PROTOCOL.md). In particular it
supports individual record reads and file deletion, which are absent from section 7's route table.
The following choices fill in details Appendix A leaves open.

- An inventory cursor is the last returned `collection/id` in collection and ID order. Omitting
  `after` starts either listing at the beginning. An empty page returns the incoming cursor.
  `limit` and `wait` are capped at the configured values. Waiting defaults to zero. The changes
  feed returns the current version of each changed record, caps each page at about 8 MiB of stored
  records after the first record, and wakes on record writes, account retirement, or a change in
  the number of waiting inbox items, or a shared-library update during a wait. The page always
  includes that number as `inbox` and the library revision as `libraries`. A wait does not end at once only because the number is already above zero.
- If a conditional update targets a missing record, the 412 response contains `"record":null`.
  A range error returns 416 with `bad-request`. File deletion returns 204, or 404 when absent.
  File copy returns `{"ids":[...]}` with each requested ID once in request order, including an
  identical file already present. It checks existence, conflicts and quota before copying.
  After resolving a disk failure mid-copy and restarting the server, an identical retry can
  finish any remaining files.
- A freeze blocks record writes, file uploads and deletions, copying into the frozen account,
  inbox posts and deletes, inbox-token changes, inbox key updates, share creates and deletes,
  passkey registration, seed updates and revocation, new grants, and all shared library
  mutations by the frozen account.
  It permits reads, grant revocation, sign-out, refresh, and a public open of a share. Copy and
  move need the live freeze, the recorded link, and a grant on the successor for the same key.
  Move also needs the successor's account marker and `If-Match` on the predecessor's newest
  position. A missing link answers 403, a successor without its account marker answers 409
  `not-ready`, and a stale position answers 412. An authenticated moved account returns 410
  with its successor's id until the periodic sweep deletes it after 30 days. Repeating a
  completed move returns 410. Authority sign-in and ended grants on the predecessor also return
  410 `moved`. The move deletes the predecessor's passkeys and their stored seed wraps. Signing
  in with a deleted passkey returns 401 `unauthorized`. The successor inherits no passkeys or
  library memberships.
- The predecessor leaves shared libraries it joined. It loses access to the library and its
  history, pending invites are deleted, and the members are woken. New invites and snippet
  writes stay blocked until the owner rotates the key. Libraries owned by the predecessor
  close with their final snippet generation. The move removes the owner from the member list
  and deletes pending invites. Closed summaries include `"closed": true` and `closesAt` in Unix
  seconds. Remaining members can read the library and their history until that deadline,
  30 days after the move. They can leave with a 204 response without triggering a rekey.
  Other mutations of the closed library return 409 `library-closed` when a current member has
  access to the target. Requests from non-members return 404. The periodic sweep deletes the
  library after the deadline.
- An account created with a predecessor's access token is staged and can create or join libraries
  only after activation. The sweep deletes it when the predecessor
  moves to a different account or disappears, or seven days after its creation if the
  predecessor has not moved to it. Creating an account that already exists with the same key returns 200.
- Pairing posts return 204, including exact replays. Fetching leaves messages available until
  expiry and returns an empty array if none are present. One client address may open at most
  8 new pairing ids and post at most 256 KiB of decoded messages. Those counts are released when
  the exchanges expire. The server-wide caps remain 1024 ids and 8 MiB. A full mailbox, an address
  over either of its caps, a fifth distinct request or a second distinct response returns 429
  with `Retry-After`.
- A successful relay acknowledgement returns 202. The server maps relay 404 and 429 replies to
  the sync error format and other relay failures to 502 `bad-gateway`. Wake attempts count against
  a rolling one-hour window even if the relay fails. Storage failures return 500 `internal`.
- Client, account and wake limits each track at most 16,384 distinct keys at once. The server
  allows up to 16 concurrent file uploads. It may use temporary disk space for those uploads before
  checking the final account quota.
