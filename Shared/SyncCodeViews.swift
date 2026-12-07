// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import CoreImage.CIFilterBuiltins
import SwiftUI

struct SyncCodeText<GroupContent: View>: View {
    let label: String
    let code: String
    let groupsPerLine: Int
    var large = false
    var pointSize: CGFloat? = nil
    var lineHeight: CGFloat? = nil
    @ViewBuilder let groupContent: (Int, Int, Text) -> GroupContent

    var body: some View {
        let groups = YankSyncPresentation.groupedCode(code).split(separator: " ")
        let lines = Array(stride(from: 0, to: groups.count, by: groupsPerLine))
        VStack(spacing: 0) {
            ForEach(lines, id: \.self) { start in
                let end = min(start + groupsPerLine, groups.count)
                HStack(spacing: 0) {
                    ForEach(start..<end, id: \.self) { index in
                        if index > start {
                            Text("\u{00A0}").accessibilityHidden(true)
                        }
                        groupContent(index, groups.count, Text(groups[index]))
                            .accessibilityLabel("\(label), group \(index + 1) of \(groups.count)")
                            .accessibilityValue(Text(groups[index]).speechSpellsOutCharacters())
                    }
                }
                .font(.system(size: pointSize ?? (large ? TypeScale.stat : TypeScale.title), design: .monospaced))
                .frame(height: lineHeight ?? (large ? TypeScale.stat + Space.sm : TypeScale.stat))
            }
        }
        .frame(maxWidth: .infinity)
    }
}

extension SyncCodeText where GroupContent == Text {
    init(label: String, code: String, groupsPerLine: Int, large: Bool = false,
         pointSize: CGFloat? = nil, lineHeight: CGFloat? = nil) {
        self.init(label: label, code: code, groupsPerLine: groupsPerLine, large: large,
                  pointSize: pointSize, lineHeight: lineHeight) { _, _, group in group }
    }
}

struct SyncPairingQRCode: View {
    static let defaultSide: CGFloat = 120
    private static let quietModules: CGFloat = 4
    private static let generatorMargin: CGFloat = 1
    private static let context = CIContext()

    private let mask: CGImage?
    private let outerSide: CGFloat

    init(text: String, side: CGFloat = Self.defaultSide) {
        outerSide = side
        let qr = CIFilter.qrCodeGenerator()
        qr.message = Data(text.utf8)
        qr.correctionLevel = "M"
        let invert = CIFilter.colorInvert()
        invert.inputImage = qr.outputImage
        let alpha = CIFilter.maskToAlpha()
        alpha.inputImage = invert.outputImage
        if let output = alpha.outputImage {
            let matrix = output.extent.insetBy(dx: Self.generatorMargin, dy: Self.generatorMargin)
            mask = Self.context.createCGImage(output, from: matrix)
        } else {
            mask = nil
        }
    }

    var body: some View {
        Group {
            if let mask {
                let matrixSize = CGFloat(mask.width)
                let side = outerSide * matrixSize / (matrixSize + 2 * Self.quietModules)
                Image(decorative: mask, scale: 1)
                    .renderingMode(.template)
                    .resizable()
                    .interpolation(.none)
                    .foregroundStyle(Color.yankCodeText)
                    .frame(width: side, height: side)
            }
        }
        .frame(width: outerSide, height: outerSide)
        .accessibilityElement(children: .ignore)
        .accessibilityAddTraits(.isImage)
        .accessibilityLabel("Pairing code as a QR code")
        .accessibilityHidden(mask == nil)
    }
}
