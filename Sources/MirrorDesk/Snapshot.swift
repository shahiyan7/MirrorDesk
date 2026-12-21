import AppKit

/// Development aid: `MIRRORDESK_SNAPSHOT=<folder>` makes the app render its windows in several
/// states to PNG files and quit. Lets the UI be checked without screen-recording access.
@MainActor
enum Snapshot {
    static func run(stage: StageView, window: NSWindow, app: AppDelegate) {
        guard let folder = ProcessInfo.processInfo.environment["MIRRORDESK_SNAPSHOT"] else { return }
        func sheet() -> NSWindow { window.attachedSheet ?? window }
        func endSheet() { if let s = window.attachedSheet { window.endSheet(s) } }
        let steps: [(String, () -> Void, () -> NSWindow)] = [
            ("1-empty", {}, { window }),
            ("2-empty-small", { window.setContentSize(NSSize(width: 520, height: 460)) }, { window }),
            ("3-connect-android", { window.setContentSize(NSSize(width: 1100, height: 760)); app.pairWiFi() }, sheet),
            ("4-connect-iphone", { app.showConnect(nil) }, sheet),
            ("5-tiles", { endSheet(); app.addDemoDevices() }, { window }),
            ("6-presenting", { app.togglePresenting() }, { window }),
            ("7-settings", { app.togglePresenting(); app.perform(NSSelectorFromString("showSettings")) },
             { NSApp.windows.first { $0.isVisible && $0 !== window && $0.attachedSheet == nil && $0.sheetParent == nil } ?? window }),
        ]
        func step(_ index: Int) {
            guard index < steps.count else { NSApp.terminate(nil); return }
            steps[index].1()
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                save(steps[index].2(), to: "\(folder)/\(steps[index].0).png")
                step(index + 1)
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { step(0) }
    }

    private static func save(_ window: NSWindow, to path: String) {
        // The window contents: the macOS 26 title bar doesn't render in an offscreen capture.
        guard let view = window.contentView, let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
        view.cacheDisplay(in: view.bounds, to: rep)
        try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
    }
}
