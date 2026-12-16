import SwiftUI

struct MenuBarView: View {
    @ObservedObject var store: ProfileStore
    @ObservedObject var vpn: VPNManager
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Image(systemName: vpn.state.isConnected ? "checkmark.shield.fill" : "shield")
                    .foregroundColor(vpn.state.isConnected ? .green : .secondary)
                Text(vpn.state.statusText)
                    .font(.subheadline.bold())
                    .lineLimit(2)
            }

            if vpn.state.isConnected {
                HStack {
                    Text("Conns: \(vpn.activeConnections)")
                    Spacer()
                    Text("TX \(ByteCountFormatter.string(fromByteCount: Int64(vpn.bytesSent), countStyle: .binary))")
                    Text("RX \(ByteCountFormatter.string(fromByteCount: Int64(vpn.bytesReceived), countStyle: .binary))")
                }
                .font(.caption)
                .foregroundColor(.secondary)
            }

            Divider()

            if !store.profiles.isEmpty {
                ForEach(store.profiles) { profile in
                    Button {
                        store.selectedProfileId = profile.id
                    } label: {
                        HStack {
                            Image(systemName: store.selectedProfileId == profile.id ? "checkmark.circle.fill" : "circle")
                            Text(profile.name)
                            if !profile.vpnAllowed {
                                Image(systemName: "terminal")
                                    .foregroundColor(.secondary)
                                    .help(VPNProfile.sshOnlyLabel)
                            }
                            Spacer()
                            Text(profile.hostname)
                                .foregroundColor(.secondary)
                                .font(.caption)
                        }
                    }
                    .buttonStyle(.plain)
                    .disabled(vpn.state.isConnected || vpn.state.isBusy)
                }
                Divider()
            }

            HStack {
                if vpn.state.isConnected || vpn.state.isBusy {
                    Button("Disconnect") {
                        vpn.disconnect()
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.red)
                } else if let selected = store.selectedProfile, !selected.vpnAllowed {
                    Text(VPNProfile.sshOnlyLabel)
                        .font(.caption)
                        .foregroundColor(.secondary)
                } else if let selected = store.selectedProfile {
                    let prefix: String = {
                        switch selected.proxyMode {
                        case .fullVPN: return "Connect VPN"
                        case .systemProxy: return "Connect SysProxy"
                        case .localOnly: return "Connect Proxy"
                        }
                    }()
                    Button("\(prefix) · \(selected.name)") {
                        vpn.connect(profile: selected)
                    }
                    .buttonStyle(.borderedProminent)
                }

                Spacer()

                Button("SSH Terminal") {
                    openWindow(id: "ssh-terminal")
                    NSApp.activate(ignoringOtherApps: true)
                }
                .disabled(store.selectedProfile == nil)

                Button("Open Window") {
                    openWindow(id: "main")
                    NSApp.activate(ignoringOtherApps: true)
                }
            }

            Divider()
            Button("Quit SwiftSshVPN") {
                vpn.disconnectSync()
                NSApp.terminate(nil)
            }
            .buttonStyle(.plain)
            .foregroundColor(.secondary)
        }
        .padding(12)
        .frame(width: 315)
    }
}
