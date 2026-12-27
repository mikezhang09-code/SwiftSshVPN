import Foundation
import FileTransfer
import Network

/// One line of a file list.
struct FileRow: Identifiable, Equatable {
    let entry: DirectoryEntry
    let name: String
    let isFolder: Bool
    let size: UInt64
    let modified: Date

    var id: [UInt8] { entry.name }

    init(_ entry: DirectoryEntry) {
        self.entry = entry
        let info = entry.resolved ?? entry.info
        name = entry.displayName
        isFolder = info.kind == .directory
        size = isFolder ? 0 : info.size
        modified = Date(timeIntervalSince1970: TimeInterval(info.modified))
    }
}

/// One side of the file window: a folder on this Mac or on the VPS.
///
/// Each side and the transfer status are separate objects, so progress updates do not redraw the
/// file lists.
@MainActor
final class FilePaneModel: ObservableObject {
    /// Opens a folder and returns its real path and entries.
    typealias Load = @Sendable (TransferPath) async throws -> (TransferPath, [DirectoryEntry])

    @Published private(set) var folder: TransferPath?
    @Published private(set) var rows: [FileRow] = []
    @Published private(set) var isLoading = false
    @Published private(set) var errorText: String?
    @Published var selection: Set<FileRow.ID> = []
    @Published var pathText = ""
    @Published var sortOrder = [KeyPathComparator(\FileRow.name, comparator: .localizedStandard)] {
        didSet { updateRows() }
    }
    @Published var showsHidden = false {
        didSet { updateRows() }
    }

    private let home: TransferPath
    private var load: Load?
    private var entries: [FileRow] = []
    /// Counts requests, so that a slow answer does not replace a newer one.
    private var request = 0

    init(home: TransferPath, load: Load?) {
        self.home = home
        self.load = load
    }

    /// The full paths of the selected rows, in list order.
    var selectedPaths: [TransferPath] {
        guard let folder else { return [] }
        return rows.filter { selection.contains($0.id) }.map { folder.appending($0.entry.name) }
    }

    /// Switches to another source, for example another VPS, and opens its home folder.
    func reset(load: Load?) {
        self.load = load
        request += 1
        folder = nil
        entries = []
        rows = []
        selection = []
        pathText = ""
        errorText = nil
        isLoading = false
        if load != nil { open(home) }
    }

    func open(_ path: TransferPath) {
        guard let load else { return }
        request += 1
        let current = request
        isLoading = true
        errorText = nil
        Task {
            do {
                let (real, listed) = try await load(path)
                guard current == request else { return }
                let changedFolder = real != folder
                folder = real
                pathText = real.display
                entries = listed.map(FileRow.init)
                if changedFolder { selection = [] }
                updateRows()
            } catch {
                guard current == request else { return }
                errorText = error.localizedDescription
                if let folder { pathText = folder.display }
            }
            isLoading = false
        }
    }

    func openHome() { open(home) }

    func refresh() { open(folder ?? home) }

    func openParent() {
        if let folder { open(folder.parent) }
    }

    /// Opens what was typed in the path field.
    func openTypedPath() {
        open(Self.path(typed: pathText, home: home, current: folder))
    }

    /// Opens a folder that was double-clicked.
    func activate(_ ids: Set<FileRow.ID>) {
        guard ids.count == 1, let folder, let row = rows.first(where: { ids.contains($0.id) }), row.isFolder else { return }
        open(folder.appending(row.entry.name))
    }

    static func path(typed: String, home: TransferPath, current: TransferPath?) -> TransferPath {
        let text = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty || text == "~" { return home }
        if text.hasPrefix("~/") { return home.appending(String(text.dropFirst(2))) }
        if text.hasPrefix("/") { return TransferPath(text) }
        return (current ?? home).appending(text)
    }

    private func updateRows() {
        let visible = showsHidden ? entries : entries.filter { !$0.name.hasPrefix(".") }
        let sorted = visible.sorted(using: sortOrder)
        rows = sorted.filter(\.isFolder) + sorted.filter { !$0.isFolder }
        // Never act on a row the user cannot see.
        let remaining = selection.intersection(rows.map(\.id))
        if remaining != selection { selection = remaining }
    }
}

/// The transfer shown at the bottom of the file window.
@MainActor
final class TransferStatusModel: ObservableObject {
    enum State: Equatable {
        case idle
        case running(TransferProgress)
        /// Stopped by a lost connection; can be resumed.
        case interrupted(TransferProgress, reason: String)
        case finished(TransferSummary)
        case stopped(String)
    }

