// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import CoreText
import Foundation
import SwiftUI
#if os(macOS)
import AppKit
typealias YankPlatformColor = NSColor
#else
import UIKit
typealias YankPlatformColor = UIColor
#endif

enum AppTheme: String, CaseIterable, Identifiable {
    case amber, terracotta, rose, plum, indigo, teal, forest, graphite

    var id: String { rawValue }
    var color: Color { .yankHighlight }
    var onAccent: Color { .yankInk }
    var foreground: Color { .yankText }
    var selectionFill: Color { .yankTint }

    static func from(id: String?) -> AppTheme {
        AppTheme(rawValue: id ?? "") ?? .amber
    }
}

extension YankPlatformColor {
    convenience init(yankRGB rgb: Int, alpha: CGFloat = 1) {
        let red = CGFloat((rgb >> 16) & 0xFF) / 255
        let green = CGFloat((rgb >> 8) & 0xFF) / 255
        let blue = CGFloat(rgb & 0xFF) / 255
        #if os(macOS)
        self.init(srgbRed: red, green: green, blue: blue, alpha: alpha)
        #else
        self.init(red: red, green: green, blue: blue, alpha: alpha)
        #endif
    }

    static func yankDynamic(
        light: Int, dark: Int, lightAlpha: CGFloat = 1, darkAlpha: CGFloat = 1
    ) -> YankPlatformColor {
        #if os(macOS)
        NSColor(name: nil) { appearance in
            let isDark = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            return NSColor(yankRGB: isDark ? dark : light, alpha: isDark ? darkAlpha : lightAlpha)
        }
        #else
        UIColor { traits in
            let isDark = traits.userInterfaceStyle == .dark
            return UIColor(yankRGB: isDark ? dark : light, alpha: isDark ? darkAlpha : lightAlpha)
        }
        #endif
    }

    static func yankDynamic(_ pair: (light: Int, dark: Int)) -> YankPlatformColor {
        yankDynamic(light: pair.light, dark: pair.dark)
    }

    static var yankCard: YankPlatformColor { yankDynamic(YankInk.raised) }
    static var yankText: YankPlatformColor { yankDynamic(light: YankInk.ink, dark: YankInk.sand) }
    static var yankSecondary: YankPlatformColor { yankDynamic(YankInk.secondary) }
    static var yankGround: YankPlatformColor { YankPlatformColor(yankRGB: YankInk.midnight) }
    static var yankSand: YankPlatformColor { YankPlatformColor(yankRGB: YankInk.sand) }
    static var yankHighlight: YankPlatformColor { YankPlatformColor(yankRGB: YankInk.tangerine) }
    static var yankInk: YankPlatformColor { YankPlatformColor(yankRGB: YankInk.ink) }
    static var yankWhiteWash: YankPlatformColor { YankPlatformColor.white.withAlphaComponent(0.10) }
    static var yankDivider: YankPlatformColor {
        yankDynamic(light: YankInk.sandDark, dark: YankInk.sand, darkAlpha: 0.10)
    }

    static var yankCardShadow: YankPlatformColor {
        yankDynamic(light: YankInk.ink, dark: 0, lightAlpha: 0.25, darkAlpha: 0.7)
    }

    #if os(iOS)
    static var yankKeyboard: UIColor { yankDynamic(YankInk.keyboard) }
    static var yankKeyShadow: UIColor { yankInk.withAlphaComponent(0.25) }
    #endif
}

extension Color {
    static func yankDynamic(light: Int, dark: Int) -> Color {
        Color(YankPlatformColor.yankDynamic(light: light, dark: dark))
    }

