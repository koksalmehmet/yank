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
                    Log.app.error("Could not finish the Devices settings highlight.")
                }
                highlighted = nil
            }
        }
        .onDisappear { state.didClose() }
        .onChange(of: state.controller?.accountStatus) { previous, current in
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