    struct ConflictQuestion: Identifiable {
        let id = UUID()
        let conflicts: [TransferConflict]
    }

    @Published fileprivate(set) var state: State = .idle
    @Published fileprivate(set) var direction = TransferDirection.upload
    @Published fileprivate(set) var bytesPerSecond: Double?
    @Published fileprivate(set) var question: ConflictQuestion?

    fileprivate var meter = SpeedMeter()
    private var answer: CheckedContinuation<[Int: ConflictChoice]?, Never>?

    init() {}

    /// Whether a new transfer has to wait.
    var isBusy: Bool {
        switch state {
        case .running, .interrupted: return true
        case .idle, .finished, .stopped: return false
        }
    }

    func show(_ state: State, direction: TransferDirection) {
        self.state = state
        self.direction = direction
    }

    fileprivate func ask(_ conflicts: [TransferConflict]) async -> [Int: ConflictChoice]? {
        await withCheckedContinuation { continuation in
            answer = continuation
            question = ConflictQuestion(conflicts: conflicts)
        }
    }

    /// Nil cancels the transfer. Calls after the first do nothing.
    func answerQuestion(_ choices: [Int: ConflictChoice]?) {
        question = nil
        answer?.resume(returning: choices)
        answer = nil
    }
}

/// Speed over the last few seconds.
struct SpeedMeter {
    private var samples: [(time: TimeInterval, bytes: UInt64)] = []

    mutating func add(_ bytes: UInt64, at time: TimeInterval) -> Double? {
        if let last = samples.last, bytes < last.bytes || time < last.time { return current }
        samples.append((time, bytes))
        while samples.count > 2, time - samples[1].time >= 5 { samples.removeFirst() }
        return current
    }

    private var current: Double? {
        guard let first = samples.first, let last = samples.last, last.time - first.time >= 0.5 else { return nil }
        return Double(last.bytes - first.bytes) / (last.time - first.time)
    }
}

/// Connects the two file lists and the transfers of the file window.
///
/// It belongs to the app, not to the window: closing the window ends browsing, while a running
/// transfer goes on and is shown again when the window is reopened.
@MainActor
final class FileTransferModel: ObservableObject {
    let mac: FilePaneModel
    let server: FilePaneModel
    let status = TransferStatusModel()
    @Published private(set) var profile: VPNProfile?

    private let makeLaunch: @MainActor (VPNProfile) -> SftpLaunch?
    private let log: @MainActor (String) -> Void
    private var session: SftpSession?
    private var windowIsOpen = false
    private var job: TransferJob?
    private var running: Task<Void, Never>?
    private var activity: NSObjectProtocol?
    /// The most connections the running transfer has used, for the log.
    private var connectionsLogged = 0
    private let pathMonitor = NWPathMonitor()
    private var lastPath: String?
    private var isCheckingConnections = false

    /// How long the server may stay silent after the network changed.
    static let connectionCheckSeconds: TimeInterval = 8

    init(
        macHome: TransferPath = TransferPath(NSHomeDirectory()),
        makeLaunch: @escaping @MainActor (VPNProfile) -> SftpLaunch?,
        log: @escaping @MainActor (String) -> Void
    ) {
        self.makeLaunch = makeLaunch
        self.log = log
        mac = FilePaneModel(home: macHome) { path in
            let files = LocalFiles()
            let real = try await files.realPath(path)
            return (real, try await files.list(real))
        }
        server = FilePaneModel(home: TransferPath("."), load: nil)
        pathMonitor.pathUpdateHandler = { [weak self] path in
            let summary = Self.pathSummary(path)
            Task { @MainActor [weak self] in self?.networkPathChanged(summary) }
        }
        pathMonitor.start(queue: DispatchQueue(label: "FileTransferModel.path"))
    }

    // MARK: - Network

    /// What a change of which matters to an ssh connection: whether there is a network, the
    /// physical interfaces and the gateways.
    nonisolated static func pathSummary(_ path: NWPath) -> String {
        guard path.status == .satisfied else { return "down" }
        let uplinks = NetworkPathSnapshot.uplinkInterfaces(from: path.availableInterfaces.map(\.name)).sorted()
        let gateways = path.gateways.map { "\($0)" }.sorted()
        return "up:" + uplinks.joined(separator: ",") + "@" + gateways.joined(separator: ",")
    }

