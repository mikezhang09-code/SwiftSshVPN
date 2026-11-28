import SwiftUI
import AppKit

enum DetailTab: String, CaseIterable, Identifiable {
    case logs = "Logs"
    case browser = "Browser"
    case forwards = "Port Forwards (-L)"

    var id: String { rawValue }
}

struct MainView: View {
    @Environment(\.openWindow) private var openWindow
    @ObservedObject var store: ProfileStore
    @ObservedObject var vpn: VPNManager

    @State private var editingProfile: VPNProfile?
    @State private var secretInput = ""
    @State private var detailTab: DetailTab = .logs

    var body: some View {
        NavigationSplitView {
            VStack(spacing: 0) {
                List(selection: $store.selectedProfileId) {
                    Section("VPS Profiles") {
                        ForEach(store.profiles) { profile in
                            HStack {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(profile.name)
                                        .fontWeight(.medium)
                                    Text("\(profile.username)@\(profile.hostname):\(String(profile.port))")
                                        .font(.caption)
                                        .foregroundColor(.secondary)
                                }
                                Spacer()
                                if vpn.state.isConnected && store.selectedProfileId == profile.id {
                                    Circle()
                                        .fill(Color.green)
                                        .frame(width: 8, height: 8)
                                }
                            }
                            .tag(profile.id)
                            .contextMenu {
                                Button("Edit") { editingProfile = profile }
                                Button("Delete", role: .destructive) { store.delete(profile) }
                            }
                        }
                    }
                }
                .listStyle(.sidebar)

                Divider()
                HStack {
                    Button {
                        editingProfile = VPNProfile()
                    } label: {
                        Label("Add VPS", systemImage: "plus")
                    }
                    Spacer()
                    if let current = store.selectedProfile {
                        Button {
                            editingProfile = current
                        } label: {
                            Image(systemName: "pencil")
                        }
                        .disabled(vpn.state.isConnected || vpn.state.isBusy)
                    }
                }
                .padding(10)
            }
            .navigationSplitViewColumnWidth(min: 220, ideal: 240)
        } detail: {
            VStack(spacing: 12) {
                statusCard
                if let profile = store.selectedProfile {
                    connectionPanel(for: profile)
                } else {
                    emptyPanel
                }

                if let testResult = vpn.tunnelTestResult {
                    HStack(spacing: 8) {
                        Image(systemName: testResult.contains("OK") ? "checkmark.circle.fill" : (vpn.isTestingTunnel ? "hourglass" : "exclamationmark.triangle.fill"))
                            .foregroundColor(testResult.contains("OK") ? .green : (vpn.isTestingTunnel ? .orange : .red))
                        Text(testResult)
                            .font(.system(.caption, design: .monospaced))
                            .textSelection(.enabled)
                        Spacer()
                    }
                    .padding(8)
                    .background(Color(NSColor.controlBackgroundColor))
                    .cornerRadius(8)
                }

                Picker("", selection: $detailTab) {
                    ForEach(DetailTab.allCases) { tab in
                        Text(tab.rawValue).tag(tab)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()

                ZStack {
                    logPanel
                        .opacity(detailTab == .logs ? 1 : 0)
                        .allowsHitTesting(detailTab == .logs)

                    SocksBrowserView(
                        vpn: vpn,
                        socksPort: store.selectedProfile?.socksPort ?? 1088
                    )
                    .opacity(detailTab == .browser ? 1 : 0)
                    .allowsHitTesting(detailTab == .browser)

                    PortForwardsView(store: store, vpn: vpn)
                        .opacity(detailTab == .forwards ? 1 : 0)
                        .allowsHitTesting(detailTab == .forwards)
                }
            }
            .padding()
            .frame(minWidth: 620, minHeight: 540)
        }
        .sheet(item: $editingProfile) { profile in
            ProfileEditorSheet(store: store, profile: profile)
        }
        .sheet(item: $vpn.hostKeyPrompt) { prompt in
            HostKeyVerifySheet(prompt: prompt) { accepted in
                vpn.resolveHostKeyPrompt(accepted: accepted)
            }
        }
        .sheet(item: $vpn.secretPrompt) { prompt in
            SecretPromptSheet(prompt: prompt, input: $secretInput) { value in
                secretInput = ""
                vpn.resolveSecretPrompt(value: value)
            }
        }
    }

    private var statusCard: some View {
        HStack(spacing: 12) {
            Image(systemName: vpn.state.isConnected ? "checkmark.shield.fill" : (vpn.state.isBusy ? "arrow.triangle.2.circlepath.circle.fill" : "shield.slash"))
                .font(.system(size: 30))
                .foregroundColor(statusColor)

            VStack(alignment: .leading, spacing: 4) {
                Text(vpn.state.statusText)
                    .font(.headline)
                HStack(spacing: 16) {
                    Text("Connections: \(vpn.activeConnections)")
                    Text("TX: \(formatBytes(vpn.bytesSent))")
                    Text("RX: \(formatBytes(vpn.bytesReceived))")
                }
                .font(.caption)
                .foregroundColor(.secondary)
            }
            Spacer()
        }
        .padding()
        .background(Color(NSColor.controlBackgroundColor))
        .cornerRadius(10)
    }

    private func connectionPanel(for profile: VPNProfile) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 4) {
                Text(profile.name)
                    .font(.title3.bold())
                Text("\(profile.username)@\(profile.hostname):\(String(profile.port)) · \(profile.authMode.rawValue) · SOCKS5 :\(String(profile.socksPort))")
                    .font(.subheadline)
                    .foregroundColor(.secondary)
            }
            Spacer()

