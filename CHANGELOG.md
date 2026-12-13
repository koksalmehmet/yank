# Changelog

All notable changes to Yank are documented here.

This file is the source for GitHub release notes. The release workflow extracts the
section matching the pushed tag, for example `v1.0.0` from `## [1.0.0] - YYYY-MM-DD`,
and passes that section to `gh release create --notes-file`.

## [Unreleased]

### Redesign

- Yank looks and reads the same on the Mac, iPhone, Windows, Linux, Android and the web: one panel, Recent and Saved lists, four pages of settings and a first-run screen drawn from the same boards. The website follows it.
- The Mac launcher and clipboard panel are one panel on one key. The clip actions menu is amber, and the first Ask AI action offers a choice of model.
- Delete a clip from the panel with an Undo notice that names it. Keep clips for is one setting on every platform, and the history holds up to 10,000 clips.
- Preview shows the clip name and a Paste button. Clip rows show the device a clip came from and how old it is.

### Saved

- Saved is a library for notes, readable pages, meetings and files, next to saved clips, with groups. Save the selection with the Save key, a new note with the New note command, or a page or note from the browser extension on Chrome and Firefox.
- Share a link, text, an image or a file from a phone into Saved. Large files sync in pieces and carry on after a stop; the account says when the server is full.
- Open a saved page in a clean reader on every platform, and keep the place you stopped. Pages never read come back a day and a week later. The Mac also says once when something you copy is close in meaning to a saved page or note.
- Ask about, summarise and group saved pages with the model you chose.
- Save a clip with a name and a keyword, and type the keyword in any app to paste it.

### Speech

- Dictate on the Mac, iPhone, Windows and Android by holding the Yank key or using the keyboard. Speech is turned into text on the device with a model you download, and nothing is sent anywhere. Pick the model and the language, add words to spell right with how they sound, swap words, and set how text reads in each app.
- Dictate on a phone and have it typed on your computer, when you allow it under Settings.
- Record a call on the Mac, iPhone, Windows or Android and get a live transcript, speaker labels and notes in Saved. The audio stays on the device.
- Have saved pages, notes and the selection read aloud, with the same sentences and the same place on every device.
- The iPhone keyboard is a full typing keyboard with swipe typing, held accents and dictation. Android adds swipe typing and six more languages.

### Agents and keep awake

- Ask your own Claude Code or Codex in place of a model service. Answers appear as a table, list or chart card when the agent sends one.
- Send what you copied to Claude Code or Codex in a terminal session, on the Mac, Windows and Linux.
- Keep the computer awake while an agent runs, until a program you pick ends, or with the lid closed on power, and get an alert on your phone when it finishes or stalls.
- A morning digest at the top of the panel lists what finished overnight, to-dos from meetings and pages to read.

### Clipboard

- Empty the clipboard after a set time, clean tracking from copied links (on by default), paste as plain text, and select several clips to paste them in order. Available on the Mac, Windows and Linux; Android cleans links and empties the clipboard too.
- On the desktops, capture a screen area as a picture, grab text from an area, read QR codes, and move the front window into halves, thirds and corners.
- On the Mac, drop files on the menu bar icon to make a clip for each file.

### Devices and sync

- Sign in with Cloudflare to find your Yank Worker or Tunnel. You can use your own Cloudflare app registration without rebuilding Yank, or choose Direct and paste an invitation.

- Add a device by showing a code and checking that six digits match, or from an invite link. Remove one device from a row menu. Removing a device changes the account key, so the removed device is locked out.
- Make a separate recovery key and replace it later. Devices show when they were last seen, and the ones that must pair again are named before you remove one.
- Turn on Send to Yank by email from Devices, and revoke other inbox tokens.
- Saved items, alerts and the new settings sync between devices.

## [2.0.0-preview.1] - 2026-12-03

### Licence

- Yank is now licensed under the GNU Affero General Public License, version 3 (AGPL-3.0-only). Releases up to 1.5.0 remain available under the MIT License. The Yank name and logo are covered by a separate trademark policy.

### Mac setup and settings

