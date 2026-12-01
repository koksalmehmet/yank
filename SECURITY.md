# Security Policy

## Supported Versions

Yank publishes stable releases. Security fixes land on `main` and in the latest stable
release when they affect shipped code. Install the newest release before reporting an issue.

| Version | Supported |
| ------- | --------- |
| Latest stable release | Yes |
| `main` | Yes, as the next-release development line |
| Older releases | No |

## Reporting a Vulnerability

If you discover a security vulnerability in Yank, please **do not** open a public GitHub issue.

Instead, report it privately using GitHub's private vulnerability reporting:

1. Open the [private advisory form](https://github.com/koksalmehmet/yank/security/advisories/new)
   (or go to the **Security** tab of this repository and click **"Report a vulnerability"**)
2. Fill in the details

If private vulnerability reporting is unavailable, contact the maintainer
[@koksalmehmet](https://github.com/koksalmehmet) through GitHub first
without posting exploit details publicly.

### What to include

- A clear description of the vulnerability
- Steps to reproduce it
- Potential impact
- Any suggested fix (optional)

### Response timeline

- **Acknowledgement**: Within 48 hours
- **Status update**: Within 7 days
- **Fix / patch**: As soon as reasonably possible, depending on severity

## Scope

Yank's macOS and iOS apps, its self-hosted sync server, and its Apple push relay are in
scope for security reports. Clipboard history is local by default. You can choose your
private CloudKit database or a Yank server you run. On the server route, devices encrypt
records and files before upload and keep the content keys. The relay forwards encrypted
phone previews and wake notifications. macOS clipboard data is stored in
`~/Library/Application Support/Yank/`.

For a plain-language description of the data Yank processes and the controls available to
users, see the [Privacy Policy](PRIVACY.md).

### macOS Sandbox Posture

The macOS Developer ID build is intentionally unsandboxed because continuous clipboard monitoring, the global hotkey, and simulated paste rely on pasteboard, Accessibility, and CGEvent behavior that is not compatible with the App Sandbox. The compensating controls are Developer ID signing, notarization, hardened runtime, feature-specific entitlements, access-controlled local storage (see below), and update verification before replacing the installed app. Yank distributes the Mac app as a notarized DMG.

### Update Trust Model

The `releases.json` manifest is fetched from the pinned public HTTPS release host and is not separately signed. The manifest is not the trust anchor: each staged app must match the expected SHA-256, bundle ID/version, Developer ID team requirement, and Gatekeeper assessment before install. A tampered manifest can only select a different asset, which then fails staging; the updater also refuses any asset link outside the project's own `releases/download/` path on `github.com`, checks the final host before saving anything, and stops an archive download that exceeds 128 MiB. The updater also keeps a monotonic version floor — it will not "update" below the highest version ever installed on the machine — so a tampered manifest cannot re-offer a signed-but-older build.

### Local Storage

macOS clipboard history (`~/Library/Application Support/Yank/`) is **access-controlled, not encrypted by Yank**: files are written with owner-only POSIX permissions and Yank excludes them from backups. Confidentiality at rest relies on the operating system (FileVault) and the user account boundary. Because the Developer ID build is unsandboxed, another process running as the same user could read these files — FileVault and the OS account boundary are the protections, not app-level encryption. On iOS, the shared App-Group container uses the `completeUntilFirstUserAuthentication` data-protection class, and Yank asks the system to leave its history, deletion log, attachments, keyboard copy and share inbox out of iPhone and iPad device backups unless you turn on Include History in Device Backups in Settings; iOS treats this as a request, not a guarantee.

When iCloud sync is enabled, clip text, tags, OCR text, the source app name and the search index are stored in an end-to-end encrypted CloudKit field. While devices are being updated, Yank also writes a readable copy of those fields so older versions keep working; once every device appears to be updated, Yank stops writing it and erases the existing copies. An older version that stays signed in can put a readable copy back, and a device that only reads cannot be detected, so this is a time-and-evidence rule, not a guarantee. Clip type, timestamps, flags, sizes, file names, synced settings and the random installation identifier remain readable by Apple. Images and large text are CloudKit assets: CloudKit encrypts them by default, but Yank does not place them in the end-to-end encrypted field. Losing iCloud Keychain loses the cloud copy; Yank re-uploads from the device. See the [Privacy Policy](PRIVACY.md) for details.

### Clipboard Privacy

By default, Yank skips copies marked as concealed, transient or auto-generated. These are the three `org.nspasteboard.*` markers (`ConcealedType`, `TransientType`, `AutoGeneratedType`), the 1Password marker `com.agilebits.onepassword`, and the older transient markers `de.petermaurer.TransientPasteboardType`, `com.typeit4me.clipping` and `Pasteboard generator type`. On the Mac, **Forget one-time codes and passwords** under **Settings → Clipboard → Capture** lets Yank keep eligible concealed and 1Password-marked copies in memory until they expire. Transient and auto-generated copies are always skipped.

The markers are the primary safeguard against recording secrets and cover a manager regardless of how it is bundled (including browser-based managers). A curated app-exclusion list, plus any apps the user adds from disk, is a secondary control for managers that don’t mark the pasteboard. On the Mac the exclusion also covers apps that were in front during the last half second, so a very fast switch away from or into an excluded app skips the copy. The optional `org.nspasteboard.source` hint can only add exclusions. If it names an excluded app, Yank skips the copy. iOS cannot see which app wrote the clipboard, so it honours the markers but cannot exclude by app. Clips stored by an earlier version stay in history, and a device still running an earlier version can capture such copies and sync them.

### On-Device Intelligence

The optional Apple Intelligence features (tag suggestions, Smart Paste rewrites, natural-language search) run entirely on-device through Apple's Foundation Models. These features process clip text on the device without logging it. Background tag suggestion is opt-in and off by default; Smart Paste and natural-language search are user-invoked and only available when Apple Intelligence is present. AI-derived tags sync as ordinary clip metadata through the route you choose. Older records may retain AI-title metadata for decoding and sync compatibility. It does not generate, display, or search AI titles.

Launcher AI can also send an explicit request to a service you configure. See the
[Privacy Policy](PRIVACY.md#on-device-intelligence-and-ocr) for what that request contains.

Security concerns most relevant to this project:

- Local privilege escalation
- Unauthorized access to clipboard data stored on disk
- Vulnerabilities in the accessibility/hotkey permission flow
- Update integrity or release asset substitution

## Disclosure Policy

We follow responsible disclosure. Once a fix is released, we will publicly acknowledge the report (with your permission).
