// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import SwiftUI
import CloudKit
import UIKit
import UniformTypeIdentifiers

/// Track generations in memory and persist an installation marker to avoid recapturing Yank's own writes.
enum IOSForegroundCaptureOutcome: Equatable {
    case durable
    case alreadyHandled
    case terminalPolicyRejection
    case noText
    case retryableFailure
}

@MainActor
final class IOSForegroundRefreshCoordinator {
    private struct InFlightCapture {
        let id: UUID
        let pasteboardChangeCount: Int
        let task: Task<IOSForegroundCaptureOutcome, Never>
    }

    static let shared = IOSForegroundRefreshCoordinator(
        acknowledgementStore: PasteboardAcknowledgementStore.live()
    )

    private var lastHandledPasteboardChangeCount: Int?
    private var latestObservedPasteboardChangeCount: Int?
    private var inFlightCapture: InFlightCapture?
    private let acknowledgementStore: PasteboardAcknowledgementStore?

    /// A missing acknowledgement store limits generation tracking to this process.
    init(acknowledgementStore: PasteboardAcknowledgementStore? = nil) {
        self.acknowledgementStore = acknowledgementStore
    }

    func markPasteboardChangeHandled(_ changeCount: Int) {
        latestObservedPasteboardChangeCount = changeCount
        lastHandledPasteboardChangeCount = changeCount
        persistAcknowledgement(changeCount)
    }

    @discardableResult
    func refresh(
        pasteboardChangeCount: Int,
        pasteboardTypes: [String],
        isAutomaticCaptureAuthorized: @escaping @MainActor () -> Bool,
        currentPasteboardChangeCount: (@MainActor () -> Int)? = nil,
        isPasteboardOwnedByThisInstallation: @escaping @MainActor () -> Bool = { false },
        readText: @escaping @MainActor () -> String?,
        capture: @escaping @MainActor (String, Int, Bool) async -> IOSForegroundCaptureOutcome,
        readImage: @escaping @MainActor () async -> PasteboardImageReader.Result = { .unsupported },
        captureImage: @escaping @MainActor (Data, Int) async -> IOSForegroundCaptureOutcome = { _, _ in
            .terminalPolicyRejection
        },
        retryPendingCapture: @escaping @MainActor (Int) async -> IOSForegroundCaptureOutcome? = { _ in nil },
        refreshSync: @MainActor () async -> Void
    ) async -> Bool {
        let didCapture = await processPasteboard(
            pasteboardChangeCount: pasteboardChangeCount,
            pasteboardTypes: pasteboardTypes,
            isAutomaticCaptureAuthorized: isAutomaticCaptureAuthorized,
            currentPasteboardChangeCount: currentPasteboardChangeCount,
            isPasteboardOwnedByThisInstallation: isPasteboardOwnedByThisInstallation,
            readText: readText,
            capture: capture,
            readImage: readImage,
            captureImage: captureImage,
            retryPendingCapture: retryPendingCapture
        )
        await refreshSync()
        return didCapture
    }

    @discardableResult
    func processPasteboard(
        pasteboardChangeCount: Int,
        pasteboardTypes: [String],
        isAutomaticCaptureAuthorized: @escaping @MainActor () -> Bool,
        currentPasteboardChangeCount: (@MainActor () -> Int)? = nil,
        isPasteboardOwnedByThisInstallation: @escaping @MainActor () -> Bool = { false },
        readText: @escaping @MainActor () -> String?,
        capture: @escaping @MainActor (String, Int, Bool) async -> IOSForegroundCaptureOutcome,
        readImage: @escaping @MainActor () async -> PasteboardImageReader.Result = { .unsupported },
        captureImage: @escaping @MainActor (Data, Int) async -> IOSForegroundCaptureOutcome = { _, _ in
            .terminalPolicyRejection
        },
        retryPendingCapture: @escaping @MainActor (Int) async -> IOSForegroundCaptureOutcome? = { _ in nil }
    ) async -> Bool {
        let outcome = await processPasteboardOutcome(
            pasteboardChangeCount: pasteboardChangeCount,
            pasteboardTypes: pasteboardTypes,
            isAutomaticCaptureAuthorized: isAutomaticCaptureAuthorized,
            currentPasteboardChangeCount: currentPasteboardChangeCount,
            isPasteboardOwnedByThisInstallation: isPasteboardOwnedByThisInstallation,
            readText: readText,
            capture: capture,
            readImage: readImage,
            captureImage: captureImage,
            retryPendingCapture: retryPendingCapture
        )
        return outcome == .durable
    }

    func processPasteboardOutcome(
        pasteboardChangeCount: Int,
        pasteboardTypes: [String],
        isAutomaticCaptureAuthorized: @escaping @MainActor () -> Bool,
        currentPasteboardChangeCount: (@MainActor () -> Int)? = nil,
        isPasteboardOwnedByThisInstallation: @escaping @MainActor () -> Bool = { false },
        readText: @escaping @MainActor () -> String?,
        capture: @escaping @MainActor (String, Int, Bool) async -> IOSForegroundCaptureOutcome,
        readImage: @escaping @MainActor () async -> PasteboardImageReader.Result = { .unsupported },
        captureImage: @escaping @MainActor (Data, Int) async -> IOSForegroundCaptureOutcome = { _, _ in
            .terminalPolicyRejection
        },
        retryPendingCapture: @escaping @MainActor (Int) async -> IOSForegroundCaptureOutcome? = { _ in nil }
    ) async -> IOSForegroundCaptureOutcome {
        guard isAutomaticCaptureAuthorized() else { return .retryableFailure }
        latestObservedPasteboardChangeCount = pasteboardChangeCount
        let currentPasteboardChangeCount = currentPasteboardChangeCount ?? {
            pasteboardChangeCount
        }
        if lastHandledPasteboardChangeCount == nil,
           acknowledgementStore?.isAcknowledged(changeCount: pasteboardChangeCount) == true {
            lastHandledPasteboardChangeCount = pasteboardChangeCount
        }
        guard pasteboardChangeCount != lastHandledPasteboardChangeCount else {
            return .alreadyHandled
        }

        while let existing = inFlightCapture {
            if existing.pasteboardChangeCount == pasteboardChangeCount {
                let outcome = await existing.task.value
                clearInFlightCapture(existing)
                guard isAutomaticCaptureAuthorized() else { return .retryableFailure }
                return outcome
            }
            _ = await existing.task.value
            clearInFlightCapture(existing)
            guard isAutomaticCaptureAuthorized() else { return .retryableFailure }
        }

        guard isAutomaticCaptureAuthorized() else { return .retryableFailure }
        let id = UUID()
        let task = Task { @MainActor [weak self] in
            guard let self else { return IOSForegroundCaptureOutcome.retryableFailure }
            return await self.resolve(
                pasteboardChangeCount: pasteboardChangeCount,
                pasteboardTypes: pasteboardTypes,
                isAutomaticCaptureAuthorized: isAutomaticCaptureAuthorized,
                currentPasteboardChangeCount: currentPasteboardChangeCount,
                isPasteboardOwnedByThisInstallation: isPasteboardOwnedByThisInstallation,
                readText: readText,
                capture: capture,
                readImage: readImage,
                captureImage: captureImage,
                retryPendingCapture: retryPendingCapture
            )
        }
        let inFlight = InFlightCapture(
            id: id,
            pasteboardChangeCount: pasteboardChangeCount,
            task: task
        )
        inFlightCapture = inFlight
        let outcome = await inFlight.task.value
        clearInFlightCapture(inFlight)

        return outcome
    }

