import SwiftUI
import WidgetKit

@main
struct YankWidgetBundle: WidgetBundle {
    var body: some Widget {
        PinnedClipsWidget()
        if #available(iOS 18.0, *) {
            SaveClipboardControl()
            OpenYankControl()
        }
    }
}
