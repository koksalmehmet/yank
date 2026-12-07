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

public actor WindowsSyncSeedVault: SyncSeedVault {
    private let directory: URL

    public init(directory: URL) throws(SyncError) {
        guard directory.isFileURL else { throw .invalidLength }
        #if DEBUG
        let service = "Yank.debug.ServerSync"
        #else
        let service = "Yank.ServerSync"
        #endif
        let scoped = directory.appendingPathComponent(service, isDirectory: true)
        _ = try withVaultDirectory(scoped, create: true) { _ in () }
        self.directory = scoped
    }

    public func store(_ seed: Data, for accountID: Data) throws(SyncError) {
        guard Wire.isKeyChainSize(seed.count) else { throw .invalidLength }
        let name = try seedName(accountID)
        let protected = try transform(seed, protecting: true)
        guard try withVaultDirectory(directory, { path throws(SyncError) in
            guard let (handle, _) = try openSeedFile(path + name, access: DWORD(GENERIC_WRITE), disposition: DWORD(OPEN_ALWAYS))
            else { throw .inputOutput }
            defer { closeVaultHandle(handle) }
            var written: DWORD = 0
            let success = protected.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
                WriteFile(handle, bytes.baseAddress, DWORD(bytes.count), &written, nil)
            }
            guard success, written == protected.count, SetEndOfFile(handle), FlushFileBuffers(handle)
            else { throw .inputOutput }
        }) != nil else { throw .inputOutput }
    }

    public func load(for accountID: Data) throws(SyncError) -> Data? {
        let name = try seedName(accountID)
        return try withVaultDirectory(directory) { path throws(SyncError) -> Data? in
            guard let (handle, info) = try openSeedFile(path + name, access: DWORD(GENERIC_READ)) else { return nil }
            defer { closeVaultHandle(handle) }
            guard info.nFileSizeHigh == 0, info.nFileSizeLow > 0 else { throw .inputOutput }
            let size = info.nFileSizeLow
            var protected = Data(count: Int(size))
            var read: DWORD = 0
            let success = protected.withUnsafeMutableBytes { (bytes: UnsafeMutableRawBufferPointer) in
                ReadFile(handle, bytes.baseAddress, size, &read, nil)
            }
            guard success, read == size else { throw .inputOutput }
            return try transform(protected, protecting: false)
        } ?? nil
    }

    public func delete(for accountID: Data) throws(SyncError) {
        let name = try seedName(accountID)
        _ = try withVaultDirectory(directory) { path throws(SyncError) in
            try deleteSeedFile(path + name)
        }
    }

    public func deleteAll() throws(SyncError) {
        _ = try withVaultDirectory(directory) { path throws(SyncError) in
            let names: [String]
            do {
                names = try FileManager.default.contentsOfDirectory(atPath: String(path.dropLast()))
            } catch {
                throw .inputOutput
            }
            for name in names where isVaultFile(name) {
                try deleteSeedFile(path + name, skipUnsafe: true)
            }
        }
    }
}

private let seedExtension = ".seed"
private let cryptProtectUIForbidden = DWORD(CRYPTPROTECT_UI_FORBIDDEN)

private func seedName(_ accountID: Data) throws(SyncError) -> String {
    guard accountID.count == Wire.idSize else { throw .invalidLength }
    return Wire.hex(accountID) + seedExtension
}

private func isVaultFile(_ name: String) -> Bool {
    let normalized = name.lowercased()
    guard normalized.utf8.count == Wire.idSize * 2 + seedExtension.utf8.count,
          normalized.hasSuffix(seedExtension)
    else { return false }
    return normalized.utf8.prefix(Wire.idSize * 2).allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
}

private func withVaultDirectory<T>(_ url: URL, create: Bool = false,
                                   _ body: (String) throws(SyncError) -> T) throws(SyncError) -> T? {
    let representation = url.withUnsafeFileSystemRepresentation { pointer in pointer.flatMap { String(validatingCString: $0) } }
    guard let path = representation?.replacingOccurrences(of: "/", with: "\\") else { throw .inputOutput }
    let parts = path.split(separator: "\\")
    guard let drive = parts.first, drive.utf8.count == 2, drive.last == ":",
          let letter = drive.utf8.first, (65...90).contains(letter) || (97...122).contains(letter),
          path.hasPrefix(String(drive) + "\\")
    else { throw .inputOutput }

    var prefix = String(drive) + "\\"
    var handles: [HANDLE] = []
    defer { for handle in handles.reversed() { closeVaultHandle(handle) } }
    for part in parts.dropFirst() {
        guard !part.contains(":"), part.last != ".", part.last != " " else { throw .inputOutput }
        prefix += part
        var handle = try openVaultPath(prefix, access: DWORD(FILE_LIST_DIRECTORY))
        if handle == nil, create {
            let error = withWindowsWideString(prefix) { path -> DWORD in
                if CreateDirectoryW(path, nil) { return 0 }
                return GetLastError()
            }
            guard error == 0 || error == ERROR_ALREADY_EXISTS else { throw .inputOutput }
            handle = try openVaultPath(prefix, access: DWORD(FILE_LIST_DIRECTORY))
            guard handle != nil else { throw .inputOutput }
        }
        guard let handle else { return nil }
        handles.append(handle)
        let info = try fileInformation(handle)
        guard info.dwFileAttributes & DWORD(FILE_ATTRIBUTE_REPARSE_POINT) == 0,
              info.dwFileAttributes & DWORD(FILE_ATTRIBUTE_DIRECTORY) != 0 else { throw .inputOutput }
        prefix += "\\"
    }
    return try body(prefix)
}

