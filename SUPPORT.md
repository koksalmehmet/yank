# Yank Support

Yank support is provided through this public GitHub repository.

## Get help

Before reporting a problem, install the latest available version and search the
[existing issues](https://github.com/koksalmehmet/yank/issues) for a matching report.

Ask questions about using Yank in
[Q&A discussions](https://github.com/koksalmehmet/yank/discussions/categories/q-a).
To report a bug, open a [new GitHub issue](https://github.com/koksalmehmet/yank/issues/new).
Include:

- which platform you are using (macOS, iPhone, iPad, Windows, Android, Linux, or the web client);
- the Yank version and operating-system version, or your browser name, version, and web client host or release tag when using the web client;
- which sync route you use, if the problem is about sync;
- what you expected to happen and what happened instead; and
- concise steps that reproduce the problem.

Do not include clipboard contents, screenshots containing private information, account
details, pairing codes, recovery keys, enrolment tokens, or other sensitive data in a public issue or discussion.

## Mac help

- **Open settings:** Choose **Settings** in the Yank menu bar menu, use the gear in
  Clipboard History, or reopen Yank from Finder when the menu bar icon is hidden.
- **Find a setting:** Press **⌘F** in the Yank home. **Tools** includes shortcuts and
  capture settings. **Assistant** holds the AI provider and **Access** shows permissions.
- **Manage sync:** Open **Devices** to choose a route, add a device, or see clips waiting to sync.
- **Find the version or check for updates:** Open **Yank** in the home.

## iPhone and iPad help

- **Save clipboard content:** Run Yank's **Save Clipboard** action from Shortcuts, or share
  selected text, a link, or an image to **Save to Yank**. iOS does not allow Yank to monitor
  the clipboard automatically in the background.
- **Enable the keyboard:** Open **Settings > General > Keyboard > Keyboards > Add New
  Keyboard**, then select **Yank Keyboard**. Full Access is not required and should remain
  disabled.
- **Use shared content:** Open Yank after using the share extension so the app can import the
  item into history.
- **Use iCloud sync:** Enable iCloud Sync in Yank on devices signed in to the same Apple
  Account. Sync is optional and off by default.
- **Use your own server:** Choose **Your server** in Sync settings. See the
  [server guide](server/README.md) for setup and pairing.

## Web client help

- **Check server and origin settings:** The web client runs on its own hostname separate from
  `yank-sync`, and the server must allow the web client's origin in `YANK_SYNC_WEB_ORIGINS`. See
  [Web client hosting](server/README.md#web-client-hosting) in the server guide.
- **Check sign-in, passkeys, and headers:** Passkeys require HTTPS (or loopback HTTP) and belong
  to the web client's exact hostname, and reloading clears the in-memory session. Verify hosted
  files and security headers with the steps in
  [Release trust and verification](web/README.md#release-trust-and-verification).

## Privacy and security

Read the [Privacy Policy](PRIVACY.md) for information about local storage, both sync routes,
extensions, AI, permissions, and deletion controls.

Security vulnerabilities must not be posted in a public issue. Follow the private reporting
instructions in the [Security Policy](SECURITY.md) instead.
