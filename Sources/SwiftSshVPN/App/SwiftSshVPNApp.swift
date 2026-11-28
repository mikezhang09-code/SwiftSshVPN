import SwiftUI
import AppKit

final class AppDelegate: NSObject, NSApplicationDelegate {
    weak var vpnManager: VPNManager?

    func applicationWillTerminate(_ notification: Notification) {
        MainActor.assumeIsolated {
            vpnManager?.disconnectSync()
        }
    }
}

@main
struct SwiftSshVPNApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var store: ProfileStore
    @StateObject private var vpn: VPNManager

    init() {
        let profileStore = ProfileStore()
        let manager = VPNManager(store: profileStore)
        _store = StateObject(wrappedValue: profileStore)
        _vpn = StateObject(wrappedValue: manager)
        appDelegate.vpnManager = manager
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
            Image(systemName: vpn.state.isConnected ? "lock.shield.fill" : "shield")
        }
        .menuBarExtraStyle(.window)
    }
}
