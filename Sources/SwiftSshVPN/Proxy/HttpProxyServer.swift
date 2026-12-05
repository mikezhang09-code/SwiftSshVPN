import Foundation
import Darwin

/// Local HTTP CONNECT and HTTP/1.1 forwarding proxy server on `127.0.0.1:<port>`,
/// also serving `/proxy.pac` for macOS Auto-Proxy configuration.
final class HttpProxyServer: @unchecked Sendable {
    let port: UInt16
    private let socksPort: UInt16
    private let transport: TunnelTransport
    private let pacBypassLAN: Bool
    private let pacBypassCIDRs: [String]
    private let allowPacDirectFallback: Bool
    private let onTraffic: (DispatchQueue, UInt64, UInt64) -> Void

    private var listenFd: Int32 = -1
    private var acceptSource: DispatchSourceRead?
    private let controlQueue = DispatchQueue(label: "com.swiftsshvpn.httpproxy", qos: .userInitiated)
    private let lock = NSLock()
    private var connections: [ObjectIdentifier: HttpProxyConnection] = [:]
    private var killSwitchBlocking = false

    init(
        port: UInt16,
        socksPort: UInt16,
        transport: TunnelTransport,
        pacBypassLAN: Bool = true,
        pacBypassCIDRs: [String] = [],
        allowPacDirectFallback: Bool = false,
        onTraffic: @escaping (DispatchQueue, UInt64, UInt64) -> Void
    ) {
        self.port = port
        self.socksPort = socksPort
        self.transport = transport
        self.pacBypassLAN = pacBypassLAN
        self.pacBypassCIDRs = pacBypassCIDRs
        self.allowPacDirectFallback = allowPacDirectFallback
        self.onTraffic = onTraffic
    }

    func setKillSwitchBlocking(_ blocking: Bool, closeActiveFlows: Bool = true) {
        let toClose: [HttpProxyConnection] = lock.withLock {
            killSwitchBlocking = blocking
            guard blocking, closeActiveFlows else { return [] }
            let values = Array(connections.values)
            connections.removeAll()
            return values
        }
        toClose.forEach { $0.close() }
    }

    func start() throws {
        // Reuse the loopback listener helper so SO_REUSEADDR + SO_REUSEPORT are both set;
        // stop() closes the previous socket asynchronously on controlQueue, and rebinding
        // immediately on CSSH reconnect would otherwise race with EADDRINUSE.
        let fd = try Socks5Dialer.createLoopbackListener(port: port, backlog: 128)
        self.listenFd = fd

        let src = DispatchSource.makeReadSource(fileDescriptor: fd, queue: controlQueue)
        src.setEventHandler { [weak self] in
            self?.acceptPending()
        }
        src.setCancelHandler {
            Darwin.close(fd)
        }
        src.resume()
        self.acceptSource = src
    }

    func stop() {
        acceptSource?.cancel()
        acceptSource = nil
        listenFd = -1
        let active = lock.withLock {
            let values = Array(connections.values)
            connections.removeAll()
            return values
        }
        active.forEach { $0.close() }
    }

    private func acceptPending() {
        while listenFd >= 0 {
            var addr = sockaddr_storage()
            var len = socklen_t(MemoryLayout<sockaddr_storage>.size)
            let clientFd = withUnsafeMutablePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.accept(listenFd, $0, &len)
                }
            }
            if clientFd < 0 {
                if errno == EINTR { continue }
                break
            }