    private func clearInFlightCapture(_ capture: InFlightCapture) {
        guard inFlightCapture?.id == capture.id else { return }
        inFlightCapture = nil
    }

    private func resolve(
        pasteboardChangeCount: Int,
        pasteboardTypes: [String],
        isAutomaticCaptureAuthorized: @MainActor () -> Bool,
        currentPasteboardChangeCount: @MainActor () -> Int,
        isPasteboardOwnedByThisInstallation: @MainActor () -> Bool,
        readText: @MainActor () -> String?,
        capture: @MainActor (String, Int, Bool) async -> IOSForegroundCaptureOutcome,
        readImage: @MainActor () async -> PasteboardImageReader.Result,
        captureImage: @MainActor (Data, Int) async -> IOSForegroundCaptureOutcome,
        retryPendingCapture: @MainActor (Int) async -> IOSForegroundCaptureOutcome?
    ) async -> IOSForegroundCaptureOutcome {
        guard isAutomaticCaptureAuthorized() else { return .retryableFailure }
        if isPasteboardOwnedByThisInstallation() {
            guard isAutomaticCaptureAuthorized() else { return .retryableFailure }
            updateLatestObserved(using: currentPasteboardChangeCount)
            guard latestObservedPasteboardChangeCount == pasteboardChangeCount else {
                return .retryableFailure
            }
            markCurrentGenerationHandled(pasteboardChangeCount)
            return .terminalPolicyRejection
        }

        let captureDecision = CapturePolicy(excludedBundleIDs: []).decide(
            frontmostBundleID: nil,
            pasteboardTypes: pasteboardTypes
        )
        switch captureDecision {
        case .skipConcealed, .skipExcludedApp:
            guard isAutomaticCaptureAuthorized() else { return .retryableFailure }
            updateLatestObserved(using: currentPasteboardChangeCount)
            markCurrentGenerationHandled(pasteboardChangeCount)
            return .terminalPolicyRejection
        case .capture:
            guard isAutomaticCaptureAuthorized() else { return .retryableFailure }
            // Retry persistence without reading the clipboard again, which could prompt for paste permission.
            if let outcome = await retryPendingCapture(pasteboardChangeCount) {
                guard isAutomaticCaptureAuthorized() else { return .retryableFailure }
                updateLatestObserved(using: currentPasteboardChangeCount)
                if outcome != .retryableFailure {
                    markCurrentGenerationHandled(pasteboardChangeCount)
                }
                return outcome
            }
            if PasteboardAcknowledgement.prefersImage(in: pasteboardTypes) {
                return await resolveImage(
                    pasteboardChangeCount: pasteboardChangeCount,
                    isAutomaticCaptureAuthorized: isAutomaticCaptureAuthorized,
                    currentPasteboardChangeCount: currentPasteboardChangeCount,
                    readImage: readImage,
                    captureImage: captureImage
                )
            }
            guard PasteboardAcknowledgement.hasTextRepresentation(in: pasteboardTypes) else {
                guard isAutomaticCaptureAuthorized() else { return .retryableFailure }
                updateLatestObserved(using: currentPasteboardChangeCount)
                markCurrentGenerationHandled(pasteboardChangeCount)
                return .noText
            }
            let hasRichContent = PasteboardArchive.isRich(utis: pasteboardTypes)
            guard let text = readText() else { return .retryableFailure }
            guard isAutomaticCaptureAuthorized() else { return .retryableFailure }
            updateLatestObserved(using: currentPasteboardChangeCount)
            guard latestObservedPasteboardChangeCount == pasteboardChangeCount else {
                return .retryableFailure
            }
            guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                if PasteboardAcknowledgement.declaresImage(in: pasteboardTypes) {
                    return await resolveImage(
                        pasteboardChangeCount: pasteboardChangeCount,
                        isAutomaticCaptureAuthorized: isAutomaticCaptureAuthorized,
                        currentPasteboardChangeCount: currentPasteboardChangeCount,
                        readImage: readImage,
                        captureImage: captureImage
                    )
                }
                markCurrentGenerationHandled(pasteboardChangeCount)
                return .terminalPolicyRejection
            }

            guard isAutomaticCaptureAuthorized() else { return .retryableFailure }
            let outcome = await capture(text, pasteboardChangeCount, hasRichContent)
            guard isAutomaticCaptureAuthorized() else { return .retryableFailure }
            updateLatestObserved(using: currentPasteboardChangeCount)
            if outcome != .retryableFailure {
                markCurrentGenerationHandled(pasteboardChangeCount)
            }
            return outcome
        }
    }

    /// The image counterpart of the text branch in `resolve`: the same generation checks, with a
    /// read that can tell a denied paste (retry later) from an image that can never be saved.
    private func resolveImage(
        pasteboardChangeCount: Int,
        isAutomaticCaptureAuthorized: @MainActor () -> Bool,
        currentPasteboardChangeCount: @MainActor () -> Int,
        readImage: @MainActor () async -> PasteboardImageReader.Result,
        captureImage: @MainActor (Data, Int) async -> IOSForegroundCaptureOutcome
    ) async -> IOSForegroundCaptureOutcome {
        let read = await readImage()
        guard isAutomaticCaptureAuthorized() else { return .retryableFailure }
        updateLatestObserved(using: currentPasteboardChangeCount)
        guard latestObservedPasteboardChangeCount == pasteboardChangeCount else {
            return .retryableFailure
        }
        switch read {
        case .unreadable:
            return .retryableFailure
        case .unsupported:
            markCurrentGenerationHandled(pasteboardChangeCount)
            return .terminalPolicyRejection
        case let .png(data):
            let outcome = await captureImage(data, pasteboardChangeCount)
            guard isAutomaticCaptureAuthorized() else { return .retryableFailure }
            updateLatestObserved(using: currentPasteboardChangeCount)
            if outcome != .retryableFailure {
                markCurrentGenerationHandled(pasteboardChangeCount)
            }
            return outcome
        }
    }

    private func updateLatestObserved(
        using currentPasteboardChangeCount: @MainActor () -> Int
    ) {
        latestObservedPasteboardChangeCount = currentPasteboardChangeCount()
    }

    private func markCurrentGenerationHandled(_ changeCount: Int) {
        guard latestObservedPasteboardChangeCount == changeCount else { return }
        lastHandledPasteboardChangeCount = changeCount
        persistAcknowledgement(changeCount)
    }

    private func persistAcknowledgement(_ changeCount: Int) {
        do {
            try acknowledgementStore?.record(changeCount: changeCount)
        } catch {
            clipStoreLog.error("Could not persist the pasteboard acknowledgement: \(error.localizedDescription)")
        }
    }
}