- Set up the Yank and Clipboard keys in one window. Settings, sync pairing and updates open in the same window.
- Click Yank in the menu bar to open Yank or Clipboard History and access capture, paste sequence, and sync controls. Running timers count down beside the icon.
- Clipboard copy and delete use the same confirmation, with ⌘Z to undo deletion.
- Copy feedback flies to the menu bar when it is visible on the same display, and the optional copy sound plays for copies made from Yank’s panels.
- Swipe clipboard rows left to delete or right to pin. New clips, pinning, colour swatches and drag previews animate when Reduce Motion is off.
- Setup checkmarks draw as steps become ready, shortcuts show a key press, and the settings sidebar highlight follows the selection. Settings switches give a trackpad tap when Haptics is on.

### Launcher

- Ask a question in the Mac launcher to search clipboard history on this Mac, with Forget and a Settings switch.
- Writing helpers fix spelling and grammar in place with Undo, rewrite tone live in an inline card, underline words above CEFR B1 with meanings when translating to Dutch or chosen learning languages, and draft three replies in your voice.
- On Mac, turn on the local MCP server under **Settings › Launcher › Agents** to let authorized local agents search eligible clips, list snippets, put text on the clipboard, and run Yank actions with on-screen approval.
- On Mac, turn a plain-language request into a plan you can review, run, and undo.
- Search a chosen folder directly, and make, review, and run tools from the Yank window.
- Grab Text copies recognized text from a selected screen region to the clipboard and history.
- Pick Colour samples a screen colour and offers hex, RGB, HSL, SwiftUI and CSS formats.
- Translate works on typed text, clips and the current selection on macOS 15 or later.
- Keep Awake prevents display sleep for one hour, three hours or until turned off, with a menu bar countdown and Allow Sleep control.
- Use the File Shelf, app-aware Smart paste and optional expiry for one-time codes and private clips. Press the Yank key twice to act on selected text.
- Open the Mac launcher from the menu bar or record your own shortcut. Find apps, Spotlight-indexed files, and Yank commands.
- The Mac launcher opens as a single search bar. Click it, press Down Arrow, or start typing to show results. With an empty search, Escape folds it and a second Escape closes it.
- The folded search bar offers rotating tips. Search prefixes become mode pills, calculator digits roll as the result changes, and shortcut hints react to their keys.
- See suggestions, pinned items, commands, and apps without typing. Choose Most used, Recently used, or Name under Sort apps in Launcher settings.
- Swipe down from the top to close the launcher. The launcher, clipboard panel, and action confirmation animate and respect Reduce Motion.
- Paste from clipboard history, create reusable snippets, and open quicklinks that can take a search term.
- Choose Rows, Split, or Tiles for Clips, Snippets, and Quicklinks.
- Reopen a clip's saved page or document, or reveal an executable file in Finder.
- Save clip text as a snippet and use placeholders for the date, time, newest text clip, and caret position.
- Set an alias to find a supported launcher command by a short name.
- Calculate, convert units, generate sample text and IDs, and copy results from encoding, hash, date, colour, or JWT commands.
- Paste a clip or snippet in a different case, trimmed, on one line, URL-encoded or decoded, or formatted as JSON.
- Add clips to Paste Stack and paste them one at a time with Paste Sequence.
- Switch windows, tile or center the front window, maximize it, or move it to another display.
- Quit apps and run system commands for sleep, volume, disks, power, and Trash.
- Search the previous app's menu, look up a definition, or find and paste emoji.
- Start or cancel a timer and get an alert when it finishes.
- Type `note` to show or hide one floating note, or `note` and some text to add a line to it.
- Run Apple Shortcuts and scripts from Yank's Application Scripts folder.
- Open browser bookmarks and switch tabs in supported browsers. Safari bookmarks require Full Disk Access.
- See upcoming calendar events and add reminders.
- Ask a question or rewrite selected text and eligible clips with Apple Intelligence or a model you configure.
- Turn on **Open snippets with ;** under **Settings → Clipboard → Paste** to find snippets, text clips, dates, times, and calculations inside supported fields.
- Before text goes to your own AI service, Yank hides keys, tokens, passwords, email addresses, phone numbers, IBANs and card numbers, then puts them back in the answer. Hide secrets is on by default.
- Pack context gathers chosen clips, the selection, files and the front window's title into one Markdown block to copy or paste.
- Save prompts with `{selection}`, `{clipboard}`, `{app}`, `{url}`, `{date}` and your own fill-in fields. A token meter shows how much a request sends.
- Ask about the screen answers a question about the front window. With Hide secrets on, only its recognized text is sent, with secrets hidden.
- Plans run with Apple's on-device model when no AI service is set. When a step fails, fix it and continue, or undo what ran.
- Forget in Ask your history removes an item from memory and keeps the clip. Forget everything from one app or a time range. Text Yank works on, such as translations and grabbed text, is remembered unless you turn it off. Memory syncs encrypted, and one answer can use your AI service.
- Tools can be JavaScript files or Shortcuts, get their own key and alias, and be shared by link. A shared or generated tool runs only after you review its code, and again after the code changes.

