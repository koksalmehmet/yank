// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation

/// Keeps the Mac working with the lid closed, on power only. macOS offers this to a program with no
/// display attached only through the administrator setting `pmset disablesleep`, so the person types their
/// password once per run. A small helper that starts with it puts the setting back as soon as the marker file
/// is gone, Yank has quit, or the Mac is on battery.
@MainActor
final class LidClosedAwake {
    private static let helperPollSeconds = 5
    private static let thermalPollSeconds: Duration = .seconds(10)

    private let marker: URL
    private var thermalTask: Task<Void, Never>?
    private(set) var isOn = false

    init(directory: URL) {
        marker = directory.appendingPathComponent("lid-closed-awake", isDirectory: false)
    }

    /// Whether a run is waiting to be undone: the marker is there at launch because Yank ended without
    /// putting the setting back.
    var needsCleanup: Bool { FileManager.default.fileExists(atPath: marker.path) }

    /// Writes the marker, then asks for the password and sets the setting. `false` when the person declined
    /// or the Mac refused, or the run ended while the prompt was open; nothing is left changed then.
    func begin() async -> Bool {
        guard !isOn, onPower() else { return false }
        do {
            try FileManager.default.createDirectory(
                at: marker.deletingLastPathComponent(), withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            try Data().write(to: marker, options: .atomic)
        } catch {
            Log.app.warning("Could not write the lid-closed marker.")
            return false
        }
        let pid = ProcessInfo.processInfo.processIdentifier
        let watch = "while [ -e \(ShellQuote.quoted(marker.path)) ] && kill -0 \(pid) 2>/dev/null "
            + "&& /usr/bin/pmset -g batt | /usr/bin/grep -q 'AC Power'; do sleep \(Self.helperPollSeconds); done; "
            + "/usr/bin/pmset -a disablesleep 0"
        let command = "/usr/bin/pmset -a disablesleep 1 && (/usr/bin/nohup /bin/sh -c \(ShellQuote.quoted(watch)) "
            + ">/dev/null 2>&1 &)"
        guard await runAsAdministrator(command) else {
            removeMarker()
            return false
        }
        // `end()` ran while the password prompt was open. The run is over, and the helper puts the setting back.
        guard FileManager.default.fileExists(atPath: marker.path) else { return false }
        isOn = true
        thermalTask = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: Self.thermalPollSeconds) } catch { return }
                guard let self else { return }
                if ProcessInfo.processInfo.thermalState.rawValue >= ProcessInfo.ThermalState.serious.rawValue {
                    self.end()
                    return
                }
            }
        }
        return true
    }

    /// Takes the marker away; the helper then puts the setting back within a few seconds.
    func end() {
        thermalTask?.cancel()
        thermalTask = nil
        isOn = false
        removeMarker()
    }

    /// After a crash or a restart mid-run: clears the marker, and if the Mac was left unable to sleep, asks for
    /// the password to put the setting back.
    func cleanUp() async {
        guard needsCleanup else { return }
        removeMarker()
        guard await sleepIsDisabled() else { return }
        _ = await runAsAdministrator("/usr/bin/pmset -a disablesleep 0")
    }

    private func removeMarker() {
        do {
            try FileManager.default.removeItem(at: marker)
        } catch let error as CocoaError where error.code == .fileNoSuchFile {
            return
        } catch {
            Log.app.warning("Could not remove the lid-closed marker.")
        }
    }

    private func onPower() -> Bool {
        guard let output = Self.output(of: "/usr/bin/pmset", ["-g", "batt"]) else { return false }
        return output.contains("AC Power")
    }

    private func sleepIsDisabled() async -> Bool {
        guard let output = await Task.detached(operation: { Self.output(of: "/usr/bin/pmset", ["-g"]) }).value else {
            return false
        }
        return output.split(separator: "\n").contains { $0.contains("SleepDisabled") && $0.hasSuffix("1") }
    }

    /// Runs one shell command with administrator rights. The command goes in as an argument of a fixed script,
    /// never inside script text.
    private func runAsAdministrator(_ command: String) async -> Bool {
        await Task.detached {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
            process.arguments = [
                "-e", "on run argv", "-e", "do shell script (item 1 of argv) with administrator privileges",
                "-e", "end run", command
            ]
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            do {
                try process.run()
            } catch {
                return false
            }
            process.waitUntilExit()
            return process.terminationStatus == 0
        }.value
    }

    private nonisolated static func output(of tool: String, _ arguments: [String]) -> String? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            return nil
        }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return String(data: data, encoding: .utf8)
    }
}