/// Runs foreground work without touching the pasteboard unless the user selected
/// automatic capture. Explicit extension handoffs and CloudKit refresh in every mode.
@MainActor
enum IOSForegroundRefreshPipeline {
    static func refresh(
        currentMode: @MainActor () -> IOSForegroundCaptureMode,
        drainExplicitCaptures: @MainActor () async -> Set<String>,
        recordSuccessfulCaptureMethods: @MainActor (Set<String>) -> Void,
        captureAutomatically: @MainActor () async -> Void,
        refreshSync: @MainActor () async -> Void
    ) async {
        let sources = await drainExplicitCaptures()
        recordSuccessfulCaptureMethods(sources)
        // `drainExplicitCaptures` can suspend. Re-read the live choice immediately
        // before invoking the lazy pasteboard boundary so a queued automatic refresh
        // cannot inspect after the user switches to explicit-only.
        if currentMode() == .automatic {
            await captureAutomatically()
        }
        await refreshSync()
    }

    static func refreshAfterModeChange(
        from oldMode: IOSForegroundCaptureMode,
        to newMode: IOSForegroundCaptureMode,
        refresh: @MainActor () async -> Void
    ) async {
        guard oldMode != .automatic, newMode == .automatic else { return }
        await refresh()
    }
}

enum IOSForegroundCaptureDisclosurePresentation: Equatable {
    case hidden
    case prompt
}

struct IOSForegroundCaptureDisclosureSession: Equatable {
    private(set) var deferredForCurrentSession = false
    /// Freeze the first-run disclosures while the screen is open.
    private(set) var activeSections: FirstRunSections?

    func presentation(
        for mode: IOSForegroundCaptureMode
    ) -> IOSForegroundCaptureDisclosurePresentation {
        mode == .undecided && !deferredForCurrentSession ? .prompt : .hidden
    }

    mutating func deferForCurrentSession() {
        deferredForCurrentSession = true
    }

    mutating func beginAutomatically(
        mode: IOSForegroundCaptureMode,
        captureSetupCompleted: Bool
    ) {
        guard presentation(for: mode) == .prompt else { return }
        var sections: FirstRunSections = .clipboard
        if !captureSetupCompleted {
            sections.insert(.methods)
        }
        activeSections = sections
    }

    /// Keep the sync choice out of capture-method review.
    mutating func beginReview(mode: IOSForegroundCaptureMode) {
        activeSections = mode == .undecided ? [.clipboard, .methods] : .methods
    }

    mutating func end() {
        activeSections = nil
    }
}

/// Repeated empty reads of eligible content can indicate paste permission is denied. Count foreground visits rather than reads.
@MainActor
@Observable
final class PasteAccessMonitor {
    private static let failedVisitsBeforeBanner = 2

    private var failedVisits = 0
    private var currentVisitFailed = false

    var isDenied: Bool { failedVisits >= Self.failedVisitsBeforeBanner }

    func beginVisit() {
        currentVisitFailed = false
    }

    /// Count only generations that declare eligible text or image content.
    func recordEmptyRead(declaredTypes: [String]) {
        guard !currentVisitFailed,
              Self.declaresPlainText(declaredTypes) || PasteboardAcknowledgement.prefersImage(in: declaredTypes)
        else { return }
        currentVisitFailed = true
        failedVisits += 1
    }

    func recordSuccessfulRead() {
        reset()
    }

    func reset() {
        failedVisits = 0
    }

    private static func declaresPlainText(_ types: [String]) -> Bool {
        types.contains { UTType($0)?.conforms(to: .plainText) == true }
    }
}

/// Only missing or restricted CloudKit accounts tear down sync. Transient errors preserve push registration.
enum IOSCloudAccountDecision: Equatable {
    case proceed
    case hardUnavailable(reason: SyncStatus.Reason)
    case restricted
    case transient(SyncFailure)
}

enum IOSSyncRunOutcome: Equatable, Sendable {
    case newData
    /// Protected storage awaiting unlock also reports no data.
    case noData
    case failed
}

/// The controller owns the sync task so disabling sync can cancel it across SwiftUI App value updates.
@MainActor
@Observable
final class IOSCloudSyncController {
    struct ContainerHandle {
        let database: any CloudKitDatabase
        let accountStatus: @MainActor () async throws -> CKAccountStatus
        let userRecordID: @MainActor () async throws -> CKRecord.ID
    }

    private enum Request {
        case foreground(refreshExisting: Bool)
        case start(force: Bool)
        case remote
    }

    /// A forced start supersedes a queued refresh.
    private enum PendingRequest: Int, Comparable {
        case none
        case remote
        case forcedStart

        static func < (lhs: PendingRequest, rhs: PendingRequest) -> Bool {
            lhs.rawValue < rhs.rawValue
        }
    }

