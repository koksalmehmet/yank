// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import AppKit
import Observation
import SwiftUI

/// The state of one Saved item open in its panel.
@MainActor
@Observable
final class SavedReaderModel {
    private static let saveDelay: Duration = .milliseconds(600)
    private static let readDelay: Duration = .seconds(2)

    private(set) var record: SavedRecord
    var draft: String
    private(set) var summary: String?
    private(set) var working = false
    private(set) var message: String?
    let paragraphs: [String]
    private let library: SavedLibrary
    private let settings: LauncherAISettings
    @ObservationIgnored private var saveTask: Task<Void, Never>?
    @ObservationIgnored private var work: Task<Void, Never>?
    @ObservationIgnored private var readTask: Task<Void, Never>?
    @ObservationIgnored private var pendingReadIndex = 0

    init(record: SavedRecord, library: SavedLibrary, settings: LauncherAISettings) {
        self.record = record
        self.library = library
        self.settings = settings
        draft = record.text
        paragraphs = (library.pageText(of: record) ?? "").components(separatedBy: "\n\n").filter { !$0.isEmpty }
    }

    var title: String { record.name.isEmpty ? (record.kind?.fallbackTitle ?? "") : record.name }

    var canUseOwnProvider: Bool { settings.hasCloudProvider }

    /// What the reader reads aloud: the page, or the note as it is now.
    var readableText: String {
        record.kind == .note ? draft : paragraphs.joined(separator: "\n\n")
    }

    /// Keeps the note a moment after the last keystroke. Its name follows its first line until it is renamed.
    func noteChanged() {
        saveTask?.cancel()
        saveTask = Task { [weak self] in
            do { try await Task.sleep(for: Self.saveDelay) } catch { return }
            self?.commitNote()
        }
    }

    func commitNote() {
        saveTask?.cancel()
        let text = draft
        guard record.kind == .note, text != record.text else { return }
        do {
            if library.store.record(id: record.id) == nil {
                guard !text.allSatisfy(\.isWhitespace) else { return }
                let note = SavedRecord.note(id: record.id, text: text, now: Date(), deviceName: ThisMac.name)
                try library.store.save(note)
                record = note
                return
            }
            try library.store.update(id: record.id) { record, now in record.setText(text, now: now) }
            if let current = library.store.record(id: record.id) { record = current }
        } catch {
            message = "Could not save this note."
        }
    }

    /// Keeps the furthest paragraph shown, a moment after the reading stops moving.
    func reached(paragraph index: Int) {
        guard index > max(record.readIndex, pendingReadIndex) else { return }
        pendingReadIndex = index
        readTask?.cancel()
        readTask = Task { [weak self] in
            do { try await Task.sleep(for: Self.readDelay) } catch { return }
            self?.commitReadIndex()
        }
    }

    private func commitReadIndex() {
        readTask?.cancel()
        let index = pendingReadIndex
        guard record.kind == .page, index > record.readIndex else { return }
        do {
            try library.store.update(id: record.id) { record, now in record.setReadIndex(index, now: now) }
            if let current = library.store.record(id: record.id) { record = current }
        } catch {
            Log.store.warning("Could not keep the reading place.")
        }
    }

    func move(toGroup group: String?) {
        do {
            try library.store.update(id: record.id) { record, now in record.setGroup(group, now: now) }
            if let current = library.store.record(id: record.id) { record = current }
        } catch {
            message = "Could not move this item."
        }
    }

    func summarise(via route: LibraryAI.Route) {
        run { [self] ai in summary = try await ai.summarise(readableText, via: route) }
    }

    func suggestGroup(via route: LibraryAI.Route) {
        run { [self] ai in
            let group = try await ai.suggestGroup(for: readableText, via: route)
            if !group.isEmpty { move(toGroup: group) }
        }
    }

    func stop() {
        commitNote()
        commitReadIndex()
        work?.cancel()
    }

    private func run(_ operation: @escaping @MainActor (LibraryAI) async throws -> Void) {
        work?.cancel()
        working = true
        message = nil
        work = Task { [weak self] in
            guard let self else { return }
            do {
                try await operation(LibraryAI(settings: settings))
            } catch let failure as LauncherAIError {
                message = failure.message
            } catch is CancellationError {
                return
            } catch {
                message = "The model could not complete the request."
            }
            working = false
        }
    }
}

struct SavedReaderView: View {
    @Bindable var model: SavedReaderModel
    let groups: [String]
    let openOriginal: () -> Void
    let readAloud: ((String) -> Void)?
    let delete: () -> Void
    let close: () -> Void

