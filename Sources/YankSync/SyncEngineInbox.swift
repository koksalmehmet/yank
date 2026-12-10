// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation

extension SyncEngine {
    struct InboxImportDecision: Sendable {
        let shouldImport: Bool
        let discardPage: Bool
    }

    func inboxImportDecision(_ firstPage: SyncChangePage?) -> InboxImportDecision {
        guard inboxClips != nil else { return InboxImportDecision(shouldImport: false, discardPage: false) }
        if inboxWatermark == nil { return InboxImportDecision(shouldImport: true, discardPage: true) }
        if let firstPage, firstPage.inbox != inboxWatermark {
            return InboxImportDecision(shouldImport: true, discardPage: true)
        }
        return InboxImportDecision(shouldImport: false, discardPage: false)
    }

    func registerInboxKeyIfNeeded() async throws(SyncEngineError) {
        if inboxKeyRegistered { return }
        try await checkWritable()
        do {
            let record = try sync.inboxKeyRecord(keys)
            do {
                try await client.putInboxKey(keys, record: record)
            } catch SyncHTTPError.inboxKeyDowngrade {} catch { throw error }
            inboxKeyRegistered = true
        } catch let error as SyncHTTPError {
            throw .http(error)
        } catch let error as SyncError {
            throw .record(error)
        } catch let error as SyncEngineError {
            throw error
        } catch {
            throw .http(.invalidResponse)
        }
    }

    func importWaitingInbox(info: SyncServerInfo, arrivals: inout Int,
                            result: inout SyncPassResult) async throws(SyncEngineError) {
        guard inboxClips != nil else { return }
        let folder = state.stagingDirectory.appendingPathComponent("inbox-import", isDirectory: true)
        let resumes = info.resumableUpload == true
        do {
            if !resumes, FileManager.default.fileExists(atPath: folder.path) {
                try FileManager.default.removeItem(at: folder)
            }
            try SyncDisk.createDirectory(folder)
        } catch {
            throw .state(.inputOutput)
        }
        defer { if !resumes { try? FileManager.default.removeItem(at: folder) } }
        var after: String?
        var seenIDs: Set<String> = []
        while true {
            try checkCancellation()
            let page: SyncInboxPage
            do { page = try await client.inbox(keys, after: after) }
            catch { throw .http(error) }
            for item in page.items {
                seenIDs.insert(item.id)
                try checkCancellation()
                let itemFolder = resumes && Wire.readHexID(item.id) != nil
                    ? folder.appendingPathComponent(item.id, isDirectory: true) : folder
                let outcome = try await importInboxItem(item, info: info, folder: itemFolder)
                switch outcome {
                case .created:
                    arrivals += 1
                    uploadedChanges &+= 1
                    try await removeInboxItem(item.id)
                case .already:
                    try await removeInboxItem(item.id)
                case .failed(let recordID, let error):
                    // This client can never import the item, so it must not keep one of the inbox's places. The
                    // issue is reported once, here, and the item is deleted like an imported one.
                    if let recordID {
                        recordInboxIssue(SyncRecordIssue(id: recordID, error: error), into: &result)
                    }
                    try await removeInboxItem(item.id)
                case .needsAnotherDevice:
                    reportUnopenableInboxItem(item.id)
                    continue
                }
                if itemFolder != folder {
                    try removeInboxStaging(itemFolder)
                }
            }
            guard page.more else {
                pendingInboxDeletions = pendingInboxDeletions.filter { seenIDs.contains($0.key) }
                if resumes {
                    let children: [URL]
                    do {
                        children = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
                    } catch { throw .state(.inputOutput) }
                    for child in children where !seenIDs.contains(child.lastPathComponent) {
                        try removeInboxStaging(child)
                    }
                }
                return
            }
            guard page.next != after else { throw .http(.invalidResponse) }
            after = page.next
        }
    }