    private enum UnavailableStatus {
        case unavailable(SyncStatus.Reason)
        case failed(SyncFailure)
    }

    static let containerID = "iCloud.com.thepatientzero.yank"
    /// How this install names its platform in the Apple Account's device records.
    static let applePlatform = "iOS"
    private static let transientRetryDelayNanoseconds: UInt64 = 10_000_000_000
    private static let accountIdentityDefaultsKey = "cloudkit.accountIdentity.\(containerID)"

    private let store: ClipStore
    private let settings: IOSSettings
    @ObservationIgnored private weak var library: IOSLauncherLibraryStore?
    @ObservationIgnored private let makeContainer: @MainActor () -> ContainerHandle?
    @ObservationIgnored private let makeService:
        @MainActor (any CloudKitDatabase, ClipStore, any SyncedSettingsStore) -> CloudKitSyncService
    @ObservationIgnored private let makeRecoveryTriggers: @MainActor (
        _ onNetworkRestored: @escaping @MainActor () -> Void,
        _ onAccountChanged: @escaping @MainActor () -> Void
    ) -> SyncRecoveryTriggers?
    @ObservationIgnored private let registerForRemoteNotifications: @MainActor () -> Void
    @ObservationIgnored private let unregisterForRemoteNotifications: @MainActor () -> Void
    @ObservationIgnored private let transientRetryDelayNanoseconds: UInt64
    /// The controller must reset checkpoints in the same defaults domain the service uses.
    @ObservationIgnored private let syncDefaults: UserDefaults

    @ObservationIgnored private var container: ContainerHandle?
    @ObservationIgnored private var sync: CloudKitSyncService?
    /// The devices on this Apple Account, as of the last sync pass. Read it again after the status changes.
    var appleDevices: [SyncAppleDevice] { sync?.appleDevices ?? [] }
    /// Assign the service before starting it so retries reuse the instance. Pull and push require a successful start.
    @ObservationIgnored private var syncStarted = false
    @ObservationIgnored private var operation: (id: UUID, task: Task<IOSSyncRunOutcome, Never>)?
    /// Use the operation generation to skip a retry if another request has run.
    @ObservationIgnored private var operationSequence: UInt64 = 0
    @ObservationIgnored private var pendingRequest = PendingRequest.none
    /// Keep recovery triggers registered during sign-out so signing in can restart sync.
    @ObservationIgnored private var recoveryTriggers: SyncRecoveryTriggers?
    @ObservationIgnored private var accountChangeTask: Task<Void, Never>?
    @ObservationIgnored private var transientRetryTask: Task<Void, Never>?
    /// Cache the iCloud identity for foreground refreshes until this controller stops.
    @ObservationIgnored private var cachedAccountIdentity: String?
    @ObservationIgnored private var lifecycleGeneration: UInt64 = 0
    /// Retain the settings bridge here because the sync service holds it weakly.
    @ObservationIgnored private let settingsBridge: IOSSyncedSettingsBridge

    private(set) var iCloudSignedOut = false

    init(
        store: ClipStore,
        settings: IOSSettings,
        library: IOSLauncherLibraryStore? = nil,
        makeContainer: @escaping @MainActor () -> ContainerHandle? = IOSCloudSyncController.makeLiveContainer,
        makeService: @escaping @MainActor (
            any CloudKitDatabase,
            ClipStore,
            any SyncedSettingsStore
        ) -> CloudKitSyncService = { database, store, settingsStore in
            let service = CloudKitSyncService(
                containerIdentifier: IOSCloudSyncController.containerID,
                store: store,
                database: database,
                settingsStore: settingsStore
            )
            service.enableEncryptionRollout(
                deviceID: DeviceIdentity.current,
                device: SyncAppleDeviceDescription(name: UIDevice.current.name, platform: IOSCloudSyncController.applePlatform),
                statusReporter: store
            )
            return service
        },
        makeRecoveryTriggers: @escaping @MainActor (
            _ onNetworkRestored: @escaping @MainActor () -> Void,
            _ onAccountChanged: @escaping @MainActor () -> Void
        ) -> SyncRecoveryTriggers? = IOSCloudSyncController.makeLiveRecoveryTriggers,
        registerForRemoteNotifications: @escaping @MainActor () -> Void = {
            UIApplication.shared.registerForRemoteNotifications()
        },
        unregisterForRemoteNotifications: @escaping @MainActor () -> Void = {
            UIApplication.shared.unregisterForRemoteNotifications()
        },
        transientRetryDelayNanoseconds: UInt64 = IOSCloudSyncController.transientRetryDelayNanoseconds,
        syncDefaults: UserDefaults = .standard
    ) {
        self.store = store
        self.settings = settings
        self.library = library
        self.makeContainer = makeContainer
        self.makeService = makeService
        self.makeRecoveryTriggers = makeRecoveryTriggers
        self.registerForRemoteNotifications = registerForRemoteNotifications
        self.unregisterForRemoteNotifications = unregisterForRemoteNotifications
        self.transientRetryDelayNanoseconds = transientRetryDelayNanoseconds
        self.syncDefaults = syncDefaults
        self.settingsBridge = IOSSyncedSettingsBridge(settings: settings, store: store)
    }

    // Wait for hydration before applying pulled clips or reading the pull-position reset marker.
    @discardableResult
    func refreshForeground() async -> IOSSyncRunOutcome {
        await store.hydrate()
        return await run(.foreground(refreshExisting: true))
    }

    func start(force: Bool = false) async {
        await store.hydrate()
        _ = await run(.start(force: force))
    }

    func handleRemoteChange() async -> IOSSyncRunOutcome {
        await store.hydrate()
        return await run(.remote)
    }

    func keepLocalOnly(clipIDs: [UUID]) {
        sync?.keepLocalOnly(clipIDs: clipIDs)
    }

    func stop(markUnavailable: Bool = true) {
        lifecycleGeneration &+= 1
        sync?.stop()
        syncStarted = false
        transientRetryTask?.cancel()
        transientRetryTask = nil
        accountChangeTask?.cancel()
        accountChangeTask = nil
        recoveryTriggers?.stop()
        recoveryTriggers = nil
        pendingRequest = .none
        cachedAccountIdentity = nil
        operation?.task.cancel()
        operation = nil
        sync = nil
        container = nil
        unregisterForRemoteNotifications()
        iCloudSignedOut = false
        if markUnavailable { store.markSyncUnavailable(reason: .disabled) }
    }