    private static let width: CGFloat = 640
    private static let height: CGFloat = 520

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            content
            Divider()
            footer
        }
        .frame(width: Self.width, height: Self.height)
        .background(Color.yankSurface)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(model.title)
    }

    private var header: some View {
        HStack(spacing: Space.md) {
            Button(action: close) { Image(systemName: "chevron.left") }
                .buttonStyle(.plain)
                .accessibilityLabel("Back")
                .keyboardShortcut(.cancelAction)
            Text(model.title).font(.system(size: TypeScale.input, weight: .semibold)).lineLimit(1)
            Spacer(minLength: Space.md)
            if let group = model.record.group {
                Text(group).font(.system(size: TypeScale.control)).foregroundStyle(.secondary)
            }
        }
        .padding(Space.lg)
    }

    @ViewBuilder
    private var content: some View {
        switch model.record.kind {
        case .note:
            TextEditor(text: $model.draft)
                .font(.system(size: TypeScale.body))
                .scrollContentBackground(.hidden)
                .padding(Space.md)
                .onChange(of: model.draft) { model.noteChanged() }
                .accessibilityLabel("Note")
        case .page:
            page
        case .meeting:
            meeting
        case .file, nil:
            Spacer()
        }
    }

    private var page: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: Space.lg) {
                    Text(pageSubtitle).font(.system(size: TypeScale.caption)).foregroundStyle(.secondary)
                    if let summary = model.summary {
                        Text(summary)
                            .font(.system(size: TypeScale.body))
                            .padding(Space.md)
                            .background(Color.yankSubtleFill, in: RoundedRectangle(cornerRadius: Radius.md))
                            .textSelection(.enabled)
                    }
                    if model.paragraphs.isEmpty {
                        Text("This page has no text to show. Open the original to read it.")
                            .foregroundStyle(.secondary)
                    }
                    ForEach(Array(model.paragraphs.enumerated()), id: \.offset) { index, paragraph in
                        Text(paragraph)
                            .font(.system(size: TypeScale.body))
                            .lineSpacing(Space.xs)
                            .textSelection(.enabled)
                            .id(index)
                            .onAppear { model.reached(paragraph: index) }
                    }
                }
                .padding(Space.xl)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .onAppear {
                let place = model.record.readIndex
                if place > 0 { proxy.scrollTo(min(place, max(0, model.paragraphs.count - 1)), anchor: .top) }
            }
        }
    }

    private var pageSubtitle: String {
        let host = model.record.address.flatMap { URL(string: $0)?.host } ?? ""
        let saved = model.record.createdAt.formatted(.dateTime.day().month(.abbreviated))
        return [host, "saved \(saved)"].filter { !$0.isEmpty }.joined(separator: " · ")
    }

    private var meeting: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Space.lg) {
                if !model.record.summary.isEmpty { section("Summary") { Text(model.record.summary) } }
                if !model.record.decisions.isEmpty {
                    section("Decisions") { ForEach(model.record.decisions, id: \.self) { Text($0) } }
                }
                if !model.record.todos.isEmpty {
                    section("To-dos") {
                        ForEach(model.record.todos) { todo in
                            Label(todo.text, systemImage: todo.done ? "checkmark.square" : "square")
                        }
                    }
                }
            }
            .font(.system(size: TypeScale.body))
            .padding(Space.xl)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func section<Body: View>(_ title: String, @ViewBuilder _ body: () -> Body) -> some View {
        VStack(alignment: .leading, spacing: Space.sm) {
            Text(title).font(.system(size: TypeScale.control, weight: .semibold)).foregroundStyle(.secondary)
            body()
        }
    }

    private var footer: some View {
        HStack(spacing: Space.md) {
            Text(model.message ?? (model.working ? "Working…" : "Opens where you left off"))
                .font(.system(size: TypeScale.caption))
                .foregroundStyle(model.message == nil ? Color.secondary : Color.yankDanger)
                .lineLimit(1)
            Spacer(minLength: Space.md)
            if let readAloud, model.record.kind != .note || !model.draft.isEmpty {
                Button { readAloud(model.readableText) } label: { Label("Read aloud", systemImage: "play.fill") }
            }
            Button("Summarise") { model.summarise(via: .onDevice) }.disabled(model.working)
            Menu {
                if model.canUseOwnProvider {
                    Button("Summarise with your provider") { model.summarise(via: .ownProvider) }
                }
                Button("Suggest a group") { model.suggestGroup(via: .onDevice) }
                Menu("Move to group") {
                    ForEach(groups, id: \.self) { group in Button(group) { model.move(toGroup: group) } }
                    if model.record.group != nil { Button("No group") { model.move(toGroup: nil) } }
                }
                if model.record.address != nil { Button("Open original", action: openOriginal) }
                Divider()
                Button("Delete", role: .destructive, action: delete)
            } label: {
                Image(systemName: "ellipsis")
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .accessibilityLabel("More")
        }
        .padding(.horizontal, Space.lg)
        .frame(height: 48)
    }
}
