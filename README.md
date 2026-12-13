<h1 align="center">Yank by Istanoz</h1>

<p align="center">Find copied text, links and screenshots, pin favourites and paste them again.</p>

<p align="center">
  <a href="https://istanoz.com/open-source/yank/">Website</a> ·
  <a href="https://github.com/koksalmehmet/yank/releases/latest">Download for Mac</a> ·
  <a href="https://apps.apple.com/app/id6791990020">App Store</a> ·
  <a href="SUPPORT.md">Get help</a>
</p>

<p align="center">
  <img src="https://img.shields.io/badge/macOS-14.0+-black?style=for-the-badge&logo=apple" alt="macOS 14+">
  <img src="https://img.shields.io/badge/Swift-6-orange?style=for-the-badge&logo=swift" alt="Swift 6">
  <img src="https://img.shields.io/badge/License-AGPL--3.0-blue?style=for-the-badge" alt="AGPL-3.0">
  <a href="https://scorecard.dev/viewer/?uri=github.com/koksalmehmet/yank"><img src="https://img.shields.io/ossf-scorecard/github.com/koksalmehmet/yank?style=for-the-badge&label=OpenSSF%20Scorecard" alt="OpenSSF Scorecard"></a>
</p>

The Mac app is signed and notarised. The iPhone and iPad app includes a keyboard
and a Share extension.