    /// Requests queued during a run receive the outcome of the run that serves them.
    private func run(
        _ request: Request,
        isTransientRetryAttempt: Bool = false
    ) async -> IOSSyncRunOutcome {
        if let operation {
            remember(request)
            return await operation.task.value
        }
        guard settings.syncEnabled else {
            if settings.syncRoute == .off { stop() }
            return .failed
        }
        startRecoveryTriggers()

        let generation = lifecycleGeneration
        let operationID = UUID()
        operationSequence &+= 1
        let task = Task { @MainActor [weak self] () -> IOSSyncRunOutcome in
            guard let self else { return .failed }
            var outcome = await self.perform(
                request,
                generation: generation,
                isTransientRetryAttempt: isTransientRetryAttempt
            )
            while let next = self.takePendingRequest(generation: generation) {
                self.operationSequence &+= 1
                outcome = await self.perform(next, generation: generation)
            }
            // Clear the operation before yielding so later requests cannot join a finished task.
            if self.operation?.id == operationID {
                self.operation = nil
            }
            return outcome
        }
        operation = (operationID, task)
        return await task.value
    }

    private func remember(_ request: Request) {
        switch request {
        case .remote, .foreground(refreshExisting: true):
            pendingRequest = max(pendingRequest, .remote)
        case .start(force: true):
            pendingRequest = .forcedStart
            clipStoreLog.notice("Forced sync start queued behind running operation")
        case .foreground(refreshExisting: false), .start(force: false):
            break
        }
    }

    private func takePendingRequest(generation: UInt64) -> Request? {
        let pending = pendingRequest
        pendingRequest = .none
        guard isActive(generation) else { return nil }
        switch pending {
        case .none:
            return nil
        case .remote:
            return .remote
        case .forcedStart:
            clipStoreLog.notice("Forced sync start running after the earlier operation")
            return .start(force: true)
        }
    }

    private func startRecoveryTriggers() {
        guard recoveryTriggers == nil else { return }
        let triggers = makeRecoveryTriggers(
            { [weak self] in self?.networkDidReturn() },
            { [weak self] in self?.accountDidChange() }
        )
        triggers?.start()
        recoveryTriggers = triggers
    }

    private func networkDidReturn() {
        guard settings.syncEnabled else { return }
        Task { @MainActor [weak self] in
            _ = await self?.run(.remote)
        }
    }

    /// Account notifications can fire without a switch. Replace the service only for a missing or different account.
    private func accountDidChange() {
        guard settings.syncEnabled else { return }
        accountChangeTask?.cancel()
        let generation = lifecycleGeneration
        accountChangeTask = Task { @MainActor [weak self] in
            guard let self, await self.accountChangeRequiresNewService(),
                  self.isActive(generation) else { return }
            self.dropServiceForAccountChange()
            _ = await self.run(.start(force: false))
        }
    }

    private func accountChangeRequiresNewService() async -> Bool {
        guard let probe = makeContainer() else { return false }
        do {
            switch Self.accountDecision(for: try await probe.accountStatus()) {
            case .hardUnavailable, .restricted: return true
            case .transient: return false
            case .proceed: break
            }
            let identity = try await probe.userRecordID().recordName
            guard sync != nil, syncStarted,
                  let known = cachedAccountIdentity ?? syncDefaults.string(forKey: Self.accountIdentityDefaultsKey)
            else { return true }
            return identity != known
        } catch {
            clipStoreLog.info("Could not check the iCloud account after a change: \(error.localizedDescription, privacy: .public)")
            return false
        }
    }

    /// Preserve push registration and recovery triggers when replacing an account's sync service.
    private func dropServiceForAccountChange() {
        lifecycleGeneration &+= 1
        container = nil
        cachedAccountIdentity = nil
        sync?.stop()
        sync = nil
        syncStarted = false
        transientRetryTask?.cancel()
        transientRetryTask = nil
        pendingRequest = .none
        operation?.task.cancel()
        operation = nil
    }

    private func perform(
        _ request: Request,
        generation: UInt64,
        isTransientRetryAttempt: Bool = false
    ) async -> IOSSyncRunOutcome {
        guard isActive(generation) else { return .failed }
        // Protected storage can make history and settings appear empty before the first unlock.
        guard !store.isAwaitingFirstUnlock else { return .noData }
        if case .remote = request, syncStarted, let sync {
            return await performRemoteChange(using: sync, generation: generation)
        }

        if container == nil {
            container = makeContainer()
        }
        guard isActive(generation) else { return .failed }
        guard let container else {
            tearDownService(
                status: .unavailable(.notProvisioned),
                generation: generation
            )
            return .failed
        }

        do {
            let status = try await container.accountStatus()
            guard isActive(generation) else { return .failed }
            switch Self.accountDecision(for: status) {
            case .proceed:
                iCloudSignedOut = false
                registerForRemoteNotifications()
                await reconcileAccountIdentity(container: container, generation: generation)
                guard isActive(generation) else { return .failed }
                restartPullPositionIfHistoryWasMissing()
            case .hardUnavailable(let reason):
                iCloudSignedOut = true
                tearDownService(
                    status: .unavailable(reason),
                    generation: generation
                )
                return .failed
            case .restricted:
                iCloudSignedOut = true
                tearDownService(
                    status: .failed(SyncFailure(kind: .accountRestricted)),
                    generation: generation
                )
                return .failed
            case .transient(let failure):
                // Keep push registration so a foreground refresh or silent push can resume sync.
                iCloudSignedOut = false
                store.markSyncFailure(failure)
                // Retry a transient account result once. Further attempts wait for a foreground refresh or push.
                if !isTransientRetryAttempt {
                    scheduleTransientRetry(request: request, generation: generation)
                }
                return .failed
            }
        } catch {
            guard isActive(generation) else { return .failed }
            clipStoreLog.error("iCloud account lookup failed: \(error.localizedDescription, privacy: .public)")
            tearDownService(
                status: .failed(CloudKitSyncFailureClassifier.classify(error)),
                generation: generation
            )
            return .failed
        }

        guard isActive(generation) else { return .failed }
        switch request {
        case .foreground(let refreshExisting):
            if refreshExisting, syncStarted, let sync {
                return await performRemoteChange(using: sync, generation: generation)
            }
            return await performStart(force: false, container: container, generation: generation)
                ? .noData : .failed
        case .start(let force):
            return await performStart(force: force, container: container, generation: generation)
                ? .noData : .failed
        case .remote:
            let existing = sync
            let fetchedBefore = existing?.fetchedChangesTotal ?? 0
            guard await performStart(force: false, container: container, generation: generation),
                  isActive(generation),
                  let sync else { return .failed }
            // A service built or restarted by this run pulled before the remote change below.
            let fetchedByStart = sync.fetchedChangesTotal - (sync === existing ? fetchedBefore : 0)
            let outcome = await performRemoteChange(using: sync, generation: generation)
            return outcome == .noData && fetchedByStart > 0 ? .newData : outcome
        }
    }

