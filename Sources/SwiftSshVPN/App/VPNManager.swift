import Foundation
import SwiftUI

enum VPNState: Equatable {
    case disconnected
    case connecting(String)
    case connected(utunName: String?, remoteIP: String, socksPort: Int)
    case error(String)

    var isConnected: Bool {
        if case .connected = self { return true }
        return false
    }

    var isBusy: Bool {
        if case .connecting = self { return true }
        return false
    }

    var statusText: String {
        switch self {
        case .disconnected:
            return "Disconnected"
        case .connecting(let step):
            return step
        case .connected(let utunName, let remoteIP, let socksPort):
            if let utunName {
                return "VPN Active (\(utunName)) → \(remoteIP)"
            }
            return "SOCKS5 Active (127.0.0.1:\(socksPort)) → \(remoteIP)"
        case .error(let msg):
            return "Error: \(msg)"
        }
    }
}

struct HostKeyPrompt: Identifiable {
    let id = UUID()
    let hostname: String
    let port: Int
    let fingerprint: String
    let mismatch: Bool
    let continuation: CheckedContinuation<Bool, Never>
}

struct SecretPrompt: Identifiable {
    let id = UUID()
    let title: String
    let message: String
    let continuation: CheckedContinuation<String?, Never>
}

@MainActor
final class VPNManager: ObservableObject, VpnSessionDelegate {
    @Published var state: VPNState = .disconnected
    @Published var activeConnections: Int = 0
    @Published var bytesSent: UInt64 = 0
    @Published var bytesReceived: UInt64 = 0
    @Published var logs: [String] = []

    @Published var hostKeyPrompt: HostKeyPrompt?
    @Published var secretPrompt: SecretPrompt?
    @Published var activeForwardIds: Set<UUID> = []
    @Published var isTestingTunnel = false
    @Published var tunnelTestResult: String?

    let store: ProfileStore

    private var sshSession: SocketSession?
    private var openSshProcesses: [OpenSshTunnelProcess] = []
    private var openSshPool: OpenSshPortPool?
    private var tunnelTransport: TunnelTransport?
    private var socksServer: Socks5Server?
    private var portForwarders: [UUID: LocalPortForwarder] = [:]
    private var tunnelHelper: TunnelHelperClient?
    private var activeProfile: VPNProfile?
    private var connectionAttemptId = UUID()
    private let probeQueue = DispatchQueue(label: "com.swiftsshvpn.probe", qos: .userInitiated)
    private let openSshPoolSize = 1

    init(store: ProfileStore) {
        self.store = store
    }

    func connect(profile: VPNProfile) {
        guard !state.isBusy, !state.isConnected else { return }
        guard !profile.hostname.trimmingCharacters(in: .whitespaces).isEmpty else {
            state = .error("Hostname is empty")
            return
        }

        disconnectSync(nextState: .connecting("Connecting to \(profile.hostname)..."))
        let attemptId = UUID()
        connectionAttemptId = attemptId
        activeProfile = profile
        bytesSent = 0
        bytesReceived = 0
        activeConnections = 0
        appendLog("Starting \(profile.enableFullVPN ? "Full VPN" : "SOCKS5 Proxy") for \(profile.username)@\(profile.hostname):\(profile.port)")

        if let direct = directOpenSshCandidate(for: profile) {
            Task { @MainActor in
                await self.connectDirectOpenSsh(profile: profile, candidate: direct, attemptId: attemptId)
            }
        } else {
            startLibsshSetup(profile: profile)
        }
    }

    private struct DirectOpenSshCandidate {
        let keyPath: String?
        let secret: String?
    }

