import SwiftUI
import AppKit

/// Whether the VPN is connected, published only when that flips.
///
/// The menu bar icon observes this instead of `VPNManager`. When the app's `body` read
/// `vpn.state` directly, every `VPNManager` update (about one a second while connected) made
/// SwiftUI rebuild the app's scenes and AppKit redraw the status item's image on every menu
/// bar. In round 11b's sample of the idle, connected app that was about a quarter of the main
/// thread's work.
@MainActor
final class ConnectionIndicator: ObservableObject {
    @Published private(set) var isConnected = false

    /// Nonisolated so `VPNManager` can create one in a stored property's initial value.
    nonisolated init() {}

    func update(isConnected: Bool) {
        guard self.isConnected != isConnected else { return }
        self.isConnected = isConnected
    }
}

/// Shows `content` only while its window is open.
///
/// SwiftUI keeps a closed window's views alive, so a closed main window still re-evaluated and
/// laid out `MainView` on every `VPNManager` update. The gate drops the content when the
/// window closes, so nothing in it observes anything, and builds it again when the window is
/// shown, the way a newly opened window starts. It reacts only to closing: a window that is
/// minimized, covered, on another Space or hidden with the app keeps its content and state.
struct WindowVisibilityGate<Content: View>: View {
    @ViewBuilder let content: () -> Content
    @State private var windowOpen = true

    var body: some View {
        ZStack {
            if windowOpen {
                content()
            } else {
                Color.clear
            }
        }
        .background(
            WindowOpenReader { signal in
                let next = WindowOpenState.next(current: windowOpen, signal: signal)
                if next != windowOpen {
                    windowOpen = next
                }
            }
        )
    }
}

/// What the gate learns about its window.
enum WindowOpenSignal: Equatable {
    /// The window is closing.
    case willClose
    /// The window changed (ordered in or out, became key or main); `isVisible` is its state now.
    case changed(isVisible: Bool)
}

enum WindowOpenState {
    /// Closing drops the content; any sign that the window is on screen again brings it back.
    /// A change that leaves the window not visible keeps the current state, so a minimized or
    /// hidden window is never taken for a closed one.
    static func next(current: Bool, signal: WindowOpenSignal) -> Bool {
        switch signal {
        case .willClose:
            return false
        case .changed(let isVisible):
            return isVisible ? true : current
        }
    }
}

/// Reports `WindowOpenSignal`s for the window this view is in.
private struct WindowOpenReader: NSViewRepresentable {
    let onSignal: (WindowOpenSignal) -> Void

    func makeNSView(context: Context) -> ReaderView {
        let view = ReaderView()
        view.onSignal = onSignal
        return view
    }

    func updateNSView(_ nsView: ReaderView, context: Context) {
        nsView.onSignal = onSignal
    }

    final class ReaderView: NSView {
        var onSignal: ((WindowOpenSignal) -> Void)?
        private var observers: [NSObjectProtocol] = []
        private static let changeNotifications: [Notification.Name] = [
            NSWindow.didChangeOcclusionStateNotification,
            NSWindow.didBecomeKeyNotification,
            NSWindow.didBecomeMainNotification
        ]

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            removeObservers()
            guard let window else { return }
            let center = NotificationCenter.default
            for name in Self.changeNotifications {
                observers.append(center.addObserver(forName: name, object: window, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.reportChange() }
                })
            }
            observers.append(center.addObserver(forName: NSWindow.willCloseNotification, object: window, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.onSignal?(.willClose) }
            })
            reportChange()
        }

        private func reportChange() {
            guard let window else { return }
            onSignal?(.changed(isVisible: window.isVisible))
        }

        private func removeObservers() {
            for observer in observers {
                NotificationCenter.default.removeObserver(observer)
            }
            observers = []
        }
    }
}
