// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation
#if canImport(CryptoKit)
import CryptoKit
#elseif os(Windows)
import YankSync
#endif

enum LauncherDigest {
    static func hash(_ text: String, using helper: LauncherDeveloperHelper) -> String? {
        #if canImport(CryptoKit)
        let data = Data(text.utf8)
        switch helper {
        case .md5: return hexadecimal(Insecure.MD5.hash(data: data))
        case .sha1: return hexadecimal(Insecure.SHA1.hash(data: data))
        case .sha256: return hexadecimal(SHA256.hash(data: data))
        default: return nil
        }
        #elseif os(Windows)
        let algorithm: WindowsHash.Algorithm
        switch helper {
        case .md5: algorithm = .md5
        case .sha1: algorithm = .sha1
        case .sha256: algorithm = .sha256
        default: return nil
        }
        guard let bytes = try? WindowsHash.digest(Data(text.utf8), using: algorithm) else { return nil }
        return hexadecimal(bytes)
        #else
        return nil
        #endif
    }

    #if canImport(CryptoKit) || os(Windows)
    private static func hexadecimal(_ bytes: some Sequence<UInt8>) -> String {
        bytes.map { String(format: "%02x", $0) }.joined()
    }
    #endif
}