    private func removeInboxStaging(_ folder: URL) throws(SyncEngineError) {
        do { try FileManager.default.removeItem(at: folder) }
        catch let error as CocoaError where error.code == .fileNoSuchFile {}
        catch { throw .state(.inputOutput) }
    }

    func retryPendingInboxDeletions() async throws(SyncEngineError) {
        guard inboxClips != nil, !pendingInboxDeletions.isEmpty else { return }
        let current = now()
        let due = pendingInboxDeletions
            .filter { $0.value.nextAttempt <= current }
            .map(\.key)
            .sorted()
        for id in due {
            try checkCancellation()
            try await removeInboxItem(id)
        }
    }

    func hasDueInboxDeletion() -> Bool {
        guard !pendingInboxDeletions.isEmpty else { return false }
        let current = now()
        return pendingInboxDeletions.values.contains { $0.nextAttempt <= current }
    }

    func nextInboxDeletionDelay() -> TimeInterval? {
        guard let earliest = pendingInboxDeletions.values.map(\.nextAttempt).min() else { return nil }
        return max(0, earliest.timeIntervalSince(now()))
    }

    func inboxDeletionWaitSeconds(maxWait: Int) -> Int {
        guard let remaining = nextInboxDeletionDelay() else { return maxWait }
        guard remaining > 0 else { return 0 }
        return min(maxWait, max(1, Int(ceil(remaining))))
    }
}

extension SyncEngine {
    fileprivate enum InboxItemResult {
        case created
        case already
        case failed(SyncRecordID?, SyncEngineError)
        case needsAnotherDevice
    }

    fileprivate func inboxIssueRecordID(hex: String) -> SyncRecordID? {
        let bytes = Wire.readHexID(hex) ?? Data(repeating: 0, count: Wire.idSize)
        return try? SyncRecordID(collection: .clips, id: bytes)
    }

