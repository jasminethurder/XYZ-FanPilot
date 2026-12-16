import AppKit
import SwiftUI

/// Tells `AppModel` whether the window hosting this view is really on screen (open, not minimised,
/// not completely covered). While nothing is visible the model stops refreshing the UI entirely.
struct VisibilityReporter: NSViewRepresentable {
    let surface: AppModel.Surface

    func makeNSView(context: Context) -> ReporterView { ReporterView(surface: surface) }
    func updateNSView(_ view: ReporterView, context: Context) {}
    static func dismantleNSView(_ view: ReporterView, coordinator: ()) { view.stop() }

    final class ReporterView: NSView {
        private let surface: AppModel.Surface
        private var observers: [NSObjectProtocol] = []
        private var reported: Bool?

        init(surface: AppModel.Surface) {
            self.surface = surface
            super.init(frame: .zero)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            removeObservers()
            guard let window else { report(false); return }
            let names: [Notification.Name] = [
                NSWindow.didChangeOcclusionStateNotification,
                NSWindow.willCloseNotification,
                NSWindow.didMiniaturizeNotification,
                NSWindow.didDeminiaturizeNotification,
            ]
            for name in names {
                observers.append(NotificationCenter.default.addObserver(forName: name, object: window, queue: .main) { [weak self] note in
                    let closing = note.name == NSWindow.willCloseNotification
                    MainActor.assumeIsolated { self?.evaluate(closing: closing) }
                })
            }
            evaluate(closing: false)
        }

        func stop() {
            removeObservers()
            report(false)
        }

        private func evaluate(closing: Bool) {
            guard let window, !closing else { report(false); return }
            report(window.isVisible && !window.isMiniaturized && window.occlusionState.contains(.visible))
        }

        private func report(_ visible: Bool) {
            guard reported != visible else { return }
            reported = visible
            AppModel.shared.setSurface(surface, visible: visible)
        }

        private func removeObservers() {
            for observer in observers { NotificationCenter.default.removeObserver(observer) }
            observers.removeAll()
        }
    }
}
