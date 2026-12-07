// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import AppKit
import SwiftUI

struct LauncherTokenMeter: View {
    let input: LauncherTokenMeterInput

    @State private var estimate = LauncherTokenEstimate.local(text: "", model: "")

    var body: some View {
        Text(estimate.label)
            .font(.system(size: TypeScale.control))
            .foregroundStyle(estimate.isNearLimit ? AppTheme.active.foreground : Color.yankTextTertiarySelected)
            .lineLimit(1)
            .accessibilityLabel(estimate.label)
            .task(id: input) {
                let local = LauncherTokenEstimate.local(text: input.text, model: input.modelName)
                estimate = local
                guard let cloud = input.cloudCount else { return }
                do {
                    try await Task.sleep(for: LauncherTokenEstimate.countPause)
                } catch {
                    return
                }
                guard !Task.isCancelled else { return }
                guard let count = await LauncherTokenCounter.count(
                    input.text, model: cloud.model, endpoint: cloud.endpoint, key: cloud.key
                ) else {
                    return
                }
                guard !Task.isCancelled else { return }
                estimate = .confirmed(count, model: cloud.model)
            }
    }
}

struct LauncherHiddenLabel: View {
    let count: Int

    var body: some View {
        if count > 0 {
            Text("\(count) kept on this Mac")
                .font(.system(size: TypeScale.control))
                .foregroundStyle(Color.yankTextTertiarySelected)
                .lineLimit(1)
        }
    }
}