    /// Reset checkpoints before starting sync for a different iCloud account. Leave them intact if identity lookup fails.
    private func reconcileAccountIdentity(container: ContainerHandle, generation: UInt64) async {
        guard cachedAccountIdentity == nil else { return }
        let identity: String
        do {
            identity = try await container.userRecordID().recordName
        } catch {
            return
        }
        guard isActive(generation) else { return }

        if let previous = syncDefaults.string(forKey: Self.accountIdentityDefaultsKey),
           previous != identity {
            sync?.stop()
            sync = nil
            syncStarted = false
            CloudKitSyncService.resetPersistedState(
                containerIdentifier: Self.containerID,
                defaults: syncDefaults
            )
            clipStoreLog.info("iCloud account changed; reset CloudKit sync checkpoints.")
        }
        syncDefaults.set(identity, forKey: Self.accountIdentityDefaultsKey)
        cachedAccountIdentity = identity
    }

    /// Reset only the download position after missing history so iCloud can refill it. Stop any service holding that position in memory.
    private func restartPullPositionIfHistoryWasMissing() {
        guard syncDefaults.bool(forKey: ClipStore.pullPositionRestartPendingKey) else { return }
        sync?.stop()
        sync = nil
        syncStarted = false
        CloudKitSyncService.resetPullPosition(
            containerIdentifier: Self.containerID,
            defaults: syncDefaults
        )
        syncDefaults.removeObject(forKey: ClipStore.pullPositionRestartPendingKey)
        clipStoreLog.info("Restarting iCloud download position: history file was missing at launch")
    }

    private func performStart(
        force: Bool,
        container: ContainerHandle,
        generation: UInt64
    ) async -> Bool {
        guard isActive(generation) else { return false }
        if sync != nil, syncStarted, !force { return true }
        let service = sync ?? makeService(container.database, store, settingsBridge)
        guard isActive(generation) else { return false }
        service.launcherStore = library
        sync = service
        // Wait for synced settings before applying age retention under a potentially stale local window.
        store.holdRetentionForSettings()
        let result = await service.start()
        guard isActive(generation), sync === service else { return false }
        switch result {
        case .started:
            syncStarted = true
            return true
        case .failed:
            syncStarted = false
            return false
        }
    }

    private func scheduleTransientRetry(request: Request, generation: UInt64) {
        transientRetryTask?.cancel()
        let sequenceAtSchedule = operationSequence
        let delay = transientRetryDelayNanoseconds
        transientRetryTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: delay)
            guard let self, !Task.isCancelled else { return }
            guard self.isActive(generation), self.operationSequence == sequenceAtSchedule else {
                return
            }
            _ = await self.run(request, isTransientRetryAttempt: true)
        }
    }

    private func performRemoteChange(
        using service: CloudKitSyncService,
        generation: UInt64
    ) async -> IOSSyncRunOutcome {
        guard isActive(generation), sync === service else { return .failed }
        let outcome = await service.handleRemoteChangeOutcome()
        guard isActive(generation), sync === service else { return .failed }
        switch outcome {
        case .newData: return .newData
        case .noData: return .noData
        case .failed: return .failed
        }
    }

    private func isActive(_ generation: UInt64) -> Bool {
        lifecycleGeneration == generation && settings.syncEnabled && !Task.isCancelled
    }

    nonisolated static func accountDecision(
        for status: CKAccountStatus
    ) -> IOSCloudAccountDecision {
        switch status {
        case .available:
            .proceed
        case .noAccount:
            .hardUnavailable(reason: .notAuthenticated)
        case .restricted:
            .restricted
        case .temporarilyUnavailable, .couldNotDetermine:
            .transient(SyncFailure(kind: .accountUnavailable))
        @unknown default:
            .proceed
        }
    }

    private func tearDownService(
        status: UnavailableStatus,
        generation: UInt64
    ) {
        guard isActive(generation) else { return }
        sync?.stop()
        sync = nil
        syncStarted = false
        unregisterForRemoteNotifications()
        switch status {
        case .unavailable(let reason):
            store.markSyncUnavailable(reason: reason)
        case .failed(let failure):
            store.markClipsWaiting([])
            store.markSyncFailure(failure)
        }
    }

    private static func makeLiveRecoveryTriggers(
        onNetworkRestored: @escaping @MainActor () -> Void,
        onAccountChanged: @escaping @MainActor () -> Void
    ) -> SyncRecoveryTriggers? {
        guard CloudContainerProvisioning.isProvisioned(for: containerID) else { return nil }
        return SyncRecoveryTriggers(
            container: CKContainer(identifier: containerID),
            onNetworkRestored: onNetworkRestored,
            onAccountChanged: onAccountChanged
        )
    }

    private static func makeLiveContainer() -> ContainerHandle? {
        guard CloudContainerProvisioning.isProvisioned(for: containerID) else { return nil }
        let container = CKContainer(identifier: containerID)
        return ContainerHandle(
            database: container.privateCloudDatabase,
            accountStatus: { try await container.accountStatus() },
            userRecordID: { try await container.userRecordID() }
        )
    }
}

@main
struct YankApp: App {
    @UIApplicationDelegateAdaptor(YankAppDelegate.self) private var appDelegate
    @Environment(\.scenePhase) private var scenePhase

    init() {
        guard !YankAppDelegate.usesFixture else { return }
        let settings = IOSAppRuntime.shared.settings
        IOSAppLock.shared.configure(enabled: settings.appLockEnabled, timeout: settings.appLockTimeout)
    }

    var body: some Scene {
        WindowGroup {
            YankMainView(appDelegate: appDelegate, scenePhase: scenePhase)
        }
    }
}