    static let yankSurface = Color(YankPlatformColor.yankDynamic(YankInk.surface))
    static let yankRaised = Color(YankPlatformColor.yankCard)
    static let yankText = Color(YankPlatformColor.yankText)
    static let yankTextTertiary = Color(YankPlatformColor.yankSecondary)
    static let yankCodeText = yankText
    static let yankHairline = Color(YankPlatformColor.yankDivider)
    static let yankSubtleFill = Color(YankPlatformColor.yankDynamic(
        light: YankInk.sandDark, dark: YankInk.sand, darkAlpha: 0.08))
    static let yankControlBorder = Color(YankPlatformColor.yankDynamic(YankInk.controlBorder))
    static let yankGround = Color(YankPlatformColor.yankGround)
    static let yankSand = Color(YankPlatformColor.yankSand)
    static let yankHighlight = Color(YankPlatformColor.yankHighlight)
    static let yankInk = Color(YankPlatformColor.yankInk)
    static let yankTint = Color(YankPlatformColor.yankDynamic(YankInk.tint))
    static let yankWhiteWash = Color(YankPlatformColor.yankWhiteWash)
    static let yankCardShadow = Color(YankPlatformColor.yankCardShadow)
    static let yankPlaceholderFill = yankSubtleFill
    static let yankSubtleBorder = yankControlBorder
    static let yankMultiSelect = yankTint
    static let yankBookmark = yankText
    static let yankDanger = Color(YankPlatformColor.yankDynamic(YankInk.danger))
    static let yankSuccess = Color(YankPlatformColor.yankDynamic(YankInk.success))
    static let yankSuccessFill = Color(YankPlatformColor.yankDynamic(YankInk.successFill))
    static let yankOnSuccess = yankDynamic(light: 0xFFFFFF, dark: YankInk.ink)

    #if os(iOS)
    static let yankQuietFill = yankSubtleFill
    static let yankLateTint = Color(YankPlatformColor(yankRGB: YankInk.lateTint))
    static let yankLateInk = yankDynamic(light: YankInk.danger.light, dark: YankInk.danger.light)
    #endif
}

enum YankTypeface {
    case body, strong, heading, display

    private var postScriptName: String {
        switch self {
        case .body, .strong: "DMSans-9ptRegular"
        case .heading, .display: "BricolageGrotesque-96ptExtraBold"
        }
    }

    private var weight: CGFloat {
        switch self {
        case .body: 400
        case .strong, .heading: 700
        case .display: 800
        }
    }

    private static let weightAxis = NSNumber(value: 0x77676874)

    private func font(_ size: CGFloat) -> CTFont? {
        let registered = CTFontCreateWithName(postScriptName as CFString, size, nil)
        let base: CTFontDescriptor
        if CTFontCopyPostScriptName(registered) as String == postScriptName {
            base = CTFontCopyFontDescriptor(registered)
        } else {
            let file = switch self {
            case .body, .strong: ("DMSans-Variable", "Fonts/dmsans")
            case .heading, .display: ("BricolageGrotesque-Variable", "Fonts/bricolage")
            }
            guard let url = Bundle.main.url(forResource: file.0, withExtension: "ttf", subdirectory: file.1),
                  let descriptors = CTFontManagerCreateFontDescriptorsFromURL(url as CFURL) as? [CTFontDescriptor],
                  let descriptor = descriptors.first else { return nil }
            base = descriptor
        }
        let variation = [kCTFontVariationAttribute as String: [Self.weightAxis: weight]]
        let descriptor = CTFontDescriptorCreateCopyWithAttributes(base, variation as CFDictionary)
        return CTFontCreateWithFontDescriptor(descriptor, size, nil)
    }

    func swiftUI(_ size: CGFloat) -> Font {
        if let font = font(size) { return Font(font) }
        return .system(size: size, weight: self == .body ? .regular : .bold)
    }

    #if os(macOS)
    func appKit(_ size: CGFloat) -> NSFont {
        if let font = font(size) { return font as NSFont }
        return .systemFont(ofSize: size, weight: self == .body ? .regular : .bold)
    }
    #else
    func uiKit(_ size: CGFloat) -> UIFont {
        guard let font = UIFont(name: postScriptName, size: size) else {
            return .systemFont(ofSize: size, weight: self == .body ? .regular : .bold)
        }
        let variation = UIFontDescriptor.AttributeName(rawValue: kCTFontVariationAttribute as String)
        let descriptor = font.fontDescriptor.addingAttributes([variation: [Self.weightAxis: weight]])
        return UIFont(descriptor: descriptor, size: size)
    }
    #endif
}

extension Font {
    static func yankBody(_ size: CGFloat = TypeScale.body, weight: Font.Weight = .regular) -> Font {
        (weight == .regular ? YankTypeface.body : .strong).swiftUI(size)
    }

    static func yankHeading(_ size: CGFloat, prominent: Bool = false) -> Font {
        (prominent ? YankTypeface.display : .heading).swiftUI(size)
    }