    fileprivate func importInboxItem(_ item: SyncInboxItem, info: SyncServerInfo,
                                     folder: URL) async throws(SyncEngineError) -> InboxItemResult {
        let fallbackID = inboxIssueRecordID(hex: item.id)
        guard let maker = inboxClips, let id = Wire.readHexID(item.id),
              let encapsulated = Wire.readBase64URL(item.enc),
              encapsulated.count == Wire.keySize || encapsulated.count == PostQuantum.xwingEncapsulatedSize,
              let ciphertext = Wire.readBase64URL(item.ciphertext) else {
            return .failed(fallbackID, .record(.invalidPayload))
        }
        let opened: InboxPlaintext
        do {
            opened = try sync.openInbox(privateKey: keys.inboxKey, xwingSeed: keys.xwingSeed, accountID: keys.accountID,
                                        itemID: id, encapsulated: encapsulated, ciphertext: ciphertext,
                                        listedSource: item.source, listedKind: item.kind)
        } catch SyncError.inboxNeedsAnotherDevice {
            return .needsAnotherDevice
        } catch {
            return .failed(fallbackID, .record(error))
        }
        let clips: [SyncInboxClip]
        do {
            clips = try await maker.makeClips(SyncInboxText(
                id: id, text: opened.text, title: opened.title, sender: opened.sender,
                source: opened.source, kind: opened.kind, receivedAt: opened.receivedAt,
                attachments: opened.attachments, save: opened.save
            ))
        } catch {
            // Stopping, a disk fault or anything else that can pass keeps the item queued for the next pass; only
            // an item that can never become a clip is reported and deleted.
            if error == .cancelled { throw .cancelled }
            guard isPermanentClipFailure(error) else { throw .adapter(error) }
            return .failed(fallbackID, .adapter(error))
        }
        guard !clips.isEmpty else { return .already }

        // Validate every clip's ID and sealed file bounds before writing any clip to the server,
        // so an oversized attachment never causes a partial import that stays stuck in the inbox.
        var validated: [(clip: SyncInboxClip, clipID: Data, recordID: SyncRecordID)] = []
        validated.reserveCapacity(clips.count)
        for clip in clips {
            let clipID = clip.id ?? id
            let recordID: SyncRecordID
            do { recordID = try SyncRecordID(collection: clip.collection, id: clipID) }
            catch { return .failed(fallbackID, .record(error)) }
            if let text = clip.textFile {
                guard !text.isEmpty else { return .failed(recordID, .record(.invalidPayload)) }
                let length = UInt64(text.count)
                guard let sealed = sealedInboxBytes(length), sealed <= info.maxFileBytes, length <= info.maxFileBytes else {
                    return .failed(recordID, .fileTooLarge)
                }
            }
            if let image = clip.imageFile {
                guard !image.isEmpty else { return .failed(recordID, .record(.invalidPayload)) }
                let length = UInt64(image.count)
                guard let sealed = sealedInboxBytes(length), sealed <= info.maxFileBytes, length <= info.maxFileBytes else {
                    return .failed(recordID, .fileTooLarge)
                }
            }
            validated.append((clip, clipID, recordID))
        }

        var anyCreated = false
        var allAlready = true
        for (index, entry) in validated.enumerated() {
            let clip = entry.clip
            let clipID = entry.clipID
            let recordID = entry.recordID

            var files: [String: SyncFileDescriptor] = [:]
            var uploaded: [Data] = []
            if let text = clip.textFile {
                let descriptor: SyncFileDescriptor
                do throws(SyncEngineError) {
                    descriptor = try await uploadInboxText(text, name: "\(Wire.hex(clipID))-text-\(index)", folder: folder, info: info)
                } catch {
                    if info.resumableUpload != true || isPermanentInboxItemFailure(error) {
                        for fileID in uploaded { await removeUploadedFile(fileID) }
                    }
                    if isPermanentInboxItemFailure(error) { return .failed(recordID, error) }
                    throw error
                }
                files["text"] = descriptor
                uploaded.append(descriptor.id)
            }
            if let image = clip.imageFile {
                let descriptor: SyncFileDescriptor
                do throws(SyncEngineError) {
                    descriptor = try await uploadInboxText(image, name: "\(Wire.hex(clipID))-img-\(index)", folder: folder, info: info)
                } catch {
                    if info.resumableUpload != true || isPermanentInboxItemFailure(error) {
                        for fileID in uploaded { await removeUploadedFile(fileID) }
                    }
                    if isPermanentInboxItemFailure(error) { return .failed(recordID, error) }
                    throw error
                }
                files["image"] = descriptor
                uploaded.append(descriptor.id)
            }

            let sealed: SealedSyncRecord
            do { sealed = try sealInboxRecord(clip.item, files: files, id: clipID, collection: clip.collection) }
            catch {
                for fileID in uploaded { await removeUploadedFile(fileID) }
                return .failed(recordID, .record(error))
            }
            guard UInt64(sealed.ciphertext.count) <= info.maxRecordBytes else {
                for fileID in uploaded { await removeUploadedFile(fileID) }
                return .failed(recordID, .recordTooLarge)
            }
            let outcome = try await putInboxRecord(sealed, id: recordID, uploaded: uploaded,
                                                   resumes: info.resumableUpload == true)
            switch outcome {
            case .created:
                anyCreated = true
                allAlready = false
            case .already:
                break
            case .failed(let failedID, let failedError):
                return .failed(failedID, failedError)
            case .needsAnotherDevice:
                return .needsAnotherDevice
            }
        }
        return anyCreated ? .created : (allAlready ? .already : .failed(fallbackID, .record(.invalidPayload)))
    }

