// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import SwiftUI

struct YankSyncSettings: View {
    @Bindable var state: YankSyncState
    let setting: String?
    let request: Int
    @FocusState var syncFocus: SyncSettingsFocus?
    @Environment(\.locale) var locale
    @State private var highlighted: SyncSettingsFocus?

    private struct SearchRequest: Equatable {
        let setting: String?
        let request: Int
    }

    var body: some View {
        ScrollViewReader { scroll in
            Form {
                syncSection
            }
            .formStyle(.grouped)
            .scrollContentBackground(.hidden)
            .contentMargins(.horizontal, 0, for: .scrollContent)
            .font(.system(size: TypeScale.body))
            .sheet(isPresented: $state.showAddDevice) {
                YankAddDeviceSheet(
                    onCancel: { state.showAddDevice = false },
                    onContinue: { continueAddingDevice($0) }
                )
            }
            .task(id: SearchRequest(setting: setting, request: request)) {
                guard let setting, !setting.isEmpty else {
                    highlighted = nil
                    return
                }
                let target = searchTarget(for: setting)
                highlighted = target
                if target == .waiting { state.waitingClipsExpanded = true }
                await Task.yield()
                guard !Task.isCancelled else { return }
                scroll.scrollTo(target, anchor: .center)
                syncFocus = target
                do {
                    try await Task.sleep(for: .seconds(1.2))
                } catch is CancellationError {
                    return
                } catch {
                    Log.app.error("Could not finish the Sync settings highlight.")
                }
                highlighted = nil
            }
        }
        .onDisappear { state.didClose() }
        .onChange(of: syncController?.pairingOffer?.code) { _, _ in state.syncForm.confirmation = "" }
        .onAppear(perform: populateSyncForm)
        .onChange(of: syncController?.serverAddress) { _, address in fillKnownServerAddress(address) }
        .onChange(of: syncSetupIssue, initial: true) { _, issue in
            if let issue { focusSetupIssue(issue) }
        }
        .onChange(of: state.controller?.accountStatus) { previous, current in
            if case .active(_, false) = current {
                state.syncForm.credential = ""
                state.syncForm.addressWasEdited = false
                state.syncForm.readdingMac = false
            }
            guard case .joining = previous, case .active = current, let id = state.controller?.deviceID else { return }
            state.noticeArrival([id], local: true)
        }
        .onChange(of: state.deviceIDs) { previous, current in
            let added = Set(current.filter { $0 != state.controller?.deviceID }).subtracting(previous)
            if !added.isEmpty { state.noticeArrival(added) }
        }
        .sheet(isPresented: Binding(
            get: { state.sheetTitle != nil },
            set: { _ in }
        )) {
            syncSheet
                .interactiveDismissDisabled()
                .modifier(SyncActionErrorAlert(state: state, presentingOnSheet: true))
        }
        .modifier(SyncActionErrorAlert(state: state, presentingOnSheet: false))
        #if DEBUG
        .onChange(of: debugSyncAvailability, initial: true) { _, _ in runDebugSyncActions() }
        #endif
    }

    @ViewBuilder
    func syncRow<Content: View>(_ id: SyncSettingsFocus? = nil, @ViewBuilder content: () -> Content) -> some View {
        let row = content()
            .listRowInsets(EdgeInsets(top: 0, leading: Space.lg, bottom: 0, trailing: Space.lg))
        if let id {
            row.listRowBackground(highlighted == id ? AppTheme.active.selectionFill : nil)
                .id(id)
        } else {
            row
        }
    }
}

private struct SyncActionErrorAlert: ViewModifier {
    let state: YankSyncState
    let presentingOnSheet: Bool

    func body(content: Content) -> some View {
        content.alert(SyncCopy.problemHeadline, isPresented: Binding(
            get: { (state.sheetTitle != nil) == presentingOnSheet && state.controller?.actionError != nil },
            set: { if !$0 { state.controller?.clearActionError() } }
        )) {
            Button("OK") { state.controller?.clearActionError() }
        } message: {
            Text(state.controller?.actionError ?? "")
        }
    }
}
