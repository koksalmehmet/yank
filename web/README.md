# Yank web client

[Yank by Istanoz](https://istanoz.com/open-source/yank/) · [Design system](../docs/DESIGN-SYSTEM.md)

Host this static web client on your own domain. The product website is for downloads.
Enter your sync server
address on first use (stored in browser `localStorage`) or open a link that suggests it. A link
never silently replaces a saved sync server—the client shows both addresses and asks first. Your
account seed lives only in tab memory and is never persisted by the browser; reloading the page asks
for your passkey again, and any legacy `yank-web-vault` IndexedDB database is deleted on startup
without migration.

The client pins its WebAuthn RP ID to its own hostname, refuses API hosts covered by that RP ID
(the sync server must use a separate hostname, not the client hostname or a subdomain of it),
refuses redirects on API and identity requests, and pins each server's OpenID Connect provider on
first confirmation so a compromised API cannot redirect sign-in to another host.

## Build locally

```sh
npm ci
npx ng build
```

The production build writes static files with Subresource Integrity (`integrity="sha384-..."`) and a
strict Content Security Policy `<meta>` tag to `dist/browser/`.

To run locally against a sync server on another origin (for example `http://127.0.0.1:8080` with
`YANK_SYNC_WEB_ORIGINS=http://localhost:4300`):

```sh
python3 -m http.server 4300 --directory dist/browser
```

## Self-host with Docker

Build and run the static container on its own dedicated hostname, separate from `yank-sync`:

```sh
docker build -t yank-web .
docker run --rm -p 127.0.0.1:4300:8080 --read-only --tmpfs /tmp yank-web
```

`web/Caddyfile` serves the required HTTP security headers (`Content-Security-Policy` with
`frame-ancestors 'none'`, `X-Frame-Options: DENY`, `X-Content-Type-Options: nosniff`,
`Referrer-Policy: no-referrer`, `Cross-Origin-Opener-Policy`, `Cross-Origin-Resource-Policy`, and
`Permissions-Policy`). Raw GitHub Pages cannot set custom HTTP response headers, so only enable the
workflow's `deploy` job (`WEB_CLIENT_ORIGIN` repository variable) when serving a dedicated custom
domain at the site root behind a proxy or CDN that injects those headers.

See [`server/README.md`](../server/README.md) for a complete Docker Compose example with Caddy.

## Release trust and verification

Protect `web-v*` tags in repository rulesets so only maintainers or trusted release automation can
create or update them. The release workflow builds in a read-only job with no signing or deployment
permissions, checks that the tag points to a commit on the default branch, and passes the built
artifact and its SHA-256 digests to separate release and deployment jobs that never run dependency
installs.

Each `web-v*` release publishes:

- `SHA256SUMS`: SHA-256 digests of every built file in `dist/browser`
- `yank-web-v<version>.tar.gz`: archive of the built static files
- `yank-web-v<version>.intoto.jsonl`: Sigstore build provenance bundle signed by GitHub Actions

1. Download `SHA256SUMS` and `yank-web-v<version>.tar.gz` from the GitHub release, then verify both
   against the expected repository, workflow, and tag:

   ```sh
   TAG="web-v1.0.0"
   gh attestation verify SHA256SUMS \
     --repo koksalmehmet/yank \
     --signer-workflow "koksalmehmet/yank/.github/workflows/web-client.yml" \
     --source-ref "refs/tags/${TAG}"

   gh attestation verify "yank-${TAG}.tar.gz" \
     --repo koksalmehmet/yank \
     --signer-workflow "koksalmehmet/yank/.github/workflows/web-client.yml" \
     --source-ref "refs/tags/${TAG}"
   ```

   You can also pin `--source-digest <commit-sha>` to verify the exact source commit.

2. Verify the archive contents against `SHA256SUMS`:

   ```sh
   mkdir -p verify-archive
   tar -xzf "yank-${TAG}.tar.gz" -C verify-archive
   (cd verify-archive && sha256sum -c ../SHA256SUMS)
   ```

3. Check the live hosted files and HTTP security headers on both the client root and the share
   fallback:

   ```sh
   mkdir -p verify-live && cd verify-live
   CLIENT_ORIGIN="https://yank.example.com"
   curl -fsS --max-redirs 0 -I "$CLIENT_ORIGIN/" | grep -iE 'content-security-policy|x-content-type-options|x-frame-options'
   curl -sS --max-redirs 0 -I "$CLIENT_ORIGIN/s/probe" | grep -iE 'content-security-policy|x-content-type-options|x-frame-options'
   while read -r expected file; do
     mkdir -p "$(dirname "$file")"
     curl -fsS --max-redirs 0 "$CLIENT_ORIGIN/$file" -o "$file"
   done < ../SHA256SUMS
   sha256sum -c ../SHA256SUMS
   ```

   Every file must report `OK`, and both `/` and `/s/probe` must return HTTP
   `Content-Security-Policy` containing `frame-ancestors 'none'` and
   `X-Content-Type-Options: nosniff`. Because `index.html` includes `integrity="sha384-..."` on
   every script and stylesheet bundle, verifying `index.html` and the referenced bundles confirms
   the browser runs the exact attested build.