            let workerQueue = ProxyWorkerPool.nextQueue()
            let conn = HttpProxyConnection(
                clientFd: clientFd,
                httpPort: port,
                socksPort: socksPort,
                transport: transport,
                pacBody: buildPacScript(),
                queue: workerQueue,
                isKillSwitchBlocking: { [weak self] in
                    self?.lock.withLock { self?.killSwitchBlocking ?? true } ?? true
                },
                onTraffic: { [weak self] sent, received in
                    self?.onTraffic(workerQueue, sent, received)
                },
                onClose: { [weak self] c in
                    self?.lock.withLock {
                        _ = self?.connections.removeValue(forKey: ObjectIdentifier(c))
                    }
                }
            )
            lock.withLock {
                connections[ObjectIdentifier(conn)] = conn
            }
            workerQueue.async {
                conn.start()
            }
        }
    }

    func buildPacScript() -> String {
        Self.generatePacScript(
            socksPort: socksPort,
            httpPort: port,
            bypassLAN: pacBypassLAN,
            customBypassCIDRs: pacBypassCIDRs,
            allowDirectFallback: allowPacDirectFallback
        )
    }

    static func generatePacScript(
        socksPort: UInt16,
        httpPort: UInt16,
        bypassLAN: Bool,
        customBypassCIDRs: [String],
        allowDirectFallback: Bool = false
    ) -> String {
        var directChecks: [String] = [
            "isPlainHostName(host)",
            "dnsDomainIs(host, '.local')",
            "dnsDomainIs(host, '.ts.net')",
            "host === 'localhost'",
            "host === '127.0.0.1'",
            "host === '::1'"
        ]
        if bypassLAN {
            directChecks.append(contentsOf: [
                "isInNet(host, '10.0.0.0', '255.0.0.0')",
                "isInNet(host, '172.16.0.0', '255.240.0.0')",
                "isInNet(host, '192.168.0.0', '255.255.0.0')",
                "isInNet(host, '169.254.0.0', '255.255.0.0')",
                "isInNet(host, '100.64.0.0', '255.192.0.0')"
            ])
        }
        for cidr in customBypassCIDRs {
            if let (ip, mask) = ipv4NetworkAndMask(fromCIDR: cidr) {
                directChecks.append("isInNet(host, '\(ip)', '\(mask)')")
            }
        }
        let joinedChecks = directChecks.joined(separator: " ||\n        ")
        let fallbackRule = allowDirectFallback
            ? "SOCKS5 127.0.0.1:\(socksPort); PROXY 127.0.0.1:\(httpPort); DIRECT"
            : "SOCKS5 127.0.0.1:\(socksPort); PROXY 127.0.0.1:\(httpPort)"
        return """
        function FindProxyForURL(url, host) {
            if (\(joinedChecks)) {
                return "DIRECT";
            }
            return "\(fallbackRule)";
        }
        """
    }

    private static func ipv4NetworkAndMask(fromCIDR cidr: String) -> (String, String)? {
        let parts = cidr.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: "/")
        guard parts.count == 2, let prefix = Int(parts[1]), (0...32).contains(prefix) else { return nil }
        var addr = in_addr()
        guard inet_pton(AF_INET, String(parts[0]), &addr) == 1 else { return nil }
        let maskBits: UInt32 = prefix == 0 ? 0 : (~UInt32(0) << UInt32(32 - prefix))
        let maskBytes = [
            (maskBits >> 24) & 0xff,
            (maskBits >> 16) & 0xff,
            (maskBits >> 8) & 0xff,
            maskBits & 0xff
        ]
        let mask = maskBytes.map(String.init).joined(separator: ".")
        return (String(parts[0]), mask)
    }

    /// Parses an HTTP proxy first-line + headers cleanly into either CONNECT, absolute-URI forwarding, or `/proxy.pac`.
    enum ParsedHttpRequest: Equatable {
        case pac
        case connect(host: String, port: Int, leftover: Data)
        case forward(host: String, port: Int, rewrittenHeader: Data, leftover: Data)
        case badRequest
    }

    static func parseRequestHeader(_ buffer: Data) -> ParsedHttpRequest? {
        guard let range = buffer.range(of: Data("\r\n\r\n".utf8)) else {
            return nil
        }
        let headerData = buffer[..<range.lowerBound]
        let leftover = Data(buffer[range.upperBound...])
        guard let headerText = String(data: headerData, encoding: .utf8) else {
            return .badRequest
        }
        let lines = headerText.components(separatedBy: "\r\n")
        guard let requestLine = lines.first else { return .badRequest }
        let tokens = requestLine.split(separator: " ", maxSplits: 2).map(String.init)
        guard tokens.count == 3 else { return .badRequest }
        let method = tokens[0].uppercased()
        let target = tokens[1]
        let version = tokens[2]

        if method == "CONNECT" {
            guard let (host, port) = splitHostPort(target, defaultPort: 443) else {
                return .badRequest
            }
            return .connect(host: host, port: port, leftover: leftover)
        }

        if target == "/proxy.pac" || target.hasPrefix("/proxy.pac?") {
            return .pac
        }

        guard let url = URL(string: target),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = url.host,
              !host.isEmpty else {
            return .badRequest
        }
        let defaultPort = (scheme == "https") ? 443 : 80
        let targetPort = url.port ?? defaultPort
        var path = url.path.isEmpty ? "/" : url.path
        if let query = url.query, !query.isEmpty {
            path += "?\(query)"
        }

        var outLines = ["\(method) \(path) \(version)"]
        for headerLine in lines.dropFirst() where !headerLine.isEmpty {
            let lower = headerLine.lowercased()
            if lower.hasPrefix("proxy-connection:") {
                let value = headerLine.dropFirst("proxy-connection:".count).trimmingCharacters(in: .whitespaces)
                outLines.append("Connection: \(value)")
            } else if lower.hasPrefix("proxy-authorization:") {
                continue
            } else {
                outLines.append(headerLine)
            }
        }
        let raw = outLines.joined(separator: "\r\n") + "\r\n\r\n"
        return .forward(host: host, port: targetPort, rewrittenHeader: Data(raw.utf8), leftover: leftover)
    }

    private static func splitHostPort(_ authority: String, defaultPort: Int) -> (String, Int)? {
        let trimmed = authority.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("[") {
            guard let closeIdx = trimmed.firstIndex(of: "]") else { return nil }
            let host = String(trimmed[trimmed.index(after: trimmed.startIndex)..<closeIdx])
            let rest = trimmed[trimmed.index(after: closeIdx)...]
            if rest.isEmpty { return (host, defaultPort) }
            guard rest.hasPrefix(":"), let p = Int(rest.dropFirst()), (1...65535).contains(p) else { return nil }
            return (host, p)
        }
        if let colon = trimmed.lastIndex(of: ":") {
            let host = String(trimmed[..<colon])
            guard !host.isEmpty, let p = Int(trimmed[trimmed.index(after: colon)...]), (1...65535).contains(p) else {
                return nil
            }
            return (host, p)
        }
        guard !trimmed.isEmpty else { return nil }
        return (trimmed, defaultPort)
    }
}

