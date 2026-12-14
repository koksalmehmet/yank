# Yank Support

[Yank by Istanoz](https://istanoz.com/open-source/yank/) is available for
[Mac](https://github.com/koksalmehmet/yank/releases/latest) and
[iPhone and iPad](https://apps.apple.com/app/id6791990020).
The steps below describe the preview. For the released apps, see
[stable support](https://github.com/koksalmehmet/yank/blob/main/SUPPORT.md).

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

- Choose **Settings** from Yank’s menu or reopen Yank from Finder.
- Press **⌘F** to find a setting. Look in **General** for the Yank key and Mac permissions,
  **History** for capture and retention, and **Commands** for search sources and AI.
- To stop saving web addresses and file paths, open **History → Clipboard options** and
  turn off **Remember where clips come from**. Confirm to remove saved locations from this Mac.
- When **Ask your history** is on, choose **History → Forget…** to exclude items from
  answers. Your clips stay in history. Use **Clear history…** to remove clips.
- Open **Devices → Add device** to choose **iCloud** or **Your Yank server**.
  Both work with a Mac, iPhone or iPad.
- With Settings open, use the **Yank** menu for **About Yank** and **Check for Updates…**.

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
- **Use your own server:** Open **Settings → Devices → Add device**. Scan the code or choose **Paste link**. See the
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
