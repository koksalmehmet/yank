# Yank application data in server sync

This describes the application collections carried inside the encrypted record envelope in
[the sync protocol](SYNC-PROTOCOL.md). The envelope is
`{"v":1,"item":{…},"files":{…}}`. The item has no separate version key.
Date values are signed JSON integers in milliseconds since 1970 UTC. Writers round to the nearest
millisecond, with ties away from zero. A reader treats an integer below 100000000000 as a time in seconds, so
that a writer that stored seconds is read correctly. All field names are case sensitive. Optional keys may be
omitted or null. An empty string, false and zero are values. A length given in characters counts Unicode scalar
values (code points), not bytes, UTF-16 units or grapheme clusters; a length given in UTF-8 bytes says so.

Clips, snippets and quicklinks use their existing UUID as the record ID. Use the 16 bytes in
canonical UUID text order, for example `00112233-4455-6677-8899-aabbccddeeff` becomes
`00 11 22 33 44 55 66 77 88 99 aa bb cc dd ee ff`. The settings ID is 16 zero bytes.
The ID is carried by the enclosing record and does not appear inside these items.

Ignore unfamiliar item keys when interpreting values. When writing a merged result, carry unknown
keys from a retained remote item or retained nested object, including unknown keys alongside a
field's value and clock. A tombstone discards the former live content and its nested fields.

## Clips

The item has one of these shapes.

- `{"deletedAt":milliseconds}` is a deletion. Keep it indefinitely. It names no files.
- `{"clip":{…}}` holds the live fields listed below.

| Key inside `clip` | JSON type | Change time |
| --- | --- | --- |
| `type` | String, `text` or `image` | `modifiedAt` |
| `timestamp` | Integer | Capture or most recent reuse time |
| `modifiedAt` | Integer | Last whole-clip write or derived merge stamp |
| `sourceApp` | Optional string | `modifiedAt` |
| `textContent` | Optional string, inline text or preview | `modifiedAt` |
| `hasTextFile` | Boolean | `modifiedAt` |
| `hasImageFile` | Boolean | `modifiedAt` |
| `hasRichFile` | Boolean | `modifiedAt` |
| `hasRichContent` | Boolean, whether rich representations existed at capture | `modifiedAt` |
| `isPinned` | Boolean | `annotationClocks.pinnedAt` |
| `isBookmarked` | Boolean | `annotationClocks.bookmarkedAt` |
| `tags` | Array of strings | `annotationClocks.tagsAt` |
| `annotationClocks` | Optional object with integer keys `pinnedAt`, `bookmarkedAt`, `tagsAt` | Each key is its field's clock. Use `modifiedAt` for all three when absent. |
| `ocrText` | Optional string | `modifiedAt` |
| `isTruncated` | Boolean | `modifiedAt` |
| `originalSizeBytes` | Optional integer | `modifiedAt` |
| `searchIndex` | Optional string | `modifiedAt` |
| `aiTags` | Array of strings | `aiEnrichedAt` |
| `aiTitle` | Optional string | `aiEnrichedAt` |
| `aiEnrichedAt` | Optional integer | When enrichment ran |
| `deviceOrigin` | String, installation identifier or empty when unknown | `modifiedAt` |
| `deviceName` | Optional string, the name of the device that copied it, at most 64 UTF-8 bytes | `modifiedAt` |
| `source` | Optional object with optional string `address` and integer `changedAt` | `source.changedAt` |

A source address is a full HTTP or HTTPS URL or an absolute local file path, at most 2,048 characters.
Use forward slashes on the wire. A Windows drive path such as `C:\Users\Name\notes.txt`
is represented as `/C:/Users/Name/notes.txt`.
A source object with an absent or null `address` clears the recorded location at `changedAt`.
An absent `source` has no opinion. On equal clocks, a clear wins, then the larger UTF-8 address
wins. The source has separate local persistence from clipboard history.
A device that does not save sources keeps the incumbent source when it writes an edit to that clip.