    private func directOpenSshCandidate(for profile: VPNProfile) -> DirectOpenSshCandidate? {
        guard FileManager.default.isExecutableFile(atPath: "/usr/bin/ssh") else { return nil }
        switch profile.authMode {
        case .password:
            let pw = store.password(for: profile)
            guard !pw.isEmpty else { return nil }
            return DirectOpenSshCandidate(keyPath: nil, secret: pw)
        case .sshKey:
            let passphrase = store.passphrase(for: profile)
            let keyPath: String
            if !profile.privateKeyPath.isEmpty {
                keyPath = profile.privateKeyPath
            } else if let first = SshKeyDiscovery.discoverPrivateKeys().first {
                keyPath = first
            } else {
                return nil
            }
            guard FileManager.default.fileExists(atPath: keyPath) else { return nil }
            if passphrase.isEmpty && SshKeyDiscovery.keyFileRequiresPassphrase(path: keyPath) {
                return nil
            }
            return DirectOpenSshCandidate(keyPath: keyPath, secret: passphrase.isEmpty ? nil : passphrase)
        }
    }

    private func connectDirectOpenSsh(profile: VPNProfile, candidate: DirectOpenSshCandidate, attemptId: UUID) async {
        let cleanHost = profile.hostname.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanUser = profile.username.trimmingCharacters(in: .whitespacesAndNewlines)

        state = .connecting("Starting OpenSSH tunnel pool...")
        let resolvedIP = await resolveRemoteIP(hostname: cleanHost)
        guard connectionAttemptId == attemptId else { return }
        let remoteIP = resolvedIP ?? cleanHost
        let isIPv4 = Self.isIPv4Address(remoteIP)

        do {
            let procs = try await launchOpenSshPool(
                hostname: cleanHost,
                port: profile.port,
                username: cleanUser,
                keyPath: candidate.keyPath,
                secret: candidate.secret,
                strictHostKeyChecking: true,
                forceIPv4: isIPv4,
                attemptId: attemptId
            )
            guard connectionAttemptId == attemptId else {
                procs.forEach { $0.stop() }
                return
            }
            let pool = OpenSshPortPool(ports: procs.map(\.socksPort))
            self.openSshProcesses = procs
            self.openSshPool = pool
            appendLog("[ssh] OpenSSH direct pool ready (\(procs.count) multiplexed connections)")
            let transport = TunnelTransport.openSsh(pool: pool) { [weak self] line in
                Task { @MainActor in self?.appendLog(line) }
            }
            await finishTunnelBringUp(transport: transport, profile: profile, remoteIP: remoteIP, attemptId: attemptId)
        } catch {
            guard connectionAttemptId == attemptId else { return }
            appendLog("[ssh] Direct OpenSSH deferred to CSSH verification/auth: \(error.localizedDescription)")
            startLibsshSetup(profile: profile)
        }
    }

    private func startLibsshSetup(profile: VPNProfile) {
        let config = SshTargetConfig(
            hostname: profile.hostname.trimmingCharacters(in: .whitespacesAndNewlines),
            port: profile.port,
            username: profile.username.trimmingCharacters(in: .whitespacesAndNewlines),
            authMode: profile.authMode,
            password: store.password(for: profile),
            privateKeyPath: profile.privateKeyPath,
            keyPassphrase: store.passphrase(for: profile)
        )
        sshSession = SocketSession(config: config, knownHostsPath: store.knownHostsPath, delegate: self)
    }

    private func resolveRemoteIP(hostname: String) async -> String? {
        if Self.isIPv4Address(hostname) || Self.isIPv6Address(hostname) {
            return hostname
        }
        return await withCheckedContinuation { cont in
            probeQueue.async {
                cont.resume(returning: SocketSession.resolveIPv4(hostname: hostname))
            }
        }
    }

    private static func isIPv4Address(_ value: String) -> Bool {
        var addr = in_addr()
        return inet_pton(AF_INET, value, &addr) == 1
    }

    private static func isIPv6Address(_ value: String) -> Bool {
        var addr = in6_addr()
        return inet_pton(AF_INET6, value, &addr) == 1
    }

    func disconnect() {
        appendLog("Disconnecting...")
        disconnectSync(nextState: .disconnected)
    }