### Sync

- Choose iCloud for Apple-only clip sync or Your server for end-to-end encrypted sync of clips, snippets, quicklinks, and supported settings.
- Add a device to your server account with a pairing code or recover the account with its recovery key.
- Change the account key to remove a device.
- Snippets, quicklinks, and a clip's recorded source also sync through iCloud when that route is chosen.
- A webhook or an agent seals text before it reaches your server, using a send key your device shows once. `yank-send` posts that sealed item, and `yank-send mcp` is the local agent tool. The MCP connection is local. Your Mac adds the item to your history.
- Share one clip as a link that works once, for a day or for a week. Links open in your configured standalone web client with the sync server address, share ID and decryption key in the URL fragment, so neither the client host nor the sync server can read the clip.
- Yank on the web is a separate, signed static client hosted on its own origin (`web/Dockerfile` for self-hosting or signed GitHub Pages builds with `SHA256SUMS`, build provenance, strict CSP and Subresource Integrity). The sync server is API-only and allows browser origins explicitly via `YANK_SYNC_WEB_ORIGINS` (CORS with credentials off, bearer tokens only, and WebAuthn bound to configured origins). The browser keeps the account seed in tab memory only, so reloading asks for your passkey again.
- Self-hosters can place an optional OpenID Connect provider (such as Pocket ID) in front of web API access using a cross-origin public-client PKCE flow. The web client posts the ID token once to `/v1/web/oidc/exchange` and then sends the opaque grant in `Yank-OIDC`. The server checks that grant by hash, expiry, origin and scope. Signature, audience and the allow-list are checked at exchange, on a single claim kind (`sub:` or verified `email:`). Native apps, inbox posts, email intake and public share-link API calls stay outside that gate.
- Forward email to your server's inbox. Each email arrives on your Mac as a clip with its attachments.
- Share a snippet library with other people on the same server through a one-time invite link. Removing a member changes the library's key.
- Add up to eight custom headers for your server, such as a Cloudflare Access service token, on every app and in `yank-send`. Headers are saved per server and sent only to that address. A gateway's login page or redirect shows as "Can't reach the server".

### iPhone

- Create and edit snippets and quicklinks on iPhone and iPad. Copy a snippet or open a quicklink from the library.
- Scan a pairing QR code when adding a device to Your server.
- Turn on Receive Sent Clips to get a notification when a Mac sends a clip. This needs an iOS build and server configured for a push relay. Delivery through Apple's live service is unverified.
- On iPhone, browse one list grouped into Pinned, Today, Yesterday and Earlier. Tap to copy, press and hold for actions, or swipe to pin or delete. The keyboard shows clips in a grid with filters. Add a pinned-clips widget, and on iOS 18 the Save Clipboard and Open Yank controls.

### Windows

- The unreleased Windows app uses C# and WinUI 3. It covers the launcher, clipboard history with images, the tray menu, notifications, and sync through a server you run.

### Android

- The unreleased Android app uses Kotlin and Jetpack Compose. It keeps clip history, adds a clip keyboard, a share target and a Quick Settings tile, and syncs through a server you run.

### Linux

- The unreleased Linux app uses GTK 4 and libadwaita. It has the launcher, clipboard history and preferences, and syncs through a server you run.

## [1.5.0] - 2026-11-20

### Added