| File name in `files` | Present when | Unsealed bytes | Maximum |
| --- | --- | --- | --- |
| `text` | `hasTextFile` is true on a text clip | UTF-8 text | 16 MiB |
| `image` | `hasImageFile` is true on an image clip | PNG image | 32 MiB |
| `rich` | `hasRichFile` is true and `hasRichContent` is true | Apple property list with a `representations` array. Each entry has `uti` (string) and `data` (byte data). | 16 MiB |

Rich representation identifiers are `public.rtf`, `public.rtfd`, `com.apple.flat-rtfd`,
`public.html` and `com.adobe.pdf`. Local blob filenames are assigned by the receiving client.
A version awaiting a verified file can still lose to a local deletion. If the winner still needs
the missing file, retry that record and continue with other records in the page.

Use Yank's shared clipboard merge. Resolve same-ID copies together, including deletion versus
reuse or later protection. Compare arriving clips with known local clips once per fetched page
for cross-device duplicate collapse. A clip kept on one device and a blank text record with no
file or OCR are excluded from upload.

## Snippets and quicklinks

Each field object has `value` and integer `changedAt`. A clear snippet keyword may omit `value`
or use null. These collections have no named files.

| Key | Snippet value | Quicklink value | Change time |
| --- | --- | --- | --- |
| `createdAt` | Integer | Integer | Creation time, oldest wins |
| `name` | String | String | `name.changedAt` |
| `keyword` | Optional string | Optional string | `keyword.changedAt` |
| `group` | Optional string, a group name of Saved | Optional string | `group.changedAt` |
| `text` | String | Omitted | `text.changedAt` |
| `address` | Omitted | String, may contain `{query}` | `address.changedAt` |
| `deleted` | Boolean | Boolean | `deleted.changedAt` |
| `openedAt` | Optional integer | Optional integer | `openedAt.changedAt` |
| `dismissedAt` | Optional integer | Optional integer | `dismissedAt.changedAt` |

The deletion field chooses a generation. Delete wins an equal-clock tie with a live copy.
Merge the other fields separately only within the same generation. Equal clocks use the larger
UTF-8 string, with an absent keyword sorted before a string. Deleted records retain the clocks,
with empty strings and an absent keyword. Keep both records when two snippets claim the same
keyword. Command ownership uses the later keyword clock, then the smaller UUID on a tie.

Saved shows snippets as text items and quicklinks as link items, with one name, keyword and group each.
A snippet and a quicklink may not claim the same keyword: command ownership uses the later keyword
clock across both collections, then the smaller UUID. A client that predates Saved ignores `group` and
the quicklink `keyword` and writes neither, and a writer that knows them keeps the incumbent value
when it merges such a record. Saved never sends a pin, a bookmark or a tag: a migrated clip becomes a
snippet or a quicklink with the same UUID, so the clip and the item are one record on each device
that migrates.

## Settings

There is one record and there are no named files.

| Key | JSON type | Change time |
| --- | --- | --- |
| `historyLimit` | Integer, currently 100, 500 or 1000 | `updatedAt` |
| `retentionMinutes` | Optional nonnegative integer, zero keeps clips indefinitely | `updatedAt` |
| `retentionDays` | Optional nonnegative integer, the minute window rounded up to whole days | `updatedAt` |
| `updatedAt` | Integer | Last time the user chose either setting |

"Keep clips for" is one choice: 1 week (10080 minutes), 1 month (43200), 3 months (129600), 1 year (525600) or
forever (0). A writer publishes it as `retentionMinutes` and `retentionDays`, and publishes
`historyLimit` as 1000, the largest value older readers know. A reader that knows the choice ignores
`historyLimit`. A reader that migrates an older record never shortens what it keeps: it chooses the
shortest choice that keeps at least the retention the record names.

Prefer minutes if their ceiling in days matches the days field. Otherwise use days converted to
minutes, or keep local retention when there is no usable value. A newer readable record replaces
local settings using its original stamp. A record with an unknown history limit still defends
the slot by its stamp, and the incumbent server record stands on ties. An unchosen default is
never published.

