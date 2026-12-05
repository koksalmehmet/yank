// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation

struct YankPlanDraft: Decodable, Sendable {
    let steps: [Step]
    let reason: String?

    struct Step: Decodable, Sendable {
        let action: String
        let sentence: String
        let inputs: [Input]

        enum CodingKeys: String, CodingKey, CaseIterable { case action, sentence, inputs }

        init(action: String, sentence: String, inputs: [Input]) {
            self.action = action
            self.sentence = sentence
            self.inputs = inputs
        }

        init(from decoder: Decoder) throws {
            let fields = try decoder.planContainer(keyedBy: CodingKeys.self)
            self.init(action: try fields.decode(String.self, forKey: .action),
                      sentence: try fields.decode(String.self, forKey: .sentence),
                      inputs: try fields.decode([Input].self, forKey: .inputs))
        }
    }

    struct Input: Decodable, Sendable {
        let key: String
        let binding: Binding

        enum Binding: Sendable {
            case text(String), number(Double), files([String]), output(Int, fileNames: Bool)
        }

        enum CodingKeys: String, CodingKey, CaseIterable { case key, text, number, files, step, fileNames }

        init(key: String, binding: Binding) {
            self.key = key
            self.binding = binding
        }

        init(from decoder: Decoder) throws {
            let fields = try decoder.planContainer(keyedBy: CodingKeys.self)
            key = try fields.decode(String.self, forKey: .key)
            let alternatives = fields.allKeys.filter { $0 != .key && $0 != .fileNames }
            guard alternatives.count == 1, let alternative = alternatives.first,
                  alternative == .step || !fields.contains(.fileNames) else {
                throw YankPlanError("An input needs exactly one value or step reference.")
            }
            binding = switch alternative {
            case .text: .text(try fields.decode(String.self, forKey: .text))
            case .number: .number(try fields.decode(Double.self, forKey: .number))
            case .files: .files(try fields.decode([String].self, forKey: .files))
            case .step:
                .output(try fields.decode(Int.self, forKey: .step),
                        fileNames: fields.contains(.fileNames) ? try fields.decode(Bool.self, forKey: .fileNames) : false)
            case .key, .fileNames: throw YankPlanError("An input value is missing.")
            }
        }
    }

    enum CodingKeys: String, CodingKey, CaseIterable { case steps, reason }

    init(steps: [Step], reason: String? = nil) {
        self.steps = steps
        self.reason = reason
    }

    init(from decoder: Decoder) throws {
        let fields = try decoder.planContainer(keyedBy: CodingKeys.self)
        self.init(steps: try fields.decode([Step].self, forKey: .steps),
                  reason: try fields.decodeIfPresent(String.self, forKey: .reason))
    }

    func restoring(_ redaction: LauncherRedaction) -> YankPlanDraft {
        YankPlanDraft(steps: steps.map { step in
            Step(action: step.action, sentence: redaction.restore(step.sentence), inputs: step.inputs.map { input in
                let binding: Input.Binding = switch input.binding {
                case let .text(text): .text(redaction.restore(text))
                case let .number(number): .number(number)
                case let .files(files): .files(files.map { redaction.restore($0) })
                case let .output(index, fileNames): .output(index, fileNames: fileNames)
                }
                return Input(key: input.key, binding: binding)
            })
        }, reason: reason.map { redaction.restore($0) })
    }
}

private struct YankPlanCodingKey: CodingKey {
    let stringValue: String
    var intValue: Int? { nil }

    init(stringValue: String) { self.stringValue = stringValue }
    init?(intValue: Int) { return nil }
}

private extension Decoder {
    func planContainer<Key>(keyedBy type: Key.Type) throws -> KeyedDecodingContainer<Key>
    where Key: CodingKey & CaseIterable {
        let all = try container(keyedBy: YankPlanCodingKey.self)
        let expected = Set(Key.allCases.map(\.stringValue))
        guard all.allKeys.allSatisfy({ expected.contains($0.stringValue) }) else {
            throw YankPlanError("The model returned an unexpected field.")
        }
        return try container(keyedBy: type)
    }
}

