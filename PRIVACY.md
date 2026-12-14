# Yank Privacy Policy

Effective: November 4, 2026

Yank is a clipboard manager for macOS, iPhone, and iPad, with a keyboard launcher on the
Mac. Yank contains no ads, analytics, or tracking SDKs. It works locally without an account.
Sync is optional.

## Data Yank processes

Depending on what you copy or share, Yank may process text, links, images, file references,
rich pasteboard representations, source-app names, timestamps, tags, bookmarks, pins, OCR
text, and settings. This data may contain personal or sensitive information because it comes
from your clipboard.

Yank stores clipboard history on the device by default:

- On macOS, history is stored in `~/Library/Application Support/Yank/`.
- On iPhone and iPad, the app and its extensions use Yank's private App Group container.
- Rich pasteboard archives are stored on the Mac. Only the server route syncs supported rich formats.
- Launcher aliases and usage data used to rank results stay on the Mac. Snippets and
  quicklinks are stored locally and sync through iCloud or your own server when you choose that route.

On macOS, Yank remembers where clips come from by default. When Yank already has
Accessibility access and the source app supplies a location, Yank saves the full HTTP or
HTTPS page address (including query and fragment) or the local file path, associated with
the clip's identifier. Values over 2,048 characters are skipped. Sources are kept in a
private file at `~/Library/Application Support/Yank/ClipSources/sources.json` on the
Mac. On iPhone and iPad, synced sources are stored in the private App Group container.
Yank asks the system to exclude source files from device backups. Either sync route
encrypts these locations when syncing the clip.

To stop saving locations, turn off **Settings → History → Clipboard options → Remember
where clips come from**. Once you confirm, Yank removes saved locations from this Mac.
Your clips stay in history. Locations already synced to iCloud, your server or another
device stay there.

On iPhone and iPad, you choose between automatic foreground capture and explicit-only
capture. Automatic mode checks the latest eligible clipboard generation (plain text, or an image
when there is no plain text) when the app launches or returns to the foreground, subject to the system's Paste from Other Apps
permission. Undecided and explicit-only modes do not inspect the clipboard. Yank does not
continuously read the clipboard while suspended. The share extension and Save Clipboard
action capture only the item you explicitly provide. The keyboard does not capture clipboard
content.

On Mac, set retention limits and automatic deletion under **Settings → History**.
On iPhone and iPad, use **Settings**. Pinned, bookmarked, or
tagged clips are retained until you remove their protection or delete them.

## Optional iCloud sync

Sync is off by default. Each device uses one route at a time. If you enable it, the following are stored in your private
CloudKit database so your Yank devices can reconcile history:

- clip text and images, including large clips that are stored as separate files;
- the name of the app a clip was copied from;
- recorded clip sources, in a separate end-to-end encrypted field;
- tags, including AI-suggested tags, and text recognized in images (OCR);
- pin and bookmark flags;
- timestamps and deletion marks, so deletions reach your other devices;
- your history-limit and retention settings;
- launcher snippets and quicklinks, including deletion marks, in end-to-end encrypted fields; and
- a random identifier, generated once for each Yank installation, that is attached to every
  synced clip to show which of your devices created it. It is a random value, not derived
  from your name, Apple ID, or hardware.

Rich pasteboard archives are not synced.

Clip text, the name of the source app, tags (including AI-suggested tags), text recognized in
images, and the search index Yank builds from them are stored in an end-to-end encrypted
CloudKit field. Apple cannot read that field; it can only be decrypted with a key held in your
iCloud Keychain. This applies once every device signed in to your iCloud runs a Yank version
that reads that field:

- While you update your devices, Yank also keeps a readable copy of the same fields in
  iCloud, so older versions of Yank keep working. Apple can read those copies.
- Yank stops writing readable copies, and then erases the ones already in iCloud, after at
  least 14 days since your first updated device reported in and when it has seen no activity
  from an older version of Yank in the last 60 days. The Mac home’s **Devices** page and iOS **Settings → Devices → Your devices** show the progress.
  Yank cannot see an older device that only reads your clips, so it cannot be certain that
  every device is updated.
