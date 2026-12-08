# Yank: save from the browser

Saves the page you are on, a link or the selected text to your Yank, sealed in the browser so only your devices can read it. It holds one thing: the send key from Devices, under Save from the browser.

Load it unpacked: Chrome 133 or newer, `chrome://extensions`, turn on Developer mode, Load unpacked, pick this folder. Firefox 129 or newer, `about:debugging`, This Firefox, Load Temporary Add-on, pick `manifest.json`.

There is no build step and no dependency. `seal.js` is a copy of the sending half of the web client's sealing code in `web/src/app/crypto/`, and names the files it follows.