private enum YankActionValue: Sendable {
    case text(String), number(Double), files([URL]), folder(URL), app(String), date(Date)
}

struct YankActionValues {
    private let values: [YankActionKey: YankActionValue]

    fileprivate init(_ values: [YankActionKey: YankActionValue]) { self.values = values }

    func contains(_ key: YankActionKey) -> Bool { values[key] != nil }

    func text(_ key: YankActionKey) throws -> String {
        guard case let .text(value) = values[key] else { throw missing(key) }
        return value
    }

    func app(_ key: YankActionKey) throws -> String {
        guard case let .app(value) = values[key] else { throw missing(key) }
        return value
    }

    func files(_ key: YankActionKey) throws -> [URL] {
        guard case let .files(value) = values[key] else { throw missing(key) }
        return value
    }

    func file(_ key: YankActionKey) throws -> URL {
        guard case let .folder(value) = values[key] else { throw missing(key) }
        return value
    }

    func number(_ key: YankActionKey) -> Double? {
        guard case let .number(value) = values[key] else { return nil }
        return value
    }

    func date(_ key: YankActionKey) -> Date? {
        guard case let .date(value) = values[key] else { return nil }
        return value
    }

    private func missing(_ key: YankActionKey) -> YankPlanError { .init("\(key.label) is missing.") }
}

enum YankPlanActor: Hashable, Sendable {
    case action(YankCommandID)
    case tool(String)
}

struct YankPlanStep: Sendable {
    private enum Input: Sendable {
        case literal(YankActionValue)
        case reference(Int, fileNames: Bool)

        func resolve(from outputs: [YankActionOutput]) throws -> YankActionValue {
            switch self {
            case let .literal(value): return value
            case let .reference(index, fileNames):
                guard outputs.indices.contains(index) else {
                    throw YankPlanError("Step \(index + 1) hasn’t returned a result.")
                }
                switch outputs[index] {
                case let .files(files):
                    return fileNames ? .text(files.map(\.lastPathComponent).joined(separator: "\n")) : .files(files)
                case let .text(text): return .text(text)
                case .none: throw YankPlanError("Step \(index + 1) has no result to use.")
                }
            }
        }
    }

    let actor: YankPlanActor
    let sentence: String
    var details: [String]
    let action: YankAction
    let referencedSteps: Set<Int>
    private var inputs: [YankActionKey: Input]
    private var toolInputs: [String: Input]
    private var toolFieldOrder: [String] = []

    var id: YankCommandID {
        if case let .action(id) = actor { return id }
        preconditionFailure("Tool steps have no built-in action.")
    }

    func readsOutput(of index: Int) -> Bool { referencedSteps.contains(index) }

    fileprivate init(_ step: YankPlanDraft.Step, earlier: [Self], paths: YankPlanFiles,
                     tools: [YankToolManifest] = []) throws {
        let sentence = step.sentence.trimmingCharacters(in: .whitespacesAndNewlines)
        guard Self.isSingleLine(sentence) else {
            throw YankPlanError("The model didn’t describe a step in a short sentence.")
        }
        if let tool = tools.first(where: { $0.id == step.action }) {
            try self.init(tool: tool, step: step, sentence: sentence, earlier: earlier, paths: paths)
            return
        }
        guard let id = YankCommandCatalog.planID(step.action) else {
            throw YankPlanError("The model requested an unknown action.", offerTool: true)
        }
        try self.init(id: id, step: step, sentence: sentence, earlier: earlier, paths: paths)
    }