    func disconnectSync(nextState: VPNState = .disconnected) {
        connectionAttemptId = UUID()
        tunnelHelper?.stop()
        tunnelHelper = nil

        socksServer?.stop()
        socksServer = nil

        for forwarder in portForwarders.values {
            forwarder.stop()
        }
        portForwarders.removeAll()
        activeForwardIds.removeAll()
        tunnelTestResult = nil
        isTestingTunnel = false

        for proc in openSshProcesses {
            proc.stop()
        }
        openSshProcesses.removeAll()
        openSshPool = nil
        tunnelTransport = nil

        if let sess = sshSession {
            sshSession = nil
            sess.shutdown()
        }

        activeConnections = 0
        activeProfile = nil
        state = nextState
    }

    func resolveHostKeyPrompt(accepted: Bool) {
        guard let prompt = hostKeyPrompt else { return }
        hostKeyPrompt = nil
        prompt.continuation.resume(returning: accepted)
    }

    func resolveSecretPrompt(value: String?) {
        guard let prompt = secretPrompt else { return }
        secretPrompt = nil
        prompt.continuation.resume(returning: value)
    }

    // MARK: - VpnSessionDelegate

    nonisolated func verifyHostKey(hostname: String, port: Int, fingerprint: String, mismatch: Bool) async -> Bool {
        await MainActor.run {
            NSApp.activate(ignoringOtherApps: true)
        }
        return await withCheckedContinuation { cont in
            Task { @MainActor in
                self.hostKeyPrompt = HostKeyPrompt(
                    hostname: hostname,
                    port: port,
                    fingerprint: fingerprint,
                    mismatch: mismatch,
                    continuation: cont
                )
            }
        }
    }

    nonisolated func promptSecret(title: String, message: String) async -> String? {
        await MainActor.run {
            NSApp.activate(ignoringOtherApps: true)
        }
        return await withCheckedContinuation { cont in
            Task { @MainActor in
                self.secretPrompt = SecretPrompt(title: title, message: message, continuation: cont)
            }
        }
    }

    nonisolated func sessionConnected(session: SocketSession, remoteIP: String) async {
        await MainActor.run {
            guard self.sshSession === session, let profile = self.activeProfile else { return }
            let attemptId = self.connectionAttemptId
            Task { @MainActor in
                await self.startProxyAndTunnel(session: session, profile: profile, remoteIP: remoteIP, attemptId: attemptId)
            }
        }
    }

    nonisolated func sessionDisconnected(session: SocketSession, reason: String) async {
        await MainActor.run {
            guard self.sshSession === session else { return }
            self.appendLog("SSH disconnected: \(reason)")
            self.disconnectSync(nextState: .error(reason))
        }
    }

    nonisolated func sessionLog(_ message: String) {
        Task { @MainActor in
            self.appendLog(message)
        }
    }

    // MARK: - Proxy + utun bring-up

