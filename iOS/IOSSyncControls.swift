// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Accessibility
import SwiftUI
import UniformTypeIdentifiers

enum IOSSyncColors {
    static let ink = Color.yankDynamic(light: YankInk.surface.dark, dark: YankInk.surface.light)
    static let selected = Color.yankDynamic(light: 0xFFFFFF, dark: YankInk.raised.dark)
    static let secondary = Color.yankDynamic(light: 0x67625A, dark: 0xC4BCB2)
    static let disabled = Color.yankDynamic(light: 0x6F695F, dark: 0xC4BCB2)
    private static let defaultEdgeOpacity = 0.22
    private static let increasedContrastEdgeOpacity = 0.60

    static func edge(_ contrast: ColorSchemeContrast, opacity: Double = defaultEdgeOpacity) -> Color {
        ink.opacity(contrast == .increased ? increasedContrastEdgeOpacity : opacity)
    }

    static func line(_ contrast: ColorSchemeContrast) -> CGFloat {
        contrast == .increased ? 1 : Hairline.width
    }
}

/// Puts a secret on the pasteboard for this device only, out of pasteboard history, and lets it expire.
@MainActor
enum IOSConcealedPasteboard {
    private static let lifetime: TimeInterval = 120

    static func copy(_ text: String) {
        UIPasteboard.general.setItems([[
            UTType.plainText.identifier: text,
            ConcealedPasteboardType.concealed: "",
            ConcealedPasteboardType.transient: ""
        ]], options: [.localOnly: true, .expirationDate: Date().addingTimeInterval(lifetime)])
    }
}

struct IOSSyncSegments<Value: Hashable>: View {
    private var minimumLabelScale: CGFloat { 0.8 }
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.isEnabled) private var enabled

    let title: String
    let options: [Value]
    let selection: Value
    let label: (Value) -> String
    let select: (Value) -> Void

    var body: some View {
        HStack(spacing: 0) {
            ForEach(options, id: \.self) { option in
                Button {
                    select(option)
                } label: {
                    Text(label(option))
                        .font(.yank(.footnote))
                        .lineLimit(1)
                        .minimumScaleFactor(minimumLabelScale)
                        .foregroundStyle(enabled ? IOSSyncColors.ink : IOSSyncColors.disabled)
                        .frame(minWidth: 0, maxWidth: .infinity)
                        .frame(minHeight: ControlTarget.touch - 2 * Space.xxs)
                        .background {
                            if selection == option {
                                Capsule()
                                    .fill(IOSSyncColors.selected)
                                    .strokeBorder(contrast == .increased ? IOSSyncColors.ink : IOSSyncColors.edge(contrast),
                                                  lineWidth: IOSSyncColors.line(contrast))
                            }
                        }
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(selection == option ? .isSelected : [])
            }
        }
        .padding(Space.xxs)
        .background(Color.yankSubtleFill, in: Capsule())
        .accessibilityElement(children: .contain)
        .accessibilityLabel(title)
        .accessibilityValue(label(selection))
    }
}

struct IOSSyncButtonStyle: ButtonStyle {
    enum Kind { case neutral, primary, destructive }
    private static let pressedOpacity = 0.78

    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.isEnabled) private var enabled
    @Environment(\.colorScheme) private var scheme

    var kind: Kind = .neutral
    var theme: AppTheme = .amber

    private var foreground: Color {
        guard enabled else { return IOSSyncColors.disabled }
        switch kind {
        case .neutral: return IOSSyncColors.ink
        case .primary: return theme.onAccent
        case .destructive: return scheme == .dark ? AppTheme.amber.onAccent : .white
        }
    }

    private var background: Color {
        guard enabled else { return .yankSubtleFill }
        switch kind {
        case .neutral: return .yankRaised
        case .primary: return theme.color
        case .destructive: return .yankDanger
        }
    }

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.yank(.body))
            .multilineTextAlignment(.center)
            .foregroundStyle(foreground)
            .padding(.horizontal, Space.sm)
            .frame(minWidth: 0, maxWidth: .infinity, minHeight: ControlTarget.touch)
            .background(background, in: Capsule())
            .overlay {
                Capsule().strokeBorder(IOSSyncColors.edge(contrast), lineWidth: IOSSyncColors.line(contrast))
            }
            .opacity(configuration.isPressed ? Self.pressedOpacity : 1)
            .contentShape(Capsule())
    }
}

struct IOSSyncField<Field: Hashable>: View {
    private var fieldEdgeOpacity: Double { 0.58 }
    @Environment(\.colorSchemeContrast) private var contrast
    @ScaledMetric(relativeTo: .body) private var codeSize = 15.0

    let title: String
    @Binding var text: String
    var secure = false
    var code = false
    var address = false
    var acceptsRecoveryNote = false
    var issue: String?
    var scan: (() -> Void)?
    var scanUnavailable = false
    let focus: FocusState<Field?>.Binding
    let field: Field
    var submit: () -> Void = {}
    var edited: () -> Void = {}

