// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Darwin
import Foundation

/// The programs running as this person, with the processor time each has used. Only the person's own
/// processes can be read, which is all Keep awake watches.
nonisolated enum ProcessList {
    struct Entry: Equatable, Sendable {
        let pid: pid_t
        /// The program's file name, such as `claude`.
        let name: String
        /// The words the program was started with, for programs that run inside another, such as `node`.
        let arguments: [String]
        /// Processor time used since the program started, in nanoseconds.
        let cpuNanoseconds: UInt64
    }

    private static let runtimeNames: Set<String> = ["node", "bun", "deno", "python", "python3", "ruby"]
    private static let openFileLimit = 2_048

    struct Output: Equatable, Sendable {
        let inode: UInt64
        let bytes: Int64
    }

    static func running() -> [Entry] {
        let slots = proc_listallpids(nil, 0)
        guard slots > 0 else { return [] }
        var pids = [pid_t](repeating: 0, count: Int(slots) + 64)
        // The buffer size is in bytes, and the result is how many process numbers were written.
        let written = proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.size))
        guard written > 0 else { return [] }
        let timebase = timebaseRatio()
        return pids.prefix(Int(written)).compactMap { pid in
            guard pid > 0, let name = executableName(of: pid), let cpu = cpuTime(of: pid, timebase: timebase) else {
                return nil
            }
            return Entry(pid: pid, name: name, arguments: arguments(of: pid) ?? [], cpuNanoseconds: cpu)
        }
    }

    /// Whether the program is the named one, whether it runs on its own or inside `node` and similar.
    static func isProgram(_ entry: Entry, named name: String) -> Bool {
        if matches(entry.name, name) { return true }
        if let first = entry.arguments.first, matches(URL(fileURLWithPath: first).lastPathComponent, name) {
            return true
        }
        guard runtimeNames.contains(entry.name), entry.arguments.count > 1 else { return false }
        return URL(fileURLWithPath: entry.arguments[1]).pathComponents.contains { matches($0, name) }
    }

    private static func matches(_ file: String, _ name: String) -> Bool {
        let stem = URL(fileURLWithPath: file).deletingPathExtension().lastPathComponent.lowercased()
        return stem == name || stem.hasPrefix(name + "-")
    }

    /// The name of the folder a program was started in, such as `yank-web`.
    static func workingFolder(of pid: pid_t) -> String? {
        var info = proc_vnodepathinfo()
        let size = Int32(MemoryLayout<proc_vnodepathinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &info, size) == size else { return nil }
        let path = withUnsafePointer(to: &info.pvi_cdir.vip_path) {
            $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) { String(cString: $0) }
        }
        let name = URL(fileURLWithPath: path).lastPathComponent
        return name.isEmpty || name == "/" ? nil : name
    }

    static func outputFiles(of pid: pid_t, includingAgentLogs: Bool) -> [Output] {
        let stride = MemoryLayout<proc_fdinfo>.stride
        let available = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
        guard available > 0 else { return [] }
        let count = min(openFileLimit, Int(available) / stride)
        var files = Array(repeating: proc_fdinfo(), count: count)
        let read = files.withUnsafeMutableBytes { buffer -> Int32 in
            guard let pointer = buffer.baseAddress else { return 0 }
            return proc_pidinfo(pid, PROC_PIDLISTFDS, 0, pointer, Int32(buffer.count))
        }
        guard read > 0 else { return [] }
        return files.prefix(Int(read) / stride).compactMap { file in
            guard file.proc_fdtype == PROX_FDTYPE_VNODE,
                  includingAgentLogs || file.proc_fd == STDOUT_FILENO || file.proc_fd == STDERR_FILENO else { return nil }
            var info = vnode_fdinfowithpath()
            let size = Int32(MemoryLayout<vnode_fdinfowithpath>.size)
            guard proc_pidfdinfo(pid, file.proc_fd, PROC_PIDFDVNODEPATHINFO, &info, size) == size,
                  info.pvip.vip_vi.vi_stat.vst_mode & UInt16(S_IFMT) == UInt16(S_IFREG) else { return nil }
            if file.proc_fd != STDOUT_FILENO, file.proc_fd != STDERR_FILENO {
                let path = withUnsafePointer(to: &info.pvip.vip_path) {
                    $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) { String(cString: $0) }
                }
                guard path.hasSuffix(".jsonl") else { return nil }
            }
            let stat = info.pvip.vip_vi.vi_stat
            return Output(inode: stat.vst_ino, bytes: stat.vst_size)
        }.sorted { ($0.inode, $0.bytes) < ($1.inode, $1.bytes) }
    }

    private static func executableName(of pid: pid_t) -> String? {
        var buffer = [CChar](repeating: 0, count: Int(PROC_PIDPATHINFO_MAXSIZE))
        guard proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 else { return nil }
        return URL(fileURLWithPath: String(cString: buffer)).lastPathComponent
    }

    private static func timebaseRatio() -> (numerator: UInt64, denominator: UInt64) {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        return (UInt64(info.numer), UInt64(max(info.denom, 1)))
    }

    private static func cpuTime(of pid: pid_t, timebase: (numerator: UInt64, denominator: UInt64)) -> UInt64? {
        var info = proc_taskinfo()
        let size = Int32(MemoryLayout<proc_taskinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTASKINFO, 0, &info, size) == size else { return nil }
        let ticks = info.pti_total_user &+ info.pti_total_system
        return ticks / timebase.denominator * timebase.numerator
    }

    /// The words a program was started with, from the layout `KERN_PROCARGS2` returns: a count, the program's
    /// path, padding, then that many words.
    private static func arguments(of pid: pid_t) -> [String]? {
        var request: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&request, UInt32(request.count), nil, &size, nil, 0) == 0, size > MemoryLayout<Int32>.size else {
            return nil
        }
        var buffer = [UInt8](repeating: 0, count: size)
        guard sysctl(&request, UInt32(request.count), &buffer, &size, nil, 0) == 0 else { return nil }
        let count = buffer.withUnsafeBytes { Int($0.loadUnaligned(as: Int32.self)) }
        var index = MemoryLayout<Int32>.size
        while index < size, buffer[index] != 0 { index += 1 }
        while index < size, buffer[index] == 0 { index += 1 }
        var words: [String] = []
        while words.count < count, index < size {
            var end = index
            while end < size, buffer[end] != 0 { end += 1 }
            words.append(String(decoding: buffer[index..<end], as: UTF8.self))
            index = end + 1
        }
        return words
    }
}
