// SPDX-FileCopyrightText: 2026 Samir Patil and the Buffer contributors
// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only AND MIT

import SwiftUI
import Translation

struct LauncherToneCardView: View {
    let state: ToneCardState
    let maxHeight: CGFloat
    let onSelectTone: (WritingTone) -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: Space.md) {
                Image(systemName: "slider.horizontal.3")
                    .font(.system(size: TypeScale.title))
                    .foregroundStyle(Color.yankTextTertiarySelected)
                    .accessibilityHidden(true)
                Text("Change tone")
                    .font(.system(size: TypeScale.input, weight: .semibold))
                    .accessibilityAddTraits(.isHeader)
                Spacer(minLength: 0)
                Text(LauncherSelectionText.preview(state.selection.text))
                    .font(.system(size: TypeScale.control))
                    .foregroundStyle(Color.yankTextTertiarySelected)
                    .lineLimit(1)
                LauncherHiddenLabel(count: state.hiddenCount)
            }
            .padding(.horizontal, Space.xl)
            .padding(.top, Space.lg)
            .padding(.bottom, Space.md)

            Picker("Tone", selection: Binding(
                get: { state.selectedTone },
                set: { onSelectTone($0) }
            )) {
                ForEach(WritingTone.allCases) { tone in
                    Text(tone.title).tag(tone)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .padding(.horizontal, Space.xl)
            .padding(.bottom, Space.lg)

            LauncherRule()

            ScrollView {
                ZStack(alignment: .topLeading) {
                    switch state.phase {
                    case .working:
                        HStack(spacing: Space.sm) {
                            ProgressView().controlSize(.small).accessibilityHidden(true)
                            Text("Rewriting…")
                                .font(.system(size: TypeScale.body))
                                .foregroundStyle(.secondary)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .id("working")
                        .transition(.opacity)
                    case let .ready(text):
                        Text(text)
                            .font(.system(size: TypeScale.body))
                            .lineSpacing(LauncherLayout.fullTextLineSpacing)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .id("ready-\(state.selectedTone.rawValue)-\(state.transitionVersion)")
                            .transition(.opacity)
                    case let .failed(message):
                        Label(message, systemImage: "exclamationmark.circle")
                            .font(.system(size: TypeScale.body))
                            .foregroundStyle(Color.yankDanger)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .id("failed-\(message)")
                            .transition(.opacity)
                    }
                }
                .animation(
                    reduceMotion ? nil : .easeInOut(duration: MotionDuration.state),
                    value: state.phase
                )
                .padding(.horizontal, Space.xl)
                .padding(.vertical, Space.lg)
            }
            .frame(minHeight: 88, maxHeight: min(maxHeight, 220))
            if let meter = state.meter {
                LauncherTokenMeter(input: meter)
                    .padding(.horizontal, Space.xl)
                    .padding(.bottom, Space.sm)
            }
        }
    }
}

struct LauncherLearningTranslationView: View {
    let state: TranslationLearningState

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var underlinesDrawn = false

