import AppKit

/// Development aid: `MIRRORDESK_SNAPSHOT=<folder>` makes the app render its windows in several
/// states to PNG files and quit. Lets the UI be checked without screen-recording access.
@MainActor
enum Snapshot {
    static func run(stage: StageView, window: NSWindow, app: AppDelegate) {
        guard let folder = ProcessInfo.processInfo.environment["MIRRORDESK_SNAPSHOT"] else { return }
        NSLog("MirrorDesk snapshot: into \(folder)")
        let steps: [(String, () -> Void)] = [
            ("1-welcome", {}),
            ("2-welcome-narrow", { window.setContentSize(NSSize(width: 620, height: 900)) }),
            ("2b-welcome-short", { window.setContentSize(NSSize(width: 620, height: 420)) }),
            ("3-pairing", { window.setContentSize(NSSize(width: 1100, height: 760)); app.pairWiFi() }),
            ("4-tiles", { NSApp.windows.filter { $0 !== window && $0.isVisible }.forEach { $0.close() }; app.addDemoDevices() }),
            ("5-presenting", { app.togglePresenting() }),
        ]
        func step(_ index: Int) {
            guard index < steps.count else { NSApp.terminate(nil); return }
            steps[index].1()
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                let target = NSApp.keyWindow ?? window
                save(index == 3 ? (NSApp.windows.first { $0 is NSPanel && $0.isVisible } ?? target) : window,
                     to: "\(folder)/\(steps[index].0).png")
                step(index + 1)
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { step(0) }
    }

    private static func save(_ window: NSWindow, to path: String) {
        guard let view = window.contentView?.superview ?? window.contentView,
              let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
        view.cacheDisplay(in: view.bounds, to: rep)
        do { try rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path)) }
        catch { NSLog("MirrorDesk snapshot: \(error.localizedDescription)") }
        NSLog("MirrorDesk snapshot: \(path) \(rep.pixelsWide)x\(rep.pixelsHigh)")
    }
}
