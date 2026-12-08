# Agent answer cards

When the person picks their own Claude Code or Codex as the provider, Yank asks it to answer with one small
JSON object. Yank shows it as a card. Anything that is not a valid card is shown as plain text, so an answer
is never lost.

The same shape is read on every desktop. Yank asks for the shape in its instructions, so the agent needs no
setup. Text inside a card is untrusted: it is shown, never run.

## Shape

One JSON object, and nothing else around it. Unknown keys are ignored.

| Key | Type | Meaning |
| --- | --- | --- |
| `card` | String | `table`, `list`, `chart` or `text` |
| `title` | Optional string, at most 80 characters | Shown above the card |
| `footer` | Optional string, at most 120 characters | A short line under the card, such as the source |
| `actions` | Optional array, at most 3 | Buttons, below |

### `table`

`columns` is an array of at most 6 strings. `rows` is an array of at most 50 rows, each an array of strings with
the same length as `columns`. A short row is padded and a long row is cut.

### `list`

`items` is an array of at most 50 objects `{"title": string, "detail": optional string}`.

### `chart`

`kind` is `bar` or `line`. `points` is an array of at most 60 objects `{"label": string, "value": number}`.
Values must be finite.

### `text`

`text` is a string. It is the same as the fallback, for an agent that wants to answer in one shape.

### Actions

Each action is `{"title": string of at most 32 characters, "copy": string}`. The button copies `copy` to the
clipboard. An action cannot run anything else. Something the agent proposes to do goes through the plan and
review step, never through an action.

## Example

```json
{"card":"table","title":"My meetings this week",
 "columns":["Day","Time","Meeting","With"],
 "rows":[["Mon","10:00","Studio stand-up","Team"],["Thu","14:00","Design review","Maya, Sam"]],
 "actions":[{"title":"Copy as table","copy":"Mon\t10:00\tStudio stand-up\tTeam"}]}
```

## Reading an answer

1. Take the agent's answer text. If it holds one fenced block marked `json`, use the text inside the block.
2. Parse it as JSON. If that fails, or `card` is not one of the four names, show the answer as text.
3. Cut every field to its limit above. A card with nothing to show, such as a table with no columns, is shown as
   text.