    private init(id: YankCommandID, step: YankPlanDraft.Step, sentence: String, earlier: [Self],
                 paths: YankPlanFiles) throws {
        let action = id.action
        var validated: [YankActionKey: Input] = [:]
        var referenced: Set<Int> = []
        for input in step.inputs {
            guard let key = YankActionKey(rawValue: input.key), let field = action.inputs[key],
                  validated[key] == nil else {
                throw YankPlanError("The model returned an unexpected or repeated input for \(action.title).")
            }
            switch input.binding {
            case let .output(index, fileNames):
                guard earlier.indices.contains(index), action.effect != .sends else {
                    throw YankPlanError("Each reference must use an earlier step, and anything sent must be shown in the plan.")
                }
                let output = earlier[index].action.output
                let compatible = switch (output, field.kind, fileNames) {
                case (.files, .files, false), (.files, .string, true), (.text, .string, false): true
                default: false
                }
                guard compatible else { throw YankPlanError("The earlier step doesn’t return the right type for \(key.label).") }
                validated[key] = .reference(index, fileNames: fileNames)
                referenced.insert(index)
            default:
                validated[key] = .literal(try Self.literal(input.binding, key: key, field: field, paths: paths))
            }
        }
        guard action.orderedKeys.allSatisfy({ validated[$0] != nil || action.inputs[$0]?.optional == true }) else {
            throw YankPlanError("The model left out an input for \(action.title).")
        }
        self.actor = .action(id)
        self.action = action
        self.sentence = sentence
        self.referencedSteps = referenced
        inputs = validated
        toolInputs = [:]
        details = action.orderedKeys.compactMap { key in
            validated[key].map { Self.detail(key, input: $0, paths: paths) }
        } + (id == .searchFiles && validated[.folder] == nil ? ["Folder · ~"] : [])
            + (id == .runShortcut ? ["This shortcut runs with its own permissions and controls its own changes."] : [])
    }

    private init(tool: YankToolManifest, step: YankPlanDraft.Step, sentence: String, earlier: [Self],
                 paths: YankPlanFiles) throws {
        var validated: [String: Input] = [:]
        var referenced: Set<Int> = []
        for input in step.inputs {
            guard let field = tool.inputs.first(where: { $0.key == input.key }), validated[input.key] == nil else {
                throw YankPlanError("The model returned an unexpected or repeated input for \(tool.name).")
            }
            switch input.binding {
            case let .output(index, fileNames):
                guard earlier.indices.contains(index), tool.effect != .sends else {
                    throw YankPlanError("Each reference must use an earlier step, and anything sent must be shown in the plan.")
                }
                let output = earlier[index].action.output
                let compatible = switch (output, field.type, fileNames) {
                case (.files, .files, false), (.files, .text, true), (.text, .text, false): true
                default: false
                }
                guard compatible else {
                    throw YankPlanError("The earlier step doesn’t return the right type for \(field.key).")
                }
                validated[input.key] = .reference(index, fileNames: fileNames)
                referenced.insert(index)
            default:
                validated[input.key] = .literal(try Self.toolLiteral(input.binding, field: field, paths: paths))
            }
        }
        guard tool.inputs.allSatisfy({ validated[$0.key] != nil || !$0.required }) else {
            throw YankPlanError("The model left out an input for \(tool.name).")
        }
        actor = .tool(tool.id)
        action = YankAction(tool.name, tool.description, tool.icon, [:], output: .text, effect: tool.effect)
        self.sentence = sentence
        referencedSteps = referenced
        inputs = [:]
        toolInputs = validated
        toolFieldOrder = tool.inputs.map(\.key).filter { validated[$0] != nil }
        details = toolFieldOrder.compactMap { key in
            validated[key].map { "\(key) · \(Self.detailText($0, paths: paths))" }
        }
    }

    func editableFields(paths: YankPlanFiles) -> [YankPlanField] {
        switch actor {
        case .action:
            return action.orderedKeys.compactMap { key in
                guard let input = inputs[key] else { return nil }
                return Self.planField(id: key.rawValue, label: key.label, input: input, paths: paths)
            }
        case .tool:
            return toolFieldOrder.compactMap { key in
                guard let input = toolInputs[key] else { return nil }
                return Self.planField(id: key, label: key, input: input, paths: paths)
            }
        }
    }

