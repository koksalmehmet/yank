// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation
#if canImport(FoundationModels)
import FoundationModels
#endif

@MainActor
enum YankToolAuthor {
    static func draft(for request: String, settings: LauncherAISettings) async throws -> YankToolDraft {
        let prompt = "Request: " + request
        let instructions = """
        Write one Yank tool for the person’s request. They will read the script before it runs.
        Return only the tool. Use a shell script, AppleScript, JavaScript, or the name of an installed Shortcut.
        Shell and AppleScript read inputs from environment variables named YANK_INPUT_<KEY> in uppercase, and from a JSON object on standard input. Do not expect inputs in the command line. Print a JSON object with optional text, rows (each with title and optional subtitle), and clip, or print plain text.
        JavaScript is a function body. The argument is named input. Return a string, or an object with optional text, rows, and clip. It cannot read files or use the network unless touches includes files or network, and then only through yank.readText, yank.writeText, and yank.fetchText.
        A Shortcut tool’s source is one line: the Shortcut’s exact name. The entry file is shortcut.txt.
        The id is lowercase words separated by hyphens. The entry file is run.zsh for shell, run.applescript for AppleScript, run.js for JavaScript, or shortcut.txt for a Shortcut. Use an SF Symbol for the icon.
        effect is reads, changes, or sends. touches lists files, apps, network, or other short names for what the script may use.
        Do not include an origin field.
        """
        switch settings.provider {
        case .off:
            throw LauncherAIError("Choose an AI provider in Settings.")
        case .onDevice:
            return try await onDevice(prompt, instructions: instructions)
        case .ownService:
            let provider = try settings.makeProvider()
            let outbound = LauncherOutbound.prepare(prompt, cloud: true, hideSecrets: settings.hideSecrets)
            var response = ""
            try await provider.stream(.init(
                instructions: instructions + "\nReturn only JSON matching this schema:\n" + schema,
                text: outbound.text
            )) { response = $0 }
            try Task.checkCancellation()
            do {
                return try YankToolDraft.make(from: Data(response.utf8), restoring: outbound.redaction)
            } catch let error as YankToolFormatError {
                throw error
            } catch is DecodingError {
                throw YankPlanError("The service didn’t return a usable tool.")
            }
        }
    }

    private static func onDevice(_ prompt: String, instructions: String) async throws -> YankToolDraft {
        if let reason = MacLauncherAI.unavailableReason { throw LauncherAIError(reason) }
        #if canImport(FoundationModels)
        if #available(macOS 26.0, *) {
            let session = LanguageModelSession(instructions: Instructions(instructions))
            let response: LanguageModelSession.Response<YankGeneratedTool>
            do {
                response = try await session.respond(to: Prompt(prompt), generating: YankGeneratedTool.self)
            } catch LanguageModelSession.GenerationError.exceededContextWindowSize {
                throw YankPlanError("The on-device model ran out of room. Try a shorter description.")
            } catch let error as LanguageModelSession.GenerationError {
                throw YankPlanError(error.failureReason ?? error.localizedDescription)
            }
            return try response.content.draft()
        }
        #endif
        throw LauncherAIError("Apple Intelligence requires macOS 26 or later.")
    }

    private static let schema = """
    {"type":"object","additionalProperties":false,"required":["id","name","icon","keywords","description","inputs","effect","touches","entry","source"],"properties":{
      "id":{"type":"string"},"name":{"type":"string"},"icon":{"type":"string"},"description":{"type":"string"},"source":{"type":"string"},
      "keywords":{"type":"array","maxItems":8,"items":{"type":"string"}},
      "touches":{"type":"array","maxItems":8,"items":{"type":"string"}},
      "effect":{"enum":["reads","changes","sends"]},
      "inputs":{"type":"array","maxItems":8,"items":{"type":"object","additionalProperties":false,"required":["key","type","required"],"properties":{
        "key":{"type":"string"},"type":{"enum":["text","number","files"]},"required":{"type":"boolean"}}}},
      "entry":{"type":"object","additionalProperties":false,"required":["kind","file"],"properties":{
        "kind":{"enum":["shell","applescript","javascript","shortcut"]},"file":{"type":"string"}}}
    }}
    """
}

#if canImport(FoundationModels)
@available(macOS 26.0, *)
@Generable
private struct YankGeneratedTool {
    var id: String
    var name: String
    var icon: String
    @Guide(description: "Short search words.")
    var keywords: [String]
    var description: String
    var inputs: [Input]
    @Guide(description: "reads, changes, or sends.")
    var effect: String
    @Guide(description: "Short names of what the script may touch, such as files, apps, or network.")
    var touches: [String]
    @Guide(description: "shell, applescript, javascript, or shortcut.")
    var entryKind: String
    @Guide(description: "run.zsh, run.applescript, run.js, or shortcut.txt.")
    var entryFile: String
    @Guide(description: "The full script, or one Shortcut name.")
    var source: String

    @Generable
    struct Input {
        var key: String
        @Guide(description: "text, number, or files.")
        var type: String
        var required: Bool
    }

    func draft() throws -> YankToolDraft {
        let payload = Payload(
            id: id, name: name, icon: icon, keywords: keywords, description: description,
            inputs: inputs.map { .init(key: $0.key, type: $0.type, required: $0.required) },
            effect: effect, touches: touches, entry: .init(kind: entryKind, file: entryFile), source: source
        )
        return try YankToolDraft.make(from: JSONEncoder().encode(payload))
    }

    private struct Payload: Encodable {
        struct Input: Encodable { var key: String; var type: String; var required: Bool }
        struct Entry: Encodable { var kind: String; var file: String }
        var id: String
        var name: String
        var icon: String
        var keywords: [String]
        var description: String
        var inputs: [Input]
        var effect: String
        var touches: [String]
        var entry: Entry
        var source: String
    }
}
#endif
