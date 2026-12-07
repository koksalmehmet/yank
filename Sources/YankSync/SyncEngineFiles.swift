// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation

extension SyncEngine {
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
        guard let size = sealedSize(length: descriptor.length), size <= info.maxFileBytes else {
            throw .fileTooLarge
        }
        let folder = try makeStagingFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let sealed = folder.appendingPathComponent("sealed")
        let plain = folder.appendingPathComponent("plain")
        try checkCancellation()
        do { try await client.getFile(keys, id: descriptor.id, to: sealed) }
        catch {
            try checkCancellation()
            switch error {
            case .unauthorized, .forbidden, .invalidGrant, .invalidDPoP, .notReady, .dpopNonce,
                 .oidcRequired, .accountUnknown,
                 .moved, .frozen, .rateLimited, .cancelled, .notFound, .tooLarge:
                throw .http(error)
            default:
                throw .fileDownload(error)
            }
        }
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

    func pushItem(_ original: SyncLocalItem, id: SyncRecordID, adapter: any SyncCollectionAdapter,
                  info: SyncServerInfo) async throws(SyncEngineError) {
        let maxAttempts = 3
        var item = original
        if adapter is SyncDevices {
            guard let refreshed = try await refreshDeviceBeforeWrite(original, id: id, adapter: adapter, info: info) else {
                return
            }
            item = refreshed
        }
        for _ in 0..<maxAttempts {
            let wasPending = await state.snapshot().pending[id] != nil
            if !wasPending {
                guard try await prepareWrite(item, id: id, adapter: adapter, info: info) else { return }
            }
            guard let merged = try await pushPending(id: id, adapter: adapter, info: info) else {
                if wasPending { continue }
                return
            }
            if let replacement = merged.first(where: { $0.id == id.id }) { item = replacement }
            else {
                guard let replacement = try await currentItem(id, adapter: adapter) else { return }
                item = replacement
            }
        }
        throw .conflictsExhausted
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
        var localFiles: [String: LocalFile] = [:]
        for name in item.fileNames.sorted() {
            try checkCancellation()
            let url: URL
            do { url = try await adapter.fileForUpload(named: name, in: item) }
            catch { throw .adapter(error) }
            localFiles[name] = LocalFile(url: url, content: try hashFile(at: url, limit: info.maxFileBytes))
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
                guard let bytes = sealedSize(length: file.content.length), bytes <= info.maxFileBytes else {
                    throw SyncEngineError.fileTooLarge
                }
                if !createdFolder {
                    try createStagingFolder(folder)
                    createdFolder = true
                }
                let fileID = try sync.crypto.randomBytes(count: Wire.idSize)
                let descriptor = try sealFile(file, id: fileID, in: folder)
                files[name] = descriptor
                uploads.append(fileID)
            }

            let envelope = try SyncRecordEnvelope(item: upload.json, files: files).encoded()
            let digest = try sync.crypto.sha256(envelope)
            if digest == agreement?.envelopeDigest { return false }
            guard UInt64(envelope.count) < info.maxRecordBytes else { throw SyncEngineError.recordTooLarge }
            let sealed = try sync.sealRecord(envelope, accountID: keys.accountID, dataKey: keys.dataKey,
                                             collection: id.collection, recordID: id.id)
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
        try await save { $0.pending.removeValue(forKey: id) }
        do { try FileManager.default.removeItem(at: stagingFolder(pending.folder)) }
        catch let error as CocoaError where error.code == .fileNoSuchFile {}
        catch { throw .state(.inputOutput) }
    }

    private func matchesPending(_ item: SyncLocalItem, id: SyncRecordID, pending: SyncState.PendingWrite,
                                adapter: any SyncCollectionAdapter, info: SyncServerInfo)
        async throws(SyncEngineError) -> Bool {
        guard item.fileNames == Set(pending.files.keys) else { return false }
        let upload = try await uploadItem(item, id: id, adapter: adapter)
        do {
            let envelope = try SyncRecordEnvelope(item: upload.json, files: pending.files).encoded()
            guard try sync.crypto.sha256(envelope) == pending.digest else { return false }
        } catch { throw .record(.invalidRecord) }
        for (name, descriptor) in pending.files {
            let url: URL
            do { url = try await adapter.fileForUpload(named: name, in: item) }
            catch { throw .adapter(error) }
            guard try hashFile(at: url, limit: info.maxFileBytes) == SyncFileContent(descriptor) else { return false }
        }
        if pending.files.isEmpty, !item.needsRemoteItemForUpload { return true }
        return try await currentItem(id, adapter: adapter) == item
    }

