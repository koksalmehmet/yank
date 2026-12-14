// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import SwiftUI

enum YankAddDeviceChoice: CaseIterable {
    case icloud, server

    var title: String {
        switch self {
        case .icloud: "iCloud"
        case .server: "Your Yank server"
        }
    }

    var detail: String {
        switch self {
        case .icloud: "Mac, iPhone and iPad with the same Apple Account."
        case .server: "Mac, iPhone, iPad, Windows, Android, Linux and the web."
        }
    }
}

struct YankAddDeviceSheet: View {
    static let title = "How do you want to sync?"

    let onCancel: () -> Void
    let onContinue: (YankAddDeviceChoice) -> Void

    @State var choice: YankAddDeviceChoice

    private static let width: CGFloat = 420

    var body: some View {
        VStack(alignment: .leading, spacing: Space.xl) {
            Text(Self.title)
                .font(.yankHeading(TypeScale.title))
                .accessibilityAddTraits(.isHeader)
            VStack(spacing: Space.sm) {
                ForEach(YankAddDeviceChoice.allCases, id: \.self) { option in
                    optionRow(option)
                }
            }
            HStack(spacing: Space.md) {
                Spacer()
                Button("Cancel", action: onCancel)
                    .buttonStyle(YankButtonStyle())
                    .keyboardShortcut(.cancelAction)
                Button("Continue") { onContinue(choice) }
                    .buttonStyle(YankButtonStyle(role: .primary))
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(Space.xxxl)
        .frame(width: Self.width)
    }

    private func optionRow(_ option: YankAddDeviceChoice) -> some View {
        let selected = choice == option
        return Button { choice = option } label: {
            HStack(spacing: Space.lg) {
                Image(systemName: selected ? "largecircle.fill.circle" : "circle")
                    .foregroundStyle(selected ? Color.yankText : .yankTextTertiary)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: Space.xxs) {
                    Text(option.title)
                        .font(.yankBody(TypeScale.body, weight: .bold))
                    Text(option.detail)
                        .font(.yankBody(TypeScale.caption))
                        .foregroundStyle(Color.yankTextTertiary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
            }
            .padding(Space.lg)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.yankSubtleFill, in: RoundedRectangle(cornerRadius: Radius.md))
            .overlay {
                RoundedRectangle(cornerRadius: Radius.md)
                    .strokeBorder(selected ? Color.yankHighlight : Color.yankHairline, lineWidth: selected ? Stroke.focusRing : Hairline.width)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}