    /// The transfer's ssh notices a dead connection only when its keepalive gives up, after
    /// about 25 s; round 19 waited 29 s after each switch. After a network change the
    /// connections are asked for an answer, and closed, so they reconnect, if none comes soon.
    private func networkPathChanged(_ summary: String) {
        let previous = lastPath
        lastPath = summary
        guard let previous, previous != summary, !isCheckingConnections else { return }
        let transfer = running == nil ? nil : job
        let browsing = session
        guard transfer != nil || browsing != nil else { return }
        isCheckingConnections = true
        let seconds = Self.connectionCheckSeconds
        Task {
            defer { isCheckingConnections = false }
            async let transferAnswered = transfer?.checkConnection(within: seconds)
            async let browsingAnswered = browsing?.checkConnection(within: seconds)
            if await transferAnswered == false {
                log("[Files] no answer for \(Int(seconds)) s after the network changed; reconnecting the transfer")
            }
            _ = await browsingAnswered
        }
    }

    /// Large files go over several connections at once, each its own login. With a security key
    /// every login needs a touch, so those profiles use one.
    nonisolated static func connectionsPerFile(for profile: VPNProfile) -> Int {
        let usual = TransferSettings().connectionsPerFile
        guard profile.authMode == .sshKey else { return usual }
        let key = profile.privateKeyPath.isEmpty ? SshKeyDiscovery.discoverPrivateKeys().first : profile.privateKeyPath
        if let key, SshKeyDiscovery.isSecurityKeyFile(path: key) { return 1 }
        return usual
    }

    static func serverName(_ profile: VPNProfile) -> String {
        "\(profile.username)@\(profile.hostname):\(profile.port)"
    }

    // MARK: - Window

    /// Chooses the VPS to show. A transfer that is not finished keeps its own VPS on screen.
    func choose(_ newProfile: VPNProfile) {
        guard newProfile != profile, !status.isBusy else { return }
        profile = newProfile
        if windowIsOpen { startBrowsing() }
    }

    func windowOpened(selectedProfile: VPNProfile?) {
        windowIsOpen = true
        if profile == nil { profile = selectedProfile }
        if mac.folder == nil { mac.openHome() } else { mac.refresh() }
        startBrowsing()
    }

    func windowClosed() {
        windowIsOpen = false
        if status.question != nil { status.answerQuestion(nil) }
        endBrowsing()
    }

    private func startBrowsing() {
        endBrowsing()
        guard let profile else { return }
        let opened = SftpSession(connect: connector(for: profile))
        session = opened
        server.reset { path in
            try await opened.withFiles { files in
                let real = try await files.realPath(path)
                return (real, try await files.list(real))
            }
        }
    }

    private func endBrowsing() {
        guard let old = session else { return }
        session = nil
        server.reset(load: nil)
        Task { await old.close() }
    }

    private func connector(for profile: VPNProfile) -> TransferJob.Connect {
        let makeLaunch = makeLaunch
        return {
            // Made anew each time: the login details are temporary files used once.
            guard let launch = await makeLaunch(profile) else {
                throw SftpError.rejected("This profile has no host name or user name.")
            }
            return try await launch.connect()
        }
    }

    // MARK: - Transfers

    func copySelection(_ direction: TransferDirection) {
        let (from, to) = direction == .upload ? (mac, server) : (server, mac)
        guard let folder = to.folder else { return }
        let status = status
        startTransfer(direction, sources: from.selectedPaths, destination: folder) { conflicts in
            await status.ask(conflicts)
        }
    }

    /// Starts a transfer with the VPS on show; `choose` picks another first. Returns why it
    /// cannot start, or nil.
    @discardableResult
    func startTransfer(
        _ direction: TransferDirection,
        sources: [TransferPath],
        destination: TransferPath,
        resolveConflicts: @escaping TransferJob.ResolveConflicts
    ) -> String? {
        guard !status.isBusy else {
            return "Another transfer is running or waiting to be resumed in the Files window."
        }
        guard let profile else { return "No VPS is chosen for file transfers." }
        guard !sources.isEmpty else { return "Nothing to copy." }
        let token = UUID()
        currentToken = token
        var settings = TransferSettings()
        settings.connectionsPerFile = Self.connectionsPerFile(for: profile)
        let newJob = TransferJob(
            direction: direction,
            sources: sources,
            destination: destination,
            serverName: Self.serverName(profile),
            settings: settings,
            connect: connector(for: profile),
            resolveConflicts: resolveConflicts,
            onProgress: { [weak self] progress in
                Task { @MainActor in self?.update(progress, token: token) }
            }
        )
        job = newJob
        status.direction = direction
        log("[Files] \(Self.word(direction)) started: \(sources.count) selected")
        start(newJob)
        return nil
    }