            Toggle("Full VPN (utun)", isOn: Binding(
                get: { profile.enableFullVPN },
                set: { newVal in
                    var updated = profile
                    updated.enableFullVPN = newVal
                    store.upsert(updated)
                }
            ))
            .toggleStyle(.switch)
            .disabled(vpn.state.isConnected || vpn.state.isBusy)

            Button {
                openWindow(id: "ssh-terminal")
                NSApp.activate(ignoringOtherApps: true)
            } label: {
                Label("SSH Terminal", systemImage: "terminal")
            }

            if vpn.state.isConnected {
                Button {
                    vpn.runTunnelSelfTest()
                } label: {
                    Label(vpn.isTestingTunnel ? "Testing…" : "Verify Tunnel", systemImage: "stethoscope")
                }
                .disabled(vpn.isTestingTunnel)

                Button {
                    let cmd = "export ALL_PROXY=socks5h://127.0.0.1:\(profile.socksPort)"
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(cmd, forType: .string)
                } label: {
                    Label("Copy Proxy Env", systemImage: "doc.on.doc")
                }

                Button("Disconnect") {
                    vpn.disconnect()
                }
                .buttonStyle(.borderedProminent)
                .tint(.red)
            } else if vpn.state.isBusy {
                ProgressView()
                    .controlSize(.small)
                Button("Cancel") {
                    vpn.disconnect()
                }
            } else {
                Button(profile.enableFullVPN ? "Connect VPN" : "Connect SOCKS5") {
                    vpn.connect(profile: profile)
                }
                .buttonStyle(.borderedProminent)
            }
        }
        .padding()
        .background(Color(NSColor.controlBackgroundColor))
        .cornerRadius(10)
    }

    private var emptyPanel: some View {
        VStack(spacing: 10) {
            Text("No VPS configured yet")
                .font(.headline)
            Text("Click Add VPS to configure your SSH server, then connect to route your Mac's traffic through it.")
                .font(.subheadline)
                .foregroundColor(.secondary)
            Button("Add VPS") {
                editingProfile = VPNProfile()
            }
            .buttonStyle(.borderedProminent)
        }
        .frame(maxWidth: .infinity)
        .padding(24)
        .background(Color(NSColor.controlBackgroundColor))
        .cornerRadius(10)
    }

    private var logPanel: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Logs")
                    .font(.caption.bold())
                    .foregroundColor(.secondary)
                Spacer()
                Button("Clear") {
                    vpn.logs.removeAll()
                }
                .buttonStyle(.plain)
                .font(.caption)
            }
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        ForEach(Array(vpn.logs.enumerated()), id: \.offset) { idx, line in
                            Text(line)
                                .font(.system(.caption, design: .monospaced))
                                .textSelection(.enabled)
                                .id(idx)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(8)
                }
                .background(Color(NSColor.textBackgroundColor))
                .cornerRadius(8)
                .onChange(of: vpn.logs.count) { count in
                    if count > 0 {
                        proxy.scrollTo(count - 1, anchor: .bottom)
                    }
                }
            }
        }
    }

    private var statusColor: Color {
        switch vpn.state {
        case .connected: return .green
        case .connecting, .reconnecting: return .orange
        case .error: return .red
        case .disconnected: return .secondary
        }
    }

    private func formatBytes(_ bytes: UInt64) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .binary)
    }
}

