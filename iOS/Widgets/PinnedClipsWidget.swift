// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import os
import SwiftUI
import WidgetKit

struct PinnedClipsEntry: TimelineEntry {
    let date: Date
    let clips: [ClipboardItem]
    var isAppLocked: Bool = false
}

struct PinnedClipsProvider: TimelineProvider {
    private static let unlockedRefreshIntervalSeconds: TimeInterval = 60
    private static let lockedRefreshIntervalSeconds: TimeInterval = 30 * 60
    private static let log = Logger(subsystem: "com.thepatientzero.yank", category: "widget")

    func placeholder(in context: Context) -> PinnedClipsEntry {
        PinnedClipsEntry(date: .now, clips: Self.placeholderClips)
    }

    func getSnapshot(in context: Context, completion: @escaping (PinnedClipsEntry) -> Void) {
        if context.isPreview {
            completion(PinnedClipsEntry(date: .now, clips: Self.placeholderClips))
            return
        }
        let now = Date()
        let lockState = Self.loadLockState()
        // WidgetKit cannot synchronously withdraw a clip-bearing entry on an early lock,
        // so widgets stay content-free whenever App Lock is enabled.
        if lockState.enabled || lockState.isLocked(at: now) {
            completion(PinnedClipsEntry(date: now, clips: [], isAppLocked: true))
        } else {
            completion(PinnedClipsEntry(date: now, clips: Self.loadPinnedClips()))
        }
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<PinnedClipsEntry>) -> Void) {
        let now = Date()
        let lockState = Self.loadLockState()

        if lockState.enabled || lockState.isLocked(at: now) {
            let entry = PinnedClipsEntry(date: now, clips: [], isAppLocked: true)
            let next = now.addingTimeInterval(Self.lockedRefreshIntervalSeconds)
            completion(Timeline(entries: [entry], policy: .after(next)))
            return
        }

        let clips = Self.loadPinnedClips()
        let unlockedEntry = PinnedClipsEntry(date: now, clips: clips, isAppLocked: false)
        let interval = clips.isEmpty ? Self.lockedRefreshIntervalSeconds : Self.unlockedRefreshIntervalSeconds
        completion(Timeline(entries: [unlockedEntry], policy: .after(now.addingTimeInterval(interval))))
    }

    private static func loadLockState() -> AppLockSharedState {
        guard let container = AppGroupContainer.live() else {
            return .failClosedLocked
        }
        let defaults = UserDefaults(suiteName: AppGroupContainer.identifier)
        let fallbackEnabled = defaults?.bool(forKey: AppLockSharedState.enabledDefaultsKey) ?? true
        return AppLockSharedState.load(from: container.appLockStateURL, fallbackEnabled: fallbackEnabled)
    }

    private static func loadPinnedClips() -> [ClipboardItem] {
        guard let container = AppGroupContainer.live() else {
            log.error("App Group container unavailable for pinned clips widget.")
            return []
        }
        let url = container.pinnedWidgetProjectionURL
        do {
            return try PinnedWidgetProjection.load(from: url).items
        } catch {
            let nsError = error as NSError
            if nsError.domain == NSCocoaErrorDomain, nsError.code == NSFileReadNoSuchFileError {
                return []
            }
            if nsError.domain == NSPOSIXErrorDomain, nsError.code == Int(ENOENT) {
                return []
            }
            log.error(
                "Failed to load pinned widget projection. domain=\(nsError.domain, privacy: .public) code=\(nsError.code, privacy: .public)"
            )
            return []
        }
    }

    private static var placeholderClips: [ClipboardItem] {
        [
            ClipboardItem(type: .text, sourceApp: "Notes", textContent: "Pinned clip", isPinned: true),
            ClipboardItem(type: .text, sourceApp: "Safari", textContent: "Pinned link", isPinned: true),
            ClipboardItem(type: .text, sourceApp: "Mail", textContent: "Pinned note", isPinned: true)
        ]
    }
}

struct PinnedClipsWidget: Widget {
    static let kind = "com.thepatientzero.yank.pinned-clips"

    var body: some WidgetConfiguration {
        StaticConfiguration(kind: Self.kind, provider: PinnedClipsProvider()) { entry in
            PinnedClipsWidgetView(entry: entry)
        }
        .configurationDisplayName("Pinned Clips")
        .description("Quick access to your pinned Yank clips.")
        .supportedFamilies([.systemSmall, .systemMedium, .systemLarge])
    }
}

private struct PinnedClipsWidgetView: View {
    let entry: PinnedClipsEntry
    @Environment(\.widgetFamily) private var family
    @Environment(\.redactionReasons) private var redactionReasons

    private var isPrivacyRedacted: Bool {
        redactionReasons.contains(.privacy) || entry.isAppLocked
    }