    func applying(_ edits: [String: String], paths: YankPlanFiles) throws -> YankPlanStep {
        var step = self
        switch actor {
        case let .action(id):
            let definition = id.action
            for key in definition.orderedKeys {
                guard let edit = edits[key.rawValue], let input = step.inputs[key], case .literal = input,
                      let field = definition.inputs[key] else { continue }
                let binding = Self.editedBinding(edit, kind: field.kind)
                step.inputs[key] = .literal(try Self.literal(binding, key: key, field: field, paths: paths))
            }
            step.details = definition.orderedKeys.compactMap { key in
                step.inputs[key].map { Self.detail(key, input: $0, paths: paths) }
            }
            if id == .searchFiles, step.inputs[.folder] == nil { step.details.append("Folder · ~") }
            if id == .runShortcut {
                step.details.append("This shortcut runs with its own permissions and controls its own changes.")
            }
        case .tool:
            for key in step.toolFieldOrder {
                guard let edit = edits[key], let input = step.toolInputs[key],
                      case let .literal(current) = input else { continue }
                let field = YankToolInput(key: key, type: Self.toolType(of: current), required: true)
                step.toolInputs[key] = .literal(try Self.toolLiteral(
                    Self.editedToolBinding(edit, type: field.type), field: field, paths: paths
                ))
            }
            step.details = step.toolFieldOrder.compactMap { key in
                step.toolInputs[key].map { "\(key) · \(Self.detailText($0, paths: paths))" }
            }
        }
        return step
    }

    private static func planField(id: String, label: String, input: Input, paths: YankPlanFiles) -> YankPlanField {
        switch input {
        case .reference:
            YankPlanField(id: id, label: label, text: detailText(input, paths: paths), editable: false)
        case let .literal(value):
            YankPlanField(id: id, label: label, text: editableText(value, paths: paths), editable: true)
        }
    }

    private static func editableText(_ value: YankActionValue, paths: YankPlanFiles) -> String {
        switch value {
        case let .text(text): text
        case let .number(number):
            if let whole = Int(exactly: number) { String(whole) } else { String(number) }
        case let .files(files): files.map { paths.label(for: $0) }.joined(separator: "\n")
        case let .folder(folder): paths.label(for: folder)
        case let .app(name): name
        case let .date(date): ISO8601DateFormatter().string(from: date)
        }
    }

    private static func editedBinding(_ text: String, kind: YankActionKind) -> YankPlanDraft.Input.Binding {
        switch kind {
        case .number:
            .number(Double(text.trimmingCharacters(in: .whitespacesAndNewlines)) ?? .nan)
        case .files:
            .files(Self.lines(text))
        case .string, .app, .date:
            .text(text)
        }
    }

    private static func editedToolBinding(_ text: String, type: YankToolInputType) -> YankPlanDraft.Input.Binding {
        switch type {
        case .number: .number(Double(text.trimmingCharacters(in: .whitespacesAndNewlines)) ?? .nan)
        case .files: .files(lines(text))
        case .text: .text(text)
        }
    }

    private static func toolType(of value: YankActionValue) -> YankToolInputType {
        switch value {
        case .number: .number
        case .files: .files
        default: .text
        }
    }

    private static func lines(_ text: String) -> [String] {
        text.split(whereSeparator: \.isNewline).map {
            String($0).trimmingCharacters(in: .whitespaces)
        }.filter { !$0.isEmpty }
    }

    func toolValues(using outputs: [YankActionOutput], paths: YankPlanFiles) throws -> [String: YankToolValue] {
        guard case .tool = actor else { throw YankPlanError("This step is not a tool.") }
        var resolved: [String: YankToolValue] = [:]
        for (key, input) in toolInputs {
            switch try input.resolve(from: outputs) {
            case let .text(text):
                if text.allSatisfy(\.isWhitespace) { throw YankPlanError("There’s no \(key) to use in this step.") }
                resolved[key] = .text(text)
            case let .number(number):
                resolved[key] = .number(number)
            case let .files(files):
                resolved[key] = .files(try paths.list(files).map(\.path))
            default:
                throw YankPlanError("The earlier step doesn’t return the right type for \(key).")
            }
        }
        return resolved
    }