private struct YankMainView: View {
    let appDelegate: YankAppDelegate
    let scenePhase: ScenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private let runtime = IOSAppRuntime.shared
    @State private var store: ClipStore
    @State private var settings: IOSSettings
    @State private var syncController: IOSCloudSyncController
    @State private var foregroundCaptureDisclosureSession: IOSForegroundCaptureDisclosureSession
    @State private var pasteAccess: PasteAccessMonitor
    /// Defer a requested clip until the app unlocks.
    @State private var requestedClipID: UUID?
    @State private var libraryRequest = 0
    @State private var libraryMakesSnippet = false
    @State private var queuedSnippetWhileLocked = false
    @State private var queuedDictationWhileLocked = false
    @State private var showDictationReady = false
    @State private var queuedClipIDWhileLocked: UUID?
    /// Remember the background visit because SwiftUI passes through `.inactive` before `.active`.
    @State private var wasInBackground = false
    @State private var promptedForCurrentLock = false
    private var appLock: IOSAppLock { IOSAppLock.shared }
    init(appDelegate: YankAppDelegate, scenePhase: ScenePhase) {
        self.appDelegate = appDelegate
        self.scenePhase = scenePhase
        _foregroundCaptureDisclosureSession = State(initialValue: IOSForegroundCaptureDisclosureSession())
        _pasteAccess = State(initialValue: PasteAccessMonitor())
        _store = State(initialValue: runtime.store)
        _settings = State(initialValue: runtime.settings)
        _syncController = State(initialValue: runtime.syncController)
    }

    var body: some View {
        Group {
            if appLock.isLocked {
                IOSAppLockOverlay(
                    theme: settings.theme,
                    isAuthenticating: appLock.isAuthenticating,
                    errorMessage: appLock.errorMessage
                ) {
                    Task { await appLock.unlock() }
                }
                .transition(reduceMotion ? .identity : .opacity)
            } else {
                HistoryView(
                    store: store,
                    settings: settings,
                    iCloudSignedOut: syncController.iCloudSignedOut,
                    onRetrySync: { await runtime.retrySync() },
                    syncRuntime: runtime,
                    opensSyncSettings: DebugSyncSettings.openAtLaunch,
                    onReviewCaptureMethods: {
                        foregroundCaptureDisclosureSession.beginReview(mode: settings.foregroundCaptureMode)
                    },
                    pasteAccess: pasteAccess,
                    libraryRequest: libraryRequest,
                    libraryMakesSnippet: libraryMakesSnippet,
                    requestedClipID: $requestedClipID
                )
                .iosAppLockReveal(sequence: appLock.unlockSequence)
            }
        }
            .onOpenURL { url in
                handleIncomingURL(url)
            }
            .onChange(of: runtime.syncedSentClipID, initial: true) {
                guard let clipID = runtime.takeSyncedSentClip() else { return }
                routeRequestedClip(clipID)
            }
            .sheet(item: Binding(
                get: { appLock.isLocked ? nil : foregroundCaptureDisclosureSession.activeSections },
                set: { sections in
                    if sections == nil { closeFirstRunScreen() }
                }
            )) { sections in
                FirstRunSetupView(
                    sections: sections,
                    settings: settings,
                    onFinish: { finishedSetup in
                        if finishedSetup { settings.completeCaptureSetup() }
                        closeFirstRunScreen()
                    }
                )
            }
            .sheet(isPresented: $showDictationReady) {
                IOSDictationReadyView(session: runtime.dictation)
                    .onChange(of: runtime.isForeground && settings.syncRoute == .yourServer
                              && !(runtime.serverSync?.computers.isEmpty ?? true), initial: true) { _, active in
                        runtime.updateTypingDiscovery(visible: active)
                    }
                    .onDisappear { runtime.updateTypingDiscovery(visible: false) }
            }
            .font(.yank(.body))
            .tint(settings.theme.foreground)
            .task {
                pasteAccess.beginVisit()
                appLock.configure(enabled: settings.appLockEnabled, timeout: settings.appLockTimeout)
                await IOSAppRuntime.shared.hydrate()
                appLock.configure(enabled: settings.appLockEnabled, timeout: settings.appLockTimeout)
                if appLock.isLocked && scenePhase == .active && !promptedForCurrentLock {
                    promptedForCurrentLock = true
                    _ = await appLock.unlock()
                }
                // Needs the history read: set-up counts as finished when clips already exist.
                if !DebugSyncSettings.openAtLaunch && settings.syncRoute != .yourServer {
                    foregroundCaptureDisclosureSession.beginAutomatically(
                        mode: settings.foregroundCaptureMode,
                        captureSetupCompleted: settings.captureSetupCompleted
                    )
                    // The keyboard guide has nothing to add once set-up is complete: clips are saved unless Pause is on.
                    if foregroundCaptureDisclosureSession.activeSections?.contains(.methods) == false {
                        if !settings.storageUnavailable { settings.setForegroundCaptureMode(.automatic) }
                        closeFirstRunScreen()
                    }
                } else if !DebugSyncSettings.openAtLaunch, !settings.storageUnavailable,
                          settings.foregroundCaptureMode == .undecided {
                    // A phone on a server never shows the first-run screen: it saves clips unless Pause is on.
                    settings.setForegroundCaptureMode(.automatic)
                }
                if runtime.isForeground {
                    await refreshForeground()
                }
            }
            .onChange(of: scenePhase, initial: true) { oldPhase, newPhase in
                runtime.setForeground(newPhase == .active)
                guard oldPhase != newPhase else {
                    appLock.handleScenePhase(newPhase)
                    return
                }
                if oldPhase == .active && newPhase != .active {
                    appDelegate.flushHistoryWhenLeavingActive {
                        try await store.flushPendingWritesBeforeSuspension()
                    }
                }
                if newPhase == .background {
                    wasInBackground = true
                    promptedForCurrentLock = false
                }
                appLock.handleScenePhase(newPhase)
                if newPhase == .active {
                    let returnedFromBackground = wasInBackground
                    wasInBackground = false
                    if returnedFromBackground { pasteAccess.beginVisit() }
                    store.reconcileBackupExclusionInBackground()
                    Task {
                        if appLock.isLocked && !promptedForCurrentLock {
                            promptedForCurrentLock = true
                            _ = await appLock.unlock()
                        }
                        guard !appLock.isLocked else { return }
                        await refreshForeground()
                    }
                }
            }
            .onChange(of: appLock.isLocked) { _, locked in
                if locked {
                    if let pending = requestedClipID {
                        queuedClipIDWhileLocked = pending
                        requestedClipID = nil
                    }
                } else {
                    promptedForCurrentLock = false
                    if let queued = queuedClipIDWhileLocked {
                        queuedClipIDWhileLocked = nil
                        routeRequestedClip(queued)
                    }
                    if queuedSnippetWhileLocked {
                        queuedSnippetWhileLocked = false
                        libraryMakesSnippet = true
                        libraryRequest &+= 1
                    }
                    if queuedDictationWhileLocked {
                        queuedDictationWhileLocked = false
                        readyDictation()
                    }
                    Task { await refreshForeground() }
                }
            }
            .onChange(of: settings.syncEnabled) { _, enabled in
                if enabled {
                    Task { await syncController.start() }
                } else {
                    if settings.syncRoute == .off { syncController.stop() }
                    appDelegate.disableRemoteChanges()
                }
            }
            .onChange(of: settings.syncRoute) { previous, next in
                if previous == .yourServer && next == .off { syncController.stop() }
            }
            .onChange(of: settings.includeHistoryInBackups) {
                store.reconcileBackupExclusionInBackground()
            }
            .onChange(of: settings.foregroundCaptureMode) { oldMode, newMode in
                if newMode == .undecided {
                    foregroundCaptureDisclosureSession.deferForCurrentSession()
                }
                pasteAccess.reset()
                Task {
                    await IOSForegroundRefreshPipeline.refreshAfterModeChange(
                        from: oldMode,
                        to: newMode,
                        refresh: { await refreshForeground() }
                    )
                }
            }
            .onChange(of: store.contentRevision) {
                if !store.items.isEmpty && !settings.captureSetupCompleted {
                    settings.completeCaptureSetup()
                }
            }
    }

