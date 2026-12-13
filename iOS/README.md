# Yank for iOS

[Yank by Istanoz](https://istanoz.com/open-source/yank/) · [Design system](../docs/DESIGN-SYSTEM.md)

The [App Store](https://apps.apple.com/app/id6791990020) carries the stable iPhone and iPad app. These build steps cover the preview.

The iOS app is built on shared `YankCore` logic for the clipboard model, retention policy, capture
rules, and CloudKit mapping. The Mac captures continuously. On iOS, the user chooses automatic
foreground capture or explicit-only capture. Automatic mode checks the latest eligible clipboard
generation (plain text, or an image when there is no plain text) when the app launches or returns
to the foreground, subject to the system's Paste from Other Apps permission. Undecided and
explicit-only modes do not inspect the pasteboard.
The Share extension and Save Clipboard App Intent capture only content the user explicitly sends.
The keyboard is read-only: it inserts a bounded projection of clips already saved by the host app
and pending Share previews of short shared text, and never captures the current clipboard.
Concealed and transient generations are not captured.
When a scene becomes inactive, the app draws a plain cover window above everything else so the
app-switcher snapshot holds no clip content.

## Build

The iOS targets are generated from `project.yml` with XcodeGen. The project targets iOS 17+.

```bash
XCODEGEN_BIN="$(scripts/install_xcodegen.sh)"
"$XCODEGEN_BIN" generate
xcodebuild \
  -project Yank.xcodeproj \
  -scheme YankiOS \
  -configuration Debug \
  -sdk iphonesimulator \
  CODE_SIGNING_ALLOWED=NO \
  build
```

Device runs, CloudKit, App Groups, and extension QA require an Apple Developer account and real
provisioning.

Before a public iOS build or release candidate, run the physical-device matrix in
[`docs/iOS_DEVICE_QA.md`](../docs/iOS_DEVICE_QA.md).

## Sources

| File | Role |
|---|---|
| `iOS/YankApp.swift` | App entry; starts sync when available |
| `iOS/IOSAppRuntime.swift` | Creates the store, settings and sync controller once per process, so a background push can sync without a window |
| `iOS/HistoryView.swift` | Browse/search synced clips, tap to open details, batch actions |
| `iOS/ClipStore.swift` | iOS store backed by App Group JSON, conforms to `SyncableStore` |
| `iOS/KeyboardViewController.swift` | Keyboard extension for inserting recent clips |
| `iOS/ShareViewController.swift` | Share extension for capturing shared text, URLs, and images |
| `iOS/CaptureClipIntent.swift` | App Intent for Shortcuts, Action Button, and Back Tap flows |

## Xcode Targets

The iOS targets are declared in `project.yml`; `Yank.xcodeproj` is generated and ignored by git.

| Target | Type | Bundle id | Core | App sources | Entitlements |
|---|---|---|---|---|---|
| `YankiOS` | Application | `com.thepatientzero.yank` | Full core, including CloudKit sync | iOS app UI, App Intent | `iOS/Yank-iOS.entitlements` |
| `YankKeyboard` | App extension | `com.thepatientzero.yank.keyboard` | Lean core, no CloudKit | Keyboard controller | `iOS/Yank-iOS-Extension.entitlements` |
| `YankShare` | App extension | `com.thepatientzero.yank.share` | Lean core, no CloudKit | Share controller | `iOS/Yank-iOS-Extension.entitlements` |
| `YankNotificationService` | App extension | `com.thepatientzero.yank.notification-service` | Push payload primitives, no CloudKit | Notification service | `iOS/YankNotificationService.entitlements` |
| `YankWidgets` | App extension | `com.thepatientzero.yank.widgets` | Lean core, no CloudKit | Control Center controls | `iOS/Widgets/YankWidgets.entitlements` |

The keyboard reads a bounded App Group projection, the share extension writes bounded handoff
entries and a bounded keyboard preview of short shared text, and the container app alone owns
canonical history, foreground clipboard authorisation, and CloudKit sync.

## External Gates

The App Group (`group.com.thepatientzero.yank`) and CloudKit container
(`iCloud.com.thepatientzero.yank`) must be registered under the publishing team before device
verification. Forks should replace those identifiers with their own before publishing.
