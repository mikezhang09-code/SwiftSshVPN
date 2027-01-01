import SwiftUI
import AppKit
import UniformTypeIdentifiers

enum DetailTab: String, CaseIterable, Identifiable {
    case logs = "Logs"
    case diagnostics = "Diagnostics"
    case browser = "Browser"
    case forwards = "Port Forwards (-L)"

    var id: String { rawValue }
}

enum LogCategory: String, CaseIterable, Identifiable {
    case all = "All"
    case errors = "Errors"
    case dns = "DNS"
    case ssh = "SSH"
    case helper = "Helper"

    var id: String { rawValue }
}

struct MainView: View {
    @Environment(\.openWindow) private var openWindow
    @ObservedObject var store: ProfileStore
    @ObservedObject var vpn: VPNManager
    /// Not observed: only used to point the Files window at the profile shown.
    let files: FileTransferModel

    @State private var editingProfile: VPNProfile?
    @State private var showingSshImport = false
    @State private var showingSettingsPopover = false
    @State private var showingBbrSheet = false
    @State private var showingBbrApplyConfirm = false
    @State private var logFilterText = ""
    @State private var logCategory: LogCategory = .all
    @State private var secretInput = ""
    @State private var detailTab: DetailTab = .logs
    @State private var logsCopied = false
    @State private var customWebsiteHost = ""
    /// Lives here, not in `PortForwardsView`, because that tab is only mounted while selected.
    @State private var portForwardDraft = PortForwardDraft()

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
                                    if profile.hasJumpHost {
                                        Text("via \(JumpHost.firstHop(of: profile).host)")
                                            .font(.caption2)
                                            .foregroundColor(.secondary)
                                    }
                                }
                                Spacer()
                                if !profile.vpnAllowed {
                                    Image(systemName: "terminal")
                                        .font(.caption)
                                        .foregroundColor(.secondary)
                                        .help(VPNProfile.sshOnlyLabel)
                                }
                                if vpn.state.isConnected && store.selectedProfileId == profile.id {
                                    Circle()
                                        .fill(Color.green)
                                        .frame(width: 8, height: 8)
                                }
                            }
                            .tag(profile.id)
                            .contextMenu {
                                Button("Edit") { editingProfile = profile }
                                    // The VPS in use is edited after disconnecting, like the pencil button.
                                    .disabled((vpn.state.isConnected || vpn.state.isBusy) && vpn.activeProfileID == profile.id)
                                Button("Delete", role: .destructive) { store.delete(profile) }
                            }
                        }
                    }
                }
                .listStyle(.sidebar)

                Divider()
                HStack {
                    Button {
                        editingProfile = VPNProfile.recommendedDefault()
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
                    Menu {
                        Button("Export All Profiles…") { exportProfiles(nil) }
                            .disabled(store.profiles.isEmpty)
                        if let current = store.selectedProfile {
                            Button("Export \(current.name)…") { exportProfiles([current]) }
                        }
                        Divider()
                        Button("Import Profiles…") { importProfiles() }
                    } label: {
                        Image(systemName: "arrow.up.arrow.down.square")
                    }
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .help("Export or import profiles")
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
                    // Only keep SocksBrowserView mounted off-tab so its WKWebView session survives tab switches;
                    // stateless tabs render conditionally to avoid redundant hidden AppKit layout passes.
                    if detailTab == .logs {
                        logPanel
                    } else if detailTab == .diagnostics {
                        diagnosticsPanel
                    } else if detailTab == .forwards {
                        PortForwardsView(store: store, vpn: vpn, draft: $portForwardDraft)
                    }

                    SocksBrowserView(
                        vpn: vpn,
                        socksPort: store.selectedProfile?.socksPort ?? 1088
                    )
                    .opacity(detailTab == .browser ? 1 : 0)
                    .allowsHitTesting(detailTab == .browser)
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
        .sheet(isPresented: $showingBbrSheet) {
            VpsBbrSheet(store: store, vpn: vpn, showingApplyConfirm: $showingBbrApplyConfirm)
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
                HStack(spacing: 12) {
                    Text("Connections: \(vpn.activeConnections)")
                    Text("TX: \(formatBytes(vpn.bytesSent))")
                    Text("RX: \(formatBytes(vpn.bytesReceived))")
                    if vpn.state.isConnected {
                        Text("↑\(formatRate(vpn.currentTxRateBps)) ↓\(formatRate(vpn.currentRxRateBps))")
                            .foregroundColor(.primary)
                    }
                    if let httpPort = vpn.activeHttpPort {
                        Text("HTTP: :\(String(httpPort))")
                    }
                    if vpn.systemProxyActive {
                        Text("SysProxy ON")
                            .foregroundColor(.green)
                    }
                    if vpn.state.isConnected,
                       let configured = store.selectedProfile?.sshPoolSize,
                       configured > 0,
                       !vpn.runtimeMetrics.workers.isEmpty {
                        let readyCount = vpn.runtimeMetrics.workers.filter { $0.lifecycle == "ready" }.count
                        Text("Pool: \(readyCount)/\(configured)")
                            .foregroundColor(readyCount < configured ? .orange : .green)
                    }
                }
                .font(.caption)
                .foregroundColor(.secondary)
            }
            Spacer()

            if vpn.state.isConnected && vpn.throughputSamples.count >= 2 {
                ThroughputSparklineView(samples: vpn.throughputSamples)
                    .frame(width: 96, height: 30)
            }

            VStack(alignment: .trailing, spacing: 4) {
                HStack(spacing: 8) {
                    Circle()
                        .fill(vpn.helperStatus.isReady ? Color.green : Color.orange)
                        .frame(width: 7, height: 7)
                    Text(vpn.helperStatus.isReady ? "Helper Ready" : "Helper Not Ready")
                        .font(.caption)
                        .foregroundColor(.secondary)

                    Button {
                        showingBbrSheet = true
                    } label: {
                        Image(systemName: "speedometer")
                    }
                    .buttonStyle(.plain)
                    .help("VPS TCP BBR Check / Tuning")
                    .disabled(store.selectedProfile == nil)

                    Button {
                        showingSettingsPopover.toggle()
                    } label: {
                        Image(systemName: "gearshape")
                    }
                    .buttonStyle(.plain)
                    .help("App Preferences")
                    .popover(isPresented: $showingSettingsPopover, arrowEdge: .bottom) {
                        AppPreferencesPopover(store: store)
                    }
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

            if !profile.vpnAllowed {
                Text(VPNProfile.sshOnlyLabel)
                    .font(.subheadline)
                    .foregroundColor(.secondary)
            } else {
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
            }

            Button {
                openWindow(id: "ssh-terminal")
                NSApp.activate(ignoringOtherApps: true)
            } label: {
                Label("SSH Terminal", systemImage: "terminal")
            }

            Button {
                files.choose(profile)
                openWindow(id: "ssh-files")
                NSApp.activate(ignoringOtherApps: true)
            } label: {
                Label("Files", systemImage: "folder")
            }
            .help("Copy files between this Mac and the VPS")

            if !profile.vpnAllowed, vpn.activeProfileID != profile.id {
                // SSH and files only: never connected as a VPN. A VPN on another VPS stays as it is.
                if vpn.state.isConnected, let activeName = vpn.activeProfileName {
                    Text("VPN on \(activeName)")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            } else if vpn.state.isConnected, let activeName = vpn.activeProfileName, vpn.activeProfileID != profile.id {
                // Another VPS is connected. A Full VPN keeps its tunnel up while it moves here,
                // so traffic stays blocked instead of leaving outside the VPN (Sprint 18).
                Text("Connected to \(activeName)")
                    .font(.caption)
                    .foregroundColor(.secondary)
                Button("Switch to \(profile.name)") {
                    vpn.connectOrSwitch(to: profile)
                }
                .buttonStyle(.borderedProminent)
                Button("Disconnect") {
                    vpn.disconnect()
                }
            } else if vpn.state.isConnected {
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
                editingProfile = VPNProfile.recommendedDefault()
            }
            .buttonStyle(.borderedProminent)
        }
        .frame(maxWidth: .infinity)
        .padding(24)
        .background(Color(NSColor.controlBackgroundColor))
        .cornerRadius(10)
    }

    private var filteredLogs: [(Int, String)] {
        vpn.logs.enumerated().compactMap { idx, line in
            switch logCategory {
            case .all: break
            case .errors:
                let lower = line.lowercased()
                guard lower.contains("fail") || lower.contains("error") || lower.contains("warn") || lower.contains("timed out") else { return nil }
            case .dns:
                guard line.localizedCaseInsensitiveContains("[DNS]") || line.localizedCaseInsensitiveContains("MagicDNS") else { return nil }
            case .ssh:
                guard line.localizedCaseInsensitiveContains("[ssh]") || line.localizedCaseInsensitiveContains("SSH") else { return nil }
            case .helper:
                guard line.localizedCaseInsensitiveContains("[helper]") || line.localizedCaseInsensitiveContains("[VPN]") else { return nil }
            }
            let q = logFilterText.trimmingCharacters(in: .whitespacesAndNewlines)
            if !q.isEmpty && !line.localizedCaseInsensitiveContains(q) {
                return nil
            }
            return (idx, line)
        }
    }

    /// Copies the visible log lines. Per-line selection cannot span lines in SwiftUI, so this
    /// is the way to get several lines out at once.
    private func copyShownLogs() {
        let text = filteredLogs.map(\.1).joined(separator: "\n")
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        logsCopied = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
            logsCopied = false
        }
    }

    private var logPanel: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text("Logs")
                    .font(.caption.bold())
                    .foregroundColor(.secondary)
                Picker("", selection: $logCategory) {
                    ForEach(LogCategory.allCases) { cat in
                        Text(cat.rawValue).tag(cat)
                    }
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .frame(maxWidth: 260)

                TextField("Filter logs…", text: $logFilterText)
                    .textFieldStyle(.roundedBorder)
                    .font(.caption)
                    .frame(maxWidth: 180)

                Spacer()
                Button(logsCopied ? "Copied" : "Copy") {
                    copyShownLogs()
                }
                .buttonStyle(.plain)
                .font(.caption)
                .disabled(filteredLogs.isEmpty)
                .help("Copy the log lines currently shown (respects the category and filter)")

                Button("Export…") {
                    exportLogs()
                }
                .buttonStyle(.plain)
                .font(.caption)
                .disabled(vpn.logs.isEmpty)

                Button("Clear") {
                    vpn.clearLogs()
                }
                .buttonStyle(.plain)
                .font(.caption)
            }
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        ForEach(filteredLogs, id: \.0) { idx, line in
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
                .onChange(of: vpn.logs.count) { _ in
                    if let last = filteredLogs.last?.0 {
                        proxy.scrollTo(last, anchor: .bottom)
                    }
                }
            }
        }
    }

    /// Same measurement over whichever route is active, so a VPN run and a Tailscale exit-node
    /// run (VPN disconnected) can be compared row by row.
    private var benchmarkSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text("Throughput Benchmark")
                    .font(.caption.bold())
                    .foregroundColor(.secondary)
                if vpn.isRunningBenchmark {
                    Text(vpn.benchmarkProgress)
                        .font(.caption2)
                        .foregroundColor(.secondary)
                }
                Spacer()
                Button("Copy Results") {
                    let text = vpn.benchmarkHistory.map { item in
                        "\(item.finishedAt.formatted(date: .omitted, time: .standard)) \(item.summary)"
                    }.joined(separator: "\n")
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(text, forType: .string)
                }
                .font(.caption)
                .disabled(vpn.benchmarkHistory.isEmpty)
                Button(vpn.isRunningBenchmark ? "Running…" : "Run Benchmark") {
                    vpn.runThroughputBenchmark()
                }
                .font(.caption)
                .disabled(vpn.isRunningBenchmark)
            }
            Text("Runs \(vpn.diagnosticsRouteDescription). Measures egress IP, then \(VPNManager.benchmarkRounds) rounds of latency, a 10 MB download and a 2 MB upload against speed.cloudflare.com (median shown, range in brackets). Through the VPN it also compares the network round trip to the VPS with the time to open a tunnel stream, to show whether the tunnel adds delay. Disconnect the VPN to measure another route.")
                .font(.caption2)
                .foregroundColor(.secondary)
            ForEach(vpn.benchmarkHistory) { item in
                HStack(spacing: 8) {
                    Text(item.finishedAt.formatted(date: .omitted, time: .shortened))
                        .font(.system(.caption2, design: .monospaced))
                        .foregroundColor(.secondary)
                    Text(item.path)
                        .font(.caption)
                        .lineLimit(1)
                    Spacer()
                    Text(benchmarkMetrics(item))
                        .font(.system(.caption2, design: .monospaced))
                        .foregroundColor(item.error == nil ? .primary : .red)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .textSelection(.enabled)
                }
                .help(item.summary)
                .padding(.horizontal, 6)
                .padding(.vertical, 4)
                .background(Color(NSColor.controlBackgroundColor).opacity(0.6))
                .cornerRadius(5)
            }
        }
        .padding(8)
        .background(Color(NSColor.textBackgroundColor))
        .cornerRadius(8)
    }

    private func benchmarkMetrics(_ item: ThroughputBenchmarkResult) -> String {
        if let error = item.error { return error }
        func mbps(_ v: Double?) -> String { v.map { String(format: "%.1f", $0) } ?? "–" }
        var latency = item.latencyMs.map { "\($0)ms" } ?? "–"
        let breakdown = [
            item.tunnelOpenMs.map { "open \($0)ms" },
            item.vpsRoundTripMs.map { "VPS \($0)ms" }
        ].compactMap { $0 }
        if !breakdown.isEmpty { latency += " (\(breakdown.joined(separator: ", ")))" }
        let egress = item.egressIP.map { ip in item.colo.map { "\(ip) \($0)" } ?? ip } ?? "–"
        return "↓\(mbps(item.downloadMbps)) ↑\(mbps(item.uploadMbps)) Mbps · \(latency) · \(egress)"
    }

    private var diagnosticsPanel: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                let m = vpn.runtimeMetrics
                HStack {
                    Text("Runtime Metrics & Worker Health")
                        .font(.subheadline.bold())
                    Spacer()
                    Button("Export Support Bundle…") {
                        exportSupportBundle()
                    }
                    .font(.caption)
                }

                LazyVGrid(columns: [GridItem(.adaptive(minimum: 135), spacing: 8)], alignment: .leading, spacing: 8) {
                    metricTile("Reconnects / Recoveries", "\(m.reconnectAttempts) / \(m.successfulRecoveries)")
                    metricTile("DNS Queries / Hits", "\(m.dnsQueries) / \(m.dnsCacheHits)")
                    metricTile("DNS Timeouts / Retries", "\(m.dnsTimeouts) / \(m.dnsRetries)")
                    metricTile("Pool Retries / Quarantines", "\(m.crossWorkerRetries) / \(m.workerQuarantines)")
                    metricTile("Stale Callbacks Ignored", "\(m.staleCallbacksIgnored)")
                    metricTile("UDP TX / RX", "\(formatBytes(m.udpBytesSent)) / \(formatBytes(m.udpBytesReceived))")
                }

                if !m.workers.isEmpty {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("SSH Pool Workers")
                            .font(.caption.bold())
                            .foregroundColor(.secondary)
                        ForEach(m.workers) { w in
                            HStack(spacing: 10) {
                                Circle()
                                    .fill(w.quarantined ? Color.orange : (w.lifecycle == "ready" ? Color.green : Color.red))
                                    .frame(width: 7, height: 7)
                                Text(":\(String(w.port))\(w.isPrimary ? " (primary)" : "")")
                                    .font(.system(.caption, design: .monospaced))
                                Text("flows=\(w.activeFlows)")
                                    .font(.caption)
                                Text("dials=\(w.dials) fail=\(w.failures)")
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                                Spacer()
                                if w.quarantined {
                                    Text("Quarantined")
                                        .font(.caption2)
                                        .foregroundColor(.orange)
                                }
                            }
                        }
                    }
                    .padding(8)
                    .background(Color(NSColor.textBackgroundColor))
                    .cornerRadius(8)
                }

                if !m.dnsResolvers.isEmpty {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("DNS Resolvers")
                            .font(.caption.bold())
                            .foregroundColor(.secondary)
                        ForEach(m.dnsResolvers) { r in
                            HStack(spacing: 10) {
                                Text(r.server)
                                    .font(.system(.caption, design: .monospaced))
                                Text("queries=\(r.queries) fail=\(r.failures)")
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                                Spacer()
                                Text(String(format: "%.1f ms", r.ewmaLatencyMs))
                                    .font(.system(.caption, design: .monospaced))
                            }
                        }
                    }
                    .padding(8)
                    .background(Color(NSColor.textBackgroundColor))
                    .cornerRadius(8)
                }

                benchmarkSection

                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 8) {
                        Text("Website Connectivity")
                            .font(.caption.bold())
                            .foregroundColor(.secondary)
                        if !vpn.websiteCheckResults.isEmpty {
                            let okCount = vpn.websiteCheckResults.filter { $0.status == .reachable }.count
                            let latencies = vpn.websiteCheckResults.compactMap(\.latencyMs)
                            let avgMs = latencies.isEmpty ? 0 : (latencies.reduce(0, +) / latencies.count)
                            Text("\(okCount)/\(vpn.websiteCheckResults.count) reachable · avg \(avgMs)ms · \(vpn.websiteCheckPath)")
                                .font(.caption2)
                                .foregroundColor(.secondary)
                        }
                        Spacer()
                        TextField("Custom domain (e.g. x.com)", text: $customWebsiteHost)
                            .textFieldStyle(.roundedBorder)
                            .font(.caption)
                            .frame(width: 170)
                        Button("Copy Results") {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(
                                WebsiteCheckRun.copyText(vpn.websiteCheckHistory) {
                                    $0.formatted(date: .omitted, time: .standard)
                                },
                                forType: .string
                            )
                        }
                        .font(.caption)
                        .disabled(vpn.websiteCheckHistory.isEmpty)
                        .help("Copies every kept run (up to \(VPNManager.websiteCheckHistoryLimit), newest first), so VPN and direct or exit-node runs can be compared")
                        Button(vpn.isTestingWebsites ? "Testing…" : "Test Websites") {
                            vpn.runWebsiteConnectivityTests(customDomain: customWebsiteHost)
                        }
                        .font(.caption)
                        .disabled(vpn.isTestingWebsites)
                    }

                    if vpn.websiteCheckResults.isEmpty {
                        Text("Runs \(vpn.diagnosticsRouteDescription). Tests HTTPS reachability & latency for google.com, apple.com, claude.ai, chatgpt.com, microsoft.com, github.com, cloudflare.com, youtube.com, wikipedia.org, and amazon.com.")
                            .font(.caption2)
                            .foregroundColor(.secondary)
                    } else {
                        LazyVGrid(columns: [GridItem(.flexible(), spacing: 8), GridItem(.flexible(), spacing: 8)], alignment: .leading, spacing: 6) {
                            ForEach(vpn.websiteCheckResults) { item in
                                HStack(spacing: 6) {
                                    Image(systemName: item.status == .reachable
                                        ? "checkmark.circle.fill"
                                        : (item.status == .pending ? "hourglass" : "exclamationmark.triangle.fill"))
                                        .font(.caption)
                                        .foregroundColor(item.status == .reachable
                                            ? .green
                                            : (item.status == .pending ? .orange : .red))
                                    Text(item.host)
                                        .font(.system(.caption, design: .monospaced))
                                        .lineLimit(1)
                                    Spacer()
                                    Text(item.detail)
                                        .font(.system(.caption2, design: .monospaced))
                                        .foregroundColor(item.status == .failed ? .red : .secondary)
                                        .lineLimit(1)
                                        .truncationMode(.tail)
                                        .textSelection(.enabled)
                                }
                                .help("\(item.host): \(item.detail)")
                                .padding(.horizontal, 6)
                                .padding(.vertical, 4)
                                .background(Color(NSColor.controlBackgroundColor).opacity(0.6))
                                .cornerRadius(5)
                            }
                        }
                    }
                }
                .padding(8)
                .background(Color(NSColor.textBackgroundColor))
                .cornerRadius(8)

                if !vpn.diagnosticEvents.isEmpty {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Recent Connection Events")
                            .font(.caption.bold())
                            .foregroundColor(.secondary)
                        ForEach(vpn.diagnosticEvents.suffix(25).reversed()) { ev in
                            Text("[\(ev.category.rawValue)] \(ev.eventName): \(ev.reasonCode)\(ev.detail.isEmpty ? "" : " — \(ev.detail)")")
                                .font(.system(.caption2, design: .monospaced))
                                .textSelection(.enabled)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(8)
                    .background(Color(NSColor.textBackgroundColor))
                    .cornerRadius(8)
                }
            }
            .padding(8)
        }
        .background(Color(NSColor.controlBackgroundColor))
        .cornerRadius(8)
    }

    private func metricTile(_ title: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .font(.caption2)
                .foregroundColor(.secondary)
            Text(value)
                .font(.system(.caption, design: .monospaced).bold())
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(8)
        .background(Color(NSColor.textBackgroundColor))
        .cornerRadius(6)
    }

    private func exportSupportBundle() {
        guard let data = try? vpn.exportSupportBundleData() else { return }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "SwiftSshVPN-support.json"
        panel.canCreateDirectories = true
        if panel.runModal() == .OK, let url = panel.url {
            try? data.write(to: url, options: .atomic)
        }
    }

    private func exportLogs() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "SwiftSshVPN.log"
        panel.canCreateDirectories = true
        if panel.runModal() == .OK, let url = panel.url {
            let text = vpn.logs.joined(separator: "\n") + "\n"
            try? text.write(to: url, atomically: true, encoding: .utf8)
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

    // MARK: - Profile export and import

    /// Writes `selection`, or every profile, to a file the user picks.
    private func exportProfiles(_ selection: [VPNProfile]?) {
        let panel = NSSavePanel()
        panel.title = "Export Profiles"
        panel.allowedContentTypes = [.json]
        let day = ISO8601DateFormatter.string(from: Date(), timeZone: .current, formatOptions: [.withFullDate])
        panel.nameFieldStringValue = selection?.count == 1
            ? "\(selection![0].name).swiftsshvpn.json" : "swiftsshvpn-profiles-\(day).json"
        let sshFolder = SshFolderButton.attach(to: panel)
        let answer = withExtendedLifetime(sshFolder) { panel.runModal() }
        guard answer == .OK, let url = panel.url else { return }
        do {
            try store.exportProfiles(selection).write(to: url, options: .atomic)
            vpn.appendLog("[Profiles] \(selection?.count ?? store.profiles.count) profile(s) exported to \(url.path)")
            showAlert("Profiles exported",
                      "\(selection?.count ?? store.profiles.count) profile(s) and their servers' host keys were written to \(url.lastPathComponent).\n\nPasswords, passphrases and private key files are not in it; keys are referred to by path.")
        } catch {
            showAlert("Export failed", error.localizedDescription)
        }
    }

    /// Reads export files, or every export in chosen folders, says what it would do, and
    /// applies it once confirmed.
    private func importProfiles() {
        let panel = NSOpenPanel()
        panel.title = "Import Profiles"
        panel.message = "Choose export files, or a folder to import every export in it."
        panel.prompt = "Import"
        // Any file: the contents decide, so an export without the .json ending works too.
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.showsHiddenFiles = true
        let sshFolder = SshFolderButton.attach(to: panel)
        let answer = withExtendedLifetime(sshFolder) { panel.runModal() }
        guard answer == .OK, !panel.urls.isEmpty else { return }
        let urls = panel.urls
        let source = urls.count == 1 ? urls[0].path : "\(urls.count) items"
        do {
            let skipPlan = try store.planImport(urls, policy: .skip)
            var policy = ProfileImportPolicy.skip
            if !skipPlan.skipped.isEmpty {
                let alert = NSAlert()
                alert.messageText = "Some profiles are already here"
                alert.informativeText = "Already here: \(skipPlan.skipped.joined(separator: ", ")).\n\nReplace keeps each one's saved password. Keep Both adds the imported ones with a number after the name."
                alert.addButton(withTitle: "Skip Them")
                alert.addButton(withTitle: "Replace")
                alert.addButton(withTitle: "Keep Both")
                alert.addButton(withTitle: "Cancel")
                switch alert.runModal() {
                case .alertFirstButtonReturn: policy = .skip
                case .alertSecondButtonReturn: policy = .replace
                case .alertThirdButtonReturn: policy = .keepBoth
                default: return
                }
            }
            let plan = try store.planImport(urls, policy: policy)
            if let activeId = vpn.activeProfileID, vpn.state.isConnected || vpn.state.isBusy,
               let active = store.profiles.first(where: { $0.id == activeId }),
               plan.replaced.contains(where: { $0.compare(active.name, options: .caseInsensitive) == .orderedSame }) {
                showAlert("Disconnect first", "\(active.name) is in use. Disconnect before replacing it, or choose Skip Them.")
                return
            }
            try store.applyImport(plan)
            vpn.appendLog("[Profiles] imported \(source): \(plan.summary)")
            var text = plan.summary.prefix(1).uppercased() + plan.summary.dropFirst() + "."
            if !plan.passedOver.isEmpty {
                text += "\n\nNot profile exports, passed over: " + plan.passedOver.joined(separator: ", ")
            }
            if !plan.warnings.isEmpty { text += "\n\nTo check:\n" + plan.warnings.map { "• \($0)" }.joined(separator: "\n") }
            showAlert("Profiles imported", text)
        } catch {
            showAlert("Import failed", error.localizedDescription)
        }
    }

    private func showAlert(_ title: String, _ text: String) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = text
        alert.runModal()
    }

    private func formatBytes(_ bytes: UInt64) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .binary)
    }

    private func formatRate(_ bps: Double) -> String {
        if bps < 1024 { return "\(Int(bps))B/s" }
        if bps < 1024 * 1024 { return String(format: "%.0fKB/s", bps / 1024) }
        return String(format: "%.1fMB/s", bps / (1024 * 1024))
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
    @State private var dnsServersText: String
    @State private var jumpPortText: String
    @State private var discoveredKeys: [String] = []

    init(store: ProfileStore, profile: VPNProfile) {
        self.store = store
        self._profile = State(initialValue: profile)
        self._password = State(initialValue: store.password(for: profile))
        self._passphrase = State(initialValue: store.passphrase(for: profile))
        self._customBypassText = State(initialValue: profile.customBypassCIDRs.joined(separator: ", "))
        self._customProxyText = State(initialValue: profile.customProxyCIDRs.joined(separator: ", "))
        self._dnsServersText = State(initialValue: profile.dnsServers.joined(separator: ", "))
        self._jumpPortText = State(initialValue: profile.jumpPort > 0 ? String(profile.jumpPort) : "")
    }

    /// Saved profiles that can serve as this one's jump host: not itself, and without their own.
    private var jumpCandidates: [VPNProfile] {
        store.profiles.filter { $0.id != profile.id && !$0.hasJumpHost && !$0.hostname.isEmpty }
    }

    /// The profile as it would be saved, for checking the jump host fields.
    private var profileWithJumpPort: VPNProfile {
        var copy = profile
        let text = jumpPortText.trimmingCharacters(in: .whitespaces)
        copy.jumpPort = text.isEmpty ? 0 : (Int(text) ?? -1)
        return copy
    }

    private var jumpProblem: String? {
        if Int(jumpPortText.trimmingCharacters(in: .whitespaces)) == nil, !jumpPortText.trimmingCharacters(in: .whitespaces).isEmpty {
            return "The jump port must be a number."
        }
        return JumpHost.validationError(profileWithJumpPort)
    }

    private func copyJump(from source: VPNProfile) {
        profile.jumpHost = source.hostname
        jumpPortText = source.port == 22 ? "" : String(source.port)
        profile.jumpUser = source.username == profile.username ? "" : source.username
        let key = source.authMode == .sshKey ? source.privateKeyPath : ""
        profile.jumpKeyPath = key == profile.privateKeyPath ? "" : key
        profile.proxyJump = ""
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

                Section("Jump host (optional)") {
                    HStack {
                        TextField("Jump host (name or address)", text: $profile.jumpHost)
                        Menu("Copy from") {
                            ForEach(jumpCandidates) { candidate in
                                Button("\(candidate.name) (\(candidate.username)@\(candidate.hostname))") { copyJump(from: candidate) }
                            }
                        }
                        .disabled(jumpCandidates.isEmpty)
                        .fixedSize()
                    }
                    if !profile.jumpHost.trimmingCharacters(in: .whitespaces).isEmpty {
                        TextField("Jump port (22)", text: $jumpPortText)
                        TextField("Jump user (same as the VPS)", text: $profile.jumpUser)
                        TextField("Jump key (same as the VPS)", text: $profile.jumpKeyPath)
                        Text("The VPS is reached through this host. Full VPN and the kill switch keep the jump host reachable, and its key is checked like the VPS's. It needs AllowTcpForwarding for this user.")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                    DisclosureGroup("Advanced: ProxyJump text (-J)") {
                        TextField("e.g. user@bastion or host1,host2", text: $profile.proxyJump)
                        Text("Passed to ssh as -J. The hops use your ~/.ssh/config for their keys and host keys, not this app's settings. Use the fields above unless you need a chain.")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                    if let jumpProblem {
                        Text(jumpProblem)
                            .font(.caption)
                            .foregroundColor(.red)
                    }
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

                Section("Use") {
                    Toggle("Use as VPN", isOn: $profile.vpnAllowed)
                    Text(profile.vpnAllowed
                         ? "This VPS can carry your Mac's traffic as a VPN or proxy, and failover may move to it."
                         : "SSH terminal and file transfer only. This VPS is never connected as a VPN or proxy, and failover skips it.")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }

                Group {
                Section("Recommended Presets") {
                    HStack(spacing: 6) {
                        ForEach(VPNProfilePreset.allCases) { preset in
                            let selected = profile.matchingPreset == preset
                            Button(preset.shortLabel) {
                                profile.apply(preset: preset)
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(selected ? .accentColor : Color(NSColor.controlColor))
                            .foregroundColor(selected ? .white : .primary)
                            .controlSize(.small)
                        }
                    }
                    Text(profile.matchingPreset?.summary ?? "Custom toggle setup. Choose a preset above for balanced speed, China split-tunneling, or strict PF leak protection.")
                        .font(.caption)
                        .foregroundColor(.secondary)

                    let warnings = profile.vpnAllowed ? profile.configurationWarnings() : []
                    if !warnings.isEmpty {
                        VStack(alignment: .leading, spacing: 4) {
                            ForEach(warnings, id: \.self) { warning in
                                Label(warning, systemImage: "exclamationmark.triangle.fill")
                                    .font(.caption2)
                                    .foregroundColor(.orange)
                            }
                        }
                        .padding(6)
                        .background(Color.orange.opacity(0.08))
                        .cornerRadius(6)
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
                    Toggle("Proxy Kill Switch (close & block proxy flows on reconnect)", isOn: $profile.killSwitch)
                        .disabled(!profile.autoReconnect)
                    Toggle("System Kill Switch (PF firewall anchor during Full VPN reconnect)", isOn: $profile.systemKillSwitch)
                        .disabled(!profile.autoReconnect || profile.proxyMode != .fullVPN)
                    Toggle("Allow PAC DIRECT fallback when tunnel is down", isOn: $profile.allowPacDirectFallback)
                    Toggle("Full UDP Relay (TCP-backed via udpgw — compatibility mode)", isOn: $profile.enableUdpRelay)
                    if profile.enableUdpRelay {
                        TextField("Remote udpgw Port (127.0.0.1:<port>)", value: $profile.udpgwPort, format: .number)
                    }
                }

                Section("Split Tunneling & DNS") {
                    TextField("DNS Servers (IPv4/IPv6, comma/space separated)", text: $dnsServersText)
                    Toggle("Block IPv6 DNS (instant empty AAAA response)", isOn: $profile.blockIPv6Dns)
                    Toggle("Bypass LAN & Private IPs (RFC1918 / Link-Local)", isOn: $profile.bypassLAN)
                    Toggle("Bypass Mainland China IPs (APNIC CN)", isOn: $profile.bypassChinaIPs)
                    TextField("Bypass CIDRs (comma/space separated)", text: $customBypassText)
                    TextField("Force-Proxy CIDRs via utun (optional)", text: $customProxyText)
                }
                }
                .disabled(!profile.vpnAllowed)

                Section("Recovery & Advanced Tuning") {
                    Stepper("Max Reconnect Delay: \(profile.reconnectMaxDelaySeconds)s", value: $profile.reconnectMaxDelaySeconds, in: 4...60, step: 2)
                    Stepper("Failover After: \(profile.autoFailoverAfterAttempts) attempts", value: $profile.autoFailoverAfterAttempts, in: 1...20)
                    Stepper("SSH Keepalive Interval: \(profile.sshKeepaliveIntervalSeconds)s", value: $profile.sshKeepaliveIntervalSeconds, in: SshKeepaliveSettings.intervalRange)
                    Stepper("SSH Keepalive Misses Allowed: \(profile.sshKeepaliveCountMax)", value: $profile.sshKeepaliveCountMax, in: SshKeepaliveSettings.countMaxRange)
                    Text("A worker is dropped after about \(profile.sshKeepalive.deadlineSeconds)s without a server reply. Raise this on slow or lossy uplinks.")
                        .font(.caption)
                        .foregroundColor(.secondary)
                    DisclosureGroup("HEV utun Tuning (Experimental)") {
                        TextField("MTU (576–9000)", value: $profile.hevConfig.mtu, format: .number)
                        TextField("Task Stack Size (bytes)", value: $profile.hevConfig.taskStackSize, format: .number)
                        TextField("TCP Buffer Size (bytes)", value: $profile.hevConfig.tcpBufferSize, format: .number)
                        Stepper("Idle Connection Timeout: \(profile.idleTimeoutMinutes) min", value: $profile.idleTimeoutMinutes, in: VPNProfile.idleTimeoutMinutesRange)
                    }
                }
            }
            .formStyle(.grouped)

            Divider()
            HStack {
                Button("Cancel") { dismiss() }
                Spacer()
                Button("Save") {
                    profile.name = profile.name.trimmingCharacters(in: .whitespacesAndNewlines)
                    profile.hostname = profile.hostname.trimmingCharacters(in: .whitespacesAndNewlines)
                    profile.username = profile.username.trimmingCharacters(in: .whitespacesAndNewlines)
                    profile.customBypassCIDRs = SplitTunnelCIDR.parseList(customBypassText)
                    profile.customProxyCIDRs = SplitTunnelCIDR.parseList(customProxyText)
                    let parsedDns = SplitTunnelCIDR.parseIPList(dnsServersText)
                    profile.dnsServers = parsedDns.isEmpty ? ["1.1.1.1", "8.8.8.8"] : parsedDns
                    profile.jumpHost = profile.jumpHost.trimmingCharacters(in: .whitespacesAndNewlines)
                    profile.jumpUser = profile.jumpUser.trimmingCharacters(in: .whitespacesAndNewlines)
                    profile.jumpKeyPath = profile.jumpKeyPath.trimmingCharacters(in: .whitespacesAndNewlines)
                    profile.proxyJump = profile.proxyJump.trimmingCharacters(in: .whitespacesAndNewlines)
                    profile.jumpPort = profile.jumpHost.isEmpty ? 0 : max(0, profileWithJumpPort.jumpPort)
                    if profile.jumpHost.isEmpty {
                        profile.jumpUser = ""
                        profile.jumpKeyPath = ""
                    }
                    store.upsert(profile)
                    store.setPassword(password, for: profile)
                    store.setPassphrase(passphrase, for: profile)
                    store.selectedProfileId = profile.id
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
                .disabled(profile.name.trimmingCharacters(in: .whitespaces).isEmpty || profile.hostname.trimmingCharacters(in: .whitespaces).isEmpty || profile.username.trimmingCharacters(in: .whitespaces).isEmpty || jumpProblem != nil)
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

/// The "Add Forward" fields of the Port Forwards tab. Kept by `MainView` so values typed but
/// not yet added survive switching tabs.
struct PortForwardDraft: Equatable {
    var localPort = 18080
    var remoteHost = "api.ipify.org"
    var remotePort = 80

    var trimmedHost: String {
        remoteHost.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var isValid: Bool {
        !trimmedHost.isEmpty && (1...65535).contains(localPort) && (1...65535).contains(remotePort)
    }

    func makeRule() -> PortForwardRule? {
        guard isValid else { return nil }
        return PortForwardRule(localPort: localPort, remoteHost: trimmedHost, remotePort: remotePort, enabled: true)
    }
}

struct PortForwardsView: View {
    @ObservedObject var store: ProfileStore
    @ObservedObject var vpn: VPNManager
    @Binding var draft: PortForwardDraft

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let profile = store.selectedProfile {
                HStack(spacing: 8) {
                    Text("Local -L:")
                        .font(.caption.bold())
                    TextField("Local Port", value: $draft.localPort, format: .number)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 80)
                    Text("→")
                    TextField("Remote Host", text: $draft.remoteHost)
                        .textFieldStyle(.roundedBorder)
                    Text(":")
                    TextField("Remote Port", value: $draft.remotePort, format: .number)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 75)
                    Button("Add Forward") {
                        guard let rule = draft.makeRule() else { return }
                        var updated = profile
                        updated.portForwards.append(rule)
                        store.upsert(updated)
                        if vpn.state.isConnected {
                            vpn.syncPortForwards(updated.portForwards)
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(!draft.isValid)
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
            Task.detached {
                let resolved = SshConfigParser.parseDefaultConfigResolved()
                await MainActor.run {
                    if !resolved.isEmpty {
                        entries = resolved
                    }
                }
            }
        }
    }
}

struct ThroughputSparklineView: View {
    let samples: [ThroughputSample]

    var body: some View {
        Canvas { ctx, size in
            let maxRate = max(
                1024.0,
                samples.map { max($0.txBytesPerSec, $0.rxBytesPerSec) }.max() ?? 1024.0
            )
            func drawSeries(_ values: [Double], color: Color) {
                guard values.count >= 2 else { return }
                var path = Path()
                let step = size.width / CGFloat(max(1, values.count - 1))
                for (i, v) in values.enumerated() {
                    let x = CGFloat(i) * step
                    let y = size.height - (CGFloat(v / maxRate) * (size.height - 4) + 2)
                    if i == 0 { path.move(to: CGPoint(x: x, y: y)) }
                    else { path.addLine(to: CGPoint(x: x, y: y)) }
                }
                ctx.stroke(path, with: .color(color), lineWidth: 1.5)
            }
            drawSeries(samples.map(\.txBytesPerSec), color: .cyan)
            drawSeries(samples.map(\.rxBytesPerSec), color: .green)
        }
        .padding(4)
        .background(Color(NSColor.textBackgroundColor))
        .cornerRadius(6)
    }
}

struct AppPreferencesPopover: View {
    @ObservedObject var store: ProfileStore
    @State private var launchError: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Preferences")
                .font(.headline)

            Toggle("Launch at Login", isOn: Binding(
                get: { store.launchAtLogin },
                set: { val in
                    if let err = store.setLaunchAtLogin(val) {
                        launchError = err.localizedDescription
                    } else {
                        launchError = nil
                    }
                }
            ))

            Toggle("Auto-connect on App Launch", isOn: $store.autoConnectOnLaunch)
            Toggle("Auto-failover to backup VPS (after 3 retries)", isOn: $store.autoFailover)
            Toggle("Allow command-line control", isOn: $store.allowCommandLineControl)
            Text("For swiftsshvpnctl in the app's Resources folder: status, connect, disconnect, support bundles and file transfers, from your macOS account only. It cannot change profiles or settings.")
                .font(.caption2)
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            if let launchError {
                Text(launchError)
                    .font(.caption2)
                    .foregroundColor(.red)
            }
        }
        .padding(14)
        .frame(width: 280)
    }
}

struct VpsBbrSheet: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var store: ProfileStore
    @ObservedObject var vpn: VPNManager
    @Binding var showingApplyConfirm: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("VPS TCP BBR Congestion Control")
                .font(.headline)

            Text("Because SwiftSshVPN terminates client TCP locally, the SSH connection between your Mac and VPS is the only TCP link exposed to WAN packet loss. Enabling fq + BBR on the Linux VPS significantly improves long-haul throughput.")
                .font(.caption)
                .foregroundColor(.secondary)

            if let status = vpn.bbrStatus {
                Text(status)
                    .font(.system(.caption, design: .monospaced))
                    .textSelection(.enabled)
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color(NSColor.textBackgroundColor))
                    .cornerRadius(6)
            }

            HStack {
                Button("Close") { dismiss() }
                Spacer()
                if let profile = store.selectedProfile {
                    Button(vpn.isCheckingBBR ? "Checking…" : "Check VPS") {
                        vpn.checkVpsBbr(for: profile)
                    }
                    .disabled(vpn.isCheckingBBR)

                    Button("Enable BBR on VPS…") {
                        showingApplyConfirm = true
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(vpn.isCheckingBBR)
                }
            }
        }
        .padding(20)
        .frame(width: 480)
        .confirmationDialog(
            "Apply fq + BBR sysctl settings on remote VPS?",
            isPresented: $showingApplyConfirm,
            titleVisibility: .visible
        ) {
            Button("Apply BBR Tuning", role: .destructive) {
                if let profile = store.selectedProfile {
                    vpn.enableVpsBbr(for: profile)
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Writes /etc/sysctl.d/99-swiftsshvpn-bbr.conf and runs sysctl -p on the selected VPS (requires root or passwordless sudo).")
        }
    }
}

/// Opens the profile export and import dialogs in ~/.ssh, next to the keys, with a button that
/// goes back there after browsing elsewhere (another disk, a shared or synced folder).
@MainActor
final class SshFolderButton: NSObject {
    static var sshFolder: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".ssh", isDirectory: true)
    }

    private weak var panel: NSSavePanel?

    private init(panel: NSSavePanel) {
        self.panel = panel
    }

    @objc private func goToSshFolder() {
        panel?.directoryURL = Self.sshFolder
    }

    /// Keep the result alive while the panel runs: the button's target is weak.
    static func attach(to panel: NSSavePanel) -> SshFolderButton {
        let helper = SshFolderButton(panel: panel)
        var isFolder: ObjCBool = false
        let exists = FileManager.default.fileExists(atPath: sshFolder.path, isDirectory: &isFolder) && isFolder.boolValue
        if exists { panel.directoryURL = sshFolder }

        let button = NSButton(title: "Go to ~/.ssh", target: helper, action: #selector(goToSshFolder))
        button.bezelStyle = .rounded
        button.isEnabled = exists
        button.toolTip = "Show your ~/.ssh folder"
        button.sizeToFit()
        let container = NSView(frame: NSRect(x: 0, y: 0, width: button.frame.width + 24, height: button.frame.height + 16))
        button.frame.origin = NSPoint(x: 12, y: 8)
        container.addSubview(button)
        panel.accessoryView = container
        (panel as? NSOpenPanel)?.isAccessoryViewDisclosed = true
        return helper
    }
}
