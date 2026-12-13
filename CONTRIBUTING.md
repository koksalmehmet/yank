# Contributing to Yank

[Yank by Istanoz](https://istanoz.com/open-source/yank/) is developed on `preview`. See the
[design system](docs/DESIGN-SYSTEM.md) for type, colour and controls, and
[trademark guidelines](TRADEMARK.md) for names and artwork.

You can build both Apple apps from a clean checkout. Other guides cover
[Windows](docs/WINDOWS-BUILD.md), [Linux](linux/README.md), [Android](android/README.md),
[web](web/README.md), the [browser extension](extension/README.md) and [sync](server/README.md).

Everyone taking part follows the [Code of Conduct](CODE_OF_CONDUCT.md).

## Requirements

- macOS 14 or later
- Xcode 26 or later
- Swift 6
- Command Line Tools supplied with Xcode
- Go 1.27.4 or newer and Make to build the embedded networks

XcodeGen and Gradle build the networking libraries from [the same Go modules](server/networks/README.md).
For Android, set `ANDROID_HOME` and `ANDROID_NDK_HOME` to the installed SDK and NDK.
Windows builds the helpers with Go. For Linux, follow [the packaging instructions](linux/README.md).

Install the repository-pinned XcodeGen build. The installer verifies the source archive checksum
and prints the installed executable path:

```bash
XCODEGEN_BIN="$(scripts/install_xcodegen.sh)"
```

Do not add signing identities, provisioning profiles, `.env` files, or App Store Connect
credentials to the repository. Use a signed, provisioned build to check iCloud, push, and
App Group handoff on devices.

## Required checks

Run these commands from the repository root:

```bash
# Install and select the checksum-verified project generator
XCODEGEN_BIN="$(scripts/install_xcodegen.sh)"

# Swift package tests, including encryption and shared sync protocol vectors
swift test

# Generate the app project from its tracked source of truth
"$XCODEGEN_BIN" generate

# macOS app build
xcodebuild \
  -project Yank.xcodeproj \
  -scheme Yank \
  -configuration Debug \
  -destination 'platform=macOS' \
  CODE_SIGNING_ALLOWED=NO \
  build

# iOS simulator build, including the extensions
xcodebuild \
  -project Yank.xcodeproj \
  -scheme YankiOS \
  -configuration Debug \
  -destination 'generic/platform=iOS Simulator' \
  CODE_SIGNING_ALLOWED=NO \
  build
```

Regenerate `Yank.xcodeproj` from `project.yml` whenever sources or target settings change.
`swift test` runs the package suites, including the encryption and shared sync protocol vectors.

Check the apps by hand. On the Mac, open the launcher and verify search, paste, and any
permissions the change uses. On iPhone and iPad, check the affected flows, including keyboard
insertion and Share handoff where relevant. Use signed builds on real devices to check iCloud
sync and push delivery. To check server sync, pair both apps with a server you run and verify
that a change on one device reaches the other.

## Change expectations

- Keep changes focused and verify the behavior in the affected app.
- Keep captured content out of logs. Use the selected sync route for sync and the selected AI provider for explicit AI requests.
- Do not weaken size limits, file protection, synchronization receipts, or accessibility behavior.
- Use Conventional Commit subjects such as `fix(sync): preserve failed push receipts`.
- Yank links no third-party runtime libraries, with one exception: the on-device speech engine, transcribe.cpp, pinned in [`docs/transcribe-cpp/README.md`](docs/transcribe-cpp/README.md).
- Update [`CHANGELOG.md`](CHANGELOG.md) for user-visible changes.

## Comments

A comment earns its place only by stating something the code cannot: an invariant, an
ordering or crash-safety constraint, a platform or API quirk, or a deliberate tradeoff.

- Keep it to one to three lines. If it needs more, restructure the code instead.
- Never narrate what the next line does, describe a past change, or address a reviewer.
- Public API gets a one-sentence doc comment stating the contract, not the implementation.
- State a rationale once, at the declaration that owns it; reference it elsewhere.
- No commented-out code. A `TODO` names the release or issue that retires it.

Security reports should follow [`SECURITY.md`](SECURITY.md). General support belongs in
[`SUPPORT.md`](SUPPORT.md).

## Licensing of contributions

Yank is licensed under AGPL-3.0-only. By opening a pull request, you agree that:

- your contribution is your own work, or you have the right to submit it;
- it is licensed under AGPL-3.0-only, like the rest of the project; and
- you also grant the project maintainer (koksalmehmet) a perpetual, worldwide, non-exclusive,
  royalty-free licence to distribute your contribution as part of Yank under other terms where a
  distribution channel requires it, such as the Apple App Store. The project itself stays under
  AGPL-3.0-only.

New source files start with the licence identifier used by the surrounding files, for example
`// SPDX-License-Identifier: AGPL-3.0-only`.
