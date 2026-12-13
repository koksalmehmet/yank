# Yank by Istanoz

[Yank](https://istanoz.com/open-source/yank/) is Istanoz’s clipboard manager.
A familiar mark connects the download page, the installed app and the places
where people save a clip. Inside the app, give the search field, the selected
clip and the next action the most space.

## Identity

| Where | What to use |
| --- | --- |
| Website and download page | The standalone flying bee with its swoosh. Use the reverse artwork on navy. Keep the Mac and App Store downloads visible. |
| App and settings headers | The standalone full-colour bee alongside **Yank**, with **by Istanoz** underneath. |
| Home Screen, Dock and packaged launcher icons | The navy app tile. Use the platform export so the system can apply its mask. |
| Menu bar and symbolic tray icons | The monochrome template. Check both light and dark backgrounds and leave room for status indicators. |
| Small search bars and keyboard headers | Keep the mark compact so the search field or keyboard controls have room. |
| App lists, menu titles and system dialogs | Use the product name **Yank**. Preserve installed names, bundle identifiers and storage paths. |

The SVG masters in `Assets/Brand/` are `mark.svg` for the standalone bee,
`mark-reverse.svg` for dark surfaces, `app-icon.svg` for the packaged tile
and `mark-symbolic.svg` for system templates.

Keep the proportions of the bee and swoosh. Avoid extra tiles, shadows or lettering
inside the artwork. Use the [trademark guidelines](../TRADEMARK.md) when distributing a fork.

## Colour

The identity background stays navy in both appearances. Use sand for text on navy
and ink for text on amber. An amber selection needs a separate, visible keyboard
focus ring. On a light surface use navy for small symbols, links and focus cues.

| Role | Light | Dark |
| --- | --- | --- |
| Navy | `#10104A` | `#10104A` |
| Amber | `#FFAC5D` | `#FFAC5D` |
| Canvas | Sand `#F2EEE6` | `#1B1815` |
| Card or sheet | `#FFFFFF` | `#26221E` |
| Main text | Ink `#14110F` | Sand `#F2EEE6` |
| Secondary text | `#625B52` | `#A89F93` |
| Control border | `#847F75` | `#6E675E` |
| Subtle highlight | `#FFEBD9` | `#4D3824` |
| Keyboard surface | `#E7E1D5` | `#2B2722` |
| Error text | `#A42B18` | `#FF6B5A` |
| Success text | `#25704A` | `#48BB78` |

Reserve red and green for status. Pair colour with words or an icon. Keep
[tags](../Shared/TagChip.swift) readable in the main text colour. The tag’s
dot and background use a stable colour derived from its name. Keep that mapping
independent of the current appearance. Use [status badges](../Shared/ClipStatusBadge.swift)
and [clip icons](../Shared/ClipKindIcon.swift) consistently across list and detail views.

## Type and spacing

Use Bricolage Grotesque for headings and DM Sans for controls and reading.
Use a monospaced face for code. Let system text scaling, font fallback and
long translated labels increase a row’s height.

| Role | Base size | Weight |
| --- | ---: | ---: |
| Caption, attribution and key labels | 13 | 400 or 700 |
| Body, input and actions | 16 | 400 or 700 |
| Section heading | 22 | 700 |
| Page title and product name | 28 | 800 |
| Large statement | 40 | 800 |

Tighten display headings by 2–3%. Keep body spacing natural. Use the spacing
steps 2, 4, 6, 8, 12, 16, 20 and 24. Use 3 only for a small optical adjustment.
Use platform points, density-independent units or CSS pixels as appropriate.

| Shape | Corner radius |
| --- | ---: |
| Outer block or launcher window | 28 |
| Desktop navigation or search bar | 22 |
| Keyboard bar | 20 |
| Card or sheet | 18 |
| Field | 14 |
| Inset content | 12 |

Use pill ends on buttons. Give primary and secondary actions the same height,
baseline and padding. The standard height is 44. Compact desktop targets need
at least 24 and touch targets at least 44. Primary actions use the main text
colour as a fill and the canvas colour as a label. Secondary actions use the
card surface and a control border. Keep the disabled state legible.

## Everyday tasks

- **Find and paste.** Start with search ready for typing. Keep the selected
  result visible when moving through a long list. Show the action that Return
  will perform. Keep preview and copy available without changing the selection.
- **Change a setting.** On desktop, inset the navy sidebar by 8 and mark the
  current page in amber. Keep General, History, Devices and Commands in that
  order. Search should open the matching group and reveal its control.
- **Connect a device.** Keep the network choice and the field it affects
  together. Explain what to enter. Leave a blank field quiet until the user
  acts. Keep Back available and place errors beside the relevant field.
- **Save from another app.** Keep the keyboard, Share sheet and browser
  extension recognisable at their smallest supported sizes. A confirmation
  should say what was saved and leave an obvious way back.

For [clip layouts](../Shared/ClipLayout.swift), keep selection, saved state
and actions stable when density changes. List, grid, masonry, gallery and split
are layout options where supported. Keep hover feedback distinct from selection.

## Motion and accessibility

Use 100 ms for immediate feedback, 140 ms for a quick transition, 200 ms for
a state change, 240 ms for presentation and 280 ms for navigation. Respect
Reduce Motion and keep typing and keyboard navigation responsive during transitions.

Check light and dark appearance, increased text size, keyboard-only navigation
and screen reader labels. Check the focus ring on a selected row and on a field
showing an error. Make sure narrow windows, long device names and wrapped hints
leave all actions reachable. Use sample clips without personal information.

## Where to make changes

| Surface | Implementation |
| --- | --- |
| Apple platforms | [Colours](../Shared/YankInk.swift), [theme](../Shared/Theme.swift), [scale and motion](../Shared/DesignScale.swift), [identity](../Shared/YankWordmark.swift) |
| Mac and iOS | [Mac panel](../Views/DesignSystem.swift), [iOS controls](../iOS/YankIOSDesignSystem.swift) |
| Android | [Compose theme](../android/app/src/main/java/com/thepatientzero/yank/ui/theme/YankTheme.kt) |
| Windows and Linux | [Windows theme](../windows/Yank.Windows/Theme.cs), [Linux theme](../linux/src/theme.rs) |
| Browser | [Web client](../web/src/styles.css), [extension](../extension/options.css), [Worker setup](../server/worker/welcome.html) |
| Website | [Download page](../site/index.html), [styles](../site/site.css) |

Use the shared roles in each platform’s implementation. When updating the
identity, check the packaged apps as well as the website and the setup screens.
Follow the [release guide](RELEASE.md#website-and-downloads) for distribution links.