    func values(using outputs: [YankActionOutput], paths: YankPlanFiles) throws -> YankActionValues {
        var resolved: [YankActionKey: YankActionValue] = [:]
        for (key, input) in inputs {
            let value = try input.resolve(from: outputs)
            switch value {
            case let .files(files):
                resolved[key] = .files(try paths.list(files))
            case let .folder(folder):
                resolved[key] = .folder(try paths.checked(folder))
            case let .text(text):
                if text.allSatisfy(\.isWhitespace) {
                    throw YankPlanError("There’s no \(key.label.lowercased()) to use in this step.")
                }
                if key == .folder {
                    resolved[key] = .folder(try paths.file(text))
                } else if key == .path {
                    _ = try paths.file(text)
                    resolved[key] = .text(text)
                } else if key == .url {
                    guard Self.isWebLink(text) else { throw YankPlanError("Use an http or https link.") }
                    resolved[key] = .text(text)
                } else {
                    resolved[key] = .text(text)
                }
            default:
                resolved[key] = value
            }
        }
        return YankActionValues(resolved)
    }

    private static func literal(
        _ binding: YankPlanDraft.Input.Binding, key: YankActionKey, field: YankActionInput, paths: YankPlanFiles
    ) throws -> YankActionValue {
        switch (binding, field.kind) {
        case let (.text(value), .string):
            if key == .folder || key == .path {
                guard isSingleLine(value) else { throw YankPlanError.outsideHome }
                let file = try paths.file(value)
                return key == .folder ? .folder(file) : .text(value)
            }
            if key == .url {
                guard isWebLink(value) else { throw YankPlanError("Use an http or https link.") }
                return .text(value)
            }
            if key == .text {
                guard !value.allSatisfy(\.isWhitespace) else { throw YankPlanError("Text is missing.") }
            } else if !isSingleLine(value) {
                throw YankPlanError("\(key.label) must be on one line.")
            }
            return .text(value)
        case let (.text(value), .app) where isSingleLine(value):
            return .app(value)
        case let (.text(value), .date):
            guard let date = parseDate(value) else {
                throw YankPlanError(key == .date ? "Use an ISO 8601 due date." : "Use an ISO 8601 date.")
            }
            return .date(date)
        case let (.number(value), .number)
            where value.isFinite && value.rounded() == value && (value > 0 || key == .x || key == .y)
            && Int(exactly: value) != nil:
            return .number(value)
        case let (.files(files), .files) where !files.isEmpty:
            guard files.allSatisfy(isSingleLine) else { throw YankPlanError.outsideHome }
            return .files(try paths.list(files.map(paths.file)))
        default:
            throw YankPlanError("The model returned the wrong value for \(key.label).")
        }
    }

    static func isWebLink(_ value: String) -> Bool {
        guard isSingleLine(value), let url = URL(string: value), let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https", url.host?.isEmpty == false else { return false }
        return true
    }

    private static func parseDate(_ value: String) -> Date? {
        let timestamp = ISO8601DateFormatter()
        if let date = timestamp.date(from: value) { return date }
        let localDate = DateFormatter()
        localDate.locale = Locale(identifier: "en_US_POSIX")
        localDate.calendar = Calendar(identifier: .iso8601)
        localDate.dateFormat = "yyyy-MM-dd"
        guard let date = localDate.date(from: value), localDate.string(from: date) == value else { return nil }
        return date
    }

    private static func isSingleLine(_ value: String) -> Bool {
        !value.allSatisfy(\.isWhitespace) && !value.unicodeScalars.contains {
            switch $0.value {
            case 0x061C, 0x200E...0x200F, 0x2028...0x202E, 0x2066...0x2069: true
            default: $0.properties.generalCategory == .control
            }
        }
    }

