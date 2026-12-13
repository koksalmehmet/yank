# Save to Yank from the browser

[Yank by Istanoz](https://istanoz.com/open-source/yank/) · [Design system](../docs/DESIGN-SYSTEM.md)

The preview extension saves a page, link or selection to Yank. It encrypts each item in the browser so only your devices can read it. Get the send key from **Devices → Save from the browser**.

Load it unpacked: Chrome 133 or newer, `chrome://extensions`, turn on Developer mode, Load unpacked, pick this folder. Firefox 140 or newer, `about:debugging`, This Firefox, Load Temporary Add-on, pick `manifest.json`.

There is no build step and no dependency. `seal.js` is a copy of the sending half of the web client's sealing code in `web/src/app/crypto/`, and names the files it follows.