    #if os(iOS)
    static func yank(_ style: Font.TextStyle, weight: Font.Weight = .regular) -> Font {
        let face: YankTypeface
        let size: CGFloat
        let nativeStyle: UIFont.TextStyle
        switch style {
        case .largeTitle:
            (face, size, nativeStyle) = (.display, TypeScale.statement, .largeTitle)
        case .title:
            (face, size, nativeStyle) = (.display, TypeScale.display, .title1)
        case .title2, .title3:
            (face, size, nativeStyle) = (.heading, TypeScale.title, .title2)
        case .caption, .caption2, .footnote:
            (face, size, nativeStyle) = (weight == .regular ? .body : .strong, TypeScale.caption, .footnote)
        default:
            (face, size, nativeStyle) = (weight == .regular && style != .headline ? .body : .strong, TypeScale.body, .body)
        }
        return face.swiftUI(UIFontMetrics(forTextStyle: nativeStyle).scaledValue(for: size))
    }
    #endif
}

extension View {
    func yankSectionLabel() -> some View {
        #if os(iOS)
        let labelFont = Font.yank(.footnote, weight: .bold)
        #else
        let labelFont = Font.yankBody(TypeScale.caption, weight: .bold)
        #endif
        return font(labelFont)
            .tracking(TypeScale.caption * 0.08)
            .textCase(.uppercase)
            .foregroundStyle(Color.yankTextTertiary)
    }

    func yankCard() -> some View {
        background(Color.yankRaised, in: RoundedRectangle(cornerRadius: Radius.card))
            .shadow(color: .yankCardShadow, radius: 16, y: 12)
    }
}

struct YankToggleStyle: ToggleStyle {
    var showsLabel = true

    @Environment(\.colorScheme) private var scheme
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        let dark = scheme == .dark
        return Button {
            configuration.isOn.toggle()
        } label: {
            HStack {
                if showsLabel {
                    configuration.label
                    Spacer(minLength: Space.md)
                }
                Capsule()
                    .fill(configuration.isOn ? (dark ? Color.yankHighlight : .yankGround) : .yankSubtleFill)
                    .overlay {
                        if !configuration.isOn { Capsule().strokeBorder(Color.yankControlBorder, lineWidth: 1) }
                    }
                    .overlay(alignment: configuration.isOn ? .trailing : .leading) {
                        Circle()
                            .fill(configuration.isOn ? (dark ? Color.yankInk : .yankHighlight) : .yankRaised)
                            .frame(width: Space.xxl, height: Space.xxl)
                            .padding(.horizontal, Space.hair)
                    }
                    .frame(width: ControlTarget.touch, height: 26)
            }
            .opacity(isEnabled ? 1 : 0.5)
        }
        .buttonStyle(.plain)
        .accessibilityRepresentation {
            Toggle(isOn: configuration.$isOn) { configuration.label }
                .toggleStyle(.switch)
        }
    }
}

struct YankButtonStyle: ButtonStyle {
    enum Role {
        case neutral, primary, highlight

        var fill: Color {
            switch self {
            case .neutral: .yankRaised
            case .primary: .yankText
            case .highlight: .yankHighlight
            }
        }

        var foreground: Color {
            switch self {
            case .neutral: .yankText
            case .primary: .yankSurface
            case .highlight: .yankInk
            }
        }
    }

    var role: Role = .neutral
    var expands = false

    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.isFocused) private var isFocused

    func makeBody(configuration: Configuration) -> some View {
        #if os(iOS)
        let labelFont = Font.yank(.body, weight: .bold)
        #else
        let labelFont = Font.yankBody(weight: .bold)
        #endif
        return configuration.label
            .font(labelFont)
            .foregroundStyle(role.foreground)
            .padding(.horizontal, Space.xxl)
            .frame(maxWidth: expands ? .infinity : nil, minHeight: ControlTarget.touch)
            .background(role.fill, in: Capsule())
            .overlay {
                if isFocused || role == .neutral {
                    Capsule().strokeBorder(isFocused ? Color.yankHighlight : .yankControlBorder,
                                           lineWidth: isFocused ? Stroke.focusRing : 1)
                }
            }
            .contentShape(Capsule())
            .opacity(!isEnabled ? 0.5 : configuration.isPressed ? 0.8 : 1)
    }
}
