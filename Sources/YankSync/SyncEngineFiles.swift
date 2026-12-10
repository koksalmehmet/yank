// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation

extension SyncEngine {
    private static let downloadRangeBytes: UInt64 = 8 * 1024 * 1024
    private static let partialFolderName = "partial"
    private static let partialLifetime: TimeInterval = 7 * 24 * 60 * 60

    private struct LocalFile {
        let url: URL
        let content: SyncFileContent
    }

    private struct LocalContents: Encodable {
        let item: Data
        let files: [String: SyncFileContent]
    }

    func ensureFile(_ descriptor: SyncFileDescriptor, id: SyncRecordID, name: String,
                    adapter: any SyncCollectionAdapter, info: SyncServerInfo) async throws(SyncEngineError) {
        let content = SyncFileContent(descriptor)
        let present: Bool
        do { present = try await adapter.hasFile(recordID: id.id, name: name, content: content) }
        catch { throw .adapter(error) }
        if present { return }
        guard let size = YankSync.sealedFileSize(length: descriptor.length), size <= info.maxFileBytes else {
            throw .fileTooLarge
        }
        let folder = try makeStagingFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let sealed = folder.appendingPathComponent("sealed")
        let plain = folder.appendingPathComponent("plain")
        try checkCancellation()
        try await downloadSealed(descriptor, totalBytes: size, to: sealed, folder: folder)
        try checkCancellation()
        do {
            try SyncDisk.emptyFile(plain)
            let input = try FileHandle(forReadingFrom: sealed)
            defer { try? input.close() }
            let output = try FileHandle(forWritingTo: plain)
            defer { try? output.close() }
            try sync.openFile(from: input, to: output, descriptor: descriptor)
            try output.close()
        } catch let error as SyncError {
            if error == .cancelled { throw .cancelled }
            throw .file(error)
        }
        catch { throw .file(.inputOutput) }

        try checkCancellation()
        do { try await adapter.receiveFile(at: plain, recordID: id.id, name: name, content: content) }
        catch { throw .adapter(error) }
    }

    /// Downloads the sealed file. A big file comes in ranges and is kept as it grows, so a download that stops
    /// carries on from the bytes already here the next time.
    private func downloadSealed(_ descriptor: SyncFileDescriptor, totalBytes: UInt64, to sealed: URL,
                                folder: URL) async throws(SyncEngineError) {
        guard totalBytes > Self.downloadRangeBytes else {
            try await fetchSealed(descriptor.id, to: sealed)
            return
        }
        let partial = try partialDownload(for: descriptor.id)
        var have = (try? FileManager.default.attributesOfItem(atPath: partial.path)[.size] as? UInt64) ?? 0
        if have > totalBytes {
            try? FileManager.default.removeItem(at: partial)
            have = 0
        }
        if have == 0 {
            do { try SyncDisk.emptyFile(partial) } catch { throw .file(.inputOutput) }
        }
        let piece = folder.appendingPathComponent("range")
        while have < totalBytes {
            try checkCancellation()
            let last = min(have + Self.downloadRangeBytes, totalBytes) - 1
            try await fetchSealed(descriptor.id, to: piece, range: .bytes(have...last))
            do {
                let bytes = try Data(contentsOf: piece, options: .mappedIfSafe)
                guard UInt64(bytes.count) == last - have + 1 else { throw SyncHTTPError.invalidResponse }
                let handle = try FileHandle(forWritingTo: partial)
                defer { try? handle.close() }
                try handle.seekToEnd()
                try handle.write(contentsOf: bytes)
                try FileManager.default.removeItem(at: piece)
                have = last + 1
            } catch let error as SyncHTTPError {
                throw .fileDownload(error)
            } catch { throw .file(.inputOutput) }
        }
        do { try FileManager.default.moveItem(at: partial, to: sealed) }
        catch { throw .file(.inputOutput) }
    }

