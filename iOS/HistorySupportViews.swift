// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import SwiftUI

struct FeedbackCapsule: View {
    let message: String
    var symbol: String = "checkmark"
    var isError: Bool = false

    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(spacing: Space.sm) {
            Image(systemName: symbol)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(isError ? Color.yankDanger : .primary)
                .symbolEffect(.bounce, value: !reduceMotion)
            Text(message)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(isError ? Color.yankDanger : .primary)
                .lineLimit(1)
        }
        .padding(.horizontal, 16)
        .frame(height: IOSMetric.copiedCapsuleHeight)
        .background(capsuleSurface)
        .shadow(color: .black.opacity(0.14), radius: 14, y: 6)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(message)
    }

    @ViewBuilder private var capsuleSurface: some View {
        if reduceTransparency {
            Capsule()
                .fill(Color.yankRaised)
                .overlay(Capsule().strokeBorder(Color.yankHairline, lineWidth: Hairline.width))
        } else if #available(iOS 26.0, *) {
            Capsule()
                .fill(Color.yankRaised.opacity(0.72))
                .glassEffect(.regular, in: .capsule)
        } else {
            Capsule()
                .fill(.regularMaterial)
                .overlay(Capsule().strokeBorder(Color.yankHairline, lineWidth: Hairline.width))
        }
    }
}

extension View {
    func clipAccessibility(label: String, isSelected: Bool, action: String) -> some View {
        accessibilityElement(children: .ignore)
            .accessibilityLabel(label)
            .accessibilityHint(action)
            .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : [.isButton])
    }
}

enum IOSDeviceWords {
    @MainActor static var name: String {
        UIDevice.current.userInterfaceIdiom == .pad ? "iPad" : "iPhone"
    }

    @MainActor static var thisDevice: String { thisDevice(named: name) }

    @MainActor static var onThisDevice: String { onThisDevice(named: name) }

    static func thisDevice(named deviceName: String) -> String { "This \(deviceName)" }

    static func onThisDevice(named deviceName: String) -> String { "this \(deviceName)" }

    static let iCloudSignInPath = "Settings, then your name, then iCloud."

    static func familyLabel(_ platform: SyncDevicePlatform) -> String {
        switch platform {
        case .macOS: "Mac"
        case .iOS: "iPhone or iPad"
        case .windows: "Windows"
        case .android: "Android"
        case .linux: "Linux"
        case .web: "Browser"
        case .other(let raw): raw.isEmpty ? "Device" : raw
        }
    }
}

@MainActor
enum AppSettingsLink {
    /// Opens this app’s page in Settings. Use it only for a setting that lives on that page.
    static func openAppSettings() {
        if let url = URL(string: UIApplication.openSettingsURLString) {
            UIApplication.shared.open(url)
        }
    }

    static func openNotificationSettings() {
        if let url = URL(string: UIApplication.openNotificationSettingsURLString) {
            UIApplication.shared.open(url)
        }
    }
}

struct ICloudSignedOutBanner: View {
    let isRestricted: Bool
    let onUseWithoutICloud: () -> Void

    private static let signedOutMessage = "Yank works without iCloud. \(IOSDeviceWords.iCloudSignInPath)"

    private var message: String {
        isRestricted ? SyncFailure(kind: .accountRestricted).message : Self.signedOutMessage
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Space.sm) {
            HStack(alignment: .top, spacing: Space.md) {
                Image(systemName: "icloud.slash")
                    .font(.yank(.footnote, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                Text(message)
                    .font(.yank(.footnote))
                    .foregroundStyle(.primary)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
            }
            Button("Use Without iCloud", action: onUseWithoutICloud)
            .buttonStyle(.bordered)
            .font(.yank(.footnote, weight: .semibold))
            .frame(minHeight: ControlTarget.touch)
        }
        .padding(.horizontal, Space.xl)
        .padding(.vertical, Space.sm)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(.secondarySystemBackground))
        .overlay(
            Rectangle().frame(height: Hairline.width).foregroundColor(Color.yankHairline),
            alignment: .bottom
        )
        .accessibilityElement(children: .contain)
    }
}

struct SyncProgressLine: View {
    let clipsReceived: Int

    var body: some View {
        HStack(spacing: Space.md) {
            ProgressView()
                .controlSize(.small)
                .accessibilityHidden(true)
            Text(SyncCopy.receivedSoFar(clipsReceived))
                .font(.yank(.footnote))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, Space.xl)
        .padding(.vertical, Space.sm)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(.secondarySystemBackground))
        .overlay(
            Rectangle().frame(height: Hairline.width).foregroundColor(Color.yankHairline),
            alignment: .bottom
        )
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(SyncCopy.syncingYourClipsLabel)
        .accessibilityValue(SyncCopy.receivedCount(clipsReceived))
    }
}

struct PasteDeniedBanner: View {
    private static let message = "Paste from other apps is off in Settings."

    var body: some View {
        HStack(spacing: Space.md) {
            Image(systemName: "doc.on.clipboard")
                .font(.yank(.footnote, weight: .semibold))
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            Text(Self.message)
                .font(.yank(.footnote))
                .foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            Button(SyncCopy.openSettingsTitle, action: AppSettingsLink.openAppSettings)
                .buttonStyle(.bordered)
                .controlSize(.small)
        }
        .padding(.horizontal, Space.xl)
        .padding(.vertical, Space.sm)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(.secondarySystemBackground))
        .overlay(
            Rectangle().frame(height: Hairline.width).foregroundColor(Color.yankHairline),
            alignment: .bottom
        )
        .accessibilityElement(children: .contain)
    }
}