    private static func toolLiteral(
        _ binding: YankPlanDraft.Input.Binding, field: YankToolInput, paths: YankPlanFiles
    ) throws -> YankActionValue {
        switch (binding, field.type) {
        case let (.text(value), .text):
            guard !value.allSatisfy(\.isWhitespace), !value.unicodeScalars.contains(where: {
                $0.value != 0x09 && $0.value != 0x0A && $0.properties.generalCategory == .control
            }) else { throw YankPlanError("The model returned the wrong value for \(field.key).") }
            return .text(value)
        case let (.number(value), .number) where value.isFinite:
            return .number(value)
        case let (.files(files), .files) where !files.isEmpty:
            guard files.allSatisfy(isSingleLine) else { throw YankPlanError.outsideHome }
            return .files(try paths.list(files.map(paths.file)))
        default:
            throw YankPlanError("The model returned the wrong value for \(field.key).")
        }
    }

    private static func detailText(_ input: Input, paths: YankPlanFiles) -> String {
        switch input {
        case let .reference(index, fileNames):
            fileNames ? "File names from step \(index + 1)" : "Result of step \(index + 1)"
        case let .literal(value):
            switch value {
            case let .text(text):
                text.prefix(100).split(whereSeparator: \.isNewline).joined(separator: " ") + (text.count > 100 ? "…" : "")
            case let .number(number):
                if let whole = Int(exactly: number) { String(whole) } else { String(number) }
            case let .files(files): files.map(paths.label(for:)).joined(separator: "\n")
            case let .folder(folder): paths.label(for: folder)
            case let .app(app): app
            case let .date(date): date.formatted()
            }
        }
    }

    private static func detail(_ key: YankActionKey, input: Input, paths: YankPlanFiles) -> String {
        let label: String = switch input {
        case let .reference(index, fileNames):
            fileNames ? "File names from step \(index + 1)" : "Result of step \(index + 1)"
        case let .literal(.text(value)):
            key == .text ? value.prefix(100).split(whereSeparator: \.isNewline).joined(separator: " ")
                + (value.count > 100 ? "…" : "") : value
        case let .literal(.app(value)): value
        case let .literal(.date(value)): value.formatted()
        case let .literal(.number(value)):
            if let whole = Int(exactly: value) { String(whole) } else { String(value) }
        case let .literal(.folder(value)): paths.label(for: value)
        case let .literal(.files(values)): values.map(paths.label(for:)).joined(separator: "\n")
        }
        return "\(key.label) · \(label)"
    }
}

struct YankPlanField: Identifiable, Equatable, Sendable {
    var id: String
    var label: String
    var text: String
    var editable: Bool
}

struct YankPlan: Sendable {
    let steps: [YankPlanStep]

    init(_ draft: YankPlanDraft, paths: YankPlanFiles, tools: [YankToolManifest] = []) throws {
        if let reason = draft.reason?.split(whereSeparator: \.isWhitespace).joined(separator: " "),
           !reason.isEmpty {
            throw YankPlanError(String(reason.prefix(240)), offerTool: true)
        }
        guard !draft.steps.isEmpty else {
            throw YankPlanError("The model didn’t return any steps.", offerTool: true)
        }
        var steps: [YankPlanStep] = []
        for step in draft.steps {
            steps.append(try YankPlanStep(step, earlier: steps, paths: paths, tools: tools))
        }
        self.steps = steps
    }
}

enum YankPlanPhase {
    case planning, invalid(String, offerTool: Bool), review, running(Int), cancelled(Int), failed(Int, String)
}

struct YankPlanPresentation {
    let request: String
    var phase: YankPlanPhase
    var steps: [YankPlanStep] = []
    var isAgentApproval = false
    var wasUndone = false
    var cancellationRequested = false
}

struct YankPlanReceipt {
    let count: Int
    let copiedText: Bool
    let undo: YankUndoBatch
}
