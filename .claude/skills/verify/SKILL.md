---
name: verify
description: Walk through Yank settings and device pairing by hand.
---

Use a separate app profile and a fresh server. Keep real clipboard history and sign-in links out of captures.

- Compare the app icon, header and menu bar mark with the [design system](../../../docs/DESIGN-SYSTEM.md). Check both appearances and move through the controls with the keyboard.
- In General and History, check shortcut recording, history retention and the privacy controls. Search for an option in a collapsed group. Open it and return to the unfiltered page.
- In Devices, go back from the connection sheet, return and switch networks. Check keyboard focus, disabled buttons and long server names in light and dark appearance.
- Start a private server, approve it in the provider's browser, then use its invitation on a new device. Cancel sign-in once and retry. A different account should not find the server.
- Pair another device. Check the matching numbers and approve. Copy a short piece of text and an image in each direction. Restart both apps and the server, then repeat. Check the recovery flow on a fresh device.
- Paste a Tailscale invite, a NetBird invite on a custom domain and a public link in the same sheet. Check that the network follows the link. Stop the private connection and confirm a subsequent sync reconnects. Leave Apple sign-in open until it times out and retry.
- With a fresh Worker, choose Cloudflare, leave the link blank and sign in with one account. Check that only one sign-in is needed and that no invitation is shown. With a separate fresh Worker, verify the manual Direct fallback.
- For the Worker, restart the local runtime and check that an unused invite still works, a redeemed invite cannot start a second account, and edits arrive during an idle wait.
- Disconnect and verify that the local history remains usable. Verify Direct and iCloud separately on supported platforms.