**This branch documents the preview.** Its new settings, Mac launcher and server sync
may differ from the [current release](https://github.com/koksalmehmet/yank/blob/main/README.md).
For other platforms, see the preview guides for [Windows](docs/WINDOWS-BUILD.md),
[Android](android/README.md), [Linux](linux/README.md), the [web client](web/README.md)
and the [browser extension](extension/README.md).

<p align="center"><strong>Host your own Yank sync server</strong></p>

<p align="center">
  <a href="https://deploy.workers.cloudflare.com/?url=https://github.com/koksalmehmet/yank/tree/preview/server"><img src="https://deploy.workers.cloudflare.com/button" alt="Deploy to Cloudflare" width="260"></a>
</p>

<p align="center">Set <strong>Project name</strong> to <code>yank-sync</code> before deploying. <a href="server/worker/README.md">Connect your first device</a></p>
<p align="center">Experimental · For small personal libraries</p>

---

## Why Yank?

- **Local clipboard history.** Yank saves clips on the device by default. It excludes known
  password managers on the Mac and skips copies marked as secret.
- **Free & open source.** Yank is free, including optional sync. If Yank saves you time,
  consider [sponsoring development](https://github.com/sponsors/koksalmehmet).
- **Text, images, and OCR.** Yank captures plain text, links, rich text, images, and screenshots.
  Apple Vision makes text in images searchable on the device.
- **On-device Apple Intelligence.** On eligible Macs with macOS 26 or later, Yank can suggest
  tags, rewrite clips with Smart Paste, and search clips in plain language.
- **Pins, bookmarks, and tags.** Use `#` to filter by tag.
- **Multi-paste.** Select several items and paste them together.
- **Large text clips.** Yank stores large clips in files and loads previews in chunks.
- **One Mac shortcut.** Press **⌥Space** to find a clip, open an app or run a command.

Read the [Privacy Policy](PRIVACY.md) for details about what Yank stores and shares.
For help or to report a problem, see [Yank Support](SUPPORT.md).

## Mac settings

Open **Settings** from the Yank menu or reopen Yank from Finder. Press **⌘F** to
find a setting, even inside a collapsed group.

| Page | What you can do |
| --- | --- |
| General | Change the Yank key, start at login, manage dictation and check Mac permissions. |
| History | Set how long clips stay, pause recording, exclude apps or clear history. |
| Devices | Choose how to sync and add or remove a device. |
| Commands | Choose search sources, manage built-in and custom commands, or connect an AI provider. |

With Settings open, choose **Yank → About Yank** for the version or **Yank → Check for Updates…**.

## Mac launcher

Press **⌥Space** (Option and Space) or choose **Open Yank** from the menu bar.
To use different keys, open **Settings → General → Yank key**.

- Find and open apps and Spotlight-indexed files. Search clipboard history, paste reusable
  snippets, and open saved links with or without a search term.
- Calculate, convert units, and transform text. Search the previous app's menus, look up
  definitions, and find emoji by name.
- Move or switch windows, run system commands, start or cancel timers, and keep one
  floating note.
- Find Apple Shortcuts, run your own scripts, open browser bookmarks, and switch browser tabs.
  See upcoming calendar events and add reminders.
- Ask questions or rewrite selected text and eligible clips with Apple Intelligence or a
  model you configure.

See the [launcher reference](docs/LAUNCHER.md) for commands, keys, layouts, and permissions.
When you save a text snippet, choose **Turn on** or **Allow** in the prompt to use it while typing.
In a supported text field, type `;` at the start of a word to find a snippet, text clip, date,
time, or calculation without opening the launcher window.

In the launcher or clipboard history, choose **Open Source** to reopen a clip’s saved page
or document or reveal an executable file in Finder. Yank can save a source only when it
already has Accessibility access and the app supplies the location. See the [privacy policy](PRIVACY.md) for how Yank stores source locations.

## Sync

Sync is off by default. On Mac, open **Settings → Devices**. On iPhone or iPad,
open **Settings → Devices → Your devices**. **iCloud** syncs history between Apple
devices on the same Apple Account. **Your server** encrypts content on the device before it is
stored. Server sync is unreleased. The table lists server sync features by app.
See the [self-hosting guide](server/README.md) to set up a server, and the [Privacy Policy](PRIVACY.md)
for what each route can see.

| | Mac | iPhone and iPad | Windows | Android | Linux | Web |
| --- | --- | --- | --- | --- | --- | --- |
| Clips | yes | yes | yes | yes | yes | yes |
| Snippets | yes | yes | yes | yes | yes | no |
| Quicklinks | yes | yes | no | no | no | no |
| Memory, including forget markers | yes | no | no | no | no | no |
| Settings | yes | yes | no | no | no | no |
| Devices | yes | yes | yes | yes | yes | registers as `web` |
| Inbox | collects | collects | collects | collects | collects | collects, and shows a send key |
| Share a clip as a link | yes | yes | yes | yes | yes | yes |
| Open a share link | no | no | no | no | no | yes |
| Shared libraries | yes | syncs, no screen | no | no | no | read only |

Android and Linux are in this tree. A device list shows a `web` pairing as Browser. Share links open in the web client. The iPhone app’s sync controller stores shared libraries, and the app has no screen for creating or joining one.

## Permissions

Each permission is tied to a feature. macOS can ask on the first use of that feature.
Some features ask you to grant permission in System Settings. The app declares its
signing capabilities without a separate prompt for each one.

| macOS access or capability | What uses it |
| --- | --- |
| Accessibility | Automatic paste, placement near a focused field, the caret list, clip sources, window commands, other apps' menus and selected text, and Firefox and Zen tabs. Grant it from **Settings → Clipboard → Paste**. |
| Automation (Apple Events) | Apple Shortcuts, Safari and supported Chromium-based browser tabs, and system commands that use Finder or System Events. Yank declares the Apple Events entitlement, and macOS asks once for each app it controls. |
| Full Disk Access | Safari bookmarks. Yank opens the Full Disk Access page in System Settings when you choose the access result. |
| Browser bookmark files | For **Browser bookmarks**, Yank opens the bookmark files of supported Chromium-based browsers and Safari, and the bookmark database in Firefox and Zen profile folders. The Mac app is not sandboxed, so this limit is kept by Yank's code, not enforced by macOS. |
| Full Calendar access | Upcoming events and their meeting links. |
| Full Reminders access | Adding the reminder you type to your default list. |
| Notifications | A notification when a launcher timer finishes. |
| CloudKit and Apple Push Notification service (APNs) | The signed app declares its iCloud container and environment for iCloud sync, and registers for background change notifications when that route is in use. |
| App Sandbox | Yank's Mac app runs with the sandbox disabled. |

On iPhone and iPad, clipboard capture uses the system's **Paste from Other Apps** permission
when it applies. **Scan QR Code** requests camera access. **Receive Sent Clips** requests
notification permission when you enable it. The signed app declares CloudKit and
remote notifications for sync. The app, keyboard, and share extension share an App Group for local data. The app and
notification extension share a Keychain group for decrypting phone clip alerts. The keyboard
does not request Full Access.

## Mac keyboard shortcuts

| Shortcut | Action |
| --- | --- |
| **⌥Space** | Open the panel with the default Yank key. |
| **↑** or **↓** | Move between results. |
| **Return** | Paste a selected clip or run the selected command. |
| **⌘K** | Show actions for the selected result. |
| **⌘Y** | Preview a supported clip or snippet. |
| **Escape** | Close the current action or return to the previous view. |

See [all launcher shortcuts](docs/LAUNCHER.md#keys-and-layouts) for editing,
numbered results and quicklinks.

## Install the stable release

Grab the notarized DMG from
[Releases](https://github.com/koksalmehmet/yank/releases/latest), or use Homebrew:

```bash
brew install --cask koksalmehmet/tap/yank
```

To check that a download was built from this repository, run
`gh attestation verify Yank.dmg --repo koksalmehmet/yank`.

The iPhone and iPad app is available on the
[App Store](https://apps.apple.com/app/id6791990020). On iOS, you choose whether Yank may
check the latest eligible clipboard text or image while the app is in the foreground.
Share and Save Clipboard remain explicit capture paths in either mode. The keyboard only
reads a bounded view of clips already saved by the app; it never captures the current clipboard.
See [`CHANGELOG.md`](CHANGELOG.md) for release history.

## Building from Source

```bash
git clone --branch preview https://github.com/koksalmehmet/yank.git
cd yank
XCODEGEN_BIN="$(scripts/install_xcodegen.sh)"
"$XCODEGEN_BIN" generate   # project.yml is the source of truth
open Yank.xcodeproj
# Build & run: ⌘R   (set your own Development Team in Signing & Capabilities)
```

**Requirements:** macOS 14+ to run, Xcode 26+ and Swift 6 to build. The repository installer builds and
checksum-verifies the pinned [XcodeGen](https://github.com/yonaskolb/XcodeGen) release; the iOS app
targets iOS 17+. Use the `Yank` scheme for macOS and `YankiOS` for iPhone and iPad.
CloudKit sync requires signing with access to the configured iCloud container. iOS features
that use the App Group also need signing and provisioning for that group on a device.
Server sync needs access to the system's secure key storage. Phone push also needs a signed
iOS build configured with a relay.

See [Contributing](CONTRIBUTING.md) for build commands and manual checks.

## Acknowledgments

Yank is based on **[Buffer](https://github.com/samirpatil2000/Buffer)** by **Samir Patil** — an
open‑source (MIT) clipboard manager for macOS. Sincere thanks to Samir and the upstream
contributors whose work this builds on. See [`NOTICE`](NOTICE) for full attribution.

## License

Yank is licensed under the **GNU Affero General Public License, version 3** (AGPL-3.0-only); see
[`LICENSE`](LICENSE). You may use, study, change and share it. If you distribute a changed version,
or let people use a changed version over a network, you must publish its full source code under
the same licence. Releases up to 1.5.0 were published under the MIT License and remain available
under it, as does the code that comes from Buffer. See [`NOTICE`](NOTICE) for attribution and
[`TRADEMARK.md`](TRADEMARK.md) for the name and logo.