private func openVaultPath(_ path: String, access: DWORD, disposition: DWORD = DWORD(OPEN_EXISTING)) throws(SyncError) -> HANDLE? {
    let (handle, error) = withWindowsWideString(path) { path in
        let handle = CreateFileW(path, access, DWORD(FILE_SHARE_READ), nil, disposition,
                                 DWORD(FILE_FLAG_OPEN_REPARSE_POINT | FILE_FLAG_BACKUP_SEMANTICS), nil)
        if handle == INVALID_HANDLE_VALUE { return (nil as HANDLE?, GetLastError()) }
        return (handle, DWORD(0))
    }
    if let handle { return handle }
    if error == ERROR_FILE_NOT_FOUND || error == ERROR_PATH_NOT_FOUND { return nil }
    throw .inputOutput
}

private func fileInformation(_ handle: HANDLE) throws(SyncError) -> BY_HANDLE_FILE_INFORMATION {
    var info = BY_HANDLE_FILE_INFORMATION()
    guard GetFileType(handle) == FILE_TYPE_DISK, GetFileInformationByHandle(handle, &info) else { throw .inputOutput }
    return info
}

private func openSeedFile(_ path: String, access: DWORD, disposition: DWORD = DWORD(OPEN_EXISTING),
                          skipUnsafe: Bool = false) throws(SyncError) -> (HANDLE, BY_HANDLE_FILE_INFORMATION)? {
    guard let handle = try openVaultPath(path, access: access, disposition: disposition) else { return nil }
    var accepted = false
    defer { if !accepted { closeVaultHandle(handle) } }
    let info = try fileInformation(handle)
    let forbidden = DWORD(FILE_ATTRIBUTE_DIRECTORY | FILE_ATTRIBUTE_REPARSE_POINT)
    guard info.dwFileAttributes & forbidden == 0, info.nNumberOfLinks == 1 else {
        if skipUnsafe { return nil }
        throw .inputOutput
    }
    accepted = true
    return (handle, info)
}

private func deleteSeedFile(_ path: String, skipUnsafe: Bool = false) throws(SyncError) {
    guard let (handle, _) = try openSeedFile(path, access: DWORD(DELETE), skipUnsafe: skipUnsafe) else { return }
    defer { closeVaultHandle(handle) }
    var disposition = FILE_DISPOSITION_INFO(DeleteFile: 1)
    guard SetFileInformationByHandle(handle, FileDispositionInfo, &disposition, DWORD(MemoryLayout.size(ofValue: disposition)))
    else { throw .inputOutput }
}

private func closeVaultHandle(_ handle: HANDLE) {
    if !CloseHandle(handle) {
        let error = GetLastError()
        withWindowsWideString("YankSync vault CloseHandle failed: \(error)") { OutputDebugStringW($0) }
    }
}

private func transform(_ bytes: Data, protecting: Bool) throws(SyncError) -> Data {
    guard let inputSize = DWORD(exactly: bytes.count) else { throw .invalidLength }
    var output = DATA_BLOB(cbData: 0, pbData: nil)
    let succeeded = bytes.withUnsafeBytes { (buffer: UnsafeRawBufferPointer) in
        let pointer = UnsafeMutablePointer(mutating: buffer.bindMemory(to: UInt8.self).baseAddress)
        var input = DATA_BLOB(cbData: inputSize, pbData: pointer)
        if protecting {
            return CryptProtectData(&input, nil, nil, nil, nil, cryptProtectUIForbidden, &output)
        }
        return CryptUnprotectData(&input, nil, nil, nil, nil, cryptProtectUIForbidden, &output)
    }
    guard succeeded else { throw .inputOutput }

    let outputSize = Int(output.cbData)
    let validSize = protecting ? outputSize > 0 : Wire.isKeyChainSize(outputSize)
    guard let pointer = output.pbData else {
        throw !protecting && !validSize ? .invalidLength : .inputOutput
    }
    var result = validSize ? Data(bytes: pointer, count: outputSize) : nil
    let raw = UnsafeMutableRawPointer(pointer)
    if !protecting {
        wipeWindowsBytes(UnsafeMutableRawBufferPointer(start: raw, count: outputSize))
    }
    guard LocalFree(raw) == nil else {
        if !protecting { result?.withUnsafeMutableBytes(wipeWindowsBytes) }
        throw .inputOutput
    }
    guard let result else { throw protecting ? .inputOutput : .invalidLength }
    return result
}
#endif