    fileprivate func putInboxRecord(_ sealed: SealedSyncRecord, id: SyncRecordID,
                                    uploaded: [Data], resumes: Bool) async throws(SyncEngineError) -> InboxItemResult {
        do {
            _ = try await client.putRecord(keys, id, record: sealed, basedOn: nil)
            return .created
        } catch {
            if !uploaded.isEmpty {
                if resumes {
                    switch error {
                    case .exists: try await removeUnreferencedInboxFiles(uploaded, id: id, existing: nil)
                    case let .conflict(current) where current != nil:
                        try await removeUnreferencedInboxFiles(uploaded, id: id, existing: current)
                    case .badRequest: for fileID in uploaded { await removeUploadedFile(fileID) }
                    default: break
                    }
                } else if recordWriteRefused(error) {
                    for fileID in uploaded { await removeUploadedFile(fileID) }
                }
            }
            switch error {
            case .exists: return .already
            case .conflict(let current) where current != nil: return .already
            case .badRequest: return .failed(id, .http(.badRequest))
            default: throw .http(error)
            }
        }
    }

    private func removeUnreferencedInboxFiles(_ uploaded: [Data], id: SyncRecordID, existing: SyncRemoteRecord?)
        async throws(SyncEngineError) {
        let record: SyncRemoteRecord
        if let existing {
            record = existing
        } else {
            do { record = try await client.getRecord(keys, id) }
            catch { throw .http(error) }
        }
        let referenced: Set<Data>
        do throws(SyncError) {
            let plain = try sync.openRecord(record.sealedRecord(), accountID: keys.accountID, dataKeys: keys.dataKeys,
                                           collection: id.collection, recordID: id.id)
            let envelope = try SyncRecordEnvelope(bytes: plain)
            referenced = Set(envelope.files.values.map(\.id))
        } catch { throw .record(error) }
        for file in uploaded where !referenced.contains(file) { await removeUploadedFile(file) }
    }

    fileprivate func uploadInboxText(_ bytes: Data, name: String, folder: URL,
                                     info: SyncServerInfo) async throws(SyncEngineError) -> SyncFileDescriptor {
        let first = try stageInboxText(bytes, name: name, folder: folder, info: info)
        if try await putInboxFile(first.descriptor, from: first.url, info: info) { return first.descriptor }
        let second = try stageInboxText(bytes, name: name + "-retry", folder: folder, info: info)
        if try await putInboxFile(second.descriptor, from: second.url, info: info) { return second.descriptor }
        throw .http(.exists)
    }

    fileprivate func putInboxFile(_ descriptor: SyncFileDescriptor, from url: URL,
                                 info: SyncServerInfo) async throws(SyncEngineError) -> Bool {
        do {
            try await client.uploadFile(keys, id: descriptor.id, from: url, info: info)
            return true
        } catch {
            if case .exists = error { return false }
            throw .http(error)
        }
    }

    fileprivate func stageInboxText(_ bytes: Data, name: String, folder: URL,
                                    info: SyncServerInfo) throws(SyncEngineError) -> (descriptor: SyncFileDescriptor, url: URL) {
        let length = UInt64(bytes.count)
        guard let sealed = sealedInboxBytes(length), sealed <= info.maxFileBytes, length <= info.maxFileBytes else {
            throw .fileTooLarge
        }
        try checkCancellation()
        let sealedURL = folder.appendingPathComponent(name + ".sealed")
        let metadata = folder.appendingPathComponent(name + ".descriptor")
        do {
            if info.resumableUpload == true {
                try SyncDisk.createDirectory(folder)
                if FileManager.default.fileExists(atPath: metadata.path),
                   FileManager.default.fileExists(atPath: sealedURL.path) {
                    let descriptor = try JSONDecoder().decode(SyncFileDescriptor.self, from: Data(contentsOf: metadata))
                    if descriptor.length == length, descriptor.sha256 == (try sync.crypto.sha256(bytes)) {
                        return (descriptor, sealedURL)
                    }
                    try FileManager.default.removeItem(at: metadata)
                }
                if FileManager.default.fileExists(atPath: sealedURL.path) {
                    try FileManager.default.removeItem(at: sealedURL)
                }
            }
            try SyncDisk.emptyFile(sealedURL)
            let output = try FileHandle(forWritingTo: sealedURL)
            let descriptor = try sync.sealFile(bytes: bytes, to: output)
            try output.synchronize()
            try output.close()
            if info.resumableUpload == true {
                try SyncDisk.write(JSONEncoder().encode(descriptor), to: metadata)
            }
            try checkCancellation()
            return (descriptor, sealedURL)
        } catch let error as SyncEngineError {
            throw error
        } catch let error as SyncError {
            if error == .cancelled { throw .cancelled }
            throw .file(error)
        } catch {
            throw .file(.inputOutput)
        }
    }

