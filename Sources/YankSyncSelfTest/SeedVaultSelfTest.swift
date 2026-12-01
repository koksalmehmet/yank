// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

#if os(Windows)
import Foundation
import WinSDK
#if canImport(WinSDK.UM.Security.WinCrypt)
import WinSDK.UM.Security.WinCrypt
#elseif canImport(WinSDK.Security.WinCrypt)
import WinSDK.Security.WinCrypt
#endif
@_spi(SelfTest) import YankSync

func checkSeedVault() async throws {
    let manager = FileManager.default
    let root = manager.temporaryDirectory.appendingPathComponent("yank sync é-\(UUID().uuidString)", isDirectory: true)
    try manager.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? manager.removeItem(at: root) }

    let vault = try WindowsSyncSeedVault(directory: root)
    #if DEBUG
    let scope = "Yank.debug.ServerSync"
    let otherScope = "Yank.ServerSync"
    #else
    let scope = "Yank.ServerSync"
    let otherScope = "Yank.debug.ServerSync"
    #endif
    let active = root.appendingPathComponent(scope, isDirectory: true)
    let inactive = root.appendingPathComponent(otherScope, isDirectory: true)
    try manager.createDirectory(at: inactive, withIntermediateDirectories: false)

    let seed = Data(0...19)
    let replacement = Data(20...39)
    let account = Data(repeating: 0xab, count: 16)
    let secondAccount = Data(repeating: 0xcd, count: 16)
    let blockedAccount = Data(repeating: 0xef, count: 16)
    try await expectMissing("initialLoad", vault: vault, account: account)
    try await vault.store(seed, for: account)
    try checkBytes("loadedSeed", expected: seed, actual: await vault.load(for: account) ?? Data())
    try await vault.store(replacement, for: account)

    let reopened = try WindowsSyncSeedVault(directory: root)
    try checkBytes("reopenedSeed", expected: replacement, actual: await reopened.load(for: account) ?? Data())
    let name = Wire.hex(account) + ".seed"
    let stored = active.appendingPathComponent(name)
    let ciphertext = try Data(contentsOf: stored)
    guard ciphertext != replacement else {
        throw VectorMismatch(field: "plaintextOnDisk", expected: "", actual: Wire.hex(ciphertext))
    }
    try await reopened.delete(for: account)
    try await expectMissing("deletedSeed", vault: reopened, account: account)
    try await reopened.delete(for: account)
    try protectedEmptySeed().write(to: stored)
    try await expectVaultError(.invalidLength, field: "emptyDPAPIPlaintext") {
        _ = try await reopened.load(for: account)
    }
    try await reopened.delete(for: account)

    let marker = Data([0x42])
    let parentFile = root.appendingPathComponent(name)
    try marker.write(to: parentFile)
    let linkedAccount = Data(repeating: 0x12, count: 16)
    let linkedFile = active.appendingPathComponent(Wire.hex(linkedAccount) + ".seed")
    let linked = linkedFile.path.withCString(encodedAs: UTF16.self) { link in
        parentFile.path.withCString(encodedAs: UTF16.self) { target in
            CreateHardLinkW(link, target, nil)
        }
    }
    guard linked else { throw SyncError.inputOutput }
    try await expectVaultError(.inputOutput, field: "loadHardLink") {
        _ = try await reopened.load(for: linkedAccount)
    }
    try await expectVaultError(.inputOutput, field: "storeHardLink") {
        try await reopened.store(seed, for: linkedAccount)
    }
    try await expectVaultError(.inputOutput, field: "deleteHardLink") {
        try await reopened.delete(for: linkedAccount)
    }
    let otherFile = inactive.appendingPathComponent(name)
    try marker.write(to: otherFile)
    let protectedDirectory = active.appendingPathComponent(Wire.hex(blockedAccount) + ".seed", isDirectory: true)
    try manager.createDirectory(at: protectedDirectory, withIntermediateDirectories: false)
    let nestedFile = protectedDirectory.appendingPathComponent("keep")
    try marker.write(to: nestedFile)
    do {
        try await reopened.delete(for: blockedAccount)
        throw VectorMismatch(field: "deleteDirectory", expected: "696e7075744f7574707574", actual: "")
    } catch SyncError.inputOutput {
        try checkBytes("directoryContents", expected: marker) { try Data(contentsOf: nestedFile) }
    }

    try await reopened.store(seed, for: account)
    try await reopened.store(replacement, for: secondAccount)
    let uppercase = active.appendingPathComponent((Wire.hex(secondAccount) + ".seed").uppercased())
    try manager.moveItem(at: active.appendingPathComponent(Wire.hex(secondAccount) + ".seed"),
                         to: active.appendingPathComponent("case-change"))
    try manager.moveItem(at: active.appendingPathComponent("case-change"), to: uppercase)
    let unrelated = active.appendingPathComponent("keep.txt")
    try marker.write(to: unrelated)
    try await reopened.deleteAll()
    try await expectMissing("bulkDeletedSeed", vault: reopened, account: account)
    try checkCount("bulkDeletedUppercaseSeed", expected: 0, actual: manager.fileExists(atPath: uppercase.path) ? 1 : 0)
    for (field, file) in [("parentFile", parentFile), ("hardLink", linkedFile), ("otherScope", otherFile),
                          ("unrelatedFile", unrelated), ("nestedFile", nestedFile)] {
        try checkBytes(field, expected: marker) { try Data(contentsOf: file) }
    }
}

private func protectedEmptySeed() throws -> Data {
    var empty: UInt8 = 0
    var output = DATA_BLOB(cbData: 0, pbData: nil)
    let succeeded = withUnsafeMutablePointer(to: &empty) { empty in
        var input = DATA_BLOB(cbData: 0, pbData: empty)
        return CryptProtectData(&input, nil, nil, nil, nil, DWORD(CRYPTPROTECT_UI_FORBIDDEN), &output)
    }
    guard succeeded, let bytes = output.pbData else { throw SyncError.inputOutput }
    let protected = Data(bytes: bytes, count: Int(output.cbData))
    guard LocalFree(UnsafeMutableRawPointer(bytes)) == nil else { throw SyncError.inputOutput }
    return protected
}

private func expectVaultError(_ expected: SyncError, field: String, _ operation: () async throws -> Void) async throws {
    do {
        try await operation()
    } catch let actual as SyncError where actual == expected {
        return
    } catch {
        throw VectorMismatch(field: field, expected: String(describing: expected), actual: String(describing: error))
    }
    throw VectorMismatch(field: field, expected: String(describing: expected), actual: "accepted")
}

private func expectMissing(_ field: String, vault: WindowsSyncSeedVault, account: Data) async throws {
    if let seed = try await vault.load(for: account) {
        throw VectorMismatch(field: field, expected: "", actual: Wire.hex(seed))
    }
}
#endif