    private var entry: Binding<String> {
        Binding(get: { text }, set: { newText in
            guard newText != text else { return }
            if code {
                let lines = newText.split(whereSeparator: \.isNewline)
                let pastedCode = acceptsRecoveryNote && lines.count == 2
                    && lines[0].hasPrefix("Yank recovery key for ") ? String(lines[1]) : newText
                let additions = pastedCode.difference(from: text).insertions.count
                text = additions > 1 || pastedCode != newText
                    ? YankSyncPresentation.groupedCode(pastedCode) : pastedCode.uppercased()
            } else {
                text = newText
            }
            edited()
        })
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Space.sm) {
            Text(title)
                .font(.yank(.footnote))
                .accessibilityHidden(true)
            HStack(spacing: 0) {
                Group {
                    if secure {
                        SecureField(title, text: entry, prompt: Text(title))
                    } else {
                        TextField(title, text: entry, prompt: Text(title))
                    }
                }
                .focused(focus, equals: field)
                .accessibilityLabel(title)
                .modifier(IOSSyncFieldValue(text: text, secure: secure, code: code, issue: issue))
                .font(code ? .system(size: codeSize, design: .monospaced) : .yank(.body))
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .keyboardType(address ? .URL : .default)
                .submitLabel(.go)
                .onSubmit(submit)
                .padding(.leading, Space.lg)
                .padding(.trailing, scan == nil ? Space.lg : 0)
                if let scan {
                    Button(action: scan) {
                        Image(systemName: "qrcode.viewfinder")
                            .font(.yank(.body))
                            .foregroundStyle(IOSSyncColors.secondary)
                            .frame(width: ControlTarget.touch, height: ControlTarget.touch)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Scan QR Code")
                }
            }
            .frame(minHeight: ControlTarget.touch)
            .background(Color.yankRaised, in: RoundedRectangle(cornerRadius: Radius.md))
            .overlay {
                RoundedRectangle(cornerRadius: Radius.md)
                    .strokeBorder(issue != nil ? Color.yankDanger : focus.wrappedValue == field ? AppTheme.amber.foreground
                                  : IOSSyncColors.edge(contrast, opacity: fieldEdgeOpacity),
                                  lineWidth: focus.wrappedValue == field ? Stroke.focusRing : 1)
                    .allowsHitTesting(false)
            }
            if scanUnavailable {
                Text(IOSPairingCamera.unavailableMessage)
                    .font(.yank(.footnote))
                    .foregroundStyle(IOSSyncColors.secondary)
                    .onAppear { AccessibilityNotification.Announcement(IOSPairingCamera.unavailableMessage).post() }
            }
            if let issue {
                Text(issue)
                    .font(.yank(.footnote))
                    .foregroundStyle(Color.yankDanger)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .onChange(of: focus.wrappedValue == field) { _, focused in
            if code && !focused { text = YankSyncPresentation.groupedCode(text) }
        }
        .onChange(of: issue) { _, issue in
            if let issue { AccessibilityNotification.Announcement(issue).post() }
        }
    }
}

private struct IOSSyncFieldValue: ViewModifier {
    let text: String
    let secure: Bool
    let code: Bool
    let issue: String?

    func body(content: Content) -> some View {
        if secure {
            let masked = String(repeating: "•", count: text.count)
            content.accessibilityValue(Text(issue.map { "\(masked), Invalid, \($0)" } ?? masked))
        } else if let issue {
            content.accessibilityValue(Text("\(spokenText), Invalid, \(issue)"))
        } else if code {
            content.accessibilityValue(spokenText)
        } else {
            content
        }
    }

    private var spokenText: Text {
        guard code else { return Text(text) }
        let groups = YankSyncPresentation.groupedCode(text).split(separator: " ")
        guard let first = groups.first else { return Text("") }
        return groups.dropFirst().reduce(Text(String(first)).speechSpellsOutCharacters()) { value, group in
            Text("\(value), \(Text(String(group)).speechSpellsOutCharacters())")
        }
    }
}

struct IOSSyncPageLayout<Main: View, Bar: View>: View {
    let centered: Bool
    @ViewBuilder let content: () -> Main
    @ViewBuilder let bar: () -> Bar

    var body: some View {
        GeometryReader { geometry in
            ScrollView {
                VStack(spacing: Space.lg) {
                    if centered { Spacer(minLength: 0) }
                    content()
                    if centered { Spacer(minLength: 0) }
                }
                .frame(maxWidth: .infinity)
                .padding(.horizontal, Space.xxl)
                .padding(.top, centered ? 0 : Space.xxl)
                .frame(minHeight: centered ? geometry.size.height : 0)
            }
            .scrollDismissesKeyboard(.interactively)
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            bar()
                .padding(.horizontal, Space.xxl)
                .padding(.bottom, Space.xxl)
                .background(Color.yankSurface)
        }
        .background(Color.yankSurface.ignoresSafeArea())
    }
}
