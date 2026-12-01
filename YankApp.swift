import AppKit

@main
enum YankApp {
    @MainActor
    static func main() {
        if CommandLine.arguments.contains(YankToolJavaScript.workerArgument) {
            YankToolJavaScript.runWorkerMain()
        }
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        withExtendedLifetime(delegate) { app.run() }
    }
}