    private func launchOpenSshPool(
        hostname: String,
        port: Int,
        username: String,
        keyPath: String?,
        secret: String?,
        strictHostKeyChecking: Bool,
        forceIPv4: Bool,
        attemptId: UUID
    ) async throws -> [OpenSshTunnelProcess] {
        let knownHosts = [store.knownHostsPath, SshKeyDiscovery.userKnownHostsPath]
        let poolCount = openSshPoolSize

        var started: [OpenSshTunnelProcess] = []
        var lastError: Error?

        await withTaskGroup(of: Result<OpenSshTunnelProcess, Error>.self) { group in
            for idx in 0..<poolCount {
                group.addTask { [weak self] in
                    do {
                        let proc = try OpenSshTunnelProcess()
                        proc.onLog = { [weak self] line in
                            if idx == 0 || line.localizedCaseInsensitiveContains("error") || line.localizedCaseInsensitiveContains("failed") {
                                Task { @MainActor in self?.appendLog(line) }
                            }
                        }
                        proc.onUnexpectedExit = { [weak self, weak proc] code in
                            Task { @MainActor in
                                guard let self, let proc, self.connectionAttemptId == attemptId, self.state.isConnected else { return }
                                self.openSshProcesses.removeAll { $0 === proc }
                                self.openSshPool?.remove(port: proc.socksPort)
                                let remaining = self.openSshPool?.count ?? 0
                                if remaining == 0 {
                                    self.appendLog("OpenSSH tunnel pool exited unexpectedly (code \(code))")
                                    self.disconnectSync(nextState: .error("OpenSSH exited (\(code))"))
                                } else {
                                    self.appendLog("[ssh] worker :\(proc.socksPort) exited (code \(code)); \(remaining) active")
                                }
                            }
                        }
                        try await proc.start(
                            hostname: hostname,
                            port: port,
                            username: username,
                            keyPath: keyPath,
                            secret: secret,
                            knownHostsFiles: knownHosts,
                            strictHostKeyChecking: strictHostKeyChecking,
                            forceIPv4: forceIPv4
                        )
                        return .success(proc)
                    } catch {
                        return .failure(error)
                    }
                }
            }

            for await result in group {
                switch result {
                case .success(let proc):
                    started.append(proc)
                case .failure(let error):
                    lastError = error
                }
            }
        }

        guard self.connectionAttemptId == attemptId else {
            started.forEach { $0.stop() }
            throw CancellationError()
        }

        guard !started.isEmpty else {
            throw lastError ?? NSError(domain: "VPNManager", code: -1, userInfo: [NSLocalizedDescriptionKey: "No OpenSSH tunnel worker started"])
        }
        return started
    }

    private func startProxyAndTunnel(session: SocketSession, profile: VPNProfile, remoteIP: String, attemptId: UUID) async {
        // Prefer /usr/bin/ssh -D pool for pipelined multi-channel direct-tcpip multiplexing;
        // keep CSSH as automatic fallback if OpenSSH cannot run (e.g. interactive challenge auth).
        var transport: TunnelTransport?
        let canLaunchOpenSsh = FileManager.default.isExecutableFile(atPath: "/usr/bin/ssh")
            && (session.authenticatedKeyPath != nil || !(session.authenticatedSecret ?? "").isEmpty)

        if canLaunchOpenSsh {
            state = .connecting("Starting OpenSSH tunnel pool...")
            do {
                let procs = try await launchOpenSshPool(
                    hostname: profile.hostname.trimmingCharacters(in: .whitespacesAndNewlines),
                    port: profile.port,
                    username: profile.username.trimmingCharacters(in: .whitespacesAndNewlines),
                    keyPath: session.authenticatedKeyPath,
                    secret: session.authenticatedSecret,
                    strictHostKeyChecking: false,
                    forceIPv4: Self.isIPv4Address(remoteIP),
                    attemptId: attemptId
                )
                guard self.connectionAttemptId == attemptId else {
                    procs.forEach { $0.stop() }
                    return
                }
                // Shut down the temporary CSSH setup session once OpenSSH -D pool is live.
                if self.sshSession === session {
                    self.sshSession = nil
                    session.shutdown()
                }
                let pool = OpenSshPortPool(ports: procs.map(\.socksPort))
                self.openSshProcesses = procs
                self.openSshPool = pool
                appendLog("[ssh] OpenSSH pool ready (\(procs.count) multiplexed connections)")
                transport = .openSsh(pool: pool) { [weak self] line in
                    Task { @MainActor in self?.appendLog(line) }
                }
            } catch {
                guard self.connectionAttemptId == attemptId else { return }
                for proc in self.openSshProcesses { proc.stop() }
                self.openSshProcesses.removeAll()
                self.openSshPool = nil
                appendLog("[ssh] OpenSSH fallback to CSSH: \(error.localizedDescription)")
            }
        }

        guard self.connectionAttemptId == attemptId else { return }
        let chosenTransport = transport ?? .libssh2(session)
        await finishTunnelBringUp(transport: chosenTransport, profile: profile, remoteIP: remoteIP, attemptId: attemptId)
    }

