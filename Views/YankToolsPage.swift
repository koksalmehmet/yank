// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import SwiftUI

struct YankToolDownloadSheet: View {
    let request: YankToolDownloadRequest
    let onAllow: () -> Void
    let onDeny: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: Space.lg) {
            Text("Download shared tool?")
                .font(.system(size: TypeScale.input, weight: .semibold))
                .accessibilityAddTraits(.isHeader)
            VStack(alignment: .leading, spacing: Space.sm) {
                LabeledContent("Server") {
                    Text(request.destinationOrigin)
                        .font(.system(size: TypeScale.caption, design: .monospaced))
                        .textSelection(.enabled)
                }
                if let configured = request.configuredOrigin {
                    LabeledContent("Your sync server") {
                        Text(configured)
                            .font(.system(size: TypeScale.caption, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                    }
                }
            }
            HStack(spacing: Space.md) {
                Button("Cancel", action: onDeny)
                    .keyboardShortcut(.cancelAction)
                Spacer(minLength: 0)
                Button("Download", action: onAllow)
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
            }
        }
        .padding(Space.xxxl)
        .frame(width: 460)
        .onExitCommand(perform: onDeny)
    }
}

struct YankToolReviewSheet: View {
    let request: YankToolReviewRequest
    let onAllow: () -> Void
    let onDeny: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: Space.lg) {
            Text(request.name)
                .font(.system(size: TypeScale.input, weight: .semibold))
                .accessibilityAddTraits(.isHeader)
            Text(request.description)
                .fixedSize(horizontal: false, vertical: true)
            Text("Effect · \(effectLabel)")
            Text("Touches · \(request.touches.isEmpty ? "None" : request.touches.joined(separator: ", "))")
            if request.isShortcutHandoff {
                Text("Runs in Shortcuts with its own permissions. Asked before each run.")
                    .font(.system(size: TypeScale.control))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            ScrollView {
                Text(request.source)
                    .font(.system(size: TypeScale.caption, design: .monospaced))
                    .foregroundStyle(Color.yankCodeText)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
            }
            .frame(maxWidth: .infinity, minHeight: 160, maxHeight: 280)
            .padding(Space.md)
            .background(Color.yankRaised, in: RoundedRectangle(cornerRadius: Radius.sm))
            .accessibilityLabel("Tool code")
            HStack(spacing: Space.md) {
                Button("Don't allow", action: onDeny)
                    .keyboardShortcut(.cancelAction)
                Spacer(minLength: 0)
                Button("Allow", action: onAllow)
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
            }
        }
        .padding(Space.xxxl)
        .frame(width: 520)
        .onExitCommand(perform: onDeny)
    }

    private var effectLabel: String {
        switch request.effect {
        case .reads: "Reads"
        case .changes: "Changes"
        case .sends: "Sends"
        }
    }
}

struct YankToolsPage: View {
    private struct ToolSwipeReveal: Equatable {
        var id: String
        var offset: CGFloat
    }

    private static let revealSteps = 36
    private static let revealTick = Duration.milliseconds(16)
    private static let rowHeight: CGFloat = 56
    private static let providerSize = CGSize(width: 560, height: 420)
    private static let compactProviderHeight: CGFloat = 216