- Auto-delete can now remove clips after 1 hour, 4 hours, 12 hours or 1 day, as well as after 7, 30 or 90 days. On the Mac, a clip is removed when its time is up, even if nothing new is copied. On iPhone and iPad, the Yank keyboard hides expired clips until Yank next opens and removes them. Devices with an older version of Yank treat a window shorter than a day as 1 day.
- Clean terminal text on the Mac removes padding, shared indentation, colour codes, frames, status markers and consecutive line-number gutters when pasting. Choose Off, From chosen apps or Always in Settings; Shift-Return and the clip menu paste the other version.

### Changed

- The iPhone and iPad history list is more compact. Rows are as tall as their text, without an outline around each clip, and the source app and age share one line. Clip text uses the standard system size at the default density.

### Fixed

- Clear History with iCloud sync on now also deletes clips that the history limit removed from this device but kept in iCloud. If iCloud is unavailable, deletion finishes the next time Yank syncs.

## [1.4.1] - 2026-11-05

### Fixed

- Yank no longer crashes during iCloud sync when it saves a change to a clip that is already in iCloud. Before, the app crashed on every sync until the change was saved, which made it close right after opening.

## [1.4.0] - 2026-11-04

### Added

- A Menu bar icon style setting on the Mac, under Settings > General. Plain draws the icon in one color that matches the other menu bar icons. Color, the default, keeps the logo's colors. The update, sync and pause marks keep their colors in both styles.
- iPhone and iPad save copied images, not only text. With Check When Yank Opens, a copied photo or screenshot is saved when you return to Yank. The Save Clipboard shortcut saves a copied image, or an image passed to its new Image input. Copied text that carries an image is still saved as text, as on the Mac.

## [1.3.0] - 2026-11-04

### Added

- Include History in Device Backups on iPhone and iPad, off by default. Yank asks iOS to keep history, the deletion log, attachments, keyboard copy and share inbox out of device backups, as it does on the Mac, so existing installs stop including history in new backups unless you turn it on. A device restored without history refills from iCloud sync, up to your history limit. iOS treats the request as guidance, not a guarantee.
- iCloud sync status on Mac and iPhone: the Mac menu-bar menu shows whether sync works and has a Sync now row, and the icon shows a dot when sync has a problem. Failures are explained in plain words with a button for the next step.
- Clips that cannot be uploaded are listed in Settings, where you can keep them on the device or delete them.
- The Mac menu-bar icon shows a dot while an update is available, downloading or waiting for a relaunch, and a pause mark while capture is paused. Tooltips and VoiceOver name each state.
- An Updates row in Settings > About shows the update status and the next step, so you can update with the menu-bar icon hidden. Yank re-checks about once a day while it runs.
- The Quick Picker footer shows "Capture paused" with a Resume button. With the menu-bar icon hidden, the shortcut opens the Quick Picker instead of the full history while capture is paused.
- A Cancel button on the Paste Sequence panel and a Cancel Paste Sequence row in the menu-bar menu on the Mac. Cancelling leaves your clipboard and history as they are.
- A Copy button on clip rows and tiles on iPhone.
- Tapping a clip in Spotlight search opens it in Yank.
- The first sync on a new device shows how many clips have arrived, and files the device already has are not downloaded again.
- iPhone and iPad cover the app with a plain screen when you leave Yank, so the app switcher does not show your clips.
- A right-click menu for clips in the Mac history window, and keyboard shortcuts for layouts, Settings, pasting the first nine clips, peeking and undoing a delete. The README lists them.
- The iPhone and iPad first-run screen is one screen for clipboard access, the ways to save and paste, and the iCloud choice. The Mac welcome window has an iCloud Sync switch.

### Changed

