// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import AppKit
import AudioToolbox
import CoreAudio
import CoreServices
import IOKit.pwr_mgt

@MainActor
final class MacLauncherSystemExecutor: LauncherSystemCommandExecutor {
    private static let volumeStep: Float32 = 1 / 16
    private var isStopped = false

    var items: [LauncherItem] {
        LauncherSystemCommand.allCases.map { command in
            LauncherItem(command: command.command(),
                         icon: .symbol(symbol(for: command)))
        }
    }

    func execute(_ command: LauncherSystemCommand) async -> Bool {
        guard !isStopped else { return false }
        switch command {
        case .sleep:
            let nullPort = mach_port_t(MACH_PORT_NULL)
            let connection = IOPMFindPowerManagement(nullPort)
            guard connection != nullPort else { return false }
            defer {
                if IOServiceClose(connection) != kIOReturnSuccess {
                    Log.app.warning("Could not close the launcher power connection.")
                }
            }
            return IOPMSleepSystem(connection) == kIOReturnSuccess
        case .restart, .shutDown, .logOut, .emptyTrash:
            return await Self.sendAppleEvent(for: command)
        case .sleepDisplays:
            return await Task.detached { Self.sleepDisplays() }.value
        case .ejectAll:
            return await Task.detached { Self.ejectAll() }.value
        case .mute, .unmute:
            return Self.setMuted(command == .mute)
        case .volumeUp, .volumeDown:
            return Self.adjustVolume(by: command == .volumeUp ? Self.volumeStep : -Self.volumeStep)
        }
    }

    func stop() {
        isStopped = true
    }

    private func symbol(for command: LauncherSystemCommand) -> String {
        switch command {
        case .sleep: "moon"
        case .mute: "speaker.slash"
        case .unmute: "speaker.wave.2"
        case .sleepDisplays: "display"
        case .restart: "arrow.clockwise"
        case .shutDown: "power"
        case .logOut: "rectangle.portrait.and.arrow.right"
        case .emptyTrash: "trash"
        case .ejectAll: "eject"
        case .volumeUp: "speaker.plus"
        case .volumeDown: "speaker.minus"
        }
    }

    private nonisolated static func sendAppleEvent(for command: LauncherSystemCommand) async -> Bool {
        guard await MainActor.run(body: {
            SettingsManager.shared.isToolEnabled(.launcher) && SettingsManager.shared.isToolEnabled(.system)
        }), !Task.isCancelled, let event = command.appleEvent(), let eventDesc = event.aeDesc,
              let target = event.attributeDescriptor(forKeyword: AEKeyword(keyAddressAttr)),
              let targetDesc = target.aeDesc else {
            return false
        }

        let permission = withExtendedLifetime(target) {
            LauncherAppleEvents.authorizationStatus(
                of: targetDesc,
                target: .init(tool: .system, bundleID: command == .emptyTrash ? "com.apple.finder" : "com.apple.loginwindow"),
                eventClass: event.eventClass, eventID: event.eventID, ask: true
            )
        }
        guard permission == noErr else { return false }

        let interaction = kAECanInteract | kAECanSwitchLayer | kAEDoNotPromptForUserConsent
        return withExtendedLifetime(event) {
            let timeout = Int(kAEDefaultTimeout)
            guard command == .emptyTrash else {
                return AESendMessage(eventDesc, nil, AESendMode(kAENoReply | interaction), timeout) == noErr
            }

            var reply = AppleEvent(descriptorType: DescType(typeNull), dataHandle: nil)
            defer { AEDisposeDesc(&reply) }
            guard AESendMessage(eventDesc, &reply, AESendMode(kAEWaitReply | interaction), timeout) == noErr else {
                return false
            }
            var errorNumber: Int32 = 0
            let status = AEGetParamPtr(&reply, AEKeyword(keyErrorNumber), DescType(typeSInt32), nil,
                                       &errorNumber, MemoryLayout.size(ofValue: errorNumber), nil)
            return status == errAEDescNotFound || (status == noErr && errorNumber == noErr)
        }
    }

    private nonisolated static func sleepDisplays() -> Bool {
        let process = Process()
        let errors = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/pmset")
        process.arguments = ["displaysleepnow"]
        process.standardError = errors
        do {
            try process.run()
            let reportedError = try errors.fileHandleForReading.readToEnd()?.isEmpty == false
            process.waitUntilExit()
            return process.terminationReason == .exit && process.terminationStatus == 0 && !reportedError
        } catch {
            return false
        }
    }

    private nonisolated static func ejectAll() -> Bool {
        let fileManager = FileManager.default
        let keys: Set<URLResourceKey> = [.volumeIsEjectableKey]
        guard let volumes = fileManager.mountedVolumeURLs(includingResourceValuesForKeys: Array(keys), options: []) else {
            return false
        }
        var failed: Set<URL> = []
        for volume in volumes {
            do {
                guard try volume.resourceValues(forKeys: keys).volumeIsEjectable == true else { continue }
                try NSWorkspace.shared.unmountAndEjectDevice(at: volume)
            } catch {
                failed.insert(volume)
            }
        }
        guard !failed.isEmpty else { return true }
        guard let stillMounted = fileManager.mountedVolumeURLs(includingResourceValuesForKeys: nil, options: []) else {
            return false
        }
        return failed.isDisjoint(with: stillMounted)
    }

    private static func defaultOutputDevice() -> AudioDeviceID? {
        var property = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var output = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject), &property, 0, nil, &size, &output
        ) == noErr, output != kAudioObjectUnknown else { return nil }
        return output
    }

    private static func setMuted(_ muted: Bool) -> Bool {
        guard let output = defaultOutputDevice() else { return false }
        var property = outputProperty(kAudioDevicePropertyMute)
        var value: UInt32 = muted ? 1 : 0
        return AudioObjectSetPropertyData(
            output, &property, 0, nil, UInt32(MemoryLayout<UInt32>.size), &value
        ) == noErr
    }

    private static func adjustVolume(by step: Float32) -> Bool {
        guard let output = defaultOutputDevice() else { return false }
        var property = outputProperty(kAudioHardwareServiceDeviceProperty_VirtualMainVolume)
        if !AudioObjectHasProperty(output, &property) {
            property = outputProperty(kAudioDevicePropertyVolumeScalar)
        }
        var value: Float32 = 0
        var size = UInt32(MemoryLayout<Float32>.size)
        guard AudioObjectGetPropertyData(output, &property, 0, nil, &size, &value) == noErr,
              value.isFinite else { return false }

        value = min(1, max(0, value + step))
        return AudioObjectSetPropertyData(output, &property, 0, nil, size, &value) == noErr
    }

    private static func outputProperty(_ selector: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(
            mSelector: selector, mScope: kAudioDevicePropertyScopeOutput, mElement: kAudioObjectPropertyElementMain
        )
    }
}
