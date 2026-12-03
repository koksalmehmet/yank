// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation

@MainActor
extension LauncherModel: LauncherLibrarySyncStore {
    var libraryForSync: LauncherLibrary { library }

    func prepareLibraryForSync() throws {
        guard canWriteLibrary else { throw CocoaError(.fileReadUnknown) }
    }

    func replaceLibraryForSync(_ library: LauncherLibrary) throws {
        guard replaceLibrary(library) else { throw CocoaError(.fileWriteUnknown) }
    }
}