    /// Continues a transfer that a lost connection stopped.
    func resume() {
        guard case .interrupted = status.state, let job else { return }
        log("[Files] resuming")
        start(job)
    }

    /// Stops the transfer and removes the partial copy of unfinished files.
    func cancel() {
        guard status.isBusy, let job else { return }
        status.answerQuestion(nil)
        if let running {
            running.cancel() // `start` cleans up when the job has stopped
        } else {
            cleanUp(job)
        }
    }

    func dismissResult() {
        if !status.isBusy { status.state = .idle }
    }

    private var currentToken = UUID()

    private func update(_ progress: TransferProgress, token: UUID) {
        guard token == currentToken, case .running(let shown) = status.state else { return }
        if shown.phase != progress.phase, progress.phase == .reconnecting {
            log("[Files] connection lost after \(progress.filesDone) of \(progress.filesTotal) files; reconnecting")
        }
        if progress.connections > max(connectionsLogged, 1) {
            connectionsLogged = progress.connections
            log("[Files] copying over \(progress.connections) connections")
        }
        status.bytesPerSecond = status.meter.add(progress.bytesMoved, at: ProcessInfo.processInfo.systemUptime)
        status.state = .running(progress)
    }

    private func start(_ job: TransferJob) {
        var initial = TransferProgress()
        if case .interrupted(let progress, _) = status.state { initial = progress }
        initial.phase = .connecting
        status.meter = SpeedMeter()
        status.bytesPerSecond = nil
        connectionsLogged = 0
        status.state = .running(initial)
        // Keeps an idle Mac awake until the transfer is done.
        activity = ProcessInfo.processInfo.beginActivity(options: .userInitiated, reason: "Copying files")
        running = Task {
            let result: Result<TransferSummary, Error>
            do { result = .success(try await job.run()) } catch { result = .failure(error) }
            running = nil
            if let activity { ProcessInfo.processInfo.endActivity(activity) }
            activity = nil
            finish(job, result)
        }
    }

    private func finish(_ job: TransferJob, _ result: Result<TransferSummary, Error>) {
        switch result {
        case .success(let summary):
            status.state = .finished(summary)
            log("[Files] finished: \(summary.copied) copied, \(summary.skipped) skipped, \(summary.problems.count) not copied")
            for problem in summary.problems.prefix(10) {
                log("[Files] not copied: \(problem.name): \(problem.reason)")
            }
            self.job = nil
        case .failure(is CancellationError):
            cleanUp(job)
            return
        case .failure(let error):
            let reason = error.localizedDescription
            log("[Files] stopped: \(reason)")
            if case .running(let progress) = status.state, progress.filesTotal > 0 {
                status.state = .interrupted(progress, reason: reason)
            } else {
                status.state = .stopped(reason)
                self.job = nil
            }
        }
        refreshDestination(job.direction)
    }

    private func cleanUp(_ job: TransferJob) {
        log("[Files] cancelled")
        self.job = nil
        status.state = .stopped("Cancelled. Files that were already complete stay.")
        guard job.hasPartialFiles else { return refreshDestination(job.direction) }
        let temporary = session == nil ? profile.map { SftpSession(connect: connector(for: $0)) } : nil
        let cleaner = session ?? temporary
        Task {
            let files = job.direction == .upload ? try? await cleaner?.files() : nil
            await job.removePartialFiles(server: files)
            await temporary?.close()
            if job.hasPartialFiles, case .stopped = status.state {
                status.state = .stopped("Cancelled. A hidden partial file (.swiftsshvpn-….part) could not be removed from the destination folder.")
            }
            refreshDestination(job.direction)
        }
    }

    private func refreshDestination(_ direction: TransferDirection) {
        guard windowIsOpen else { return }
        (direction == .upload ? server : mac).refresh()
    }

    private static func word(_ direction: TransferDirection) -> String {
        direction == .upload ? "upload" : "download"
    }
}