- Save Clipboard from Shortcuts on iPhone puts the text in history and the keyboard straight away, even if Yank is closed, and sends it to your other devices when sync is on. The result says whether it was saved, saved with syncing still to finish, or only queued until Yank next opens.
- Save Clipboard takes an optional Text input that is saved instead of the clipboard, and a missing text says "No text was received" instead of claiming the clipboard is empty.
- Text shared from the Share Sheet shows in the keyboard right away; history and iCloud follow the next time Yank opens.
- The iPhone Share Sheet saves up to ten shared items, and Yank accepts up to ten photos at once. Rich text is saved as readable text, a web page saves its address once, and files are refused with a clear message.
- A share that fails or only partly works stays on screen until you tap Done and says which items were not saved. Text of only spaces is reported as empty instead of as a storage problem.
- The iPhone keyboard narrows your clips with filter chips (All, Pinned, Bookmarked and the kinds of clip you have) instead of a search box, because a custom keyboard cannot type into its own text field. VoiceOver reads each row's pin, bookmark and tags, and the switch-keyboard key stays in a fixed footer.
- On the Mac, pausing capture survives quitting, restarts and update relaunches until you resume. The setting stays on this Mac and is not synced. An older version captures again, and updating again brings the pause back.
- Clip text, tags, recognized text and the source app are stored in an end-to-end encrypted iCloud field that Apple cannot read. While your devices update, Yank keeps a readable copy too. After at least 14 days, and once no older version has been active for 60 days, it stops writing readable copies and erases the ones in iCloud. Settings shows the progress. An older Yank on the same iCloud account shows clips without their text, so update every device. See PRIVACY.md.
- Shortening auto-delete asks you to confirm on Mac and iPhone, because it deletes older clips on every synced device.
- The history window and the Quick Picker open with the newest clip selected and the search cleared.
- Paste on the Mac copies the clip and tells you to press Command-V when Accessibility access is off, instead of prompting for it.
- The updater refuses an update archive larger than 128 MB and accepts update files only from the expected GitHub release location.
- Command-B is no longer offered as a global shortcut preset, because it bookmarks a clip in the history window. A shortcut you already set stays.

### Fixed

- Edits to the same clip on two devices before they sync are merged. A pin on one device and a tag on another both survive, and reopening a clip no longer undoes a pin or tag set elsewhere. Per-field merging needs both devices on this version; with an older version, one of two simultaneous edits can still be lost.
- An edit other than a pin, bookmark or tag no longer brings back a clip that another device deleted. A pin, bookmark or tag added after the delete, or copying the clip again, still does.
- The same text copied on a Mac and an iPhone before they sync ends up as one clip that keeps the pins, bookmarks and tags of both. Duplicates already in your history are left as they are.
- iCloud sync resumes by itself on Mac and iPhone after the network returns, after you switch or sign out of iCloud and back in, and after a background update.
- A Mac that started offline sets up push delivery once it is online, two syncs no longer run at once, an iPhone refresh requested during another sync is no longer dropped, and an iPhone started before its first unlock recovers once unlocked.
- Copies carrying the older concealed and transient markers used by 1Password and some text expanders are no longer recorded on Mac and iPhone. Clips an earlier version stored stay in history.
- On the Mac, a copy made in an excluded app is not recorded when you switch to another app within half a second, and a copy whose source hint names an excluded app is skipped. iPhone cannot exclude by app.
- Auto-delete on a Mac or iPhone that was off, asleep or offline no longer deletes a clip that you copied again, pinned, bookmarked or tagged on another device in the meantime.
- Auto-delete runs once iCloud has delivered your synced settings, so a window changed on another device is used, and clips deleted long after their last use are also removed from iCloud.
- Re-saving a shared clip that is older than its last use no longer moves it down in history.
- Moving the history window or the Quick Picker no longer switches "Open at" to Last position by itself. An install that already has Last position shows a note under the setting with Restore default and Keep.

## [1.2.0] - 2026-08-21

### Added

- Synced the auto-delete retention window across devices through the shared settings record, so one device's shorter window no longer deletes clips account-wide by surprise — the policy is now a single, deliberate choice.

### Fixed

- Stopped devices from re-uploading every record (and its full image or text attachment) they had just downloaded, removing a sync echo that wasted bandwidth and invited CloudKit rate limiting.
- Re-published the newer local copy of a clip when a pull revealed the server held a stale version, instead of leaving the two silently diverged.
- Made a failed CloudKit bring-up recoverable everywhere: iOS re-runs the full zone and subscription setup on the next foreground or push instead of wedging until a force-quit, macOS retries with backoff, and local edits made while sync was down are pushed once it recovers.
- Added wake-from-sleep and hourly catch-up pulls on macOS, so a Mac that missed silent pushes while asleep converges without a relaunch.
- Committed a pending delete when the macOS app quits inside the 10-second undo window, so the deletion survives the restart and propagates to other devices.
- Preserved a clip's local rich-text formatting when an edit from another device wins the sync merge; the merge no longer discards the on-disk rich archive.
- Erased a deleted clip's text, metadata, and attachment from iCloud when its deletion syncs, instead of leaving the content readable in the private database indefinitely.
- Held the sync checkpoint when the skipped-record quarantine cannot track another failure, and granted quarantined records fresh resolution attempts after an app update.
- Reset per-account sync checkpoints after an iCloud account switch, so the new account receives the full library instead of being silently skipped.
- Swept orphaned clip attachments at launch so a crash mid-sync can no longer leak disk space permanently.