    private func fetchSealed(_ id: Data, to file: URL, range: SyncFileRange? = nil) async throws(SyncEngineError) {
        do { try await client.getFile(keys, id: id, to: file, range: range) }
        catch {
            try checkCancellation()
            switch error {
            case .unauthorized, .forbidden, .invalidGrant, .invalidDPoP, .dpopNonce,
                 .oidcRequired, .accountUnknown,
                 .rateLimited, .cancelled, .notFound, .tooLarge:
                throw .http(error)
            default:
                throw .fileDownload(error)
            }
        }
    }

    private func partialDownload(for id: Data) throws(SyncEngineError) -> URL {
        let folder = state.stagingDirectory.appendingPathComponent(Self.partialFolderName, isDirectory: true)
        try createStagingFolder(folder)
        return folder.appendingPathComponent(Wire.hex(id))
    }

    /// Forgets half-finished downloads that nothing has carried on for a week.
    func prunePartialDownloads(now: Date = Date()) {
        let folder = state.stagingDirectory.appendingPathComponent(Self.partialFolderName, isDirectory: true)
        let files = (try? FileManager.default.contentsOfDirectory(
            at: folder, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        for file in files {
            let changed = (try? file.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
            if let changed, now.timeIntervalSince(changed) > Self.partialLifetime {
                try? FileManager.default.removeItem(at: file)
            }
        }
    }

    func pushItem(_ original: SyncLocalItem, id: SyncRecordID, adapter: any SyncCollectionAdapter,
                  info: SyncServerInfo) async throws(SyncEngineError) {
        var item = original
        if item.deferredFile != nil {
            try await pushItemWrites(item, id: id, adapter: adapter, info: info, deferringFile: true)
            guard let current = try await currentItem(id, adapter: adapter) else { return }
            item = current
        }
        try await pushItemWrites(item, id: id, adapter: adapter, info: info, deferringFile: false)
    }

    private func pushItemWrites(_ original: SyncLocalItem, id: SyncRecordID, adapter: any SyncCollectionAdapter,
                                info: SyncServerInfo, deferringFile: Bool) async throws(SyncEngineError) {
        let maxAttempts = 3
        var current = original
        if adapter is SyncDevices {
            guard let refreshed = try await refreshDeviceBeforeWrite(original, id: id, adapter: adapter, info: info) else {
                return
            }
            current = refreshed
        }
        for _ in 0..<maxAttempts {
            let snapshot = await state.snapshot()
            let pending = snapshot.pending[id]
            if deferringFile {
                guard let name = current.deferredFile?.name, snapshot.records[id]?.agreement?.files[name] == nil else {
                    return
                }
                if let pending, let descriptor = pending.files[name] {
                    if YankSync.sealedFileSize(length: descriptor.length).map({ $0 <= info.maxFileBytes }) == true { return }
                    try await discardPending(pending, id: id)
                    continue
                }
            }
            let item = try writeItem(current, deferringFile: deferringFile)
            let wasPending = pending != nil
            if !wasPending {
                guard try await prepareWrite(item, id: id, adapter: adapter, info: info) else { return }
            }
            guard let merged = try await pushPending(id: id, adapter: adapter, info: info, deferringFile: deferringFile) else {
                if wasPending { continue }
                return
            }
            if let replacement = merged.first(where: { $0.id == id.id }) { current = replacement }
            else {
                guard let replacement = try await currentItem(id, adapter: adapter) else { return }
                current = replacement
            }
        }
        throw .conflictsExhausted
    }

    private func writeItem(_ item: SyncLocalItem, deferringFile: Bool) throws(SyncEngineError) -> SyncLocalItem {
        guard deferringFile else { return item }
        do { return try item.deferringFile() }
        catch { throw .record(error) }
    }

    private func refreshDeviceBeforeWrite(_ item: SyncLocalItem, id: SyncRecordID,
                                          adapter: any SyncCollectionAdapter, info: SyncServerInfo)
        async throws(SyncEngineError) -> SyncLocalItem? {
        let snapshot = await state.snapshot()
        guard let agreement = snapshot.records[id]?.agreement else { return item }
        let known: SyncLocalItem?
        do throws(SyncError) { known = try snapshot.acknowledgedDevice?.localItem() }
        catch { throw .record(error) }
        guard let remote = try await readDeviceIfNeeded(id, known: known, agreement: agreement,
                                                         adapter: adapter, info: info) else { return item }
        let merged = try await merge([remote], using: adapter)
        try await save { $0.records[id, default: SyncState.RecordState()].agreement = remote.agreement }
        if let pending = snapshot.pending[id] { try await discardPending(pending, id: id) }
        let candidate = merged.items.first
        do throws(SyncError) {
            let incumbent = try SyncDeviceRecord.decode(remote.item)
            if candidate?.json == (try incumbent.localItem()).json { return nil }
        } catch { throw .record(error) }
        return candidate
    }

    private func readDeviceIfNeeded(_ id: SyncRecordID, known: SyncLocalItem?, agreement: SyncAgreement,
                                    adapter: any SyncCollectionAdapter, info: SyncServerInfo)
        async throws(SyncEngineError) -> OpenedItem? {
        do throws(SyncError) {
            if let known {
                let envelope = try SyncRecordEnvelope(item: known.json, files: [:]).encoded()
                if try sync.crypto.sha256(envelope) == agreement.envelopeDigest { return nil }
            }
        } catch { throw .record(error) }
        let record: SyncRemoteRecord
        do { record = try await client.getRecord(keys, id) }
        catch .notFound { return nil }
        catch { throw .http(error) }
        guard record.entry.position >= agreement.position else { throw .http(.invalidResponse) }
        return try await readItem(record, id: id, adapter: adapter, info: info)
    }

    private func prepareWrite(_ item: SyncLocalItem, id: SyncRecordID, adapter: any SyncCollectionAdapter,
                              info: SyncServerInfo) async throws(SyncEngineError) -> Bool {
        let upload = try await uploadItem(item, id: id, adapter: adapter)
        let agreedFiles = item.deferredFile == nil ? nil : await state.agreement(for: id)?.files
        var localFiles: [String: LocalFile] = [:]
        for name in item.fileNames.sorted() {
            try checkCancellation()
            let url: URL
            do { url = try await adapter.fileForUpload(named: name, in: item) }
            catch { throw .adapter(error) }
            let limit = name == item.deferredFile?.name && agreedFiles?[name] != nil ? UInt64.max : info.maxFileBytes
            localFiles[name] = LocalFile(url: url, content: try hashFile(at: url, limit: limit))
        }

        let localDigest: Data
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            let local = LocalContents(item: upload.json, files: localFiles.mapValues(\.content))
            localDigest = try sync.crypto.sha256(encoder.encode(local))
        } catch { throw .record(.invalidRecord) }
        let snapshot = await state.snapshot()
        let rejection = rejected(localDigest, info: info)
        guard snapshot.rejected[id] != rejection else { return false }
        let agreement = snapshot.records[id]?.agreement
        var files: [String: SyncFileDescriptor] = [:]
        var reused: Set<Data> = []
        for name in localFiles.keys.sorted() {
            guard let old = agreement?.files[name], let local = localFiles[name],
                  SyncFileContent(old) == local.content else { continue }
            files[name] = old
            reused.insert(old.id)
        }

        let folderID = UUID()
        let folder = stagingFolder(folderID)
        var createdFolder = false
        var saved = false
        defer { if createdFolder && !saved { try? FileManager.default.removeItem(at: folder) } }
        var uploads: [Data] = []
        do {
            let oldFiles = (agreement?.files ?? [:]).sorted { $0.key < $1.key }.map(\.value)
            for (name, file) in localFiles.sorted(by: { $0.key < $1.key }) where files[name] == nil {
                if let old = oldFiles.first(where: { !reused.contains($0.id) && SyncFileContent($0) == file.content }) {
                    files[name] = old
                    reused.insert(old.id)
                    continue
                }
                guard let bytes = YankSync.sealedFileSize(length: file.content.length), bytes <= info.maxFileBytes else {
                    throw SyncEngineError.fileTooLarge
                }
                if !createdFolder {
                    try createStagingFolder(folder)
                    createdFolder = true
                }
                let descriptor = try stageFile(file, in: folder, info: info)
                files[name] = descriptor
                uploads.append(descriptor.id)
            }

            let envelope = try SyncRecordEnvelope(item: upload.json, files: files).encoded()
            let digest = try sync.crypto.sha256(envelope)
            if digest == agreement?.envelopeDigest { return false }
            guard UInt64(envelope.count) < info.maxRecordBytes else { throw SyncEngineError.recordTooLarge }
            let sealed = try sealUpload(envelope, id: id, matching: upload.sealedNotice)
            guard UInt64(sealed.ciphertext.count) <= info.maxRecordBytes else { throw SyncEngineError.recordTooLarge }
            let oldIDs = Set((agreement?.files ?? [:]).values.map(\.id))
            let removals = oldIDs.subtracting(files.values.map(\.id))
            let pending = SyncState.PendingWrite(basePosition: agreement?.position, digest: digest,
                newestChange: upload.newestChange, files: files, folder: folderID, uploads: uploads, removals: removals,
                writeSalt: sealed.writeSalt, ciphertext: sealed.ciphertext, localDigest: localDigest)
            try await save { $0.pending[id] = pending }
            saved = true
            return true
        } catch let error as SyncEngineError {
            if error == .fileTooLarge || error == .recordTooLarge {
                try await save { $0.rejected[id] = rejection }
            }
            throw error
        } catch let error as SyncError { throw .record(error) }
        catch { throw .state(.inputOutput) }
    }

    private func sealUpload(_ envelope: Data, id: SyncRecordID, matching prepared: SealedSyncRecord?)
        throws(SyncError) -> SealedSyncRecord {
        if id.collection == .notices, let prepared,
           (try? sync.openRecord(prepared, accountID: keys.accountID, dataKey: keys.dataKey,
                                 collection: id.collection, recordID: id.id)) == envelope {
            return prepared
        }
        return try sync.sealRecord(envelope, accountID: keys.accountID, dataKey: keys.dataKey,
                                   collection: id.collection, recordID: id.id)
    }

    func currentItem(_ id: SyncRecordID, adapter: any SyncCollectionAdapter) async throws(SyncEngineError)
        -> SyncLocalItem? {
        do { return try await adapter.localItem(id: id.id) }
        catch { throw .adapter(error) }
    }

    private func uploadItem(_ local: SyncLocalItem, id: SyncRecordID, adapter: any SyncCollectionAdapter)
        async throws(SyncEngineError) -> SyncLocalItem {
        guard local.needsRemoteItemForUpload else { return local }
        let record: SyncRemoteRecord
        do { record = try await client.getRecord(keys, id) }
        catch where error == .notFound { return local }
        catch { throw .http(error) }
        let envelope: SyncRecordEnvelope
        do {
            let plain = try sync.openRecord(record.sealedRecord(), accountID: keys.accountID, dataKeys: keys.dataKeys,
                                           collection: id.collection, recordID: id.id)
            envelope = try SyncRecordEnvelope(bytes: plain)
        } catch { throw .record(error) }
        do { return try await adapter.itemForUpload(local, preserving: SyncIncomingItem(id: id, envelope: envelope)) }
        catch { throw .adapter(error) }
    }

    func discardPending(_ pending: SyncState.PendingWrite, id: SyncRecordID) async throws(SyncEngineError) {
        try await save {
            $0.pending.removeValue(forKey: id)
            $0.pendingUploadRemovals = ($0.pendingUploadRemovals ?? []).union(pending.uploads)
        }
        do { try FileManager.default.removeItem(at: stagingFolder(pending.folder)) }
        catch let error as CocoaError where error.code == .fileNoSuchFile {}
        catch { throw .state(.inputOutput) }
    }

    private func refreshedPending(_ current: SyncLocalItem, id: SyncRecordID, pending: SyncState.PendingWrite,
                                  adapter: any SyncCollectionAdapter, info: SyncServerInfo, deferringFile: Bool)
        async throws(SyncEngineError) -> SyncState.PendingWrite? {
        let item = try writeItem(current, deferringFile: deferringFile)
        guard item.fileNames == Set(pending.files.keys) else { return nil }
        let upload = try await uploadItem(item, id: id, adapter: adapter)
        let envelope: Data
        let digest: Data
        do {
            envelope = try SyncRecordEnvelope(item: upload.json, files: pending.files).encoded()
            digest = try sync.crypto.sha256(envelope)
        } catch { throw .record(.invalidRecord) }
        let same = digest == pending.digest
        guard same || (info.resumableUpload == true && !pending.uploads.isEmpty) else { return nil }
        for (name, descriptor) in pending.files {
            let url: URL
            do { url = try await adapter.fileForUpload(named: name, in: item) }
            catch { throw .adapter(error) }
            let limit = pending.uploads.contains(descriptor.id) ? info.maxFileBytes : UInt64.max
            guard try hashFile(at: url, limit: limit) == SyncFileContent(descriptor) else { return nil }
        }
        if !pending.files.isEmpty || item.needsRemoteItemForUpload {
            guard try await currentItem(id, adapter: adapter) == current else { return nil }
        }
        if same { return pending }
        do {
            guard UInt64(envelope.count) < info.maxRecordBytes else { return nil }
            let sealed = try sync.sealRecord(envelope, accountID: keys.accountID, dataKey: keys.dataKey,
                                             collection: id.collection, recordID: id.id)
            guard UInt64(sealed.ciphertext.count) <= info.maxRecordBytes else { return nil }
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            let local = LocalContents(item: upload.json, files: pending.files.mapValues { SyncFileContent($0) })
            let localDigest = try sync.crypto.sha256(encoder.encode(local))
            return SyncState.PendingWrite(basePosition: pending.basePosition, digest: digest,
                                          newestChange: upload.newestChange, files: pending.files,
                                          folder: pending.folder, uploads: pending.uploads, removals: pending.removals,
                                          writeSalt: sealed.writeSalt, ciphertext: sealed.ciphertext, localDigest: localDigest)
        } catch { throw .record(.invalidRecord) }
    }

    private func changedPending(_ pending: SyncState.PendingWrite, id: SyncRecordID,
                                adapter: any SyncCollectionAdapter, info: SyncServerInfo, deferringFile: Bool)
        async throws(SyncEngineError) -> [SyncLocalItem]? {
        let current = try await currentItem(id, adapter: adapter)
        if let current {
            do {
                if let refreshed = try await refreshedPending(current, id: id, pending: pending, adapter: adapter,
                                                              info: info, deferringFile: deferringFile) {
                    if refreshed.digest == pending.digest { return nil }
                    try await save { $0.pending[id] = refreshed }
                    return [current]
                }
            } catch {
                switch error {
                case .adapter, .record, .file:
                    try await discardPending(pending, id: id)
                default: break
                }
                throw error
            }
        }
        try await discardPending(pending, id: id)
        return try await currentItem(id, adapter: adapter).map { [$0] } ?? []
    }

    private func pushPending(id: SyncRecordID, adapter: any SyncCollectionAdapter,
                             info: SyncServerInfo, deferringFile: Bool) async throws(SyncEngineError) -> [SyncLocalItem]? {
        guard let pending = await state.snapshot().pending[id] else { return nil }
        let folder = stagingFolder(pending.folder)
        try await checkWritable()
        if let changed = try await changedPending(pending, id: id, adapter: adapter, info: info, deferringFile: deferringFile) {
            return changed
        }
        do {
            guard UInt64(pending.ciphertext.count) <= info.maxRecordBytes else { throw SyncEngineError.recordTooLarge }
            for (index, fileID) in pending.uploads.enumerated() {
                if index != 0 {
                    try await checkWritable()
                    if let changed = try await changedPending(pending, id: id, adapter: adapter, info: info,
                                                              deferringFile: deferringFile) {
                        return changed
                    }
                }
                guard let (name, descriptor) = pending.files.first(where: { $0.value.id == fileID }) else {
                    throw SyncEngineError.file(.invalidFileDescriptor)
                }
                guard let bytes = YankSync.sealedFileSize(length: descriptor.length), bytes <= info.maxFileBytes else {
                    throw SyncEngineError.fileTooLarge
                }
                let sealed = folder.appendingPathComponent(Wire.hex(fileID))
                if info.resumableUpload != true, FileManager.default.fileExists(atPath: sealed.path) {
                    try await client.putFile(keys, id: fileID, from: sealed)
                    continue
                }
                guard let current = try await currentItem(id, adapter: adapter) else { return [] }
                let item = try writeItem(current, deferringFile: deferringFile)
                let plaintext: URL
                do throws(SyncError) { plaintext = try await adapter.fileForUpload(named: name, in: item) }
                catch { throw SyncEngineError.adapter(error) }
                if info.resumableUpload == true {
                    let manifest = sealed.appendingPathExtension("hashes")
                    let hashes = try fileChunkHashes(at: manifest, plaintext: plaintext, descriptor: descriptor)
                    try await client.uploadFile(keys, descriptor: descriptor, from: plaintext, hashes: hashes, info: info)
                } else {
                    try sealFile(from: plaintext, to: sealed, descriptor: descriptor)
                    try await client.putFile(keys, id: fileID, from: sealed)
                }
            }
            if !pending.uploads.isEmpty {
                try await checkWritable()
                if let changed = try await changedPending(pending, id: id, adapter: adapter, info: info,
                                                          deferringFile: deferringFile) {
                    return changed
                }
            }
            let position = try await client.putRecord(keys, id, record: pending.sealed, basedOn: pending.basePosition)
            try await accept(pending, id: id, at: position, adapter: adapter)
            if id.collection != .devices { uploadedChanges &+= 1 }
        } catch SyncHTTPError.conflict(let current) {
            let merged: [SyncLocalItem]
            let agreement: SyncAgreement?
            var retryError: SyncEngineError?
            if let current {
                guard (try? current.entry.recordID()) == id, current.entry.position > 0 else {
                    throw .http(.invalidResponse)
                }
                if let sealed = try? current.sealedRecord(), current.entry.position > (pending.basePosition ?? 0),
                   sealed.writeSalt == pending.writeSalt, sealed.ciphertext == pending.ciphertext {
                    try await accept(pending, id: id, at: current.entry.position, adapter: adapter)
                    if id.collection != .devices { uploadedChanges &+= 1 }
                    return nil
                }
                let opened = try await readItem(current, id: id, adapter: adapter, info: info)
                let result = try await merge([opened], using: adapter)
                merged = result.items
                retryError = result.retryIDs.contains(id.id) ? opened.fileErrors.first : nil
                agreement = retryError == nil ? opened.agreement : await state.agreement(for: id)
            } else {
                agreement = nil
                merged = []
            }
            try await save {
                $0.pending.removeValue(forKey: id)
                $0.records[id, default: SyncState.RecordState()].agreement = agreement
                $0.pendingUploadRemovals = ($0.pendingUploadRemovals ?? []).union(pending.uploads)
            }
            try? FileManager.default.removeItem(at: folder)
            if let retryError { throw retryError }
            return merged
        } catch let error as SyncHTTPError {
            throw .http(error)
        } catch let error as SyncEngineError {
            if error == .fileTooLarge || error == .recordTooLarge {
                try await reject(pending, id: id, info: info)
            }
            throw error
        } catch {
            throw .state(.inputOutput)
        }
        return nil
    }

    private func accept(_ pending: SyncState.PendingWrite, id: SyncRecordID,
                        at position: UInt64, adapter: any SyncCollectionAdapter) async throws(SyncEngineError) {
        let envelope: SyncRecordEnvelope
        do {
            envelope = try SyncRecordEnvelope(bytes: sync.openRecord(pending.sealed, accountID: keys.accountID,
                dataKeys: keys.dataKeys, collection: id.collection, recordID: id.id))
        } catch { throw .state(error) }
        let item = SyncIncomingItem(id: id, envelope: envelope)
        do { try await adapter.acknowledge(item, at: position) }
        catch { throw .adapter(error) }
        let agreement = SyncAgreement(position: position, envelopeDigest: pending.digest,
                                      newestChange: pending.newestChange, files: pending.files)
        let receipt = SyncAcceptedWrite(position: position, envelopeDigest: pending.digest,
                                        newestChange: pending.newestChange)
        try await save {
            $0.records[id, default: SyncState.RecordState()].agreement = agreement
            $0.records[id]?.acceptedWrite = receipt
            $0.pending.removeValue(forKey: id)
            $0.rejected.removeValue(forKey: id)
            $0.removals.formUnion(pending.removals)
        }
        let folder = stagingFolder(pending.folder)
        try? FileManager.default.removeItem(at: folder)
    }

    private func reject(_ pending: SyncState.PendingWrite, id: SyncRecordID, info: SyncServerInfo)
        async throws(SyncEngineError) {
        let rejection = rejected(pending.localDigest, info: info)
        try await save {
            $0.rejected[id] = rejection
            $0.pending.removeValue(forKey: id)
            $0.pendingUploadRemovals = ($0.pendingUploadRemovals ?? []).union(pending.uploads)
        }
        let folder = stagingFolder(pending.folder)
        try? FileManager.default.removeItem(at: folder)
    }

    private func rejected(_ localDigest: Data, info: SyncServerInfo) -> SyncState.RejectedWrite {
        SyncState.RejectedWrite(localDigest: localDigest, maxFileBytes: info.maxFileBytes, maxRecordBytes: info.maxRecordBytes)
    }

    func deleteRemovedFiles() async throws(SyncEngineError) {
        for id in await state.snapshot().removals {
            try await checkWritable()
            do { try await client.deleteFile(keys, id: id) }
            catch where error == .notFound {}
            catch { throw .http(error) }
            try await save { $0.removals.remove(id) }
        }
    }

    func deleteAbandonedUploads(info: SyncServerInfo) async throws(SyncEngineError) {
        let uploads = await state.snapshot().pendingUploadRemovals ?? []
        if info.resumableUpload == true {
            for id in uploads {
                try await checkWritable()
                do { try await client.deleteFileUpload(keys, id: id) }
                catch where error == .notFound {}
                catch { throw .http(error) }
                try await save { $0.pendingUploadRemovals?.remove(id) }
            }
        } else if !uploads.isEmpty {
            try await save { $0.pendingUploadRemovals = nil }
        }
    }

    func prepareStaging(_ snapshot: SyncState.Contents) throws(SyncEngineError) {
        do {
            let retained = Set(snapshot.pending.values.map(\.folder))
            let folders = try FileManager.default.contentsOfDirectory(at: state.stagingDirectory,
                                                                       includingPropertiesForKeys: nil)
            for folder in folders {
                if let id = UUID(uuidString: folder.lastPathComponent), !retained.contains(id) {
                    try FileManager.default.removeItem(at: folder)
                }
            }
        } catch { throw .state(.inputOutput) }
        prunePartialDownloads()
    }

    private func makeStagingFolder() throws(SyncEngineError) -> URL {
        let folder = stagingFolder(UUID())
        try createStagingFolder(folder)
        return folder
    }

    private func stagingFolder(_ id: UUID) -> URL {
        state.stagingDirectory.appendingPathComponent(id.uuidString, isDirectory: true)
    }

    private func createStagingFolder(_ url: URL) throws(SyncEngineError) {
        do { try SyncDisk.createDirectory(url) }
        catch { throw .state(.inputOutput) }
    }

    private func hashFile(at url: URL, limit: UInt64) throws(SyncEngineError) -> SyncFileContent {
        do {
            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }
            let fileLength = try handle.seekToEnd()
            guard YankSync.sealedFileSize(length: fileLength).map({ $0 <= limit }) ?? false else {
                return SyncFileContent(length: fileLength, sha256: Data())
            }
            try handle.seek(toOffset: 0)
            var hash = try sync.crypto.makeSHA256()
            var length: UInt64 = 0
            while true {
                try checkCancellation()
                guard let chunk = try handle.read(upToCount: YankSync.fileChunkSize), !chunk.isEmpty else { break }
                length += UInt64(chunk.count)
                try hash.update(chunk)
            }
            return try SyncFileContent(length: length, sha256: hash.finalize())
        } catch let error as SyncError { throw .file(error) }
        catch let error as SyncEngineError { throw error }
        catch { throw .file(.inputOutput) }
    }

    private func stageFile(_ file: LocalFile, in folder: URL, info: SyncServerInfo) throws(SyncEngineError) -> SyncFileDescriptor {
        do {
            try checkCancellation()
            let descriptor = try sync.makeFileDescriptor(length: file.content.length, sha256: file.content.sha256)
            let sealed = folder.appendingPathComponent(Wire.hex(descriptor.id))
            if info.resumableUpload == true {
                _ = try fileChunkHashes(at: sealed.appendingPathExtension("hashes"), plaintext: file.url,
                                        descriptor: descriptor)
            } else {
                try sealFile(from: file.url, to: sealed, descriptor: descriptor)
            }
            return descriptor
        } catch let error as SyncError { throw .file(error) }
        catch let error as SyncEngineError { throw error }
        catch { throw .file(.inputOutput) }
    }

    private func sealFile(from plaintext: URL, to sealed: URL, descriptor: SyncFileDescriptor) throws(SyncEngineError) {
        let temporary = sealed.appendingPathExtension("tmp")
        do {
            try SyncDisk.emptyFile(temporary)
            let input = try FileHandle(forReadingFrom: plaintext)
            let output = try FileHandle(forWritingTo: temporary)
            guard try sync.sealFile(from: input, to: output, fileID: descriptor.id, fileKey: descriptor.key) == descriptor else {
                throw SyncError.fileHashMismatch
            }
            try output.synchronize()
            try output.close()
            try FileManager.default.moveItem(at: temporary, to: sealed)
        } catch SyncError.cancelled { throw .cancelled }
        catch let error as SyncError { throw .file(error) }
        catch { throw .file(.inputOutput) }
    }

    private func fileChunkHashes(at manifest: URL, plaintext: URL, descriptor: SyncFileDescriptor) throws(SyncEngineError) -> Data {
        do {
            if FileManager.default.fileExists(atPath: manifest.path) { return try Data(contentsOf: manifest) }
            let input = try FileHandle(forReadingFrom: plaintext)
            let hashes = try sync.fileChunkHashes(from: input, descriptor: descriptor)
            try SyncDisk.write(hashes, to: manifest)
            return hashes
        } catch SyncError.cancelled { throw .cancelled }
        catch let error as SyncError { throw .file(error) }
        catch { throw .file(.inputOutput) }
    }
}
