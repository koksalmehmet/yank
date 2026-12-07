# Yank push relay

Build with `go build ./cmd/yank-relay` from `server/` using Go 1.27, then run `./yank-relay` with the environment below. The relay listens for HTTP. Put it behind an HTTPS reverse proxy and keep the relay listener private. The proxy must omit request bodies and `Yank-Handle` headers from its logs. Use one relay process per data directory.

| Environment variable | Required or default | Purpose |
| --- | --- | --- |
| `YANK_RELAY_LISTEN_ADDR` | Required | Host and port to listen on, such as `127.0.0.1:8080`. |
| `YANK_RELAY_DATA_DIR` | Required | Private writable directory for handle files. Use a local filesystem that supports atomic rename and directory sync. |
| `YANK_RELAY_APNS_TEAM_ID` | Required | Apple Developer team ID. |
| `YANK_RELAY_APNS_KEY_ID` | Required | ID of the APNs signing key. |
| `YANK_RELAY_APNS_TOPIC` | Required | Yank's bundle ID. |
| `YANK_RELAY_APNS_KEY_FILE` | Required | Path to the readable `.p8` file containing a PEM-encoded PKCS#8 P-256 private key. |
| `YANK_RELAY_CLIP_PER_HOUR` | `60` | Clip pushes per handle per hour. |
| `YANK_RELAY_WAKE_PER_HOUR` | `3` | Wake pushes per handle per hour. |
| `YANK_RELAY_ADDRESS_PER_HOUR` | `300` | Relay requests per caller IP address per hour. |
| `YANK_RELAY_GLOBAL_PER_HOUR` | `10000` | Relay requests across all addresses per hour. |
| `YANK_RELAY_TRUSTED_PROXIES` | Empty | Comma-separated IP addresses or CIDR ranges for the HTTPS proxies. |

Set limits to positive integers. Quotas reset on the UTC hour. The address and global limits apply to registration, revocation and push requests before body validation. Per-handle counters count attempted deliveries and persist across restarts. Address and global counters live in memory and reset on restart. A `429` response includes `Retry-After` in seconds until the quota resets. The relay considers `X-Forwarded-For` only through configured proxies and walks the chain from right to left to the first untrusted address. Each trusted proxy must append its observed peer's address or replace the header with it.

Each handle file is named with the hex SHA-256 of the 32 random handle bytes and lives in the directory for its Apple environment. It contains the Apple token, expiry and per-handle counters. The relay removes expired files on startup, hourly and when an expired handle is used. Each request log contains the method, route name, status and duration. Unknown methods and routes receive fixed log labels. The relay reads the key itself. Keep the system clock synchronized for token signing, expiration and quotas. `SIGINT` and `SIGTERM` give active requests up to 30 seconds to finish.

## API details

The relay makes the following choices where the sync protocol leaves details open. [Section 8](../docs/SYNC-PROTOCOL.md#8-push-for-iphone-and-ipad) and [Appendix B](../docs/SYNC-PROTOCOL.md#appendix-b-requests-to-the-push-relay).

- `POST /v1/register` responds with `200` and a JSON object containing `handle` and `expires`. The handle uses unpadded base64url. Expiry is a UTC RFC 3339 timestamp at whole-second precision for 30 days after registration or renewal. Apple tokens are case-insensitive hex. The environment is `production` or `sandbox`. Renew by sending the same token and environment with the `Yank-Handle` header. This lets a sync server use the handle to push while preventing it from changing the recipient. A changed token or environment requires a fresh registration.
- `DELETE /v1/register` revokes a registration and returns `204` with an empty body. Send the same JSON `token` and `environment` and the same `Yank-Handle` header as for renewal. A missing or invalid handle returns `400`. An expired, unknown, or already revoked handle, or a token or environment that does not match, returns `404`.
- `POST /v1/push` accepts a nonempty unpadded base64url `payload` for `clip` and for `notice`. A `notice` push is shown like a clip and counts against the same hourly limit; only its fixed text differs. For `wake`, omit `payload` or send `null` or an empty string. The relay treats sealed bytes as opaque. It returns an empty `202` after Apple accepts the push.
- Invalid JSON or fields return `400`. Unknown, expired or invalidated handles and mismatched renewals return `404`. Bodies over 8 KiB and serialized Apple payloads over 4096 bytes return `413`. Apple transport failures and other Apple rejections return `502`. A local storage failure returns `500`. The relay queues and retries no pushes.

## Apple service

The relay connects by HTTP/2 over TLS 1.2 or newer on port 443 and sends `POST /3/device/<device token>` with the publisher's bundle ID as the topic. It sends priority 10 with `alert` for clips and priority 5 with `background` for wakes. The provider JWT uses ES256 with `kid`, `iss` and `iat`. The relay reuses it and signs a new one on the first send after 50 minutes. The complete Apple JSON body fits within 4096 bytes. The clip and notice alerts use a fixed title and body (the body of a notice reads "Yank has a notice for this device.") with `mutable-content: 1` and the sealed data in `yank`. The phone replaces both with the sealed title and body. The wake body contains only `aps.content-available: 1`. No collapse identifier is supplied.

- [Sending notification requests to APNs](https://developer.apple.com/documentation/usernotifications/sending-notification-requests-to-apns)
- [Establishing a token-based connection to APNs](https://developer.apple.com/documentation/usernotifications/establishing-a-token-based-connection-to-apns)
- [Generating a remote notification](https://developer.apple.com/documentation/usernotifications/generating-a-remote-notification)
- [Pushing background updates to your app](https://developer.apple.com/documentation/usernotifications/pushing-background-updates-to-your-app)
- [Modifying content in newly delivered notifications](https://developer.apple.com/documentation/usernotifications/modifying-content-in-newly-delivered-notifications)

The relay treats an Apple `200` as acceptance and reads the JSON `reason` on rejection. A wake push sets `apns-expiration` to `0`. A clip or notice push asks Apple to keep it for one day. The phone checks the expiry inside the encrypted message. The operator must supply a signing key authorized for the configured topic and for each Apple environment offered to clients. Apple `410 Unregistered` and `400 BadDeviceToken` invalidate the handle.

Delivery through Apple's live push service is unverified.