private final class HttpProxyConnection: @unchecked Sendable {
    private enum Phase {
        case readingHeader
        case dialing
        case relaying
        case closed
    }

    private let clientStream: PosixStream
    private let httpPort: UInt16
    private let socksPort: UInt16
    private let transport: TunnelTransport
    private let pacBody: String
    private let queue: DispatchQueue
    private let isKillSwitchBlocking: () -> Bool
    private let onTraffic: (UInt64, UInt64) -> Void
    private let onClose: (HttpProxyConnection) -> Void

    private var phase: Phase = .readingHeader
    private var rxBuffer = Data()
    private var dialStream: PosixStream?
    private var relay: PosixRelay?
    private var channel: Channel?
    private var channelSession: SocketSession?
    private var clientReadEOF = false
    private var flowLease: PoolFlowLease?

    init(
        clientFd: Int32,
        httpPort: UInt16,
        socksPort: UInt16,
        transport: TunnelTransport,
        pacBody: String,
        queue: DispatchQueue,
        isKillSwitchBlocking: @escaping () -> Bool,
        onTraffic: @escaping (UInt64, UInt64) -> Void,
        onClose: @escaping (HttpProxyConnection) -> Void
    ) {
        self.clientStream = PosixStream(fd: clientFd, queue: queue)
        self.httpPort = httpPort
        self.socksPort = socksPort
        self.transport = transport
        self.pacBody = pacBody
        self.queue = queue
        self.isKillSwitchBlocking = isKillSwitchBlocking
        self.onTraffic = onTraffic
        self.onClose = onClose
    }

    func start() {
        guard phase != .closed else { return }
        clientStream.startSources(enableRead: true, enableWrite: false)
        clientStream.onError = { [weak self] _, _ in
            self?.closeOnQueue()
        }
        clientStream.onReadable = { [weak self] stream in
            self?.handleReadable(stream)
        }
    }

    private func handleReadable(_ stream: PosixStream) {
        var buf = [UInt8](repeating: 0, count: 4096)
        while phase == .readingHeader {
            let n = buf.withUnsafeMutableBytes { raw in
                Darwin.recv(stream.fd, raw.baseAddress, raw.count, 0)
            }
            if n > 0 {
                rxBuffer.append(contentsOf: buf[..<n])
                if rxBuffer.count > 65_536 {
                    sendHttpErrorAndClose("431 Request Header Fields Too Large")
                    return
                }
                guard let parsed = HttpProxyServer.parseRequestHeader(rxBuffer) else { continue }
                switch parsed {
                case .pac:
                    let bodyData = Data(pacBody.utf8)
                    let resp = "HTTP/1.1 200 OK\r\nContent-Type: application/x-ns-proxy-autoconfig\r\nContent-Length: \(bodyData.count)\r\nConnection: close\r\n\r\n"
                    _ = clientStream.writeData(Data(resp.utf8))
                    _ = clientStream.writeData(bodyData)
                    closeOnQueue()
                    return
                case .badRequest:
                    sendHttpErrorAndClose("400 Bad Request")
                    return
                case .connect(let host, let targetPort, let leftover):
                    phase = .dialing
                    clientStream.setReadingEnabled(false)
                    openTunnel(host: host, port: targetPort, isConnect: true, initialPayload: leftover)
                    return
                case .forward(let host, let targetPort, let rewrittenHeader, let leftover):
                    phase = .dialing
                    clientStream.setReadingEnabled(false)
                    var initial = rewrittenHeader
                    initial.append(leftover)
                    openTunnel(host: host, port: targetPort, isConnect: false, initialPayload: initial)
                    return
                }
            } else if n == 0 {
                closeOnQueue()
                return
            } else {
                if errno == EAGAIN || errno == EWOULDBLOCK { return }
                if errno == EINTR { continue }
                closeOnQueue()
                return
            }
        }
    }

