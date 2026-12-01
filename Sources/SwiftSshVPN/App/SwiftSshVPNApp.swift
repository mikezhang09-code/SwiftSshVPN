import SwiftUI
import AppKit
import Darwin

final class AppDelegate: NSObject, NSApplicationDelegate {
    weak var vpnManager: VPNManager?

    func applicationDidFinishLaunching(_ notification: Notification) {
        if let iconURL = Bundle.main.url(forResource: "AppIcon", withExtension: "icns")
            ?? Bundle.module.url(forResource: "AppIcon", withExtension: "icns"),
           let icon = NSImage(contentsOf: iconURL) {
            NSApplication.shared.applicationIconImage = icon
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        MainActor.assumeIsolated {
            vpnManager?.disconnectSync()
        }
    }
}

private enum MenuBarIcon {
    static let disconnected = makeIcon(connected: false)
    static let connected = makeIcon(connected: true)

    private static func makeIcon(connected: Bool) -> NSImage {
        let img = NSImage(size: NSSize(width: 18, height: 18), flipped: true) { _ in
            NSColor.black.set()

            // Sharp Swift-wing ">" chevron matching the AppIcon emblem
            let wing = NSBezierPath()
            wing.move(to: NSPoint(x: 2.0, y: 3.6))
            wing.line(to: NSPoint(x: 6.8, y: 5.5))
            wing.line(to: NSPoint(x: 9.8, y: 8.7))
            wing.line(to: NSPoint(x: 3.2, y: 14.3))
            wing.line(to: NSPoint(x: 7.0, y: 8.8))
            wing.line(to: NSPoint(x: 3.5, y: 7.2))
            wing.line(to: NSPoint(x: 5.2, y: 6.9))
            wing.close()
            if connected {
                wing.fill()
            } else {
                wing.lineWidth = 1.25
                wing.lineJoinStyle = .round
                wing.stroke()
            }

            // Slanted tunnel beam "_" matching the AppIcon cyan underscore
            let beam = NSBezierPath()
            beam.move(to: NSPoint(x: 9.2, y: 12.1))
            beam.line(to: NSPoint(x: 16.0, y: 12.1))
            beam.line(to: NSPoint(x: 14.9, y: 14.1))
            beam.line(to: NSPoint(x: 8.1, y: 14.1))
            beam.close()
            if connected {
                beam.fill()
                let pulse = NSBezierPath()
                pulse.lineWidth = 1.4
                pulse.lineCapStyle = .round
                pulse.appendArc(
                    withCenter: NSPoint(x: 9.0, y: 9.0),
                    radius: 6.6,
                    startAngle: -68,
                    endAngle: 12,
                    clockwise: false
                )
                pulse.stroke()
            } else {
                beam.lineWidth = 1.15
                beam.lineJoinStyle = .round
                beam.stroke()
            }
            return true
        }
        img.isTemplate = true
        return img
    }
}

enum ProcessLimits {
    /// Darwin's `OPEN_MAX`: `setrlimit(RLIMIT_NOFILE)` rejects a soft limit above it.
    static let darwinOpenMax: rlim_t = 10_240

    /// The soft open-file limit to request. Apps launched from Finder start with a soft limit
    /// of 256, while every proxied TCP flow holds two descriptors here and every UDP session
    /// hev keeps open holds one. The limit is only ever raised, never lowered.
    static func desiredOpenFileSoftLimit(current: rlim_t, hard: rlim_t) -> rlim_t {
        max(current, min(hard, darwinOpenMax))
    }

    static func raiseOpenFileLimit() {
        var limit = rlimit()
        guard getrlimit(RLIMIT_NOFILE, &limit) == 0 else { return }
        let desired = desiredOpenFileSoftLimit(current: limit.rlim_cur, hard: limit.rlim_max)
        guard desired > limit.rlim_cur else { return }
        limit.rlim_cur = desired
        _ = setrlimit(RLIMIT_NOFILE, &limit)
    }
}

@main
struct SwiftSshVPNApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var store: ProfileStore
    @StateObject private var vpn: VPNManager

    init() {
        // Must run before anything opens a socket. The app writes to raw sockets on several
        // paths — the privileged helper's control socket, the SOCKS5/HTTP relays, DNS and port
        // forwards — and a write to a socket whose peer has already closed raises SIGPIPE, whose
        // default disposition terminates the process. `VPNManager`'s initializer queries the
        // helper, so this cannot wait until `applicationDidFinishLaunching`.
        signal(SIGPIPE, SIG_IGN)
        ProcessLimits.raiseOpenFileLimit()

        let profileStore = ProfileStore()
        let manager = VPNManager(store: profileStore)
        _store = StateObject(wrappedValue: profileStore)
        _vpn = StateObject(wrappedValue: manager)
        appDelegate.vpnManager = manager
        if profileStore.autoConnectOnLaunch, let selected = profileStore.selectedProfile {
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 500_000_000)
                if !manager.state.isConnected && !manager.state.isBusy {
                    manager.connect(profile: selected)
                }
            }
        }
    }

    var body: some Scene {
        Window("SwiftSshVPN", id: "main") {
            MainView(store: store, vpn: vpn)
                .onAppear {
                    appDelegate.vpnManager = vpn
                }
        }
        .defaultSize(width: 780, height: 540)

        Window("SSH Terminal", id: "ssh-terminal") {
            SshTerminalWindowView(store: store, vpn: vpn)
        }
        .defaultSize(width: 820, height: 520)

        MenuBarExtra {
            MenuBarView(store: store, vpn: vpn)
        } label: {
            Image(nsImage: vpn.state.isConnected ? MenuBarIcon.connected : MenuBarIcon.disconnected)
        }
        .menuBarExtraStyle(.window)
    }
}
