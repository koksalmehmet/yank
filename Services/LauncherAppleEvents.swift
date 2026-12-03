// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import AppKit
import CoreServices
import Foundation

struct LauncherAppleEvents {
    typealias Descriptor = NSAppleEventDescriptor

    struct Target: Hashable, Sendable {
        let tool: YankTool.ID
        let bundleID: String

        static let shortcuts = Self(tool: .shortcuts, bundleID: "com.apple.shortcuts.events")

        static func browser(_ browser: LauncherBrowser) -> Self {
            Self(tool: .tabs, bundleID: browser.rawValue)
        }
    }

    struct Failure: Error {
        let status: OSStatus
        var denied: Bool { status == errAEEventNotPermitted || status == errAEEventWouldRequireUserConsent }
        static let missingDescriptor = Self(status: OSStatus(errAEDescNotFound))
    }

    private let target: Target
    private let address: Descriptor
    private let application: NSRunningApplication
    private static let lookupTimeout = 3 * 60

    init?(application: NSRunningApplication, target: Target) {
        guard application.bundleIdentifier == target.bundleID,
              application.processIdentifier > 0 else { return nil }
        self.application = application
        self.target = target
        address = Descriptor(processIdentifier: application.processIdentifier)
    }

    func authorize(eventClass: AEEventClass = AEEventClass(kAECoreSuite),
                   eventID: AEEventID = AEEventID(kAEGetData), ask: Bool = true) throws {
        try Task.checkCancellation()
        try checkApplication()
        guard let descriptor = address.aeDesc else { throw Failure.missingDescriptor }
        let status = withExtendedLifetime(address) {
            Self.authorizationStatus(of: descriptor, target: target, eventClass: eventClass, eventID: eventID, ask: ask)
        }
        guard status == noErr else { throw Failure(status: status) }
    }

    static func authorizationStatus(
        of descriptor: UnsafePointer<AEDesc>, target: Target,
        eventClass: AEEventClass, eventID: AEEventID, ask: Bool
    ) -> OSStatus {
        let current = AEDeterminePermissionToAutomateTarget(descriptor, eventClass, eventID, false)
        let requested = ask && current == errAEEventWouldRequireUserConsent && !Task.isCancelled
        if requested {
            DispatchQueue.main.async { YankPermissions.shared.beginAutomationRequest(target: target) }
        }
        let status = requested ? AEDeterminePermissionToAutomateTarget(descriptor, eventClass, eventID, true) : current
        let state: YankPermissions.State? = switch status {
        case noErr: .allowed
        case OSStatus(errAEEventNotPermitted): .needed
        default: nil
        }
        if requested || state != nil || status == errAEEventWouldRequireUserConsent {
            DispatchQueue.main.async {
                YankPermissions.shared.updateAutomation(target: target, state: state, requested: requested)
            }
        }
        return status
    }

    static func refreshAuthorization(for targets: [Target]) async {
        for target in targets {
            guard !Task.isCancelled else { return }
            guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: target.bundleID).first else { continue }
            let address = Descriptor(processIdentifier: app.processIdentifier)
            guard let descriptor = address.aeDesc else { continue }
            _ = withExtendedLifetime(address) {
                authorizationStatus(of: descriptor, target: target,
                                    eventClass: AEEventClass(typeWildCard), eventID: AEEventID(typeWildCard), ask: false)
            }
        }
    }

    @discardableResult
    func send(_ eventID: AEEventID, to object: Descriptor, eventClass: AEEventClass = AEEventClass(kAECoreSuite),
              value: Descriptor? = nil, interact: Bool = false) throws -> Descriptor? {
        try Task.checkCancellation()
        try checkApplication()
        let event = Descriptor(eventClass: eventClass, eventID: eventID, targetDescriptor: address,
                               returnID: AEReturnID(kAutoGenerateReturnID), transactionID: AETransactionID(kAnyTransactionID))
        event.setParam(object, forKeyword: AEKeyword(keyDirectObject))
        if let value { event.setParam(value, forKeyword: AEKeyword(keyAEData)) }
        guard let descriptor = event.aeDesc else { throw Failure.missingDescriptor }
        var reply = AppleEvent(descriptorType: DescType(typeNull), dataHandle: nil)
        let interaction = interact ? kAECanInteract | kAECanSwitchLayer : kAENeverInteract
        let options = kAEWaitReply | kAEDoNotPromptForUserConsent | interaction
        let status = withExtendedLifetime(event) {
            AESendMessage(descriptor, &reply, AESendMode(options),
                          interact ? Int(kAEDefaultTimeout) : Self.lookupTimeout)
        }
        let response = Descriptor(aeDescNoCopy: &reply)
        guard status == noErr else { throw Failure(status: status) }
        if let error = response.paramDescriptor(forKeyword: AEKeyword(keyErrorNumber)), error.int32Value != noErr {
            throw Failure(status: error.int32Value)
        }
        return response.paramDescriptor(forKeyword: AEKeyword(keyDirectObject))
    }

    private func checkApplication() throws {
        guard !application.isTerminated,
              let running = NSRunningApplication(processIdentifier: application.processIdentifier),
              running.isEqual(application) else { throw Failure(status: OSStatus(procNotFound)) }
    }

    func get(_ property: DescType, of object: Descriptor) throws -> Descriptor? {
        try send(AEEventID(kAEGetData), to: Self.property(property, of: object))
    }

    func set(_ property: DescType, of object: Descriptor, to value: Descriptor) throws {
        try send(AEEventID(kAESetData), to: Self.property(property, of: object), value: value)
    }

    static func elements(_ value: Descriptor?) -> [Descriptor] {
        guard let value, value.descriptorType == typeAEList, value.numberOfItems > 0 else { return [] }
        return (1...value.numberOfItems).compactMap { value.atIndex($0) }
    }

    static func all(_ type: DescType, in container: Descriptor = .null()) throws -> Descriptor {
        var code = OSType(kAEAll)
        guard let ordinal = Descriptor(descriptorType: DescType(typeAbsoluteOrdinal), bytes: &code,
                                       length: MemoryLayout<OSType>.size) else {
            throw Failure.missingDescriptor
        }
        return try specifier(type, form: DescType(formAbsolutePosition), key: ordinal, in: container)
    }

    static func identified(_ type: DescType, by id: Descriptor, in container: Descriptor = .null()) throws -> Descriptor {
        try specifier(type, form: DescType(formUniqueID), key: id, in: container)
    }

    static func code(_ term: String) -> OSType? {
        let bytes = term.utf8
        guard bytes.count == 4 else { return nil }
        return bytes.reduce(0) { ($0 << 8) | OSType($1) }
    }

    private static func property(_ code: DescType, of object: Descriptor) throws -> Descriptor {
        try specifier(DescType(typeProperty), form: DescType(formPropertyID), key: Descriptor(typeCode: code), in: object)
    }

    private static func specifier(_ type: DescType, form: DescType, key: Descriptor, in parent: Descriptor) throws -> Descriptor {
        guard var container = parent.aeDesc?.pointee, var keyData = key.aeDesc?.pointee else {
            throw Failure.missingDescriptor
        }
        var specifier = AEDesc(descriptorType: DescType(typeNull), dataHandle: nil)
        let status = withExtendedLifetime((parent, key)) {
            CreateObjSpecifier(type, &container, form, &keyData, false, &specifier)
        }
        guard status == noErr else { throw Failure(status: OSStatus(status)) }
        return Descriptor(aeDescNoCopy: &specifier)
    }
}