struct ProfileEditorSheet: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var store: ProfileStore

    @State private var profile: VPNProfile
    @State private var password: String
    @State private var passphrase: String
    @State private var discoveredKeys: [String] = []

    init(store: ProfileStore, profile: VPNProfile) {
        self.store = store
        self._profile = State(initialValue: profile)
        self._password = State(initialValue: store.password(for: profile))
        self._passphrase = State(initialValue: store.passphrase(for: profile))
    }

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section("Server") {
                    TextField("Name", text: $profile.name)
                    TextField("Hostname / IP", text: $profile.hostname)
                    TextField("Port", value: $profile.port, format: .number)
                    TextField("Username", text: $profile.username)
                }

                Section("Authentication") {
                    Picker("Method", selection: $profile.authMode) {
                        ForEach(AuthMode.allCases) { mode in
                            Text(mode.rawValue).tag(mode)
                        }
                    }
                    if profile.authMode == .sshKey {
                        Picker("Private Key", selection: $profile.privateKeyPath) {
                            Text("Auto-detect (~/.ssh/id_*)").tag("")
                            ForEach(discoveredKeys, id: \.self) { path in
                                Text(URL(fileURLWithPath: path).lastPathComponent).tag(path)
                            }
                        }
                        HStack {
                            TextField("Custom key path (optional)", text: $profile.privateKeyPath)
                            Button("Browse…") {
                                pickKeyFile()
                            }
                        }
                        SecureField("Key Passphrase (optional)", text: $passphrase)
                    } else {
                        SecureField("Password", text: $password)
                    }
                }

                Section("VPN & Proxy") {
                    Toggle("Full System VPN (macOS utun + routes + DNS)", isOn: $profile.enableFullVPN)
                    TextField("Local SOCKS5 Port", value: $profile.socksPort, format: .number)
                    Stepper("SSH Tunnel Workers: \(profile.sshPoolSize)", value: $profile.sshPoolSize, in: 1...4)
                    Toggle("Auto-reconnect SSH on network drop", isOn: $profile.autoReconnect)
                    Toggle("Kill switch while reconnecting", isOn: $profile.killSwitch)
                        .disabled(!profile.autoReconnect)
                }
            }
            .formStyle(.grouped)

            Divider()
            HStack {
                Button("Cancel") { dismiss() }
                Spacer()
                Button("Save") {
                    store.upsert(profile)
                    store.setPassword(password, for: profile)
                    store.setPassphrase(passphrase, for: profile)
                    store.selectedProfileId = profile.id
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
                .disabled(profile.name.trimmingCharacters(in: .whitespaces).isEmpty || profile.hostname.trimmingCharacters(in: .whitespaces).isEmpty || profile.username.trimmingCharacters(in: .whitespaces).isEmpty)
            }
            .padding()
        }
        .frame(width: 480, height: 570)
        .onAppear {
            discoveredKeys = SshKeyDiscovery.discoverPrivateKeys()
        }
    }

    private func pickKeyFile() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.showsHiddenFiles = true
        panel.directoryURL = SshKeyDiscovery.sshDirectory
        if panel.runModal() == .OK, let url = panel.url {
            profile.privateKeyPath = url.path
        }
    }
}

struct HostKeyVerifySheet: View {
    let prompt: HostKeyPrompt
    let completion: (Bool) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Image(systemName: prompt.mismatch ? "exclamationmark.triangle.fill" : "lock.shield")
                    .font(.title)
                    .foregroundColor(prompt.mismatch ? .red : .accentColor)
                Text(prompt.mismatch ? "Host Key Mismatch!" : "Verify SSH Host Key")
                    .font(.headline)
            }
            Text(prompt.mismatch
                 ? "WARNING: The host key for \(prompt.hostname):\(prompt.port) has changed. Only accept if you rebuilt or reinstalled the server."
                 : "First time connecting to \(prompt.hostname):\(prompt.port). Trust this fingerprint?")
                .font(.subheadline)
            Text(prompt.fingerprint)
                .font(.system(.caption, design: .monospaced))
                .textSelection(.enabled)
                .padding(8)
                .background(Color(NSColor.textBackgroundColor))
                .cornerRadius(6)
            HStack {
                Button("Reject", role: .cancel) { completion(false) }
                Spacer()
                Button("Trust & Connect") { completion(true) }
                    .buttonStyle(.borderedProminent)
                    .tint(prompt.mismatch ? .red : .accentColor)
            }
        }
        .padding(20)
        .frame(width: 460)
    }
}

