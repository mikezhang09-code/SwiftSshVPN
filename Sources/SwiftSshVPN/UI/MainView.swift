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
    @State private var showingSshImport = false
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
                    Button {
                        showingSshImport = true
                    } label: {
                        Image(systemName: "square.and.arrow.down")
                    }
                    .help("Import from ~/.ssh/config")
                    .disabled(vpn.state.isConnected || vpn.state.isBusy)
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
        .sheet(isPresented: $showingSshImport) {
            SshConfigImportSheet(store: store)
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
                    if let httpPort = vpn.activeHttpPort {
                        Text("HTTP: :\(String(httpPort))")
                    }
                    if vpn.systemProxyActive {
                        Text("SysProxy ON")
                            .foregroundColor(.green)
                    }
                }
                .font(.caption)
                .foregroundColor(.secondary)
            }
            Spacer()

            VStack(alignment: .trailing, spacing: 4) {
                HStack(spacing: 6) {
                    Circle()
                        .fill(vpn.helperStatus.isReady ? Color.green : Color.orange)
                        .frame(width: 7, height: 7)
                    Text(vpn.helperStatus.isReady ? "Helper Ready" : "Helper Not Ready")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
                if vpn.helperStatus.isReady {
                    Button("Uninstall Helper") {
                        vpn.uninstallPrivilegedHelper()
                    }
                    .buttonStyle(.link)
                    .font(.caption2)
                    .disabled(vpn.isUpdatingHelper || vpn.state.isConnected)
                } else {
                    Button(vpn.isUpdatingHelper ? "Installing…" : "Install Helper") {
                        vpn.installPrivilegedHelper()
                    }
                    .buttonStyle(.link)
                    .font(.caption2)
                    .disabled(vpn.isUpdatingHelper)
                }
            }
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
                Text("\(profile.username)@\(profile.hostname):\(String(profile.port)) · SOCKS :\(String(profile.socksPort)) · HTTP :\(String(profile.httpProxyPort))")
                    .font(.subheadline)
                    .foregroundColor(.secondary)
            }
            Spacer()

            Picker("", selection: Binding(
                get: { profile.proxyMode },
                set: { newMode in
                    var updated = profile
                    updated.proxyMode = newMode
                    store.upsert(updated)
                }
            )) {
                ForEach(ProxyMode.allCases) { mode in
                    Text(mode.rawValue).tag(mode)
                }
            }
            .labelsHidden()
            .frame(width: 175)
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
                    let httpPort = vpn.activeHttpPort ?? profile.httpProxyPort
                    let cmd = "export ALL_PROXY=socks5h://127.0.0.1:\(profile.socksPort) HTTP_PROXY=http://127.0.0.1:\(httpPort) HTTPS_PROXY=http://127.0.0.1:\(httpPort)"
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
                let connectLabel: String = {
                    switch profile.proxyMode {
                    case .fullVPN: return "Connect VPN"
                    case .systemProxy: return "Connect SysProxy"
                    case .localOnly: return "Connect Proxy"
                    }
                }()
                Button(connectLabel) {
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
    @State private var customBypassText: String
    @State private var customProxyText: String
    @State private var discoveredKeys: [String] = []

    init(store: ProfileStore, profile: VPNProfile) {
        self.store = store
        self._profile = State(initialValue: profile)
        self._password = State(initialValue: store.password(for: profile))
        self._passphrase = State(initialValue: store.passphrase(for: profile))
        self._customBypassText = State(initialValue: profile.customBypassCIDRs.joined(separator: ", "))
        self._customProxyText = State(initialValue: profile.customProxyCIDRs.joined(separator: ", "))
    }

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section("Server") {
                    TextField("Name", text: $profile.name)
                    TextField("Hostname / IP", text: $profile.hostname)
                    TextField("Port", value: $profile.port, format: .number)
                    TextField("Username", text: $profile.username)
                    TextField("ProxyJump (-J, optional)", text: $profile.proxyJump)
                }

                Section("Authentication") {
                    Picker("Method", selection: $profile.authMode) {
                        ForEach(AuthMode.allCases) { mode in
                            Text(mode.rawValue).tag(mode)
                        }
                    }
                    if profile.authMode == .sshKey {
                        Picker("Private Key", selection: $profile.privateKeyPath) {
                            Text("Auto-detect / SSH Agent").tag("")
                            ForEach(discoveredKeys, id: \.self) { path in
                                Text(URL(fileURLWithPath: path).lastPathComponent).tag(path)
                            }
                        }
                        HStack {
                            TextField("Custom key path (supports _sk FIDO)", text: $profile.privateKeyPath)
                            Button("Browse…") {
                                pickKeyFile()
                            }
                        }
                        HStack {
                            TextField("IdentityAgent socket (optional)", text: $profile.identityAgent)
                            if FileManager.default.fileExists(atPath: SshKeyDiscovery.onePasswordAgentSocketPath) {
                                Button("1Password") {
                                    profile.identityAgent = SshKeyDiscovery.onePasswordAgentSocketPath
                                }
                            }
                        }
                        SecureField("Key Passphrase (optional)", text: $passphrase)
                    } else {
                        SecureField("Password", text: $password)
                    }
                }

                Section("VPN & Proxy") {
                    Picker("Mode", selection: $profile.proxyMode) {
                        ForEach(ProxyMode.allCases) { mode in
                            Text(mode.rawValue).tag(mode)
                        }
                    }
                    TextField("Local SOCKS5 Port", value: $profile.socksPort, format: .number)
                    TextField("Local HTTP Proxy Port (+ PAC)", value: $profile.httpProxyPort, format: .number)
                    Stepper("SSH Tunnel Workers: \(profile.sshPoolSize)", value: $profile.sshPoolSize, in: 1...4)
                    Toggle("Auto-reconnect SSH on network drop", isOn: $profile.autoReconnect)
                    Toggle("Kill switch while reconnecting", isOn: $profile.killSwitch)
                        .disabled(!profile.autoReconnect)
                }

                Section("Split Tunneling (CIDR)") {
                    Toggle("Bypass LAN & Private IPs (RFC1918 / Link-Local)", isOn: $profile.bypassLAN)
                    Toggle("Bypass Mainland China IPs (APNIC CN)", isOn: $profile.bypassChinaIPs)
                    TextField("Bypass CIDRs (comma/space separated)", text: $customBypassText)
                    TextField("Force-Proxy CIDRs via utun (optional)", text: $customProxyText)
                }
            }
            .formStyle(.grouped)

            Divider()
            HStack {
                Button("Cancel") { dismiss() }
                Spacer()
                Button("Save") {
                    profile.customBypassCIDRs = SplitTunnelCIDR.parseList(customBypassText)
                    profile.customProxyCIDRs = SplitTunnelCIDR.parseList(customProxyText)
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
        .frame(width: 510, height: 670)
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

struct SshConfigImportSheet: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var store: ProfileStore

    @State private var entries: [SshConfigHostEntry] = []
    @State private var selectedIds: Set<UUID> = []

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Import Hosts from ~/.ssh/config")
                .font(.headline)

            if entries.isEmpty {
                VStack(spacing: 8) {
                    Text("No importable host entries found")
                        .font(.subheadline.bold())
                    Text("Expected non-wildcard `Host` blocks in ~/.ssh/config.")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
                .frame(maxWidth: .infinity, minHeight: 180)
            } else {
                List(entries) { entry in
                    HStack {
                        Toggle("", isOn: Binding(
                            get: { selectedIds.contains(entry.id) },
                            set: { checked in
                                if checked { selectedIds.insert(entry.id) }
                                else { selectedIds.remove(entry.id) }
                            }
                        ))
                        .labelsHidden()

                        VStack(alignment: .leading, spacing: 2) {
                            Text(entry.alias)
                                .fontWeight(.medium)
                            let jumpSuffix = entry.proxyJump.isEmpty ? "" : " · via \(entry.proxyJump)"
                            Text("\(entry.username)@\(entry.hostname):\(entry.port)\(jumpSuffix)")
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                        Spacer()
                    }
                }
                .frame(minHeight: 220)
            }

            HStack {
                Button("Cancel", role: .cancel) { dismiss() }
                Spacer()
                Button("Import Selected (\(selectedIds.count))") {
                    for entry in entries where selectedIds.contains(entry.id) {
                        let profile = entry.toVPNProfile()
                        store.upsert(profile)
                        store.selectedProfileId = profile.id
                    }
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
                .disabled(selectedIds.isEmpty)
            }
        }
        .padding(20)
        .frame(width: 480, height: 360)
        .onAppear {
            entries = SshConfigParser.parseDefaultConfig()
        }
    }
}
