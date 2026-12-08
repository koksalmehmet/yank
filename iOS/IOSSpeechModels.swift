// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation
import TranscribeCpp

/// A speech model file kept on this phone. The id is what the `speechModel` setting names.
struct IOSSpeechModel: Identifiable, Equatable, Sendable {
    let id: String
    let fileName: String
    let bytes: Int64
    /// Whether it turns speech into text, or only tells speakers apart.
    let transcribes: Bool
    let separatesSpeakers: Bool
}

enum IOSSpeechModelError: Error, Equatable {
    case storageUnavailable
    case notAModel
    case copyFailed

    var message: String {
        switch self {
        case .storageUnavailable: "Yank has no place to keep speech models."
        case .notAModel: "That file isn’t a speech model Yank can use."
        case .copyFailed: "Yank couldn’t copy the model."
        }
    }
}

/// The speech models on this phone, in a folder the backup leaves out. A model is chosen from Files and copied
/// in once; Yank checks that the engine can read its header before it keeps it.
enum IOSSpeechModels {
    private static let folderName = "SpeechModels"
    private static let fileExtension = "gguf"
    private static let maxIDLength = 64
    private static let allowedIDCharacters = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyz0123456789._-")

    static var directory: URL? {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent(folderName, isDirectory: true)
    }

    static func installed() -> [IOSSpeechModel] {
        guard let directory else { return [] }
        let names: [String]
        do {
            names = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        } catch {
            return []
        }
        return names.filter { $0.hasSuffix(".\(fileExtension)") }.sorted().compactMap { name in
            let url = directory.appendingPathComponent(name)
            do {
                let model = try Model(path: url.path, options: ModelOptions(metadataOnly: true))
                let bytes = try FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int64 ?? 0
                return IOSSpeechModel(id: id(forFileName: name), fileName: name, bytes: bytes,
                                      transcribes: model.roles.contains(.asr),
                                      separatesSpeakers: model.roles.contains(.diarize))
            } catch {
                clipStoreLog.error("Could not read the header of a speech model file.")
                return nil
            }
        }
    }

    static func url(for id: String) -> URL? {
        guard let directory,
              let name = (try? FileManager.default.contentsOfDirectory(atPath: directory.path))?
                  .first(where: { id(forFileName: $0) == id }) else { return nil }
        return directory.appendingPathComponent(name)
    }

    /// Copies a model the person chose into place and returns it.
    static func add(from source: URL) throws(IOSSpeechModelError) -> IOSSpeechModel {
        guard let directory else { throw .storageUnavailable }
        let name = source.lastPathComponent
        guard name.hasSuffix(".\(fileExtension)"), !id(forFileName: name).isEmpty else { throw .notAModel }
        let accessed = source.startAccessingSecurityScopedResource()
        defer { if accessed { source.stopAccessingSecurityScopedResource() } }
        let target = directory.appendingPathComponent(name)
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            var excluded = directory
            var attributes = URLResourceValues()
            attributes.isExcludedFromBackup = true
            try excluded.setResourceValues(attributes)
            if FileManager.default.fileExists(atPath: target.path) { try FileManager.default.removeItem(at: target) }
            try FileManager.default.copyItem(at: source, to: target)
        } catch {
            clipStoreLog.error("Could not copy a speech model.")
            throw .copyFailed
        }
        guard let model = installed().first(where: { $0.fileName == name }),
              model.transcribes || model.separatesSpeakers else {
            remove(fileName: name)
            throw .notAModel
        }
        return model
    }

    static func remove(_ model: IOSSpeechModel) {
        remove(fileName: model.fileName)
    }

    private static func remove(fileName: String) {
        guard let directory else { return }
        do {
            try FileManager.default.removeItem(at: directory.appendingPathComponent(fileName))
        } catch {
            clipStoreLog.error("Could not remove a speech model.")
        }
    }

    /// The model file's name without its extension, lowercased, with anything outside the allowed characters
    /// turned into a dash, which keeps it within what the `speechModel` setting accepts.
    static func id(forFileName name: String) -> String {
        let stem = (name as NSString).deletingPathExtension.lowercased()
        let mapped = String(stem.unicodeScalars.map { allowedIDCharacters.contains($0) ? Character($0) : "-" })
        return String(mapped.prefix(maxIDLength))
    }
}