    fileprivate func sealInboxRecord(_ item: Data, files: [String: SyncFileDescriptor], id: Data,
                                     collection: RecordCollection) throws(SyncError) -> SealedSyncRecord {
        let envelope = try SyncRecordEnvelope(item: item, files: files).encoded()
        return try sync.sealRecord(envelope, accountID: keys.accountID, dataKey: keys.dataKey,
                                   collection: collection, recordID: id)
    }

    fileprivate func sealedInboxBytes(_ length: UInt64) -> UInt64? {
        let chunks = YankSync.fileChunkCount(length)
        let (tags, tagsOverflow) = chunks.multipliedReportingOverflow(by: UInt64(Wire.tagSize))
        guard !tagsOverflow else { return nil }
        let (body, bodyOverflow) = length.addingReportingOverflow(tags)
        guard !bodyOverflow else { return nil }
        let (total, overflow) = body.addingReportingOverflow(1)
        return overflow ? nil : total
    }

    fileprivate func removeInboxItem(_ id: String) async throws(SyncEngineError) {
        do {
            try await client.deleteInboxItem(keys, id: id)
            pendingInboxDeletions.removeValue(forKey: id)
        } catch {
            switch error {
            case .unauthorized, .invalidGrant, .invalidDPoP, .dpopNonce, .cancelled,
                 .oidcRequired, .accountUnknown:
                throw .http(error)
            case .rateLimited(let retryAfter):
                scheduleInboxDeletionRetry(for: id, minimumDelay: retryAfter.map(Double.init) ?? 0)
            default:
                scheduleInboxDeletionRetry(for: id)
            }
        }
    }

    private func scheduleInboxDeletionRetry(for id: String, minimumDelay: TimeInterval = 0) {
        let attempts = (pendingInboxDeletions[id]?.attempts ?? 0) + 1
        let exponent = min(attempts - 1, Self.inboxDeleteMaxExponent)
        let backoff = min(Self.inboxDeleteBaseDelay * Double(1 << exponent), Self.inboxDeleteMaxDelay)
        let delay = max(backoff, minimumDelay)
        pendingInboxDeletions[id] = PendingInboxDeletion(
            attempts: attempts,
            nextAttempt: now().addingTimeInterval(delay)
        )
    }

    fileprivate func removeUploadedFile(_ id: Data) async {
        do { try await client.deleteFile(keys, id: id) }
        catch {}
    }

    fileprivate func recordWriteRefused(_ error: SyncHTTPError) -> Bool {
        switch error {
        case .exists, .conflict, .badRequest, .tooLarge, .quotaExceeded, .rateLimited,
             .unauthorized, .invalidGrant, .invalidDPoP, .dpopNonce,
             .oidcRequired, .accountUnknown,
             .notFound, .forbidden:
            true
        default:
            false
        }
    }

    /// The errors of making clips that say the item itself is wrong, so trying again cannot help.
    fileprivate func isPermanentClipFailure(_ error: SyncError) -> Bool {
        switch error {
        case .invalidPayload, .payloadTooLarge, .invalidRecord, .invalidVersion, .invalidFraming, .invalidLength:
            true
        default:
            false
        }
    }

    fileprivate func isPermanentInboxItemFailure(_ error: SyncEngineError) -> Bool {
        switch error {
        case .fileTooLarge, .recordTooLarge, .record, .adapter:
            true
        case .file(let syncError):
            syncError != .inputOutput && syncError != .cancelled
        case .http(.badRequest):
            true
        default:
            false
        }
    }
}