- A device that still runs an older version of Yank and stays signed in cannot read the
  encrypted field. It shows clips without their text, and when it saves a clip it can put a
  readable copy back into iCloud. Yank erases that copy once; if the older device writes it
  again, Yank leaves it and the sync page tells you to update that device.

Some information stays readable by Apple so sync can work. This includes the clip's
record ID, type, timestamps, deletion marks, pin and bookmark flags, sizes, file names, and
the time AI tags were added. Apple can also read your history-limit and retention settings
and the random installation identifier, which names the device record in iCloud.

Images and large text are stored as CloudKit assets. Yank does not add its own
encryption to them. According to Apple, CloudKit encrypts private database assets using
keys protected by your iCloud Keychain. Only the first 500 characters of a large text clip,
a preview, are kept in the end-to-end encrypted field.
[Apple CloudKit documentation on encrypting user data](https://developer.apple.com/documentation/cloudkit/encrypting-user-data).

If you lose access to your iCloud Keychain, for example after resetting your encrypted data,
the encrypted copy in iCloud can no longer be read. Yank uploads your clips again from
the history on your devices.

Yank's maintainer cannot access your private database. Apple processes the synchronized data
under your iCloud account and Apple's terms.

## Optional sync through your own server

Choose **Your server** to sync clips, images, snippets, quicklinks, device information, and
supported settings. This route can include recorded clip sources and supported rich clip
formats such as RTF, RTFD, HTML, and PDF. Your devices encrypt records and files before upload. The recovery key
and the keys that decrypt content stay with you and your devices. The server handles
encrypted pairing messages and issues per-device access and refresh tokens. A proof of
possession (DPoP) binds both tokens to the device’s signing key. The server stores hashes
of the access and refresh tokens.

The server can see the account ID, record IDs and collections, counts, versions and
positions, padded record and file sizes, when requests or changes happen, pairing activity,
and device network addresses. It can see the push handle when it forwards a notification.
Clip text, titles, tags, source paths and URLs, rich clip files, and the contents of snippets,
quicklinks, and settings are encrypted.

If the iOS build and server use a push relay, the relay receives Apple device tokens and
their environment from iOS. It stores the token, expiry and delivery counters behind a
random handle. It sees the sender's network address, handles, push type, sizes, and
timing. A wake carries no clip data. A clip sent to an iPhone carries an encrypted
preview that the server, relay, and Apple Push Notification service cannot read. The
notification extension on the recipient's device opens the preview. The relay stores
registrations and quota counters and does not queue or keep a history of clip pushes.
The server does not receive the Apple device token. See the
[sync protocol's metadata and threat summary](docs/SYNC-PROTOCOL.md#3-threats) and
[push details](docs/SYNC-PROTOCOL.md#8-push-for-iphone-and-ipad).

Webhook and agent text reaches your server's inbox already sealed by the sender. The server
stores that seal and never sees the text. Email is the one case the server sees text: mail you
forward is read only as it arrives. The server takes the sender, subject, text and attachments,
seals them to your account’s inbox key at once, and keeps no plain copy. Shared snippet libraries
are encrypted under a library key that only members hold. The server stores member account IDs
and the encrypted snippets. Changing your account key removes the old account from shared
libraries and closes the libraries it owns. The remaining members can read a closed library
for 30 days, after which the server deletes it. The new account needs a fresh invitation to join
an existing library.

Yank on the web runs as a separate, independently published static client on its own dedicated
hostname. Your sync server is API-only and never serves browser code or HTML share pages. The
browser stores the sync server address you confirm (and any OpenID Connect provider you pin for
that server) in `localStorage`. It keeps the sign-in grant, including its access and refresh
tokens, and a device key with a non-extractable private key in IndexedDB. IndexedDB also holds
encrypted checkpoints for shared libraries. The unwrapped account seed stays solely in tab memory
for the life of the tab. After reloading, unlock the account again with a passkey or an approved
pairing code. Links never silently switch your saved server. On startup, the web client attempts
to delete any legacy `yank-web-vault` IndexedDB database without migration. You never enter your
recovery key in the browser. (If a browser profile previously visited an older combined sync-server
origin, clear site data for that origin in browser settings.) Share links carry
the sync server address, share identifier and decryption key inside the URL fragment so neither the
client host nor the sync server sees the key. When you register a passkey, your browser pins the
WebAuthn RP ID to the web client’s own hostname, rejects sync servers covered by that hostname, uses
the WebAuthn PRF extension to derive a wrapping key locally, and encrypts the account seed with
AES-256-GCM before sending the wrapped seed, the PRF salt and the passkey public key to your
server. The server never sees the PRF output or the account seed. Revoking a passkey deletes its
wrapped seed. Changing the account key deletes the old account’s passkeys and their wrapped seeds.
To use a passkey again, pair the browser with the new account and register a passkey there.
Authenticators without PRF can still verify sign-in and then ask for a pairing code to unlock
keys. If you configure optional OpenID Connect on your server, the web client asks you to confirm
and pin the provider’s issuer and endpoint hosts on first use, completes a public-client PKCE
sign-in with a server-issued one-time nonce, verifies the ID token’s signature and claims locally,
and exchanges that ID token once for a short-lived, session-bound grant sent in `Yank-OIDC` without
server-side cookies. The server refuses replayed ID tokens. Inbox posts, email intake and public
share-link API calls are exempt from the gate. Native apps cannot sign in through OIDC yet, so a
server that also gates native apps (`oidcGateApps`) refuses them.

## Keyboard and share extensions

The iOS keyboard extension does not request Full Access. It has read-only access to a bounded
view of recent text clips in Yank's private App Group and can insert the clip you select into
the app you are using. It does not have network access.

The share extension receives only the text, link, or image you choose through the system
share sheet and hands it to the Yank app through private local App Group storage.

## On-device intelligence and OCR

Optional Apple Intelligence features use Apple's Foundation Models on the device for tag
suggestions, Smart Paste, and natural-language search. Image text recognition uses Apple
Vision on the device.

AI-generated tags are ordinary clip metadata and sync with the related clip when sync is on.

Mac launcher AI commands are off by default. **On this Mac** uses Apple's on-device model.
With **Your own service**, running a command sends your question or the selected text or
clip you chose to rewrite, together with the model name and the command's instructions.
Yank sends this request to the configured base address with `/chat/completions` appended.
A remote service requires HTTPS. A loopback service can use HTTP. Yank keeps the API key
in the Mac's Keychain and sends it as a bearer credential when you run a request to that
address. Yank does not sync the key or send AI requests through the sync server or relay.

Before a request leaves the Mac for your own service, **Hide secrets** (on by default)
replaces keys, tokens, passwords, email addresses, phone numbers, IBANs and card numbers with
placeholders and restores them in the answer on the Mac. Clips kept on this Mac and clips
from excluded apps are never sent. **Ask about the screen** captures only the front window
when you ask. With Hide secrets on, it sends the window's recognized text with secrets
hidden; with Hide secrets off, it sends the picture. Token counts are requested from the
service only for text that was already sent.

**Ask your history** remembers clips and the text Yank worked on, such as translations and
grabbed text, unless you turn that off. Concealed copies, excluded apps and expiring clips are
never remembered. The index stays on each device; memory items sync encrypted like clips.

## Spotlight and system permissions

Spotlight indexing is opt-in and works the same way on macOS, iPhone, and iPad. When
enabled, a short excerpt of each text clip, its first non-empty line up to 100 characters, is
added to the device's system search index. The rest of the clip is not indexed. Turning the
setting off removes Yank's Spotlight index.

On macOS, Accessibility allows automatic paste and placement near the focused field. It also
lets Yank read window and menu information and text you select for the launcher. With
**Remember where clips come from** enabled, Yank can read the source window's document
location during capture. The optional **Launcher at the text caret** watches keyboard
events to recognize its trigger and keeps the active query in memory. It does not save
a record of your typing and skips secure fields and excluded apps.

The launcher reads browser bookmark titles and addresses from local files. For Firefox
and Zen it queries a temporary private copy of each bookmark database and its write-ahead
log when present, then removes that copy. Safari bookmarks require Full Disk Access. This
system grant is broad. The launcher uses it to read Safari's bookmarks file. For open
tabs, Yank uses Automation to read titles and addresses and switch tabs in supported
scripted browsers. It uses Accessibility to read tab titles and switch tabs in Firefox
and Zen.

The Apple Shortcuts integration reads shortcut names and runs the one you choose. The
user scripts integration runs the script you select from Yank's Application Scripts
folder. With Calendar access, the launcher reads upcoming events and looks for a meeting
link. With Reminders access, it saves the title and any due date you type to the default
list. These integrations do not add browser, shortcut, script, calendar, or reminder
data to Yank sync.

## Network access

The macOS app contacts Yank's public GitHub release resources to check for and download
updates. Standard request information, such as an IP address, may be processed by GitHub
under its own privacy terms. Yank does not attach clipboard content to update requests.

Yank does not operate a service that receives your launcher AI requests.

On macOS, the optional local MCP server under **Settings → Commands → Connected agents** is off by default and listens only on `127.0.0.1`. It rejects requests with non-loopback `Host` or `Origin` headers and requires a per-agent bearer token whose SHA-256 hash is stored in the Mac Keychain. Connected agents never receive concealed, expiring, excluded-app, or local-only clips, and actions other than on-device translation require your approval in the launcher before running.

## Your controls

You can:

- pause clipboard capture or exclude selected Mac apps under **Settings → History**;
- choose automatic foreground capture or explicit-only capture on iPhone and iPad;
- keep sync, Spotlight indexing, and background tag suggestions off;
- delete clips in the history window on Mac, or clear history in iOS Settings;
- choose whether iPhone and iPad device backups include your clip history (off by default);
- disable the keyboard or share extension in system settings; and
- clear history before uninstalling when you want local clip records removed.

When sync is enabled, clip deletions are sent to other devices on the same route and
account. Removing the app alone may leave local support files and does not erase server
or iCloud records. You can manage iCloud app data through your Apple Account settings.
If you run a sync server, its backups may retain encrypted records.

On iPhone and iPad, Yank asks the system to leave your clip history, deletion log,
attachments, keyboard copy and share inbox out of device backups unless you turn on Include
History in Device Backups in Settings. iOS treats this as a request, not a guarantee. Yank's
preferences and sync bookkeeping are always part of a device backup. The setting stays on the
device and is not synced. After a restore from a backup that left history out, a device with
iCloud sync on gets recent clips back through sync, up to your history limit; with sync off, it
starts without history.

## Security and contact

By default, Yank skips pasteboard entries that source apps mark as
concealed, transient or auto-generated, including the older markers used by 1Password and
some text expanders, and supports capture exclusions. The optional Mac setting to forget
one-time codes and passwords holds concealed and 1Password-marked copies in memory until
they expire. It also applies to standalone 4–8 digit codes copied from Messages, Mail or
Passwords, excluding four-digit years from 1900 through 2099. Transient and auto-generated
entries are still skipped. Smart Paste can create a temporary PNG when pasting an image
into Terminal. Yank removes it when the private clip expires or is deleted, or when Yank
quits. Choosing Keep or swiping right to pin saves the clip in normal history, where the
usual retention and sync settings apply.
On the Mac, capture exclusions also cover the last half second, so a very fast switch
away from or into an excluded app skips the copy. iOS
cannot see which app wrote the clipboard, so it honours the markers but cannot exclude by
app. These safeguards reduce accidental capture but cannot classify every piece of
sensitive content, and a device still running an earlier version may capture such copies
and sync them, so review clipboard history before sharing a device or backup.

For security vulnerabilities, use the private reporting instructions in
[`SECURITY.md`](SECURITY.md). For general privacy questions or product support, follow the
contact instructions in [`SUPPORT.md`](SUPPORT.md) without including private clipboard
content in a public issue.

Material changes to this policy will be published in this repository with a revised
effective date.
