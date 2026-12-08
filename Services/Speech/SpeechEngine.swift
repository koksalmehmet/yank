// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation
import TranscribeCpp

/// Turns speech into text on this Mac with transcribe.cpp (`docs/transcribe-cpp/README.md`). The audio never
/// leaves the device. Input is 16 kHz mono float samples.
actor SpeechEngine {
    enum Failure: Error {
        case modelUnreadable
        case transcriptionFailed
    }

    private var loaded: (file: URL, model: Model)?

    /// The text of `samples`, with `vocabulary` terms preferred where the model supports it.
    func transcribe(_ samples: [Float], modelFile: URL, vocabulary: [String]) throws(Failure) -> String {
        let model = try model(at: modelFile)
        do {
            let session = try model.session()
            let options = RunOptions(vocabulary: model.supports(.vocabulary) ? vocabulary : [])
            return try session.run(samples, options: options).text
        } catch {
            Log.app.error("The speech engine could not transcribe.")
            throw .transcriptionFailed
        }
    }

    private func model(at file: URL) throws(Failure) -> Model {
        if let loaded, loaded.file == file { return loaded.model }
        do {
            let model = try Model(path: file.path)
            loaded = (file, model)
            return model
        } catch {
            Log.app.error("The speech engine could not open a model.")
            throw .modelUnreadable
        }
    }
}