    private func changedPending(_ pending: SyncState.PendingWrite, id: SyncRecordID,
                                adapter: any SyncCollectionAdapter, info: SyncServerInfo)
        async throws(SyncEngineError) -> [SyncLocalItem]? {
        let current = try await currentItem(id, adapter: adapter)
        if let current {
            do {
                if try await matchesPending(current, id: id, pending: pending, adapter: adapter, info: info) { return nil }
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
                     info: SyncServerInfo) async throws(SyncEngineError) -> [SyncLocalItem]? {
        guard let pending = await state.snapshot().pending[id] else { return nil }
        let folder = stagingFolder(pending.folder)
        try await checkWritable()
        if let changed = try await changedPending(pending, id: id, adapter: adapter, info: info) {
            return changed
        }
        do {
            guard UInt64(pending.ciphertext.count) <= info.maxRecordBytes else { throw SyncEngineError.recordTooLarge }
            let files = pending.files.values.filter { pending.uploads.contains($0.id) }
            guard files.allSatisfy({ descriptor in
                sealedSize(length: descriptor.length).map { $0 <= info.maxFileBytes } ?? false
            }) else { throw SyncEngineError.fileTooLarge }
            for (index, fileID) in pending.uploads.enumerated() {
                if index != 0 {
                    try await checkWritable()
                    if let changed = try await changedPending(pending, id: id, adapter: adapter, info: info) {
                        return changed
                    }
                }
                let file = folder.appendingPathComponent(Wire.hex(fileID))
                try await client.putFile(keys, id: fileID, from: file)
            }
            if !pending.uploads.isEmpty {
                try await checkWritable()
                if let changed = try await changedPending(pending, id: id, adapter: adapter, info: info) {
                    return changed
                }
            }
            let position = try await client.putRecord(keys, id, record: pending.sealed, basedOn: pending.basePosition)
            try await accept(pending, id: id, at: position, adapter: adapter)
            if id.collection != .devices { uploadedChanges &+= 1 }
        } catch SyncHTTPError.libraryClosed {
            try await discardPending(pending, id: id)
            throw .http(.libraryClosed)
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
            guard sealedSize(length: fileLength).map({ $0 <= limit }) ?? false else {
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

    private func sealFile(_ file: LocalFile, id: Data, in folder: URL,
                          using existingKey: Data? = nil) throws(SyncEngineError) -> SyncFileDescriptor {
        do {
            try checkCancellation()
            let url = folder.appendingPathComponent(Wire.hex(id))
            try SyncDisk.emptyFile(url)
            let input = try FileHandle(forReadingFrom: file.url)
            defer { try? input.close() }
            let output = try FileHandle(forWritingTo: url)
            defer { try? output.close() }
            let key = try existingKey ?? sync.crypto.randomBytes(count: Wire.keySize)
            let descriptor = try sync.sealFile(from: input, to: output, fileID: id, fileKey: key)
            guard SyncFileContent(descriptor) == file.content else { throw SyncError.fileHashMismatch }
            try checkCancellation()
            try output.synchronize()
            try output.close()
            return descriptor
        } catch let error as SyncError { throw .file(error) }
        catch let error as SyncEngineError { throw error }
        catch { throw .file(.inputOutput) }
    }

    private func sealedSize(length: UInt64) -> UInt64? {
        let overhead = 1 + YankSync.fileChunkCount(length) * UInt64(Wire.tagSize)
        let (size, overflow) = length.addingReportingOverflow(overhead)
        return overflow ? nil : size
    }
}

extension SyncEngine {
    func captureRotation(to successor: AccountKeys, freeze: SyncFreezeLease,
                         onProgress: @escaping @Sendable (Int, Int) async -> Void = { _, _ in })
        async throws -> SyncRotationSnapshot {
        let previous = await state.snapshot()
        let root = SyncRotationSnapshot.root(in: state)
        try SyncDisk.createDirectory(root)
        for folder in try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
        where folder.lastPathComponent != previous.rotationSnapshot?.folder.uuidString {
            try FileManager.default.removeItem(at: folder)
        }
        let folderID = UUID()
        let folder = root.appendingPathComponent(folderID.uuidString, isDirectory: true)
        let files = folder.appendingPathComponent("files", isDirectory: true)
        let records = folder.appendingPathComponent("records", isDirectory: true)
        try SyncDisk.createDirectory(files)
        let info = try await limits()
        let previousFiles = Dictionary(uniqueKeysWithValues: (previous.rotationSnapshot?.records ?? [])
            .map { ($0.id, $0.files) })
        var collections: [(collection: RecordCollection, adapter: any SyncCollectionAdapter,
                           local: [SyncLocalItem], remote: [(SyncRecordID, SyncAgreement)])] = []
        var total = 0
        for (collection, adapter) in adapters.sorted(by: { $0.key.rawValue < $1.key.rawValue }) {
            if collection == .libraries { continue }
            try await freeze.renewIfDue()
            let devices = adapter as? SyncDevices
            let items: [SyncLocalItem]
            if let devices {
                items = try await devices.localItem(id: devices.deviceID).map { [$0] } ?? []
            } else {
                items = try await adapter.localItems()
            }
            let ids = Set(items.map(\.id))
            guard ids.count == items.count else { throw SyncError.invalidRecord }
            var remote: [(SyncRecordID, SyncAgreement)] = []
            for (id, record) in previous.records where id.collection == collection && !ids.contains(id.id) {
                if let devices, id.id != devices.deviceID { continue }
                guard let agreement = record.agreement else { continue }
                try await freeze.renewIfDue()
                switch try await adapter.rotationDisposition(for: id.id) {
                case .omit: continue
                case .requireLocal: throw SyncEngineError.invalidConfiguration
                case .useServerCopy: remote.append((id, agreement))
                }
            }
            total += items.count + remote.count
            collections.append((collection, adapter, items, remote))
        }
        await onProgress(0, total)
        var captured: [SyncRotationSnapshot.Record] = []
        var sourceFiles: Set<Data> = []
        var allFiles: Set<Data> = []
        for (collection, adapter, local, remote) in collections {
            let collectionFolder = records.appendingPathComponent(collection.rawValue, isDirectory: true)
            try SyncDisk.createDirectory(collectionFolder)
            for item in local {
                try await freeze.renewIfDue()
                let id = try SyncRecordID(collection: collection, id: item.id)
                let upload: SyncLocalItem
                if adapter is SyncDevices {
                    let envelope = try SyncRecordEnvelope(item: item.json, files: [:])
                    var device = try SyncDeviceRecord.decode(SyncIncomingItem(id: id, envelope: envelope))
                    if let agreement = previous.records[id]?.agreement,
                       let remote = try await readDeviceIfNeeded(id, known: item, agreement: agreement,
                                                                 adapter: adapter, info: info) {
                        device = device.merged(with: try SyncDeviceRecord.decode(remote.item))
                    }
                    upload = try device.clearingPushRegistration().localItem()
                } else {
                    upload = try await uploadItem(item, id: id, adapter: adapter)
                }
                let agreed = previous.records[id]?.agreement?.files ?? [:]
                var descriptors: [String: SyncFileDescriptor] = [:]
                var reused: Set<Data> = []
                let reusable = (Array(agreed.sorted { $0.key < $1.key }.map(\.value)) +
                                Array((previousFiles[id] ?? [:]).sorted { $0.key < $1.key }.map(\.value)))
                for name in item.fileNames.sorted() {
                    try await freeze.renewIfDue()
                    let url = try await adapter.fileForUpload(named: name, in: item)
                    let content = try hashFile(at: url, limit: info.maxFileBytes)
                    guard !content.sha256.isEmpty else { throw SyncEngineError.fileTooLarge }
                    let matching = reusable.first { !reused.contains($0.id) && SyncFileContent($0) == content }
                    let fileID = try matching?.id ?? sync.makeDeviceID()
                    let descriptor = try sealFile(LocalFile(url: url, content: content), id: fileID, in: files,
                                                  using: matching?.key)
                    reused.insert(fileID)
                    guard allFiles.insert(fileID).inserted else { throw SyncError.invalidFileDescriptor }
                    descriptors[name] = descriptor
                    if agreed.values.contains(where: { $0.id == fileID }) { sourceFiles.insert(fileID) }
                }
                let envelope = try SyncRecordEnvelope(item: upload.json, files: descriptors)
                captured.append(try stageRotationRecord(id, envelope: envelope, newestChange: upload.newestChange,
                                                        successor: successor, folder: collectionFolder, info: info))
                await onProgress(captured.count, total)
            }
            for (id, agreement) in remote {
                try await freeze.renewIfDue()
                let current = try await client.getRecord(keys, id)
                guard current.entry.position == agreement.position else { throw SyncHTTPError.invalidResponse }
                let plain = try sync.openRecord(current.sealedRecord(), accountID: keys.accountID, dataKeys: keys.dataKeys,
                                                collection: collection, recordID: id.id)
                let envelope = try SyncRecordEnvelope(bytes: plain)
                guard try sync.crypto.sha256(envelope.encoded()) == agreement.envelopeDigest else {
                    throw SyncError.invalidRecord
                }
                for descriptor in envelope.files.values {
                    try await freeze.renewIfDue()
                    guard allFiles.insert(descriptor.id).inserted else { throw SyncError.invalidFileDescriptor }
                    try await stageRotationFile(descriptor, in: files, info: info)
                    sourceFiles.insert(descriptor.id)
                }
                captured.append(try stageRotationRecord(id, envelope: envelope, newestChange: agreement.newestChange,
                                                        successor: successor, folder: collectionFolder, info: info))
                await onProgress(captured.count, total)
            }
        }
        let obsolete = (previous.rotationSnapshot?.obsoleteFiles ?? [])
            .union(previous.rotationSnapshot?.fileIDs ?? []).subtracting(allFiles)
        return SyncRotationSnapshot(folder: folderID, records: captured, sourceFiles: sourceFiles,
                                    obsoleteFiles: obsolete)
    }

    private func stageRotationRecord(_ id: SyncRecordID, envelope: SyncRecordEnvelope, newestChange: Date,
                                     successor: AccountKeys, folder: URL, info: SyncServerInfo)
        throws -> SyncRotationSnapshot.Record {
        let plain = try envelope.encoded()
        let sealed = try sync.sealRecord(plain, accountID: successor.accountID, dataKey: successor.dataKey,
                                         collection: id.collection, recordID: id.id)
        guard UInt64(sealed.ciphertext.count) <= info.maxRecordBytes else { throw SyncEngineError.recordTooLarge }
        try SyncDisk.write(sealed.writeSalt + sealed.ciphertext, to: folder.appendingPathComponent(Wire.hex(id.id)))
        return try .init(id: id, digest: sync.crypto.sha256(plain), newestChange: newestChange, files: envelope.files)
    }

    private func stageRotationFile(_ descriptor: SyncFileDescriptor, in folder: URL, info: SyncServerInfo)
        async throws {
        guard let size = sealedSize(length: descriptor.length), size <= info.maxFileBytes else {
            throw SyncEngineError.fileTooLarge
        }
        let sealed = folder.appendingPathComponent(Wire.hex(descriptor.id))
        try await client.getFile(keys, id: descriptor.id, to: sealed)
        let verification = folder.appendingPathComponent(UUID().uuidString)
        try SyncDisk.emptyFile(verification)
        defer { try? FileManager.default.removeItem(at: verification) }
        let input = try FileHandle(forReadingFrom: sealed)
        defer { try? input.close() }
        let output = try FileHandle(forWritingTo: verification)
        defer { try? output.close() }
        try sync.openFile(from: input, to: output, descriptor: descriptor)
    }
}