    private func closeFirstRunScreen() {
        foregroundCaptureDisclosureSession.end()
        foregroundCaptureDisclosureSession.deferForCurrentSession()
    }

    private func routeRequestedClip(_ clipID: UUID) {
        if appLock.isLocked {
            queuedClipIDWhileLocked = clipID
            return
        }
        if foregroundCaptureDisclosureSession.activeSections != nil { closeFirstRunScreen() }
        requestedClipID = clipID
    }

    private func handleIncomingURL(_ url: URL) {
        guard url.scheme?.lowercased() == "yank" else { return }
        switch url.host?.lowercased() {
        case "unlock":
            promptedForCurrentLock = true
            Task { await appLock.unlock() }
        case "clip":
            let rawID = url.pathComponents.dropFirst().first ?? ""
            if let clipID = UUID(uuidString: rawID) {
                routeRequestedClip(clipID)
            }
        case "dictate":
            if appLock.isLocked {
                queuedDictationWhileLocked = true
            } else {
                readyDictation()
            }
        case "snippet":
            guard url.pathComponents.dropFirst().first?.lowercased() == "new" else { return }
            libraryMakesSnippet = true
            if appLock.isLocked {
                queuedSnippetWhileLocked = true
            } else {
                if foregroundCaptureDisclosureSession.activeSections != nil { closeFirstRunScreen() }
                libraryRequest &+= 1
            }
        default:
            break
        }
    }

    /// Shows the dictation sheet and turns the microphone on, so the keyboard can start listening.
    private func readyDictation() {
        showDictationReady = true
        Task {
            await runtime.publishDictationDestinations()
            await runtime.dictation.warmUp()
        }
    }

    private func refreshForeground() async {
        guard runtime.isForeground, !appLock.isLocked else { return }
        // Protected storage can become readable when the app returns to the foreground.
        IOSAppRuntime.shared.recoverProtectedStorage()
        // Apply foreground retention before importing captures from the inbox.
        store.enforceRetentionAndLimit()
        await IOSForegroundRefreshPipeline.refresh(
            currentMode: { settings.foregroundCaptureMode },
            drainExplicitCaptures: { await store.drainShareInbox() },
            recordSuccessfulCaptureMethods: {
                settings.recordSuccessfulCaptureMethods(from: $0)
            },
            captureAutomatically: { await refreshAutomaticPasteboard() },
            refreshSync: { await runtime.refreshSync() }
        )
    }

    private func refreshAutomaticPasteboard() async {
        guard settings.foregroundCaptureMode == .automatic else { return }
        let pasteboard = UIPasteboard.general
        let pasteboardChangeCount = pasteboard.changeCount
        let pasteboardTypes = pasteboard.types
        await IOSForegroundRefreshCoordinator.shared.processPasteboard(
            pasteboardChangeCount: pasteboardChangeCount,
            pasteboardTypes: pasteboardTypes,
            isAutomaticCaptureAuthorized: {
                settings.foregroundCaptureMode == .automatic
            },
            currentPasteboardChangeCount: { pasteboard.changeCount },
            isPasteboardOwnedByThisInstallation: {
                store.pasteboardHasMatchingOriginTag(
                    bundleIdentifier: Bundle.main.bundleIdentifier,
                    pasteboardTypes: pasteboardTypes,
                    readData: { pasteboard.data(forPasteboardType: $0) }
                )
            },
            readText: {
                let text = pasteboard.string
                if text == nil {
                    pasteAccess.recordEmptyRead(declaredTypes: pasteboardTypes)
                } else {
                    pasteAccess.recordSuccessfulRead()
                }
                return text
            },
            capture: { text, generation, hasRichContent in
                await store.captureForegroundText(
                    text,
                    pasteboardGeneration: generation,
                    hasRichContent: hasRichContent
                )
            },
            readImage: {
                let read = await PasteboardImageReader.read(from: pasteboard, types: pasteboardTypes)
                if read == .unreadable {
                    pasteAccess.recordEmptyRead(declaredTypes: pasteboardTypes)
                } else {
                    pasteAccess.recordSuccessfulRead()
                }
                return read
            },
            captureImage: { pngData, generation in
                await store.captureForegroundImage(pngData, pasteboardGeneration: generation)
            },
            retryPendingCapture: { generation in
                await store.retryPendingForegroundCapture(pasteboardGeneration: generation)
            }
        )
    }

}
