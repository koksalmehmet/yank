// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import SwiftUI

enum YankAddDeviceChoice: CaseIterable {
    case icloud, server

    var title: String {
        switch self {
        case .icloud: "iPhone, iPad or another Mac"
        case .server: "Windows, Android, Linux or a browser"
        }
    }

    var detail: String {
        switch self {
        case .icloud: "Through iCloud. Nothing to set up."
        case .server: "Through your Yank server."
        }
    }
}

struct YankAddDeviceSheet: View {
    let onCancel: () -> Void
    let onContinue: (YankAddDeviceChoice) -> Void

    @State private var choice = YankAddDeviceChoice.icloud

    private static let width: CGFloat = 420

    var body: some View {
        VStack(alignment: .leading, spacing: Space.xl) {
            Text("What are you adding?")
                .font(.system(size: TypeScale.input, weight: .semibold))
                .accessibilityAddTraits(.isHeader)
            VStack(spacing: Space.sm) {
                ForEach(YankAddDeviceChoice.allCases, id: \.self) { option in
                    optionRow(option)
                }
            }
            HStack(spacing: Space.md) {
                Spacer()
                Button("Cancel", action: onCancel)
                    .keyboardShortcut(.cancelAction)
                Button("Continue") { onContinue(choice) }
                    .buttonStyle(.borderedProminent)
                    .tint(Color.yankAmber)
                    .foregroundStyle(Color.yankAmberInk)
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
                    .foregroundStyle(selected ? Color.yankAmber : .secondary)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: Space.xxs) {
                    Text(option.title)
                    Text(option.detail)
                        .font(.system(size: TypeScale.caption))
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
            }
            .padding(Space.lg)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.yankSubtleFill, in: RoundedRectangle(cornerRadius: Radius.md))
            .overlay {
                RoundedRectangle(cornerRadius: Radius.md)
                    .strokeBorder(selected ? Color.yankAmber : Color.yankHairline, lineWidth: selected ? Stroke.focusRing : Hairline.width)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}
