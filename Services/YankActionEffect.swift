import Foundation

enum YankActionEffect: String, Codable, Sendable {
    case reads, changes, sends

    var needsApproval: Bool { self != .reads }
}