    private func openTunnel(host: String, port: Int, isConnect: Bool, initialPayload: Data) {
        if isKillSwitchBlocking() {
            sendHttpErrorAndClose("503 Service Unavailable")
            return
        }
        rxBuffer.removeAll(keepingCapacity: false)

        switch transport {
        case .openSsh(let pool, _):
            dialOpenSshPool(host: host, port: port, pool: pool, attempt: 0, isConnect: isConnect, initialPayload: initialPayload)
        case .libssh2(let box):
            let session = box.current
            Task { [weak self] in
                await self?.openLibsshTunnel(session: session, host: host, port: port, isConnect: isConnect, initialPayload: initialPayload)
            }
        }
    }

    private func dialOpenSshPool(
        host: String,
        port: Int,
        pool: OpenSshPortPool,
        attempt: Int,
        isConnect: Bool,
        initialPayload: Data,
        excluding: UInt16? = nil
    ) {
        guard phase == .dialing, !isKillSwitchBlocking(), let worker = pool.nextWorker(excluding: excluding) else {
            sendHttpErrorAndClose("503 Service Unavailable")
            return
        }
        let upPort = worker.port
        // The lease counts the dial in progress as load on this worker.
        flowLease?.end()
        flowLease = pool.beginFlow(on: worker)

        dialStream = Socks5Dialer.dialPosix(
            to: host,
            port: port,
            viaSocksPort: upPort,
            queue: queue,
            timeoutSeconds: 8.0
        ) { [weak self] result in
            guard let self else { return }
            self.dialStream = nil
            guard self.phase == .dialing else {
                if case .success(let (up, _)) = result { up.close() }
                return
            }

            switch result {
            case .success(let (upstream, upstreamLeftover)):
                self.phase = .relaying
                pool.recordDialSuccess(on: upPort, generation: worker.generation)

                if isConnect {
                    let ok = Data("HTTP/1.1 200 Connection Established\r\nProxy-Agent: SwiftSshVPN\r\n\r\n".utf8)
                    guard self.clientStream.writeData(ok) else {
                        upstream.close()
                        self.closeOnQueue()
                        return
                    }
                }
                if !upstreamLeftover.isEmpty {
                    self.onTraffic(0, UInt64(upstreamLeftover.count))
                    guard self.clientStream.writeData(upstreamLeftover) else {
                        upstream.close()
                        self.closeOnQueue()
                        return
                    }
                }
                if !initialPayload.isEmpty {
                    self.onTraffic(UInt64(initialPayload.count), 0)
                    guard upstream.writeData(initialPayload) else {
                        upstream.close()
                        self.closeOnQueue()
                        return
                    }
                }

                let posixRelay = PosixRelay(
                    client: self.clientStream,
                    upstream: upstream,
                    onBytes: { [weak self] sent, received in
                        guard let self else { return }
                        if received > 0 { self.flowLease?.noteUpstreamBytes() }
                        self.onTraffic(UInt64(sent), UInt64(received))
                    },
                    onClose: { [weak self] in
                        self?.closeOnQueue()
                    }
                )
                self.relay = posixRelay
                posixRelay.start()

            case .failure(let err):
                self.flowLease?.end()
                self.flowLease = nil
                let failureKind = pool.recordDialFailure(on: upPort, error: err, generation: worker.generation)
                if attempt == 0 && pool.count > 1 && failureKind.shouldRetryAlternateWorker {
                    self.dialOpenSshPool(
                        host: host,
                        port: port,
                        pool: pool,
                        attempt: 1,
                        isConnect: isConnect,
                        initialPayload: initialPayload,
                        excluding: upPort
                    )
                    return
                }
                self.sendHttpErrorAndClose("502 Bad Gateway")
            }
        }
    }

