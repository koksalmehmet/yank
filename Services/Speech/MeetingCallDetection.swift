import AppKit
@preconcurrency import ApplicationServices
import CoreAudio

@available(macOS 14.2, *)
@MainActor
enum MeetingCallDetection {
    struct Call: Equatable {
        let process: pid_t
        let name: String
    }

    private static let applications = [
        "us.zoom.xos": "Zoom",
        "com.microsoft.teams": "Teams",
        "com.microsoft.teams2": "Teams"
    ]
    private static let webHosts = [
        "meet.google.com": "Meet",
        "teams.microsoft.com": "Teams",
        "teams.live.com": "Teams",
        "teams.cloud.microsoft": "Teams"
    ]

    static func currentCall() -> Call? {
        let input = microphoneProcesses()
        for app in NSWorkspace.shared.runningApplications where input.contains(app.processIdentifier) {
            guard let identifier = app.bundleIdentifier else { continue }
            if let name = applications[identifier] {
                return Call(process: app.processIdentifier, name: name)
            }
            if LauncherBrowser(rawValue: identifier) != nil, let name = browserCall(app.processIdentifier) {
                return Call(process: app.processIdentifier, name: name)
            }
        }
        return nil
    }

    private static func browserCall(_ pid: pid_t) -> String? {
        guard AXIsProcessTrusted(),
              let window = AccessibilityAttributes.elementAttribute(AXUIElementCreateApplication(pid), kAXFocusedWindowAttribute as CFString)
        else { return nil }
        let document = AccessibilityAttributes.stringAttribute(window, kAXDocumentAttribute as CFString).flatMap(URL.init(string:))
        guard let url = document ?? AccessibilityAttributes.urlAttribute(window, kAXURLAttribute as CFString),
              url.scheme == "https", let host = url.host?.lowercased() else { return nil }
        if host == "zoom.us" || host.hasSuffix(".zoom.us") { return "Zoom" }
        return webHosts[host]
    }

    private static func microphoneProcesses() -> Set<pid_t> {
        let system = AudioObjectID(kAudioObjectSystemObject)
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyProcessObjectList,
                                                 mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        var bytes: UInt32 = 0
        let stride = UInt32(MemoryLayout<AudioObjectID>.stride)
        guard AudioObjectGetPropertyDataSize(system, &address, 0, nil, &bytes) == noErr,
              bytes > 0, bytes.isMultiple(of: stride) else { return [] }
        var processes = Array(repeating: AudioObjectID(0), count: Int(bytes / stride))
        let status = processes.withUnsafeMutableBytes { buffer -> OSStatus in
            guard let base = buffer.baseAddress else { return kAudioHardwareBadPropertySizeError }
            return AudioObjectGetPropertyData(system, &address, 0, nil, &bytes, base)
        }
        guard status == noErr else { return [] }
        var result: Set<pid_t> = []
        for process in processes.prefix(Int(bytes / stride)) {
            address.mSelector = kAudioProcessPropertyIsRunningInput
            var active: UInt32 = 0
            var size = UInt32(MemoryLayout<UInt32>.size)
            guard AudioObjectGetPropertyData(process, &address, 0, nil, &size, &active) == noErr,
                  active != 0 else { continue }
            address.mSelector = kAudioProcessPropertyPID
            var pid: pid_t = 0
            size = UInt32(MemoryLayout<pid_t>.size)
            if AudioObjectGetPropertyData(process, &address, 0, nil, &size, &pid) == noErr, pid > 0 {
                result.insert(pid)
            }
        }
        return result
    }
}