    private var maxRows: Int {
        switch family {
        case .systemSmall: 2
        case .systemMedium: 3
        case .systemLarge: 6
        default: 3
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Space.sm) {
            HStack(alignment: .firstTextBaseline) {
                YankWordmark(size: 16, dotColor: AppTheme.amber.color)
                Spacer(minLength: Space.xs)
                Text(entry.isAppLocked ? "Locked" : "Pinned")
                    .font(.yank(.caption2, weight: .semibold))
                    .foregroundStyle(.secondary)
            }

            if entry.isAppLocked {
                VStack(alignment: .leading, spacing: Space.sm) {
                    ForEach(0..<maxRows, id: \.self) { _ in
                        redactedRow
                    }
                }
                Spacer(minLength: 0)
            } else if entry.clips.isEmpty {
                Spacer(minLength: 0)
                Text(isPrivacyRedacted ? "Locked" : "No pinned clips")
                    .font(.yank(.footnote))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .privacySensitive()
                Spacer(minLength: 0)
            } else if isPrivacyRedacted {
                VStack(alignment: .leading, spacing: Space.sm) {
                    ForEach(Array(entry.clips.prefix(maxRows))) { item in
                        redactedRow
                    }
                }
                .privacySensitive()
                Spacer(minLength: 0)
            } else {
                ViewThatFits(in: .vertical) {
                    ForEach((1...min(maxRows, entry.clips.count)).reversed(), id: \.self) { count in
                        VStack(alignment: .leading, spacing: Space.sm) {
                            ForEach(Array(entry.clips.prefix(count))) { item in
                                Link(destination: clipURL(for: item)) {
                                    widgetRow(item)
                                }
                                .privacySensitive()
                            }
                        }
                    }
                    Color.clear.frame(height: 0)
                }
                .frame(maxHeight: .infinity, alignment: .topLeading)
                .privacySensitive()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .widgetURL(URL(string: entry.isAppLocked ? "yank://unlock" : "yank://open"))
        .containerBackground(.background, for: .widget)
    }

    private var redactedRow: some View {
        HStack(spacing: Space.sm) {
            RoundedRectangle(cornerRadius: 5, style: .continuous)
                .fill(Color.secondary.opacity(0.2))
                .frame(width: 22, height: 22)
                .overlay {
                    Image(systemName: "lock.fill")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.secondary)
                }
            VStack(alignment: .leading, spacing: 2) {
                Text("Pinned clip")
                    .font(.yank(.footnote, weight: .medium))
                    .foregroundStyle(.primary)
                    .redacted(reason: .placeholder)
                if family != .systemSmall {
                    Text("Locked")
                        .font(.yank(.caption2))
                        .foregroundStyle(.secondary)
                        .redacted(reason: .placeholder)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Pinned clip hidden while locked")
    }

    private func widgetRow(_ item: ClipboardItem) -> some View {
        let title = item.type == .image ? "Image" : item.excerpt
        let source = item.sourceApp?.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasSource = source != nil && !(source?.isEmpty ?? true)
        return HStack(spacing: Space.sm) {
            rowIcon(item)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                    .font(item.type == .text && item.kind.isCode ? .system(.caption, design: .monospaced) : .yank(.footnote, weight: .medium))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                if family != .systemSmall, let source, hasSource {
                    Text(source)
                        .font(.yank(.caption2))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(minWidth: ControlTarget.touch, minHeight: ControlTarget.touch)
        .contentShape(Rectangle())
        .privacySensitive()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(rowAccessibilityLabel(item: item, title: title, source: hasSource ? source : nil))
    }

    private func rowAccessibilityLabel(item: ClipboardItem, title: String, source: String?) -> String {
        if isPrivacyRedacted { return "Pinned clip hidden while locked" }
        var parts = [item.type == .image ? "Pinned image" : title]
        if let source { parts.append(source) }
        return parts.joined(separator: ", ")
    }

    @ViewBuilder private func rowIcon(_ item: ClipboardItem) -> some View {
        if item.type == .image {
            RoundedRectangle(cornerRadius: 5, style: .continuous)
                .fill(Color.secondary.opacity(0.14))
                .frame(width: 22, height: 22)
                .overlay {
                    Image(systemName: "photo")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.secondary)
                }
        } else {
            switch item.kind {
            case let .color(color, _):
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .fill(color)
                    .frame(width: 22, height: 22)
            case .link:
                Circle()
                    .strokeBorder(Color.yankHairline, lineWidth: 1)
                    .frame(width: 22, height: 22)
                    .overlay {
                        Image(systemName: "globe")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    }
            case .code:
                Text("$_")
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .frame(width: 22, height: 22)
            default:
                ClipSourceIconView(sourceApp: item.sourceApp, fallbackGlyph: item.kind.glyph, size: 22, cornerRadius: 5)
            }
        }
    }

    private func clipURL(for item: ClipboardItem) -> URL {
        URL(string: "yank://clip/\(item.id.uuidString)") ?? URL(string: "yank://open")!
    }
}
