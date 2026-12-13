# Yank launcher for Mac

Press **⌥Space** or choose **Open Yank** from the menu bar. Change the shortcut
under **Settings → General → Yank key**. The same panel finds clips and runs commands.
For downloads, visit [Yank by Istanoz](https://istanoz.com/open-source/yank/).

## Search and commands

With an empty search, Yank shows recent suggestions, pinned items, commands, and installed apps.
Open Shelf to get back to dropped items, press the launcher shortcut twice to act on selected text, and use **Settings → History** to control how long private clips stay available.

Start in **All** to open an app or a Spotlight-indexed file, or to find a command by name.
Yank searches installed apps in standard Applications folders and includes Finder. File
search starts with two characters and matches filenames. App and file results can offer
**Show in Finder** and **Copy Path**.

Use **Clips** to search clipboard history, **Snippets** for reusable text, and **Quicklinks**
for saved addresses. Return pastes a clip or snippet into the previous app and opens a
regular quicklink. A quicklink containing `{query}` asks what to search for first. If an
**All** search has no match, Yank can offer your query quicklinks as web searches.

| Type in All | What Return does |
| --- | --- |
| `menu` followed by a space and optional words | Runs the selected enabled menu item in the app you were using. With only `menu` selected, Return starts the menu search. Requires Accessibility. |
| `define word` | Copies the definition from the Mac's dictionary. **⌘Y** shows the full definition. With only `define` selected, Return lets you enter a word. |
| `emoji` or `:` followed by optional search words | Pastes the selected emoji. Use **⌘K** for **Copy**. |
| `timer 1h 5m 30s Tea` | Starts the timer. Use one or more durations in hours (`h`), minutes (`m`), or seconds (`s`), followed by an optional label. |
| `timer` | Cancels the selected running timer. Timers end when Yank quits. Allow notifications to see an alert when a timer finishes. |
| `meeting`, `next meeting`, or `calendar` | Joins a meeting if Yank finds a meeting link, or opens the event in Calendar. On first use, choose **Allow Calendar access**. |
| `remind title` | Adds a reminder to your default list. Include a date or time if you want Yank to try to set a due date. |
| `ask question` | Sends the question to the AI provider selected in **Settings → Commands → AI and writing**. When the answer is ready, Return pastes it and **Copy** in the actions list copies it. |
| `tr text` or `translate text` | Translates on your Mac using the language in **Settings → Commands → Built-in commands → Translation language**. Return pastes the result and **⌘↵** copies it. Requires macOS 15 or later. |
| `uuid` or `uuid 3` | Copies one UUID or the requested number, up to 100. |
| `base64 text` or `base64d value` | Copies Base64-encoded text or the decoded UTF-8 text. |
| `url text` or `urld value` | Copies URL-encoded or URL-decoded text. |
| `md5 text`, `sha1 text`, or `sha256 text` | Copies the corresponding hash. |
| `now` | Copies the current Unix time in seconds. |
| A 10- or 13-digit Unix timestamp, such as `1700000000` | Copies the ISO date and time. The result row shows it in local time. |
| An ISO date or timestamp, such as `2026-11-27` or `2026-11-27T09:30:00Z` | Copies the Unix time in seconds. |
| `lorem 3` | Copies the requested number of sample paragraphs, from 1 to 100. |
| A colour in hex, RGB, or HSL, such as `#ff6600`, `rgb(255, 102, 0)`, or `hsl(24, 100%, 50%)` | Copies the selected colour format. |
| `jwt token` | Copies the decoded header and payload as JSON. Yank does not verify the signature. |
| An expression such as `(12 + 8) / 2` | Copies the calculation. After `+` or `-`, a percentage is taken of the number before it, so `200 - 10%` is 180. |
| A conversion such as `10 km in mi` or `72 f to c` | Copies the converted value. |

Use **Ask your history**, or type `?` when AI is off, to search clipboard history on this Mac and open the clips Yank found.

You can also search by these command names.

| Command | What Return does |
| --- | --- |
| **Clipboard history**, **Settings** | Opens clipboard history or Settings. |
| **Paste Stack** | Pastes the first clip you queued with **Add to Paste Stack**. Use your Paste Sequence shortcut for the rest. |
| **Quit** followed by an app name | Quits the selected app. **Force Quit** is available in its actions and requires a second Return. |
| **Switch to** followed by a window title | Switches to the selected window. Requires Accessibility. |
| **Left half**, **Right half**, **Top half**, **Bottom half**, **Top left**, **Top right**, **Bottom left**, **Bottom right**, **Maximize**, **Center**, **Next display** | Moves or resizes the front window of the app you were using. Requires Accessibility. |
| **Grab text** | Drag around text on the screen under the pointer to copy it into Clipboard History. Escape cancels. Allow Screen Recording when macOS asks. |
| **Pick colour** | Opens the macOS eyedropper. The picked hex colour is copied and saved in Clipboard History. Use **⌘K** for RGB, HSL, SwiftUI or CSS formats on the command or a saved colour. |
| **Translate** | Translates the selected text in the previous app. On a clip, choose **⌘K › Translate**. The target defaults to your system language, and macOS prompts for missing language packs. Reading the previous app’s selection requires Accessibility. |
| **Fix**, **Change tone…**, **Draft replies** | Fixes spelling and grammar in place with Undo, rewrites the selection in a chosen tone, or drafts three replies in your voice from recent message clips; also available in selection mode, and translating to Dutch or languages marked under **Settings → Commands › I’m learning** underlines words above B1 with meanings on hover or arrow keys. |
| **Keep awake for 1 hour**, **Keep awake for 3 hours**, **Keep awake until turned off** | Keeps the display awake and shows the time remaining beside the menu bar icon. Choose **Allow sleep** in Yank or the menu bar menu to end it early. |
| **Sleep**, **Sleep Displays**, **Mute**, **Unmute**, **Volume Up**, **Volume Down**, **Eject All Disks** | Runs the selected system command. Audio support depends on your output device. |
| **Restart**, **Shut Down**, **Log Out**, **Empty Trash** | Asks for a second Return to confirm. macOS may ask for Automation access for Finder or System Events. |

The four tools are on by default under **Settings → Commands**. To assign a key that runs a command from the launcher, select the command and choose **⌘K → Set shortcut…**.

## Do things

Type a request of three or more words starting with a verb, or start with `Do:`.
Press **Tab** on the **Do** row to add the prefix. Press **Return** on the row
to see the plan. Choose an AI
provider in **Settings → Commands → AI and writing**. **On this Mac** requires Apple Intelligence
on macOS 26 or later. **Your own service** sends the request to the configured
provider. Use `{clipboard}` to include your latest saved text clip if it can be
sent off this Mac.

Review each step and choose **Run**. Steps marked **Needs OK** require
**Allow and run**. The card shows which files, folders, apps or earlier results
each step uses. Yank can open apps, search and move files, move files to Trash,
copy text, read text from images, add reminders, translate, run Shortcuts and
search the web.

File operations stay inside your home folder. Yank accepts up to 20 steps and
200 files per step. A failed step stops the plan. Choose **Undo what ran** to
reverse the changes already made, or **Undo** in the completion notice after
a successful run. Undo covers changes Yank made directly. A Shortcut runs with
its own permissions and controls its own changes.
Search in a chosen folder reads that folder directly, and **Custom commands** in **Settings → Commands** can make, review, and run a tool.

## Local MCP server

Turn on **Let AI agents on this Mac use Yank** under **Settings → Commands → Connected agents** to let local agents use Yank over HTTP on `127.0.0.1` (default port `47811`, or the next free port shown in Settings). It is off by default.

Choose **Connect an agent…** to name an agent and generate a one-time bearer token, with a copyable Claude Code command and JSON config. Yank stores only a SHA-256 hash of each token in Keychain and lets you remove any agent at any time.

Connected agents can search and read eligible text clips, place text on the clipboard, list snippets, and run Yank actions. Concealed, expiring, excluded-app, and local-only clips are never returned. Actions other than on-device translation open an approval card in the launcher for up to 120 seconds before running.

## Floating note

| Type | Return |
| --- | --- |
| `note` | Shows or hides the note. It floats above other windows and remembers its place and size. Escape hides it. |
| `note buy milk` | Adds the text as a new line and shows the note. |

The note is plain text, with the first line set in medium weight. It is saved in a private file on this Mac. It is never synced, and copies from it stay out of clipboard history.

## Keys and layouts

| Key | Action |
| --- | --- |
| **↑** or **↓** | Moves through results or the open action list. |
| **←** or **→** | Moves across tiles when the search caret is at the corresponding end of the field, or directly through emoji tiles. |
| **Return** | Runs the selected result's main action or the selected action in its action list. |
| **⌘1**–**⌘9** | Runs the numbered result when its shortcut is shown. Use the search scope picker for **All**, **Clips**, **Snippets**, or **Quicklinks**. |
| **⌘K** | Shows actions for the selected result. |
| **⌘Return**, **⌘C**, **⌥⌘C** | Runs **Show in Finder**, **Copy**, or **Copy Path**, respectively, when the action list is open and the action is available. |
| **Tab** | Starts a query for the selected quicklink if its address contains `{query}`. Return also starts the query. Press Return again with a query to open the resulting address. |
| **Delete** at the start of a quicklink query | Leaves the query. |
| **⌘N** | Starts a new quicklink in **Quicklinks** or a new snippet in the other views. |
| **⌘E**, **⌘Delete** | Edits or deletes the selected snippet or quicklink. |
| **⌘Z** | Undoes a recent launcher deletion while Undo is shown. |
| **⌘Y** | Peeks at supported clips and snippets or expands a definition. |
| **⌘Return** in the editor | Saves. **Tab** and **⇧Tab** move between fields. |
| **Escape** | Cancels a confirmation, closes actions, cancels editing, or leaves the AI result, quicklink query, or current view. In **All**, it closes the launcher. |

Use **Settings → General → Yank key** to change the shortcut for both clipboard history and commands.

## Clip actions, aliases, and snippets

Open a clip's actions with **⌘K**. Use **Open Source** if Yank saved the location.
Yank opens saved pages and documents and reveals
executable files in Finder. **Save as Snippet** keeps the clip's text for reuse. Eligible clips
and snippets offer paste actions for letter case, trimming, one line, URL encoding or
decoding, and JSON. Clips with formatting can also offer **Paste as Plain Text**.

Choose **Set alias…** in the action list of a supported result. Use one word and choose an
alias that no other available command uses. Type it to find that result directly. Clearing
the alias removes it. Aliases stay on this Mac. A snippet has its own **Keyword** field.

| Snippet placeholder | What it inserts |
| --- | --- |
| `{date}` | Today's date in your local short format. |
| `{time}` | The current time in your local short format. |
| `{date:FORMAT}` | The current date or time with the format you supply, such as `{date:yyyy-MM-dd}`. |
| `{clipboard}` | The newest saved text clip. If there is no text clip, the placeholder adds nothing. If Yank finds a text clip it cannot read, the paste or copy stops. |
| `{cursor}` | Marks the caret position after a paste. Only the first marker sets the position. |
| `{{` and `}}` | Insert literal opening and closing braces. |

## Launcher at the text caret

Save a text snippet and choose **Turn on** or **Allow** when Yank offers to paste it in other apps.
It is off by default and requires Accessibility. Type `;` at the start of a word in a
supported text field. Try a snippet keyword, words from a text clip, `;today`, `;tomorrow`,
`;yesterday`, `;date`, a weekday, `;now`, `;time`, or a calculation such as `;2+2`.
Date and weekday prefixes need at least three letters.

The list shows up to three results. Use **↑** and **↓** to select, and **Return** or **Tab**
to replace what you typed. **→** opens or closes actions. Choose **Copy** to copy the result
and leave the typed text in place. **Escape** closes actions or dismisses the list. In ordinary text, a query can be up to 256 characters long. Some characters, such as
emoji, count more than once. The list closes after three seconds without input.
Yank skips secure fields, pauses while Secure Input is active, and skips excluded apps.
It also skips fields where it cannot verify the caret and typed text. The list omits clips
from excluded apps and hides clips with an unknown source when exclusions exist. Other
launcher commands need the main window.

## Optional integrations

Find integration switches under **Settings → Commands → Search sources**.
Apple Shortcuts and browser tabs can ask for Automation access when you open the launcher
with the switch on. Calendar and Reminders ask when you choose the relevant result.

| Switch | What to do | Permission |
| --- | --- | --- |
| **Apple Shortcuts** | Search by shortcut name and press Return to run it. | Automation for Shortcuts Events. |
| **Scripts** | Choose **Open Folder**. Add an AppleScript or a Unix script that macOS can run, then search by file name and press Return. Yank skips symbolic links. | Yank uses the system's Application Scripts folder. |
| **Browser bookmarks** | Search a saved title or address. Return opens it in its browser. Yank reads Safari, Firefox, Zen, and supported Chromium-based browser bookmark files. | Safari needs Full Disk Access. Choose **Allow Full Disk Access for Safari bookmarks** to open System Settings. |
| **Browser tabs** | Search tabs in running browsers and press Return to switch. Firefox and Zen results use tab titles. | Automation for Safari and supported Chromium-based browsers. Accessibility for Firefox and Zen. |
| **Calendar** | Type `meeting` to see upcoming events. | Full Calendar access. |
| **Reminders** | Type `remind` followed by a title. | Full Reminders access. |

The Chromium-based browsers Yank looks for are Chrome, Chromium, Edge, Brave, Arc, Vivaldi,
Opera, and Helium. For bookmarks, Yank looks for the Default profile and Profile 1 through
Profile 9. Switching tabs requires a browser version that exposes the controls Yank uses.
The full set of browser integrations has yet to be verified on real Macs.

In **Settings → Commands → AI and writing**, choose **Off** (the default), **On this Mac**, or **Your own service**.
Choose **Fix** or **Change tone…** to set up an AI provider the first time you use a writing command.
The Mac model needs Apple Intelligence enabled and ready on a supported Mac with macOS 26 or
later. For your own service, enter the **Base address** and **Model name** for a Chat
Completions API. For a remote address, use HTTPS and enter an **API key**. A local loopback
address can use HTTP with no key.
The key is kept in the Keychain on this Mac. **Remove Saved API Keys** deletes every key Yank has saved.

With an AI provider enabled, select text in another app before opening the launcher to see
**Selected text**, or choose a rewrite action from an eligible clip's actions. The actions
are **Fix Spelling and Grammar**, **Rewrite Shorter**, **Summarise**, and
**Translate to English**. Yank needs Accessibility to read selected text and respects your
app exclusions. See the [Privacy Policy](../PRIVACY.md#on-device-intelligence-and-ocr) for
what the selected provider receives.