    var body: some View {
        VStack(spacing: 0) {
            LauncherRule()
            ScrollView {
                VStack(alignment: .leading, spacing: Space.sm) {
                    ForEach(Array(state.document.lines.enumerated()), id: \.offset) { _, line in
                        if line.isEmpty {
                            Spacer().frame(height: Space.sm)
                        } else {
                            LearningTextFlowLayout(horizontalSpacing: Space.xs, lineSpacing: Space.sm) {
                                ForEach(line) { cluster in
                                    clusterView(cluster)
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                }
                .padding(.horizontal, Space.xl)
                .padding(.vertical, Space.md)
            }
            .frame(height: LauncherLayout.previewHeight)

            if let word = state.activeWord {
                LauncherRule()
                HStack(spacing: Space.sm) {
                    Text(word.word)
                        .font(.system(size: TypeScale.control, weight: .semibold))
                        .foregroundStyle(AppTheme.active.foreground)
                    Text("—")
                        .foregroundStyle(Color.yankTextTertiarySelected)
                    Text(word.meaning)
                        .font(.system(size: TypeScale.control))
                        .foregroundStyle(Color.primary)
                        .lineLimit(2)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, Space.xl)
                .padding(.vertical, Space.sm)
                .id(word.id)
                .transition(.opacity)
                .animation(YankMotion.quick(reduceMotion), value: state.activeWordIndex)
            } else if !state.document.annotatedWords.isEmpty {
                LauncherRule()
                HStack(spacing: Space.sm) {
                    Text("Hover or press ← → on underlined words for meanings")
                        .font(.system(size: TypeScale.caption))
                        .foregroundStyle(Color.yankTextTertiarySelected)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, Space.xl)
                .padding(.vertical, Space.xs)
            }
        }
        .onChange(of: state.words) { _, words in
            guard !words.isEmpty else {
                underlinesDrawn = false
                return
            }
            if reduceMotion {
                underlinesDrawn = true
            } else {
                underlinesDrawn = false
                Task { @MainActor in
                    await Task.yield()
                    underlinesDrawn = true
                }
            }
        }
        .onAppear {
            if !state.words.isEmpty {
                underlinesDrawn = true
            }
        }
    }

    private func clusterView(_ cluster: LearningTextCluster) -> some View {
        HStack(spacing: 0) {
            ForEach(cluster.pieces) { piece in
                switch piece {
                case let .plain(_, text):
                    Text(text)
                        .font(.system(size: TypeScale.body))
                case let .annotated(_, text, word, index):
                    let active = state.activeWordIndex == index
                    Text(text)
                        .font(.system(size: TypeScale.body))
                        .padding(.horizontal, 1)
                        .background {
                            if active {
                                RoundedRectangle(cornerRadius: Radius.xs)
                                    .fill(AppTheme.active.selectionFill)
                            }
                        }
                        .overlay(alignment: .bottom) {
                            LearningWordUnderline(
                                drawn: underlinesDrawn,
                                delay: Double(index) * 0.05,
                                active: active,
                                reduceMotion: reduceMotion
                            )
                        }
                        .onHover { hovering in
                            if hovering {
                                state.hoveredWordIndex = index
                            } else if state.hoveredWordIndex == index {
                                state.hoveredWordIndex = nil
                            }
                        }
                        .help(word.meaning)
                        .accessibilityLabel("\(text), meaning: \(word.meaning)")
                }
            }
        }
    }
}

private struct LearningWordUnderline: View {
    let drawn: Bool
    let delay: Double
    let active: Bool
    let reduceMotion: Bool

    var body: some View {
        GeometryReader { proxy in
            Path { path in
                let y = proxy.size.height - 0.75
                path.move(to: CGPoint(x: 0, y: y))
                path.addLine(to: CGPoint(x: proxy.size.width, y: y))
            }
            .trim(from: 0, to: reduceMotion || drawn ? 1 : 0)
            .stroke(
                active ? AppTheme.active.foreground : AppTheme.active.foreground.opacity(0.75),
                style: StrokeStyle(lineWidth: active ? 2 : 1.5, lineCap: .round)
            )
            .animation(
                reduceMotion ? nil : .easeOut(duration: MotionDuration.present).delay(delay),
                value: drawn
            )
        }
        .allowsHitTesting(false)
    }
}

private struct LearningTextFlowLayout: Layout {
    let horizontalSpacing: CGFloat
    let lineSpacing: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxWidth = proposal.width ?? .infinity
        var x: CGFloat = 0
        var y: CGFloat = 0
        var lineHeight: CGFloat = 0
        var maxLineWidth: CGFloat = 0

        for subview in subviews {
            let size = subview.sizeThatFits(ProposedViewSize(width: maxWidth, height: nil))
            if x > 0 && x + size.width > maxWidth {
                maxLineWidth = max(maxLineWidth, x - horizontalSpacing)
                x = 0
                y += lineHeight + lineSpacing
                lineHeight = 0
            }
            x += size.width + horizontalSpacing
            lineHeight = max(lineHeight, size.height)
        }
        if x > 0 {
            maxLineWidth = max(maxLineWidth, x - horizontalSpacing)
        }
        return CGSize(width: proposal.width ?? maxLineWidth, height: y + lineHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let maxWidth = bounds.width
        var x = bounds.minX
        var y = bounds.minY
        var lineHeight: CGFloat = 0

        for subview in subviews {
            let size = subview.sizeThatFits(ProposedViewSize(width: maxWidth, height: nil))
            if x > bounds.minX && x + size.width > bounds.maxX {
                x = bounds.minX
                y += lineHeight + lineSpacing
                lineHeight = 0
            }
            subview.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(width: size.width, height: size.height))
            x += size.width + horizontalSpacing
            lineHeight = max(lineHeight, size.height)
        }
    }
}

@available(macOS 15.0, *)
struct LauncherLearningLanguagesRow: View {
    let settings: SettingsManager
    @State private var languages: [LanguageOption] = []
    @State private var isChoosing = false

    private struct LanguageOption: Identifiable {
        let id: String
        let name: String
    }

    private var summary: String {
        let chosen = settings.learningLanguages
            .map(languageName)
            .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        if chosen.isEmpty { return "None" }
        return chosen.joined(separator: ", ")
    }

    var body: some View {
        YankSettingsRow(.learningLanguages) {
            Text(summary)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.tail)
            Button("Choose…") { isChoosing = true }
                .accessibilityLabel("Choose languages you’re learning")
        }
        .task {
            let supported = await Self.supportedLanguages()
            var byCode: [String: String] = [:]
            for language in supported {
                let code = language.languageCode?.identifier ?? language.minimalIdentifier
                if byCode[code] == nil {
                    byCode[code] = languageName(code)
                }
            }
            languages = byCode.map { LanguageOption(id: $0.key, name: $0.value) }
                .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        }
        .sheet(isPresented: $isChoosing) {
            LearningLanguagesSheet(settings: settings, languages: languages, languageName: languageName)
        }
    }

    private nonisolated static func supportedLanguages() async -> [Locale.Language] {
        await LanguageAvailability().supportedLanguages
    }

    private func languageName(_ identifier: String) -> String {
        Locale.current.localizedString(forIdentifier: identifier) ?? identifier
    }

    private struct LearningLanguagesSheet: View {
        let settings: SettingsManager
        let languages: [LanguageOption]
        let languageName: (String) -> String
        @Environment(\.dismiss) private var dismiss
        @State private var query = ""

        private var allOptions: [LanguageOption] {
            var known = Set(languages.map(\.id))
            var list = languages
            for saved in settings.learningLanguages where !known.contains(saved) {
                known.insert(saved)
                list.append(LanguageOption(id: saved, name: languageName(saved)))
            }
            return list.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        }

        private var filtered: [LanguageOption] {
            let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !term.isEmpty else { return allOptions }
            return allOptions.filter {
                $0.name.localizedStandardContains(term) || $0.id.localizedStandardContains(term)
            }
        }

        var body: some View {
            VStack(alignment: .leading, spacing: Space.lg) {
                Text("I’m learning")
                    .font(.system(size: TypeScale.input, weight: .semibold))
                    .accessibilityAddTraits(.isHeader)
                TextField("Search languages", text: $query)
                    .textFieldStyle(.roundedBorder)
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(filtered) { option in
                            let selected = settings.learningLanguages.contains(option.id)
                            Toggle(isOn: Binding(
                                get: { selected },
                                set: { _ in settings.toggleLearningLanguage(option.id) }
                            )) {
                                Text(option.name)
                                    .font(.system(size: TypeScale.body))
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                            .toggleStyle(.checkbox)
                            .padding(.horizontal, Space.lg)
                            .padding(.vertical, Space.sm)
                            if option.id != filtered.last?.id { YankSettingsRule() }
                        }
                    }
                    .background(Color.yankRaised)
                    .clipShape(RoundedRectangle(cornerRadius: Radius.md))
                }
                HStack {
                    if !settings.learningLanguages.isEmpty {
                        Button("Clear all") { settings.setLearningLanguages([]) }
                    }
                    Spacer()
                    Button("Done") { dismiss() }
                        .keyboardShortcut(.defaultAction)
                }
            }
            .padding(Space.xxxl)
            .frame(width: 420, height: 360)
        }
    }
}
