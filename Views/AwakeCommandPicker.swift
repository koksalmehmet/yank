// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import AppKit
import SwiftUI

/// The programs running as this person, to search and pick one that Keep awake waits for.
struct AwakeCommandPickerView: View {
    let choose: (ProcessList.Entry) -> Void
    let close: () -> Void

    @State private var query = ""
    @State private var running: [ProcessList.Entry] = []
    @State private var loaded = false
    @FocusState private var searching: Bool

    private static let width: CGFloat = 480
    private static let listHeight: CGFloat = 320
    private static let shownArguments = 3

    private var matches: [ProcessList.Entry] {
        let words = query.split(separator: " ").map(String.init)
        return running.filter { entry in
            let text = Self.summary(of: entry)
            return words.allSatisfy { text.localizedCaseInsensitiveContains($0) }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Space.md) {
            Text("Keep awake until a command ends")
                .font(.system(size: TypeScale.body, weight: .semibold))
                .accessibilityAddTraits(.isHeader)
            TextField("Search running commands", text: $query)
                .textFieldStyle(.roundedBorder)
                .focused($searching)
                .onSubmit { if let first = matches.first { choose(first) } }
            if loaded, matches.isEmpty {
                Text(query.isEmpty ? "No commands are running." : "No running command matches “\(query)”.")
                    .font(.system(size: TypeScale.body))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: Self.listHeight, alignment: .topLeading)
            } else {
                List(matches, id: \.pid) { entry in
                    Button { choose(entry) } label: {
                        HStack(spacing: Space.md) {
                            Text(entry.name).font(.system(size: TypeScale.body, weight: .medium))
                            Text(Self.detail(of: entry))
                                .font(.system(size: TypeScale.control))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Spacer(minLength: Space.md)
                            Text(String(entry.pid)).font(.system(size: TypeScale.caption)).foregroundStyle(.tertiary)
                        }
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("\(entry.name), process \(entry.pid)")
                }
                .frame(height: Self.listHeight)
            }
            HStack {
                Spacer()
                Button("Cancel", action: close).keyboardShortcut(.cancelAction)
            }
        }
        .padding(Space.xl)
        .frame(width: Self.width)
        .background(Color.yankSurface)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Keep awake until a command ends")
        .task {
            searching = true
            let listed = await Task.detached(priority: .userInitiated) { ProcessList.running() }.value
            let own = ProcessInfo.processInfo.processIdentifier
            running = listed.filter { $0.pid != own }
                .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
            loaded = true
        }
    }

    private static func detail(of entry: ProcessList.Entry) -> String {
        entry.arguments.dropFirst().prefix(shownArguments).joined(separator: " ")
    }

    private static func summary(of entry: ProcessList.Entry) -> String {
        entry.name + " " + detail(of: entry)
    }
}

/// Shows the picker over the screen the pointer is on, and hands the choice to `onChoose`.
@MainActor
final class AwakeCommandPickerPresenter {
    private static let topShare: CGFloat = 0.62
    private var panel: LauncherPanel?

    func show(onChoose: @escaping (ProcessList.Entry) -> Void) {
        close()
        let view = NSHostingView(rootView: AwakeCommandPickerView(
            choose: { [weak self] entry in
                self?.close()
                onChoose(entry)
            },
            close: { [weak self] in self?.close() }
        ))
        let size = view.fittingSize
        let pointer = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { $0.frame.contains(pointer) } ?? NSScreen.main
        guard let frame = screen?.visibleFrame else { return }
        let origin = NSPoint(x: frame.midX - size.width / 2, y: frame.minY + frame.height * Self.topShare - size.height)
        let panel = LauncherPanel(contentRect: NSRect(origin: origin, size: size),
                                  styleMask: [.borderless, .nonactivatingPanel],
                                  accessibilityTitle: "Keep awake until a command ends")
        panel.installContent(view)
        panel.makeKeyAndOrderFront(nil)
        self.panel = panel
    }

    func close() {
        panel?.orderOut(nil)
        panel = nil
    }
}
