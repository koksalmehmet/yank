// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

#if os(macOS)
import CoreServices
import Foundation

extension LauncherSystemCommand {
    func appleEvent() -> NSAppleEventDescriptor? {
        let loginWindow = "com.apple.loginwindow"
        let coreEvents = AEEventClass(kCoreEventClass)
        let finderSuite: AEEventClass = 0x666E6472
        let (bundleIdentifier, eventClass, eventID): (String, AEEventClass, AEEventID)
        switch self {
        case .restart:
            (bundleIdentifier, eventClass, eventID) = (loginWindow, coreEvents, AEEventID(kAEShowRestartDialog))
        case .shutDown:
            (bundleIdentifier, eventClass, eventID) = (loginWindow, coreEvents, AEEventID(kAEShowShutdownDialog))
        case .logOut:
            (bundleIdentifier, eventClass, eventID) = (loginWindow, coreEvents, AEEventID(kAELogOut))
        case .emptyTrash:
            (bundleIdentifier, eventClass, eventID) = ("com.apple.finder", finderSuite, AEEventID(kAEEmptyTrash))
        default:
            return nil
        }

        return NSAppleEventDescriptor(
            eventClass: eventClass, eventID: eventID,
            targetDescriptor: NSAppleEventDescriptor(bundleIdentifier: bundleIdentifier),
            returnID: AEReturnID(kAutoGenerateReturnID), transactionID: AETransactionID(kAnyTransactionID)
        )
    }
}
#endif