### Settings fields beyond retention

These are optional keys on the same settings record. Each is a field object with `value` and integer
`changedAt`, merged by itself: the larger `changedAt` wins, and an equal clock uses the larger UTF-8
string of the value written as JSON with sorted keys and no spaces. They do not use `updatedAt`, which stays the
stamp of the retention choice. A reader that does not know a key keeps it unchanged when it rewrites the
record, as every client already does; a reader ignores a value of the wrong type or outside its range
and keeps it for the next write. Releases up to 1.5.0 synced settings only through iCloud, whose record keeps
fields it does not know, so no released client drops these keys.

| Key | `value` | Notes |
| --- | --- | --- |
| `vocabulary` | Array of at most 500 objects `{"term", "soundsLike"}`. `term` is 1 to 64 characters. `soundsLike` is an optional array of at most 8 strings of 2 to 64 characters | Names and words the speech engine should prefer. `soundsLike` holds spellings the engine tends to write for it. |
| `replacements` | Array of at most 500 objects `{"from", "to"}`. `from` is 1 to 128 characters, `to` is 0 to 256 | Applied to dictated text, whole words, ignoring case in `from`, in list order. |
| `appStyles` | Array of at most 200 objects `{"platform", "app", "name", "style"}` | `platform` is a device platform name (above). `app` is 1 to 256 characters: a bundle id on macOS and iOS, a lowercase executable name on Windows, a desktop file id on Linux, a package name on Android. `name` is a label of at most 64 characters. `style` is `formal`, `casual`, `concise` or `verbatim`. A device uses only the entries of its own platform and keeps the others. |
| `autoClearSeconds` | Integer from 0 to 3600, 0 is off | Clear the system clipboard this long after any copy. |
| `cleanLinks` | Boolean | Copy links without tracking parameters (`docs/link-cleaning.json`). |
| `speechModel` | String of 1 to 64 characters from `a-z`, `0-9`, `.`, `_` and `-` | Model id from the client's model table. Absent means the device's own default. |
| `speechLanguage` | String, a BCP 47 tag or `auto` | |
| `digest` | Object `{"enabled", "minutes"}`. `minutes` is the time of day, 0 to 1439, in each device's own time zone | Absent means enabled at 480 (08:00). |

A writer that has never chosen the retention still publishes a valid record when it writes one of these keys:
`historyLimit` 1000, `updatedAt` 0 and no retention keys. Every reader treats `updatedAt` 0 as no opinion about
retention, so nothing is resized. "Let my phones type here" does not sync: each computer keeps its own switch.

## Saved items

The `saved` collection holds notes, pages, meetings, files and voice memos. Text and link items stay
in `snippets` and `quicklinks`. A record's ID is a random UUID in the
representation above. Old clients ignore a collection they do not know.

The item is `{"saved":{…}}` for a live item, where every field object has `value` and integer `changedAt` as
in snippets and quicklinks. Merge each field by itself within the same generation: the larger `changedAt`
wins, an equal clock uses the larger UTF-8 string of the value written as JSON with sorted keys and no spaces. Delete wins an equal-clock tie
with a live copy, and a deleted record keeps its clocks with empty values; a deleted record names no files. These keys appear on every kind.

| Key | JSON type | Change time |
| --- | --- | --- |
| `kind` | String, `note`, `page`, `meeting`, `file` or `voice`. Never changes. A reader that does not know a kind keeps the record untouched and shows nothing | None |
| `createdAt` | Integer | Creation time, oldest wins |
| `name` | Field, String | `name.changedAt` |
| `keyword` | Field, optional String | `keyword.changedAt` |
| `group` | Field, optional String | `group.changedAt` |
| `deleted` | Field, Boolean | `deleted.changedAt` |
| `openedAt` | Optional field, Integer | `openedAt.changedAt` |
| `dismissedAt` | Optional field, Integer | `dismissedAt.changedAt` |
| `deviceOrigin` | Optional string, installation identifier of the device that made it | None |
| `deviceName` | Optional string of at most 64 UTF-8 bytes | None |