    private func finishTunnelBringUp(transport chosenTransport: TunnelTransport, profile: VPNProfile, remoteIP: String, attemptId: UUID) async {
        let port = UInt16(clamping: max(1024, min(65535, profile.socksPort)))
        self.tunnelTransport = chosenTransport

        let server = Socks5Server(port: port, transport: chosenTransport) { [weak self] conns, tx, rx in
            Task { @MainActor in
                guard let self else { return }
                self.activeConnections = conns
                self.bytesSent = tx
                self.bytesReceived = rx
            }
        }

        do {
            try server.start()
            self.socksServer = server
        } catch {
            appendLog("Failed to start SOCKS5 proxy: \(error.localizedDescription)")
            disconnectSync(nextState: .error(error.localizedDescription))
            return
        }

        syncPortForwards(profile.portForwards)

        if !profile.enableFullVPN {
            state = .connected(utunName: nil, remoteIP: remoteIP, socksPort: Int(port))
            return
        }

        state = .connecting("Starting macOS utun VPN (authorization required)...")
        let helper = TunnelHelperClient()
        helper.onLog = { [weak self] line in
            Task { @MainActor in
                self?.appendLog(line)
            }
        }
        helper.onUnexpectedStop = { [weak self] status in
            Task { @MainActor in
                guard let self, self.connectionAttemptId == attemptId, self.state.isConnected else { return }
                self.appendLog("Tunnel helper stopped unexpectedly: \(status)")
                self.disconnectSync(nextState: .error("Tunnel stopped (\(status))"))
            }
        }
        self.tunnelHelper = helper

        Task {
            do {
                let utunName = try await helper.start(socksPort: port, vpsIP: remoteIP)
                guard self.connectionAttemptId == attemptId else {
                    helper.stop()
                    return
                }
                self.appendLog("System-wide VPN active on \(utunName) (bypassing \(remoteIP))")
                self.state = .connected(utunName: utunName, remoteIP: remoteIP, socksPort: Int(port))
            } catch {
                guard self.connectionAttemptId == attemptId else { return }
                self.appendLog("Failed to start utun VPN: \(error.localizedDescription)")
                self.disconnectSync(nextState: .error(error.localizedDescription))
            }
        }
    }

    func syncPortForwards(_ rules: [PortForwardRule]) {
        guard let transport = tunnelTransport else {
            for fw in portForwarders.values { fw.stop() }
            portForwarders.removeAll()
            activeForwardIds.removeAll()
            return
        }

        let ruleMap = Dictionary(uniqueKeysWithValues: rules.filter(\.enabled).map { ($0.id, $0) })

        for (id, existing) in portForwarders {
            if let updated = ruleMap[id],
               updated.localPort == existing.rule.localPort,
               updated.remoteHost == existing.rule.remoteHost,
               updated.remotePort == existing.rule.remotePort {
                continue
            }
            existing.stop()
            portForwarders.removeValue(forKey: id)
            activeForwardIds.remove(id)
        }

        for rule in rules where rule.enabled && portForwarders[rule.id] == nil {
            let fw = LocalPortForwarder(rule: rule, transport: transport) { [weak self] tx, rx in
                Task { @MainActor in
                    self?.bytesSent += tx
                    self?.bytesReceived += rx
                }
            }
            do {
                try fw.start()
                portForwarders[rule.id] = fw
                activeForwardIds.insert(rule.id)
            } catch {
                appendLog("[PF -L :\(rule.localPort)] failed to start: \(error.localizedDescription)")
            }
        }
    }

