# Yank application data in server sync

This describes the application collections carried inside the encrypted record envelope in
[the sync protocol](SYNC-PROTOCOL.md). The envelope is
`{"v":1,"item":{…},"files":{…}}`. The item has no separate version key.
Date values are signed JSON integers in milliseconds since 1970 UTC. Writers round to the nearest
millisecond, with ties away from zero. A reader treats an integer below 100000000000 as a time in seconds, so
that a writer that stored seconds is read correctly. All field names are case sensitive. Optional keys may be
omitted or null. An empty string, false and zero are values.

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