A note, page or meeting keeps its name, keyword and group exactly as a snippet does, and the same keyword rules
apply across all three collections.

### Resurfacing

`openedAt` and `dismissedAt` record when the person opened or dismissed the item. The values are
timestamps in milliseconds as above. An absent field has no opinion. Clients merge these fields
independently and preserve them on writes from older clients. An opened or dismissed item stops
resurfacing on all devices.

Each device chooses up to three items for its daily card. An unopened, undismissed item is due one
day and one week after it was saved. It can also return as related when it shares a link host or at
least three title words with something copied that day. Clients make those decisions locally.

### Note

| Key | JSON type | Change time |
| --- | --- | --- |
| `text` | Field, String of at most 64 KiB of UTF-8 | `text.changedAt` |
| `renamed` | Field, Boolean, absent means false | `renamed.changedAt` |

While `renamed` is false, a writer that changes `text` sets `name` to the first non-empty line, cut to 80
characters, in the same write. Setting a name by hand sets `renamed` true.

### Page

| Key | JSON type | Change time |
| --- | --- | --- |
| `address` | Field, String, an http or https address of at most 2048 characters | `address.changedAt` |
| `title` | Field, String of at most 256 characters, may be empty | `title.changedAt` |
| `readIndex` | Field, Integer, the sentence where read-aloud stopped, 0 when unread | `readIndex.changedAt` |
| `hasText` | Field, Boolean | `hasText.changedAt` |

| File name in `files` | Present when | Unsealed bytes | Maximum |
| --- | --- | --- | --- |
| `text` | `hasText` is true | UTF-8 readable text | 2 MiB |

A page larger than 2 MiB of readable text keeps `hasText` false and its address only. The device that
saves a page fetches it; the other devices never do. A save of an address that already has a live page record updates
that record.

### Meeting

| Key | JSON type | Change time |
| --- | --- | --- |
| `startedAt` | Field, Integer | `startedAt.changedAt` |
| `endedAt` | Field, optional Integer | `endedAt.changedAt` |
| `speakers` | Field, array of at most 16 objects `{"id", "name"}`, ids like `S1` as the engine labels them | `speakers.changedAt` |
| `summary` | Field, String of at most 64 KiB | `summary.changedAt` |
| `decisions` | Field, array of at most 200 strings of at most 1024 characters | `decisions.changedAt` |
| `todos` | Field, array of at most 200 objects `{"id", "text", "done", "owner", "due"}`. `id` is a random string of 8 to 32 characters. `text` is at most 1024 characters. `owner` is an optional speaker name. `due` is an optional date: milliseconds since 1970 at 12:00 local time of the writing device on the day it is due | `todos.changedAt` |
| `hasTranscript` | Field, Boolean | `hasTranscript.changedAt` |
| `hasAudio` | Field, Boolean, absent means false | `hasAudio.changedAt` |

| File name in `files` | Present when | Unsealed bytes | Maximum |
| --- | --- | --- | --- |
| `transcript` | `hasTranscript` is true | UTF-8 JSON `{"segments":[{"speaker","start","end","text"}]}`, times in milliseconds from the start | 8 MiB |
| `content` | `hasAudio` is true | The recording, AAC in MP4 (`audio/mp4`) | The server's `maxFileBytes` |

The device that recorded the meeting uploads the recording as `content` and sets `hasAudio`. Removing the
recording clears `hasAudio` and drops the file in the same write. A device that cannot play the file offers it as a
download. The `name` is the meeting's title.

### File

A file clip (from the file shelf, a copied file or a share) and a Saved file are the same record. File clips are
not a clip type, because older Windows builds reject unknown clip types.