struct PortForwardsView: View {
    @ObservedObject var store: ProfileStore
    @ObservedObject var vpn: VPNManager

    @State private var localPort = 18080
    @State private var remoteHost = "api.ipify.org"
    @State private var remotePort = 80

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let profile = store.selectedProfile {
                HStack(spacing: 8) {
                    Text("Local -L:")
                        .font(.caption.bold())
                    TextField("Local Port", value: $localPort, format: .number)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 80)
                    Text("→")
                    TextField("Remote Host", text: $remoteHost)
                        .textFieldStyle(.roundedBorder)
                    Text(":")
                    TextField("Remote Port", value: $remotePort, format: .number)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 75)
                    Button("Add Forward") {
                        var updated = profile
                        updated.portForwards.append(
                            PortForwardRule(
                                localPort: localPort,
                                remoteHost: remoteHost.trimmingCharacters(in: .whitespacesAndNewlines),
                                remotePort: remotePort,
                                enabled: true
                            )
                        )
                        store.upsert(updated)
                        if vpn.state.isConnected {
                            vpn.syncPortForwards(updated.portForwards)
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(remoteHost.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || localPort <= 0 || remotePort <= 0)
                }

                if profile.portForwards.isEmpty {
                    VStack(spacing: 8) {
                        Text("No `-L` local port forwards yet")
                            .font(.subheadline.bold())
                        Text("Example: Local `18080` → `api.ipify.org:80` or `127.0.0.1:8080` on the VPS, then test `http://127.0.0.1:18080` in Browser (Direct / -L) or Terminal.")
                            .font(.caption)
                            .foregroundColor(.secondary)
                            .multilineTextAlignment(.center)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Color(NSColor.controlBackgroundColor))
                    .cornerRadius(8)
                } else {
                    List {
                        ForEach(profile.portForwards) { rule in
                            HStack {
                                Toggle("", isOn: Binding(
                                    get: { rule.enabled },
                                    set: { newVal in
                                        var updated = profile
                                        if let idx = updated.portForwards.firstIndex(where: { $0.id == rule.id }) {
                                            updated.portForwards[idx].enabled = newVal
                                            store.upsert(updated)
                                            if vpn.state.isConnected {
                                                vpn.syncPortForwards(updated.portForwards)
                                            }
                                        }
                                    }
                                ))
                                .labelsHidden()

                                VStack(alignment: .leading, spacing: 2) {
                                    Text("127.0.0.1:\(String(rule.localPort)) → \(rule.remoteHost):\(String(rule.remotePort))")
                                        .font(.system(.body, design: .monospaced))
                                    Text(vpn.activeForwardIds.contains(rule.id) ? "Listening" : (rule.enabled ? "Will start on connect" : "Disabled"))
                                        .font(.caption)
                                        .foregroundColor(vpn.activeForwardIds.contains(rule.id) ? .green : .secondary)
                                }
                                Spacer()
                                Button {
                                    let cmd = "curl -v http://127.0.0.1:\(rule.localPort)/"
                                    NSPasteboard.general.clearContents()
                                    NSPasteboard.general.setString(cmd, forType: .string)
                                } label: {
                                    Image(systemName: "doc.on.doc")
                                }
                                .help("Copy curl command")

                                Button(role: .destructive) {
                                    var updated = profile
                                    updated.portForwards.removeAll { $0.id == rule.id }
                                    store.upsert(updated)
                                    if vpn.state.isConnected {
                                        vpn.syncPortForwards(updated.portForwards)
                                    }
                                } label: {
                                    Image(systemName: "trash")
                                }
                            }
                        }
                    }
                    .cornerRadius(8)
                }
            } else {
                Text("Select or create a VPS profile first.")
                    .foregroundColor(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }
}

struct SecretPromptSheet: View {
    let prompt: SecretPrompt
    @Binding var input: String
    let completion: (String?) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(prompt.title)
                .font(.headline)
            Text(prompt.message)
                .font(.subheadline)
                .foregroundColor(.secondary)
            SecureField("Enter secret", text: $input)
                .textFieldStyle(.roundedBorder)
                .onSubmit { completion(input) }
            HStack {
                Button("Cancel", role: .cancel) { completion(nil) }
                Spacer()
                Button("Submit") { completion(input) }
                    .buttonStyle(.borderedProminent)
            }
        }
        .padding(20)
        .frame(width: 380)
    }
}