    private func openLibsshTunnel(
        session: SocketSession,
        host: String,
        port: Int,
        isConnect: Bool,
        initialPayload: Data
    ) async {
        let ch = await session.tunnelTcp(
            host: host,
            port: Int32(port),
            originatingHost: "127.0.0.1",
            originatingPort: Int32(httpPort)
        ) { [weak self] _, out, _, eof in
            guard let self else { return }
            self.queue.async {
                guard self.phase == .relaying else { return }
                if let out, !out.isEmpty {
                    self.onTraffic(0, UInt64(out.count))
                    if !self.clientStream.writeData(out) {
                        self.closeOnQueue()
                        return
                    }
                }
                if eof {
                    self.clientStream.shutdownWrite()
                    if self.clientReadEOF {
                        self.closeOnQueue()
                    }
                }
            }
        }

        guard let ch else {
            queue.async { [weak self] in
                self?.sendHttpErrorAndClose("502 Bad Gateway")
            }
            return
        }

        queue.async { [weak self] in
            guard let self else { return }
            guard self.phase == .dialing else {
                Task {
                    await ch.close()
                    session.unregister(channel: ch)
                }
                return
            }
            self.channel = ch
            self.channelSession = session
            self.phase = .relaying
            session.activate(channel: ch)

            if isConnect {
                let ok = Data("HTTP/1.1 200 Connection Established\r\nProxy-Agent: SwiftSshVPN\r\n\r\n".utf8)
                guard self.clientStream.writeData(ok) else {
                    self.closeOnQueue()
                    return
                }
            }

            if !initialPayload.isEmpty {
                self.onTraffic(UInt64(initialPayload.count), 0)
                Task { [weak self] in
                    await ch.send(initialPayload) { sent in
                        self?.queue.async {
                            guard let self, self.phase == .relaying else { return }
                            if sent != initialPayload.count {
                                self.closeOnQueue()
                            } else {
                                self.startLibsshReadPump(channel: ch)
                            }
                        }
                    }
                }
            } else {
                self.startLibsshReadPump(channel: ch)
            }
        }
    }

    private func startLibsshReadPump(channel: Channel) {
        let scratch = ProxyWorkerPool.sharedScratch(for: queue)
        clientStream.onReadable = { [weak self] stream in
            guard let self, self.phase == .relaying else { return }
            let n: Int
            if let scratch {
                n = Darwin.read(stream.fd, scratch, 65_536)
            } else {
                var fallback = [UInt8](repeating: 0, count: 65_536)
                n = fallback.withUnsafeMutableBytes { raw in
                    Darwin.read(stream.fd, raw.baseAddress, raw.count)
                }
                if n > 0 {
                    stream.setReadingEnabled(false)
                    self.sendLibsshPayload(Data(fallback[..<n]), count: n, channel: channel)
                    return
                }
                if n == 0 {
                    self.clientReadEOF = true
                    stream.setReadingEnabled(false)
                } else if errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR {
                    self.closeOnQueue()
                }
                return
            }
            if n > 0 {
                stream.setReadingEnabled(false)
                self.sendLibsshPayload(Data(bytes: scratch!, count: n), count: n, channel: channel)
            } else if n == 0 {
                self.clientReadEOF = true
                stream.setReadingEnabled(false)
            } else if errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR {
                self.closeOnQueue()
            }
        }
        clientStream.setReadingEnabled(true)
    }

    private func sendLibsshPayload(_ payload: Data, count n: Int, channel: Channel) {
        onTraffic(UInt64(n), 0)
        Task { [weak self] in
            await channel.send(payload) { sent in
                self?.queue.async {
                    guard let self, self.phase == .relaying else { return }
                    if sent != n {
                        self.closeOnQueue()
                    } else {
                        self.clientStream.setReadingEnabled(true)
                    }
                }
            }
        }
    }

    private func sendHttpErrorAndClose(_ status: String) {
        if phase != .closed {
            _ = clientStream.writeData(Data("HTTP/1.1 \(status)\r\nConnection: close\r\nContent-Length: 0\r\n\r\n".utf8))
        }
        closeOnQueue()
    }

    func close() {
        queue.async {
            self.closeOnQueue()
        }
    }

    private func closeOnQueue() {
        guard phase != .closed else { return }
        phase = .closed
        rxBuffer.removeAll(keepingCapacity: false)
        flowLease?.end()
        flowLease = nil
        dialStream?.close()
        dialStream = nil
        if let relay {
            self.relay = nil
            relay.close()
        } else {
            clientStream.close()
        }
        if let channel {
            let owningSession = channelSession
            self.channel = nil
            self.channelSession = nil
            Task {
                await channel.close()
                owningSession?.unregister(channel: channel)
            }
        }
        onClose(self)
    }
}
