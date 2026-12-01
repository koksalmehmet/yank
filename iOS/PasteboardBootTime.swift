// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation

extension PasteboardAcknowledgementStore {
    /// Without shared defaults, the pasteboard acknowledgement lives in memory only.
    static func live() -> PasteboardAcknowledgementStore? {
        guard let defaults = AppGroupContext.live()?.defaults else { return nil }
        return PasteboardAcknowledgementStore(defaults: defaults, readBootTime: SystemBootTime.read)
    }
}

/// Wall-clock device boot time from `kern.boottime`. It is derived from the wall clock, so
/// unlike uptime clocks it does not drift while the device sleeps. It never leaves the device.
/// Declared in the privacy manifest under the System Boot Time category.
private enum SystemBootTime {
    static func read() -> Date? {
        var bootTime = timeval()
        var size = MemoryLayout<timeval>.size
        guard sysctlbyname("kern.boottime", &bootTime, &size, nil, 0) == 0,
              size == MemoryLayout<timeval>.size else {
            return nil
        }
        return Date(
            timeIntervalSince1970: TimeInterval(bootTime.tv_sec)
                + TimeInterval(bootTime.tv_usec) / TimeInterval(USEC_PER_SEC)
        )
    }
}
