// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Vision
import CoreGraphics
import os

private let ocrLog = Logger(subsystem: "com.thepatientzero.yank", category: "ocr")

/// Convert platform images on their owning actor so only the Sendable CGImage crosses into recognition.
final class OCRService: Sendable {
    static let shared = OCRService()

    private init() {}

    func recognizeText(from cgImage: CGImage) async -> String? {
        await Task.detached(priority: .userInitiated) {
            await withCheckedContinuation { continuation in
                let request = VNRecognizeTextRequest { request, error in
                    if let error {
                        ocrLog.error("Recognition error: \(error.localizedDescription, privacy: .public)")
                        continuation.resume(returning: nil)
                        return
                    }
                    guard let observations = request.results as? [VNRecognizedTextObservation] else {
                        continuation.resume(returning: nil)
                        return
                    }
                    let lines = observations.compactMap { $0.topCandidates(1).first?.string }
                    continuation.resume(returning: lines.isEmpty ? nil : lines.joined(separator: "\n"))
                }
                request.recognitionLevel = .accurate
                request.usesLanguageCorrection = true

                let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
                do {
                    try handler.perform([request])
                } catch {
                    ocrLog.error("Handler error: \(error.localizedDescription, privacy: .public)")
                    continuation.resume(returning: nil)
                }
            }
        }.value
    }
}

