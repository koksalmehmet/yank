import AppIntents
import SwiftUI
import WidgetKit

@available(iOS 18.0, *)
struct SaveClipboardControl: ControlWidget {
    static let kind = "com.thepatientzero.yank.control.save-clipboard"

    var body: some ControlWidgetConfiguration {
        StaticControlConfiguration(kind: Self.kind) {
            ControlWidgetButton(action: SaveClipboardControlIntent()) {
                Label("Save clipboard", systemImage: "doc.on.clipboard")
            }
        }
        .displayName("Save clipboard")
        .description("Saves the current clipboard to Yank.")
    }
}

@available(iOS 18.0, *)
struct OpenYankControl: ControlWidget {
    static let kind = "com.thepatientzero.yank.control.open-yank"

    var body: some ControlWidgetConfiguration {
        StaticControlConfiguration(kind: Self.kind) {
            ControlWidgetButton(action: OpenYankControlIntent()) {
                Label("Open Yank", systemImage: "list.bullet.clipboard")
            }
        }
        .displayName("Open Yank")
        .description("Opens your Yank clipboard history.")
    }
}