| Key | JSON type | Change time |
| --- | --- | --- |
| `fileName` | String of at most 255 characters, the original name | None |
| `type` | String, the MIME type, or `application/octet-stream` | None |
| `size` | Integer, bytes | None |
| `sha256` | String, 64 lowercase hex digits of the unsealed file | None |
| `kept` | Field, Boolean. True is a Saved file that stays. False is a file clip that "Keep clips for" deletes, except one whose `origin` is `shelf`, which stays until the person deletes it | `kept.changedAt` |
| `origin` | Optional string: `shelf`, `copy`, `share` or `save` | None |

| File name in `files` | Present when | Unsealed bytes | Maximum |
| --- | --- | --- | --- |
| `content` | Always | The file | The server's `maxFileBytes` |

`name` is the display name and starts as `fileName`. A file migrated from the file shelf has `kept` true and
`origin` `shelf`. Another record with the same `sha256` is the same file: a save of a file that already has a
live record changes nothing. A device that cannot hold the file (iCloud-only, or a full account) keeps the
record and shows it as not downloaded.

### Voice memo

| Key | JSON type | Change time |
| --- | --- | --- |
| `durationMs` | Nonnegative integer, the recording duration in milliseconds | None |
| `mime` | String, the audio MIME type as recorded, such as `audio/mp4` or `audio/webm` | None |
| `transcript` | Optional field, String | `transcript.changedAt` |

| File name in `files` | Present when | Unsealed bytes | Maximum |
| --- | --- | --- | --- |
| `content` | Live voice memo | The audio as recorded | The server's `maxFileBytes`, measured after sealing |

The recording uses AAC in MP4 where the device has an encoder. The web uses the browser's recording
format. A device with a speech model installed can write the transcript on the device. Clients show
voice memos in Saved, search their transcripts, play supported audio and allow deletion. Offer download
when the device cannot play the stored MIME type.

## Notices

The `notices` collection carries short messages between a person's own devices. The ID is a random UUID. The item is
`{"deletedAt":milliseconds}` for a deletion, kept for good like a clip's, or `{"notice":{…}}`. A notice never
changes after it is written, so it has no field clocks.

| Key inside `notice` | JSON type |
| --- | --- |
| `type` | String, `keep-awake`, `meeting` or `typed-text`. A reader ignores a type it does not know |
| `from` | String, the sending device's id as 32 lowercase hex digits |
| `to` | Optional string, the receiving device's id likewise. Absent means every device |
| `createdAt` | Integer |
| `expires` | Integer. At most one day after `createdAt` for `keep-awake` and `meeting`, at most five minutes for `typed-text` |
| `title` | Optional string of at most 64 characters |
| `body` | Optional string of at most 240 characters |
| `text` | Optional string of at most 4096 characters, only for `typed-text`: what the phone typed |
| `detail` | Optional object, by type, below |

`detail` for `keep-awake` is `{"agent", "state", "startedAt", "endedAt"}` with `state` `finished`, `stalled` or
`failed`. For `meeting` it is `{"meeting", "state", "startsAt"}` with `meeting` the Saved record's ID and `state` `soon`,
`started` or `ended`.

A device acts on a notice only while it is unexpired and addressed to it or to every device. A computer
that types `typed-text` does so only when its own setting is on, then deletes the record at once, and every device
deletes expired notices it finds. The daily digest reads `keep-awake` notices from the last day. A phone
also receives alerts through the `notice` push (section 8 of the protocol), whose sealed message holds the
same `type`, `title` and `body`.

## Devices

Each device entry names its `platform`: `macOS`, `iOS`, `windows`, `android`, `linux`, or `web` for a
browser pairing, which a reader shows as "Browser". A reader shows a platform it does not know by
its raw value and keeps it when it writes the list back.

| Key | JSON type | Change time |
| --- | --- | --- |
| `receivesClips` | Optional object with a Boolean `value` and integer `changedAt` | `receivesClips.changedAt` |

An absent `receivesClips` means the device does not show clips sent on purpose. Merge the field
separately. At equal clocks, true sorts after false. A writer that does not know the field keeps
the incumbent field.
