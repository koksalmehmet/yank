// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import SwiftUI

extension YankSyncSettings {
    @ViewBuilder
    func waitingClipsSection(_ store: ClipboardStore) -> some View {
        let waiting = store.visibleWaitingClips
        if !waiting.isEmpty {
            waitingDisclosure(waiting.count) {
                ForEach(waiting) { entry in
                    waitingClipRow(name: entry.item.previewText, reason: SyncCopy.waitingReason(entry.clip.reason),
                                   keep: { keepOnThisDevice([entry.id]) }, delete: { state.deleteWaitingClip(entry.item) })
                }
                if waiting.count > 1 {
                    Button(SyncCopy.keepAllOnDevice) { keepOnThisDevice(waiting.map(\.id)) }
                        .buttonStyle(.bordered)
                }
            }
        }
        if let pending = store.pendingDeletion,
           pending.items.contains(where: { item in store.waitingClips.contains { $0.id == item.id } }) {
            Section {
                syncRow {
                    LabeledContent(PendingDeletePolicy.deletedMessage(count: pending.items.count)) {
                        Button("Undo", action: state.undoWaitingClipDelete)
                            .buttonStyle(.bordered)
                    }
                }
            }
        }
    }

    func waitingDisclosure<Content: View>(_ count: Int, @ViewBuilder content: @escaping () -> Content) -> some View {
        Section {
            syncRow(.waiting) {
                DisclosureGroup(SyncCopy.waitingCount(count), isExpanded: $state.waitingClipsExpanded, content: content)
                    .focused($syncFocus, equals: .waiting)
            }
        }
    }

    func waitingClipRow(name: String, reason: String, keep: @escaping () -> Void, delete: @escaping () -> Void) -> some View {
        VStack(alignment: .leading, spacing: Space.xs) {
            Text(name).lineLimit(1)
            Text(reason)
                .font(.system(size: TypeScale.caption))
                .foregroundStyle(.secondary)
            HStack(spacing: Space.sm) {
                Button(SyncCopy.keepOnDevice, action: keep)
                Button(SyncCopy.deleteWaitingClip, role: .destructive, action: delete)
            }
            .buttonStyle(.bordered)
        }
        .padding(.vertical, Space.xs)
        .accessibilityElement(children: .contain)
    }

    private func keepOnThisDevice(_ clipIDs: [UUID]) {
        NotificationCenter.default.post(
            name: .yankKeepClipsLocalRequested,
            object: nil,
            userInfo: [SyncNotificationKey.clipIDs: clipIDs]
        )
    }
}