    /// Tests end-to-end forwarding through the active local SOCKS5 proxy (`127.0.0.1:<socksPort>`)
    /// so `Verify Tunnel` validates the exact same multiplexed tunnel used by browsers & `utun`.
    func runTunnelSelfTest() {
        guard let server = socksServer, !isTestingTunnel else { return }
        let socksPort = server.port
        isTestingTunnel = true
        tunnelTestResult = "Testing SOCKS5 :\(socksPort) -> api.ipify.org:80..."
        appendLog("[Verify] Probing SOCKS5 127.0.0.1:\(socksPort) -> api.ipify.org:80")

        let start = Date()
        Task {
            let result = await performSocksHttpProbe(socksPort: socksPort)
            let elapsedMs = Int(Date().timeIntervalSince(start) * 1000)
            self.isTestingTunnel = false
            switch result {
            case .success(let body):
                let msg = "Tunnel OK (\(elapsedMs)ms) -> Egress IP: \(body)"
                self.tunnelTestResult = msg
                self.appendLog("[Verify] \(msg)")
            case .failure(let error):
                let msg = "Tunnel FAILED (\(elapsedMs)ms): \(error.localizedDescription)"
                self.tunnelTestResult = msg
                self.appendLog("[Verify] \(msg)")
            }
        }
    }

    private func performSocksHttpProbe(socksPort: UInt16) async -> Result<String, NSError> {
        do {
            let (conn, leftover) = try await Socks5Dialer.openStream(
                to: "api.ipify.org",
                port: 80,
                viaSocksPort: socksPort,
                queue: probeQueue,
                timeoutSeconds: 8.0
            )
            defer { conn.cancel() }

            final class RxState: @unchecked Sendable {
                let lock = NSLock()
                var data = Data()
                var done = false
            }

            let rxState = RxState()
            if !leftover.isEmpty {
                rxState.data.append(leftover)
            }

            return await withCheckedContinuation { cont in
                let finish: (Result<String, NSError>) -> Void = { res in
                    let shouldResume = rxState.lock.withLock { () -> Bool in
                        if rxState.done { return false }
                        rxState.done = true
                        return true
                    }
                    if shouldResume {
                        cont.resume(returning: res)
                    }
                }

                probeQueue.asyncAfter(deadline: .now() + 8.0) {
                    finish(.failure(NSError(domain: "Verify", code: -1, userInfo: [NSLocalizedDescriptionKey: "HTTP read timed out after 8s"])))
                }

                func receiveLoop() {
                    conn.receive(minimumIncompleteLength: 1, maximumLength: 8192) { data, _, isComplete, error in
                        if let data, !data.isEmpty {
                            rxState.lock.withLock { rxState.data.append(data) }
                        }
                        if isComplete || error != nil {
                            let raw = rxState.lock.withLock { rxState.data }
                            let text = String(data: raw, encoding: .utf8) ?? ""
                            let body = text.components(separatedBy: "\r\n\r\n").last?
                                .trimmingCharacters(in: .whitespacesAndNewlines) ?? text
                            if !body.isEmpty {
                                finish(.success(body))
                            } else {
                                finish(.failure(NSError(domain: "Verify", code: -2, userInfo: [NSLocalizedDescriptionKey: error?.localizedDescription ?? "Empty HTTP response"])))
                            }
                            return
                        }
                        receiveLoop()
                    }
                }

                let req = Data("GET / HTTP/1.1\r\nHost: api.ipify.org\r\nConnection: close\r\n\r\n".utf8)
                conn.send(content: req, completion: .contentProcessed { err in
                    if let err {
                        finish(.failure(err as NSError))
                        return
                    }
                    receiveLoop()
                })
            }
        } catch {
            return .failure(error as NSError)
        }
    }

    private static let logTimeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "HH:mm:ss"
        return formatter
    }()

    func appendLog(_ text: String) {
        let timestamp = Self.logTimeFormatter.string(from: Date())
        logs.append("[\(timestamp)] \(text)")
        if logs.count > 300 {
            logs.removeFirst(logs.count - 300)
        }
    }
}
