// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation
@_spi(SelfTest) import YankSync
#if os(Windows)
import WinSDK
#endif

func writeLine(_ line: String) {
    do {
        try FileHandle.standardOutput.write(contentsOf: Data((line + "\n").utf8))
    } catch {
        terminate(1)
    }
}

func runGroup(_ name: String, _ check: @Sendable () async throws -> Void) async -> Bool {
    do {
        try await check()
        writeLine("\(name) pass")
        return true
    } catch {
        reportFailure(name, error)
        return false
    }
}

func runGroup(_ name: String, _ check: () throws -> Void) -> Bool {
    do {
        try check()
        writeLine("\(name) pass")
        return true
    } catch {
        reportFailure(name, error)
        return false
    }
}

private func reportFailure(_ group: String, _ error: any Error) {
    if let mismatch = error as? VectorMismatch {
        writeLine("\(group) fail \(mismatch.field) expected \(mismatch.expected) actual \(mismatch.actual)")
    } else {
        writeLine("\(group) fail threw \(error)")
    }
}

func fixtureHex(_ text: String, field: String = "fixtureHex") throws -> Data {
    guard let bytes = decodeHex(text) else {
        throw VectorMismatch(field: field, expected: Wire.hex(Data("lowercase hex".utf8)),
                             actual: Wire.hex(Data(text.utf8)))
    }
    return bytes
}

func checkBytes(_ field: String, expected: Data, actual: Data) throws {
    guard actual == expected else {
        throw VectorMismatch(field: field, expected: Wire.hex(expected), actual: Wire.hex(actual))
    }
}

func checkBytes(_ field: String, expected: Data, _ calculate: () throws -> Data) throws {
    let actual: Data
    do {
        actual = try calculate()
    } catch {
        throw VectorMismatch(field: "\(field) threw \(error)", expected: Wire.hex(expected),
                             actual: Wire.hex(Data(String(describing: error).utf8)))
    }
    try checkBytes(field, expected: expected, actual: actual)
}

func checkCount(_ field: String, expected: Int, actual: Int) throws {
    try checkBytes(field, expected: Wire.integer(UInt64(expected)), actual: Wire.integer(UInt64(actual)))
}

func expectError(_ expected: SyncError, field: String, _ body: () throws -> Void) throws {
    let actual: String
    do {
        try body()
        actual = "accepted"
    } catch let error as SyncError where error == expected {
        return
    } catch {
        actual = String(describing: error)
    }
    throw VectorMismatch(field: "\(field) (expected \(expected), got \(actual))",
                         expected: Wire.hex(Data(String(describing: expected).utf8)), actual: Wire.hex(Data(actual.utf8)))
}

private func terminate(_ status: UInt32) {
    #if os(Windows)
    ExitProcess(status)
    #else
    exit(Int32(status))
    #endif
}

@main
struct SelfTest {
    static func main() async {
        guard CommandLine.arguments.count == 2 else {
            try? FileHandle.standardError.write(contentsOf: Data("usage: yank-sync-selftest <vectors.json>\n".utf8))
            terminate(1)
            return
        }

        #if os(Windows)
        let primitives: any SyncPrimitives = WindowsSyncPrimitives()
        #else
        let primitives: any SyncPrimitives = AppleSyncPrimitives()
        #endif

        let primitivesPassed = runPrimitiveVectors(using: primitives)
        let protocolPassed = runProtocolVectors(at: CommandLine.arguments[1], using: primitives)
        let platformPassed = await runPlatformChecks()
        terminate(primitivesPassed && protocolPassed && platformPassed ? 0 : 1)
    }

    private static func runPlatformChecks() async -> Bool {
        #if os(Windows)
        await runGroup("seed-vault", checkSeedVault)
        #else
        true
        #endif
    }
}
