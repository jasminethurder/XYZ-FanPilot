import AppKit
import SwiftUI

/// Debug aid: `FANPILOT_SNAPSHOT_DIR=/some/dir open FanPilot.app` renders every section of the
/// main window and the menu bar panel to PNG files (the app draws its own windows, so no
/// screen-recording permission is needed).
@MainActor
enum Snapshotter {
    static var directory: URL? {
        ProcessInfo.processInfo.environment["FANPILOT_SNAPSHOT_DIR"].map { URL(fileURLWithPath: $0) }
    }

    static func runIfRequested(model: AppModel) {
        guard let dir = directory else { return }
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 6_000_000_000)   // let some history accumulate
            let main = NSApp.windows.filter({ $0.canBecomeMain }).max(by: { $0.frame.width < $1.frame.width })
            // Render live data even if the window happens to sit behind other windows.
            model.setSurface(.mainWindow, visible: true)
            // FANPILOT_SNAPSHOT_SECTIONS=dashboard,sensors limits the tour.
            let only = ProcessInfo.processInfo.environment["FANPILOT_SNAPSHOT_SECTIONS"]?.split(separator: ",").map(String.init)
            if let window = main {
                window.setFrame(NSRect(x: 40, y: 40, width: 1280, height: 1000), display: true)
                for section in AppSection.allCases where only?.contains(section.rawValue) ?? true {
                    model.section = section
                    try? await Task.sleep(nanoseconds: 2_500_000_000)
                    capture(window, to: dir.appendingPathComponent("\(section.rawValue).png"))
                }
                model.section = .dashboard
            }

            // The menu bar panel, hosted in a plain window of its own.
            let panel = NSWindow(contentRect: NSRect(x: 1400, y: 200, width: 310, height: 520),
                                 styleMask: [.titled], backing: .buffered, defer: false)
            panel.contentView = NSHostingView(rootView: MenuBarPanel().environment(model))
            panel.setContentSize(panel.contentView?.fittingSize ?? NSSize(width: 310, height: 520))
            panel.orderFront(nil)
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            capture(panel, to: dir.appendingPathComponent("menubar.png"))
            panel.orderOut(nil)
            // The update window, when a check found a new version (e.g. with FANPILOT_UPDATE_FEED).
            if let window = UpdateWindowController.shared.window, window.isVisible {
                capture(window, to: dir.appendingPathComponent("update.png"))
            }
            // Leave the app as it usually runs: menu bar only.
            model.setSurface(.mainWindow, visible: false)
            main?.close()
        }
    }

    static func capture(_ window: NSWindow, to url: URL) {
        guard let view = window.contentView?.superview ?? window.contentView else { return }
        let bounds = view.bounds
        guard let rep = view.bitmapImageRepForCachingDisplay(in: bounds) else { return }
        view.cacheDisplay(in: bounds, to: rep)
        if let data = rep.representation(using: .png, properties: [:]) {
            try? data.write(to: url)
        }
    }
}