## [1.1.0] - 2026-08-09

### Added

- Synced the history-limit setting across devices through CloudKit with last-writer-wins resolution, so every device keeps the same amount of history.

### Changed

- Asked for confirmation before a history-limit reduction on iPhone and iPad, and warned on either platform only when the smaller limit would actually delete clips.

### Fixed

- Suppressed duplicate history entries and phantom copy sounds caused by apps that re-assert the clipboard with identical content when they gain focus.
- Made CloudKit pushes retry with bounded backoff, persist progress after every accepted batch, and skip unmappable items instead of blocking all syncing.
- Quarantined permanently unresolvable CloudKit records so a single broken record no longer freezes sync for every later item, with automatic recovery attempts on later pulls.
- Kept iOS registered for sync push notifications through transient iCloud account states and replayed silent pushes that arrived before startup finished wiring the handler.

## [1.0.4] - 2026-07-31

### Added

- Added a protected, manual TestFlight pipeline that validates, uploads, processes, and assigns an iOS build to verified internal and external testing groups.

### Changed

- Split the macOS clipboard, paste, and Quick Picker implementations into focused source files without changing their public behavior.

### Fixed

- Suppressed delayed capture sounds after expensive clipboard processing while preserving immediate copy confirmation.
- Kept Yank-authored clipboard suppression and synthetic paste dispatch bound to the exact pasteboard generation, so newer external copies and copied file paths are preserved.
- Restored the Quick Picker's intended dimensions by removing titlebar safe-area inflation, constraining image thumbnails, and validating saved window frames.
- Prevented stale deferred copy and paste work from overwriting or pasting newer clipboard content.

## [1.0.3] - 2026-07-26

### Added

- Added explicit automatic or manual-only foreground clipboard choices on iPhone and iPad.
- Added a cancellable Paste Sequence workflow with an accessible command surface.

### Changed

- Kept iOS keyboard history bounded, read-only, and generated away from the main UI path.
- Made clipboard and CloudKit persistence checkpoints transactional and retry-safe.

### Fixed

- Prevented stale async search, paste, sync, and lifecycle completions from mutating newer state.
- Preserved rich/plain capture identity and suppressed Yank-authored clipboard generations across relaunches.
- Bounded macOS pasteboard materialization and moved it off the main actor.
- Made CloudKit recovery commands return reliable process exit status.
- Selected the correct CloudKit environment for Development and Production builds.
- Recovered missing CloudKit assets when an equal-or-newer local deletion safely dominates the remote record.
- Corrected image preview accessibility labels and iOS setup copy.

## [1.0.2] - 2026-07-12

### Fixed

- Restored Quick Picker arrow-key navigation by routing keyboard commands only to the active Yank window.
- Focused the Quick Picker search field on every opening, including when reopening beside the focused text field.

## [1.0.1] - 2026-07-12

### Changed

- Kept background Apple Intelligence enrichment focused on suggested tags; Yank no longer generates, displays, or searches AI titles in clipboard history.

## [1.0.0] - 2026-06-27

Initial public release.

### Added

- Added an iOS release evidence template and required device QA gate before App Store promotion.
- Added a compact quick picker for keyboard-first clipboard selection.
- Added optional on-device Apple Intelligence (macOS 26+): tag & title suggestions, Smart Paste rewrites, and natural-language search — private, on-device via Foundation Models, and opt-in.

### Changed

- Replaced separate updater dialogs and progress HUDs with a single inline status-menu lifecycle.
- Integrated post-update "What's new" release notes into the update row.
- Made the global shortcut open the quick picker by default, with full history still available.
- Made the quick picker open beside the focused text field when Accessibility exposes one.

### Fixed

- Made actionable update rows keyboard-focusable.
- Prevented untrusted release page URLs from being offered as release-note links.