    let model: YankWindowModel

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.layoutDirection) private var layoutDirection
    @Namespace private var toolFlight
    @State private var mode = Mode.list
    @State private var prompt = ""
    @State private var draft: YankToolDraft?
    @State private var revealed = ""
    @State private var sample = ""
    @State private var output = ""
    @State private var error: String?
    @State private var generating = false
    @State private var trying = false
    @State private var generation = 0
    @State private var swipe: RowSwipe?
    @State private var swipeID: String?
    @State private var lastDrag = CGSize.zero
    @State private var revealedSwipe: ToolSwipeReveal?
    @State private var recordingToolID: String?
    @State private var keyError: String?
    @State private var sharingID: String?
    @State private var builderKey: ShortcutCandidate?
    @State private var configuringProvider = false
    @State private var builderRecording = false
    @State private var builderKeyError: String?

    private enum Mode: Equatable { case list, builder }

    private var library: YankToolLibrary { model.launcher.toolLibrary }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if mode == .builder {
                builder
            } else {
                list
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .sheet(isPresented: $configuringProvider) {
            VStack(alignment: .trailing, spacing: Space.lg) {
                Text("Choose how Yank generates commands")
                    .font(.yankHeading(TypeScale.title))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityAddTraits(.isHeader)
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        SettingsAISection(settings: model.settings.launcherAI)
                    }
                }
                Button("Done") { configuringProvider = false }
                    .buttonStyle(YankButtonStyle(role: .primary))
                    .keyboardShortcut(.cancelAction)
            }
            .padding(Space.xxxl)
            .frame(width: Self.providerSize.width, height: model.settings.launcherAI.provider == .ownService
                   ? Self.providerSize.height : Self.compactProviderHeight)
        }
        .onDisappear { generation += 1 }
        .onChange(of: model.settingsNavigation.request, initial: true) { _, _ in
            switch model.settingsNavigation.selectedRow {
            case "builder": startBuilder(model.launcher.toolBuilderPrompt)
            case "new": startBuilder("")
            case "tools": showList()
            default: break
            }
        }
    }

    private var list: some View {
        VStack(alignment: .leading, spacing: Space.lg) {
            if let notice = library.notice {
                Text(notice)
                    .foregroundStyle(Color.yankDanger)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if library.tools.isEmpty {
                ContentUnavailableView {
                    Label("No custom commands yet", systemImage: "bolt")
                } description: {
                    Text("Describe a task you repeat, like turning a list into a table.")
                } actions: {
                    newCommandButton
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                newCommandButton
                ScrollView {
                    VStack(spacing: Space.sm) {
                        ForEach(library.tools) { tool in
                            row(tool)
                        }
                    }
                }
            }
        }
        .buttonStyle(.bordered)
    }

    private var newCommandButton: some View {
        Button("New command…") { startBuilder("") }
            .buttonStyle(YankButtonStyle(role: .primary))
    }

    private func row(_ tool: YankLoadedTool) -> some View {
        let offset = rowOffset(for: tool.id)
        let tracking = swipeID == tool.id
        let contentOffset = reduceMotion ? 0 : offset
        let showDelete = offset < 0 && (!reduceMotion || !tracking)
        return VStack(alignment: .leading, spacing: Space.sm) {
            HStack(spacing: Space.md) {
                Image(systemName: tool.manifest.icon)
                    .frame(width: Space.xl, height: Space.xl)
                    .matchedGeometryEffect(id: tool.id, in: toolFlight)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: Space.xxs) {
                    Text(tool.manifest.name)
                        .font(.system(size: TypeScale.body, weight: .semibold))
                        .lineLimit(1)
                    Text(tool.manifest.description)
                        .font(.system(size: TypeScale.caption))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                keyButton(tool)
                shareMenu(tool)
                Toggle(tool.manifest.name, isOn: Binding(
                    get: { tool.isEnabled },
                    set: { library.setEnabled(tool.id, $0) }
                ))
                .labelsHidden()
                .accessibilityLabel(tool.isEnabled ? "Turn off \(tool.manifest.name)" : "Turn on \(tool.manifest.name)")
            }
            if recordingToolID == tool.id {
                recordingChrome(error: keyError, canRemove: tool.key != nil, cancel: {
                    recordingToolID = nil
                    keyError = nil
                }, remove: {
                    model.launcher.clearToolKey(tool.id)
                    recordingToolID = nil
                    keyError = nil
                }, conflict: { keyError = "\($0) is reserved by macOS." }, record: { candidate in
                    if let message = model.launcher.assignToolKey(tool.id, candidate) {
                        keyError = message
                        recordingToolID = tool.id
                    } else {
                        recordingToolID = nil
                        keyError = nil
                    }
                })
            }
            HStack(spacing: Space.md) {
                Button("Edit") { library.reveal(tool.id) }
                    .accessibilityLabel("Show \(tool.manifest.name) in Finder")
                Button("Delete", role: .destructive) { delete(tool.id) }
            }
        }
        .padding(.horizontal, Space.md)
        .frame(minHeight: Self.rowHeight)
        .background(Color.yankRaised, in: RoundedRectangle(cornerRadius: Radius.sm))
        .offset(x: contentOffset)
        .overlay(alignment: layoutDirection == .leftToRight ? .trailing : .leading) {
            if showDelete {
                Button { delete(tool.id) } label: {
                    Label("Delete", systemImage: "trash")
                        .font(.system(size: TypeScale.control, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: RowSwipe.revealWidth)
                        .frame(maxHeight: .infinity)
                        .background(Color.yankDynamic(light: YankInk.danger.light, dark: YankInk.danger.light))
                }
                .buttonStyle(.plain)
                .clipShape(RoundedRectangle(cornerRadius: Radius.sm))
                .allowsHitTesting(!tracking)
            }
        }
        .clipped()
        .contentShape(Rectangle())
        .simultaneousGesture(drag(for: tool.id))
        .accessibilityAction(named: "Delete") { delete(tool.id) }
        .animation(tracking ? nil : YankMotion.quick(reduceMotion), value: offset)
    }

    private var builder: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Space.lg) {
                TextField("What should it do?", text: $prompt, axis: .vertical)
                    .textFieldStyle(.roundedBorder)
                    .lineLimit(3...6)
                HStack(spacing: Space.md) {
                    if model.launcher.needsWritingAISetup {
                        Button("Choose AI provider…") { configuringProvider = true }
                            .buttonStyle(.borderedProminent)
                    } else {
                        Button("Generate", action: generate)
                            .buttonStyle(.borderedProminent)
                            .disabled(generating || trying || prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                    if generating || trying {
                        ProgressView().controlSize(.small)
                    }
                    Spacer(minLength: 0)
                    Button("Back to list", action: showList)
                        .disabled(trying)
                }
                if let draft {
                    HStack(spacing: Space.md) {
                        Image(systemName: draft.manifest.icon)
                            .font(.system(size: TypeScale.input))
                            .frame(width: Space.xxl, height: Space.xxl)
                            .matchedGeometryEffect(id: draft.manifest.id, in: toolFlight)
                            .accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: Space.xxs) {
                            Text(draft.manifest.name)
                                .font(.system(size: TypeScale.body, weight: .semibold))
                            Text("Effect · \(draft.manifest.effect.rawValue)")
                                .font(.system(size: TypeScale.caption))
                                .foregroundStyle(.secondary)
                        }
                    }
                    codeBlock(draft.manifestDataText, label: "tool.json")
                    codeBlock(revealed, label: draft.manifest.entry.file)
                        .task(id: draft.approvalHash) { await reveal(draft.source) }
                    TextField("Sample input", text: $sample)
                        .textFieldStyle(.roundedBorder)
                    HStack(spacing: Space.md) {
                        Button {
                            builderRecording = true
                            builderKeyError = nil
                        } label: {
                            if let builderKey {
                                LauncherKeycaps(keys: builderKey.keycaps)
                            } else {
                                Text("Key")
                            }
                        }
                        .accessibilityLabel(builderKey.map { "Shortcut \($0.displayString)" } ?? "Record a shortcut")
                    }
                    if builderRecording {
                        recordingChrome(error: builderKeyError, canRemove: builderKey != nil, cancel: {
                            builderRecording = false
                            builderKeyError = nil
                        }, remove: {
                            builderKey = nil
                            builderRecording = false
                            builderKeyError = nil
                        }, conflict: { builderKeyError = "\($0) is reserved by macOS." }, record: { candidate in
                            if let message = model.launcher.toolKeyRejection(candidate, ignoring: nil) {
                                builderKeyError = message
                                builderRecording = true
                            } else {
                                builderKey = candidate
                                builderRecording = false
                                builderKeyError = nil
                            }
                        })
                    }
                    HStack(spacing: Space.md) {
                        Button("Try it", action: tryDraft)
                            .disabled(trying || generating)
                        Button("Save", action: saveDraft)
                            .disabled(trying || generating)
                    }
                    if !output.isEmpty {
                        Text(output)
                            .font(.system(size: TypeScale.body))
                            .fixedSize(horizontal: false, vertical: true)
                            .textSelection(.enabled)
                    }
                }
                if let error {
                    Text(error)
                        .foregroundStyle(Color.yankDanger)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .buttonStyle(.bordered)
    }

    private func codeBlock(_ text: String, label: String) -> some View {
        VStack(alignment: .leading, spacing: Space.xs) {
            Text(label)
                .font(.system(size: TypeScale.caption))
                .foregroundStyle(.secondary)
            ScrollView {
                Text(text.isEmpty ? " " : text)
                    .font(.system(size: TypeScale.caption, design: .monospaced))
                    .foregroundStyle(Color.yankCodeText)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
            }
            .frame(maxWidth: .infinity, minHeight: 96, maxHeight: 180)
            .padding(Space.md)
            .background(Color.yankRaised, in: RoundedRectangle(cornerRadius: Radius.sm))
        }
        .accessibilityElement(children: .combine)
    }

    private func showList() {
        generation += 1
        mode = .list
    }

    private func startBuilder(_ text: String) {
        generation += 1
        builderKey = nil
        builderRecording = false
        builderKeyError = nil
        recordingToolID = nil
        keyError = nil
        prompt = text
        draft = nil
        revealed = ""
        sample = ""
        output = ""
        error = nil
        generating = false
        trying = false
        mode = .builder
    }

    private func generate() {
        let text = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !generating else { return }
        generation += 1
        let token = generation
        generating = true
        error = nil
        output = ""
        Task {
            do {
                let written = try await YankToolAuthor.draft(for: text, settings: model.settings.launcherAI)
                guard token == generation else { return }
                revealed = ""
                draft = written
            } catch is CancellationError {
                return
            } catch {
                guard token == generation else { return }
                Log.app.error("Could not write a tool: \(error.localizedDescription, privacy: .private)")
                self.error = (error as? LocalizedError)?.errorDescription ?? "Could not write the tool."
            }
            if token == generation { generating = false }
        }
    }

    private func reveal(_ source: String) async {
        if reduceMotion || source.isEmpty {
            revealed = source
            return
        }
        revealed = ""
        let size = max(1, source.count / Self.revealSteps)
        var index = source.startIndex
        while index < source.endIndex {
            if Task.isCancelled { return }
            let end = source.index(index, offsetBy: size, limitedBy: source.endIndex) ?? source.endIndex
            index = end
            revealed = String(source[..<index])
            if index == source.endIndex { break }
            do {
                try await Task.sleep(for: Self.revealTick)
            } catch is CancellationError {
                return
            } catch {
                Log.app.error("Could not reveal the tool script.")
                revealed = source
                return
            }
        }
    }

    private func tryDraft() {
        guard let draft, !trying, !generating else { return }
        generation += 1
        let token = generation
        trying = true
        error = nil
        output = ""
        Task {
            defer { if generation == token { trying = false } }
            do {
                let inputs = try YankToolInputs.fromQuery(sample, manifest: draft.manifest)
                let request = YankToolReviewRequest(
                    id: draft.manifest.id, name: draft.manifest.name, description: draft.manifest.description,
                    effect: draft.manifest.effect, touches: draft.manifest.touches, source: draft.source,
                    hash: draft.approvalHash, isShortcutHandoff: draft.manifest.requiresPerRunApproval
                )
                let allowed = await library.approveIfNeeded(request) {}
                guard generation == token else { return }
                guard allowed else {
                    error = "The tool was not allowed."
                    return
                }
                let result = try await YankToolRunner.run(draft: draft, inputs: inputs)
                guard generation == token else { return }
                output = result.planText ?? "Done"
            } catch is CancellationError {
                return
            } catch {
                guard generation == token else { return }
                Log.app.error("Could not try a tool: \(error.localizedDescription, privacy: .private)")
                self.error = (error as? LocalizedError)?.errorDescription ?? "Could not try the tool."
            }
        }
    }

    private func saveDraft() {
        guard let draft else { return }
        do {
            try library.save(draft)
        } catch {
            Log.app.error("Could not save a tool: \(error.localizedDescription, privacy: .private)")
            self.error = (error as? LocalizedError)?.errorDescription ?? "Could not save the tool."
            return
        }
        let id = draft.manifest.id
        var note: String?
        if let builderKey { note = model.launcher.assignToolKey(id, builderKey) }
        if let note { library.report(note) }
        builderKey = nil
        builderRecording = false
        builderKeyError = nil
        withAnimation(YankMotion.navigation(reduceMotion)) {
            mode = .list
        }
    }

    private func keyButton(_ tool: YankLoadedTool) -> some View {
        Button {
            recordingToolID = tool.id
            keyError = nil
        } label: {
            if let key = tool.key {
                LauncherKeycaps(keys: key.candidate.keycaps)
            } else {
                Text("Key")
            }
        }
        .accessibilityLabel(tool.key.map { "Shortcut \($0.label) for \(tool.manifest.name)" }
            ?? "Record a shortcut for \(tool.manifest.name)")
    }

    private func shareMenu(_ tool: YankLoadedTool) -> some View {
        Button("Share link") { share(tool) }
        .disabled(sharingID == tool.id)
        .accessibilityLabel("Share \(tool.manifest.name)")
    }

    private func recordingChrome(
        error: String?,
        canRemove: Bool,
        cancel: @escaping () -> Void,
        remove: @escaping () -> Void,
        conflict: @escaping (String) -> Void,
        record: @escaping (ShortcutCandidate) -> Void
    ) -> some View {
        HStack(spacing: Space.md) {
            Text(error ?? "Press a shortcut")
                .foregroundStyle(error == nil ? Color.secondary : Color.yankDanger)
                .lineLimit(2)
            Spacer(minLength: 0)
            if canRemove { Button("Remove shortcut", action: remove) }
            Button("Cancel", action: cancel)
        }
        .font(.system(size: TypeScale.body))
        .background {
            KeyRecorder(isRecording: true, onRecord: { code, modifiers in
                record(ShortcutCandidate(keyCode: code, modifiers: modifiers))
            }, onConflict: { message in
                if let message { conflict(message) }
            }, onCancel: cancel)
            .frame(width: 0, height: 0)
            .accessibilityHidden(true)
        }
    }

    private func share(_ tool: YankLoadedTool) {
        guard sharingID == nil else { return }
        sharingID = tool.id
        Task {
            let result = await YankToolShare.share(tool, account: model.launcher.pushAccount)
            sharingID = nil
            library.report(result.message)
        }
    }

    private func delete(_ id: String) {
        revealedSwipe = nil
        swipe = nil
        swipeID = nil
        library.delete(id)
    }

    private func rowOffset(for id: String) -> CGFloat {
        let raw: CGFloat
        if swipeID == id, let swipe {
            raw = swipe.offset
        } else if revealedSwipe?.id == id {
            raw = revealedSwipe?.offset ?? 0
        } else {
            raw = 0
        }
        return raw < 0 ? raw : 0
    }

    private func drag(for id: String) -> some Gesture {
        DragGesture(minimumDistance: 8, coordinateSpace: .local)
            .onChanged { value in
                if swipeID != id {
                    let initial = revealedSwipe?.id == id ? revealedSwipe?.offset ?? 0 : 0
                    swipe = RowSwipe(initialOffset: initial)
                    swipeID = id
                    lastDrag = .zero
                    revealedSwipe = nil
                }
                let dx = value.translation.width - lastDrag.width
                let dy = value.translation.height - lastDrag.height
                lastDrag = value.translation
                swipe?.advance(dx: dx, dy: dy)
            }
            .onEnded { _ in
                let ended = swipe?.end() ?? .close
                swipe = nil
                swipeID = nil
                lastDrag = .zero
                switch ended {
                case .commit(.delete):
                    delete(id)
                case .reveal(.delete):
                    revealedSwipe = ToolSwipeReveal(id: id, offset: RowSwipe.Action.delete.revealOffset)
                default:
                    revealedSwipe = nil
                }
            }
    }
}

private extension YankToolDraft {
    var manifestDataText: String {
        guard let text = String(data: manifestData, encoding: .utf8) else {
            Log.app.error("Could not read a tool manifest as text.")
            return ""
        }
        return text
    }
}
