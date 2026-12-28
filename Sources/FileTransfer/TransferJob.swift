import Foundation

public enum TransferDirection: Sendable {
    case upload
    case download
}

public struct TransferProgress: Sendable, Equatable {
    public enum Phase: Sendable, Equatable {
        case connecting
        case scanning
        case copying
        /// The connection was lost and the job is trying to get a new one.
        case reconnecting
    }

    public var phase: Phase = .connecting
    public var filesTotal = 0
    public var filesDone = 0
    public var bytesTotal: UInt64 = 0
    /// Includes what an earlier attempt had already copied.
    public var bytesDone: UInt64 = 0
    /// What this job sent or received itself; the basis for the speed.
    public var bytesMoved: UInt64 = 0
    public var currentName = ""
    /// SFTP connections open for this job, the extra ones for large files included.
    public var connections = 0

    public init() {}
}

public struct TransferSummary: Sendable, Equatable {
    public var copied = 0
    public var skipped = 0
    public var problems: [TransferProblem] = []
    /// Bytes sent over the network, counting any sent again after a reconnect.
    public var bytesMoved: UInt64 = 0
    /// The size of the files copied, as planned.
    public var bytesTotal: UInt64 = 0

    public init() {}
}

public struct TransferSettings: Sendable {
    /// Waits between attempts to reconnect. The last one repeats.
    public var reconnectDelays: [TimeInterval] = [1, 2, 4, 8, 15]
    /// How long to keep trying before the job stops and has to be resumed by hand.
    public var reconnectLimit: TimeInterval = 300
    /// How long the first connection keeps trying while the Mac's network is changing. Other
    /// failures of the first connection, such as a wrong host or a refused login, stop the job
    /// at once.
    public var firstConnectLimit: TimeInterval = 30
    /// Every server accepts this much in one request.
    var chunkBytes = 32 * 1024
    /// How much of one file may be in flight. OpenSSH's own channel window is the same size.
    var windowBytes: UInt64 = 2 * 1024 * 1024
    /// Large files at once.
    var filesAtOnce = 6
    /// Files at once, small ones included. A small file is mostly waiting for answers, three
    /// round trips for an upload, so many go at once. Round 19: 6 at a time took 0.13 s a file.
    var smallFilesAtOnce = 32
    /// Up to this size a file counts as small.
    var smallFileBytes: UInt64 = 256 * 1024
    /// Connections a large file is copied over at once. Each is its own ssh connection with its
    /// own 2 MB window, so on a long round trip one connection cannot fill a fast line: round 26
    /// measured 7 MB/s for one stream and 11.6 MB/s for four. 1 copies every file over one.
    public var connectionsPerFile = 4
    /// Files from this size use several connections. A partial copy of a smaller file has gaps
    /// only in its last `windowBytes`, so do not lower this without care: an earlier version's
    /// partial copies must still be continued correctly.
    var splitFileBytes: UInt64 = 16 * 1024 * 1024
    /// How far the connections copying one file may get ahead of its first unwritten byte. A
    /// partial copy of a file of `splitFileBytes` or more has gaps only in its last stretch of
    /// this size.
    var splitWindowBytes: UInt64 = 16 * 1024 * 1024
    /// After an extra connection could not be opened, how long to make do with fewer.
    var extraConnectionRetry: TimeInterval = 30

    public init() {}
}

/// Copies files and folders between this Mac and the server.
///
/// Each file is written under a temporary name and renamed when it is complete, so a file with
/// its final name is never half copied. When the connection is lost, the job reconnects and
/// continues inside the file it was copying. The temporary name depends on the source file, its
/// size and its time, so a later job for the same unchanged file continues from it as well.
public final class TransferJob: @unchecked Sendable {
    public typealias Connect = @Sendable () async throws -> SftpConnection
    /// Returns nil to cancel the transfer.
    public typealias ResolveConflicts = @Sendable ([TransferConflict]) async -> [Int: ConflictChoice]?

    public let direction: TransferDirection
    private let sources: [TransferPath]
    private let destination: TransferPath
    private let serverName: String
    private let settings: TransferSettings
    private let connect: Connect
    private let resolveConflicts: ResolveConflicts
    private let onProgress: @Sendable (TransferProgress) -> Void

    private enum Outcome { case waiting, copied, failed }

    private let lock = NSLock()
    private var progress = TransferProgress()
    private var lastReport = Date.distantPast
    private var connection: SftpConnection?
    private var hasConnected = false
    private var plan: TransferPlan?
    private var outcomes: [Outcome] = []
    private var fileBytes: [UInt64] = []
    private var problems: [TransferProblem] = []
    private var finishedFolders: Set<TransferPath> = []
    private var failedFolders: Set<TransferPath> = []
    /// Files whose rename was requested. If the answer was lost, the file may be in place.
    private var renameRequested: Set<Int> = []
    private var partialFiles: Set<TransferPath> = []
    /// Connections besides `connection`, for large files, by slot from 1.
    private var extraConnections: [Int: SftpConnection] = [:]
    private var openingExtra: [Int: Task<Void, Never>] = [:]
    private var extraUnavailableUntil = Date.distantPast
    private var isRunning = false

    /// `serverName` tells servers apart, so that a partial file is only continued from the
    /// server it came from.
    public init(
        direction: TransferDirection,
        sources: [TransferPath],
        destination: TransferPath,
        serverName: String,
        settings: TransferSettings = TransferSettings(),
        connect: @escaping Connect,
        resolveConflicts: @escaping ResolveConflicts,
        onProgress: @escaping @Sendable (TransferProgress) -> Void
    ) {
        self.direction = direction
        self.sources = sources
        self.destination = destination
        self.serverName = serverName
        self.settings = settings
        self.connect = connect
        self.resolveConflicts = resolveConflicts
        self.onProgress = onProgress
    }

    /// Runs the transfer. After it has thrown, calling it again continues where it stopped.
    public func run() async throws -> TransferSummary {
        lock.withLock {
            isRunning = true
            extraUnavailableUntil = .distantPast
        }
        defer {
            let (main, extra, opening) = lock.withLock {
                isRunning = false
                let found = (connection, Array(extraConnections.values), Array(openingExtra.values))
                extraConnections = [:]
                openingExtra = [:]
                return found
            }
            opening.forEach { $0.cancel() }
            main?.close()
            extra.forEach { $0.close() }
        }
        if lock.withLock({ plan }) == nil {
            // An upload knows its sizes before it connects, so the extra connections can log in
            // at the same time as the first.
            if direction == .upload, await hasLargeLocalFile() { openExtraConnections() }
            report(force: true) { $0.phase = .scanning }
            var found = try await withConnection { source, destination in
                try await TransferPlan.scan(
                    sources: self.sources, from: source, to: self.destination, on: destination,
                    onFound: { count in self.report { $0.filesTotal = count } }
                )
            }
            let conflicts = found.conflicts
            if !conflicts.isEmpty {
                guard let choices = await resolveConflicts(conflicts) else { throw CancellationError() }
                try Task.checkCancellation()
                found.resolve(choices)
            }
            adopt(found)
        }
        // Each login takes about ten round trips; they need not wait for the folders and the
        // first file to be opened.
        if lock.withLock({ outcomes.indices.contains { outcomes[$0] == .waiting && isSplit(plan?.files[$0].info.size ?? 0) } }) {
            openExtraConnections()
        }
        try await withConnection { source, destination in
            self.report(force: true) { $0.phase = .copying }
            try await self.makeFolders(on: destination)
            try await self.copyFiles(from: source, to: destination)
            // A source file that changed between two attempts leaves its first partial copy behind.
            for path in self.lock.withLock({ self.partialFiles }) {
                try? await destination.remove(path)
                self.lock.withLock { _ = self.partialFiles.remove(path) }
            }
        }
        return lock.withLock {
            var summary = TransferSummary()
            summary.copied = outcomes.filter { $0 == .copied }.count
            summary.skipped = plan?.skippedCount ?? 0
            summary.problems = problems
            summary.bytesMoved = progress.bytesMoved
            summary.bytesTotal = progress.bytesTotal
            return summary
        }
    }

    /// Removes what unfinished files left behind, after the job was cancelled or given up.
    public func removePartialFiles(server: RemoteFiles?) async {
        let side: (any WritableFileSide)? = direction == .download ? LocalFiles() : server
        guard let side else { return }
        for path in lock.withLock({ partialFiles }) {
            do {
                // A copy that is already gone is as good as removed.
                if try await side.info(path, followLinks: false) != nil { try await side.remove(path) }
                lock.withLock { _ = partialFiles.remove(path) }
            } catch {}
        }
    }

    /// Whether unfinished files have a partial copy at the destination.
    public var hasPartialFiles: Bool { lock.withLock { !partialFiles.isEmpty } }

    /// Closes the connection if the server sends nothing for `seconds`, so the job reconnects
    /// at once instead of after ssh's own keepalive gives up (25 s). For a moment after the
    /// network changed. Returns nil when there is no open connection, true when it answered.
    @discardableResult
    public func checkConnection(within seconds: TimeInterval) async -> Bool? {
        let open = lock.withLock { ([connection].compactMap { $0 } + extraConnections.values).filter(\.isOpen) }
        guard !open.isEmpty else { return nil }
        return await withTaskGroup(of: Bool.self) { group in
            for each in open { group.addTask { await each.checkAlive(within: seconds) } }
            var all = true
            for await answered in group where !answered { all = false }
            return all
        }
    }

    // MARK: - Connection

    private func withConnection<T: Sendable>(
        _ body: @Sendable (any WritableFileSide, any WritableFileSide) async throws -> T
    ) async throws -> T {
        var fruitless = 0
        while true {
            let connection = try await openConnection()
            let before = lock.withLock { progress }
            do {
                return try await withTaskCancellationHandler {
                    let server = RemoteFiles(connection)
                    let mac = LocalFiles()
                    return direction == .upload ? try await body(mac, server) : try await body(server, mac)
                } onCancel: {
                    connection.close()
                }
            } catch let error as SftpError where error.isConnectionLost {
                try Task.checkCancellation()
                let after = lock.withLock { progress }
                let advanced = after.bytesMoved > before.bytesMoved || after.filesDone > before.filesDone
                fruitless = advanced ? 0 : fruitless + 1
                if fruitless >= 5 { throw error }
                report(force: true) { $0.phase = .reconnecting }
            }
        }
    }

    private func openConnection() async throws -> SftpConnection {
        let (current, wasConnected) = lock.withLock { (connection, hasConnected) }
        if let current, current.isOpen { return current }
        let deadline = Date().addingTimeInterval(wasConnected ? settings.reconnectLimit : settings.firstConnectLimit)
        var attempt = 0
        while true {
            do {
                let opened = try await connect()
                lock.withLock {
                    connection = opened
                    hasConnected = true
                }
                reportConnections()
                return opened
            } catch let error as SftpError
                where error.isConnectionLost && (wasConnected || error.isLocalNetworkChanging) {
                let delays = settings.reconnectDelays
                let delay = delays.isEmpty ? 0 : delays[min(attempt, delays.count - 1)]
                attempt += 1
                if Date().addingTimeInterval(delay) >= deadline { throw error }
                report(force: true) { $0.phase = .reconnecting }
                try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            }
        }
    }

    // MARK: - Extra connections

    private enum ExtraState { case open(SftpConnection), opening, unavailable, start }

    private func isSplit(_ size: UInt64) -> Bool {
        settings.connectionsPerFile > 1 && size >= settings.splitFileBytes
    }

    private func hasLargeLocalFile() async -> Bool {
        for source in sources {
            if let info = try? await LocalFiles().info(source, followLinks: true), info.kind == .file, isSplit(info.size) {
                return true
            }
        }
        return false
    }

    /// Starts logging in the extra connections that are not open or opening.
    private func openExtraConnections() {
        guard settings.connectionsPerFile > 1 else { return }
        for slot in 1..<settings.connectionsPerFile {
            let start = lock.withLock {
                (extraConnections[slot]?.isOpen != true) && openingExtra[slot] == nil
                    && isRunning && Date() >= extraUnavailableUntil
            }
            if start { startOpening(slot) }
        }
    }

    /// The connection in `slot`, once it is open; nil when `done` turns true first, or when
    /// extra connections cannot be opened at the moment.
    private func extraConnection(_ slot: Int, until done: @Sendable () -> Bool) async -> SftpConnection? {
        while !done(), !Task.isCancelled {
            let state: ExtraState = lock.withLock {
                if let found = extraConnections[slot], found.isOpen { return .open(found) }
                if openingExtra[slot] != nil { return .opening }
                if !isRunning || Date() < extraUnavailableUntil { return .unavailable }
                return .start
            }
            switch state {
            case .open(let found): return found
            case .unavailable: return nil
            case .opening: try? await Task.sleep(nanoseconds: 50_000_000)
            case .start: startOpening(slot)
            }
        }
        return nil
    }

    /// Opens in the background, so that a file that finishes first need not wait for it. The
    /// connection is kept for the next large file.
    private func startOpening(_ slot: Int) {
        lock.withLock {
            extraConnections[slot]?.close()
            extraConnections[slot] = nil
            openingExtra[slot] = Task {
                do {
                    let opened = try await self.connect()
                    let keep = self.lock.withLock {
                        self.openingExtra[slot] = nil
                        if self.isRunning, !Task.isCancelled { self.extraConnections[slot] = opened }
                        return self.isRunning && !Task.isCancelled
                    }
                    if keep { self.reportConnections() } else { opened.close() }
                } catch {
                    // The main connection carries on alone for a while; if the network is gone,
                    // it notices that itself.
                    self.lock.withLock {
                        self.openingExtra[slot] = nil
                        self.extraUnavailableUntil = Date().addingTimeInterval(self.settings.extraConnectionRetry)
                    }
                }
            }
        }
    }

    private func reportConnections() {
        report(force: true) {
            $0.connections = ([connection].compactMap { $0 } + extraConnections.values).filter(\.isOpen).count
        }
    }

    // MARK: - Progress

    private func report(force: Bool = false, _ change: (inout TransferProgress) -> Void) {
        let snapshot: TransferProgress? = lock.withLock {
            change(&progress)
            let now = Date()
            guard force || now.timeIntervalSince(lastReport) >= 0.2 else { return nil }
            lastReport = now
            return progress
        }
        if let snapshot { onProgress(snapshot) }
    }

    private func adopt(_ found: TransferPlan) {
        lock.withLock {
            plan = found
            outcomes = Array(repeating: .waiting, count: found.files.count)
            fileBytes = Array(repeating: 0, count: found.files.count)
            problems = found.problems
            progress.filesTotal = found.files.count
            progress.bytesTotal = found.files.reduce(0) { $0 + $1.info.size }
        }
    }

    private func setFileBytes(_ index: Int, _ bytes: UInt64, moved: UInt64 = 0) {
        report {
            $0.bytesDone = $0.bytesDone - fileBytes[index] + bytes
            $0.bytesMoved += moved
            fileBytes[index] = bytes
        }
    }

    private func finish(_ index: Int, _ file: TransferPlan.File, error: Error?) {
        report(force: true) {
            if let error {
                outcomes[index] = .failed
                problems.append(TransferProblem(name: file.name, reason: error.localizedDescription))
                // Take the file out of the total so the bar can still reach the end.
                $0.bytesDone -= fileBytes[index]
                $0.bytesTotal -= min($0.bytesTotal, file.info.size)
            } else {
                outcomes[index] = .copied
                $0.bytesDone = $0.bytesDone - fileBytes[index] + file.info.size
            }
            fileBytes[index] = 0
            $0.filesDone += 1
        }
    }

    // MARK: - Folders

    private func makeFolders(on side: any WritableFileSide) async throws {
        let folders = lock.withLock { (plan?.folders ?? []).filter { !finishedFolders.contains($0.destination) } }
        for depth in Set(folders.map(\.depth)).sorted() {
            let level = folders.filter { $0.depth == depth }
            for start in stride(from: 0, to: level.count, by: 16) {
                try await withThrowingTaskGroup(of: Void.self) { group in
                    for folder in level[start..<min(start + 16, level.count)] {
                        group.addTask { try await self.makeFolder(folder, on: side) }
                    }
                    try await group.waitForAll()
                }
            }
        }
    }

    private func makeFolder(_ folder: TransferPlan.Folder, on side: any WritableFileSide) async throws {
        let parentFailed = lock.withLock {
            let failed = failedFolders.contains(folder.destination.parent)
            if failed {
                failedFolders.insert(folder.destination)
                finishedFolders.insert(folder.destination)
            }
            return failed
        }
        if parentFailed { return }
        do {
            do {
                try await side.makeDirectory(folder.destination, permissions: folder.permissions)
            } catch where !Self.stopsTheJob(error) {
                // The folder may exist by now, for example when the answer to an earlier request
                // was lost.
                guard try await side.info(folder.destination, followLinks: true)?.kind == .directory else { throw error }
            }
            lock.withLock { _ = finishedFolders.insert(folder.destination) }
        } catch where !Self.stopsTheJob(error) {
            lock.withLock {
                finishedFolders.insert(folder.destination)
                failedFolders.insert(folder.destination)
                problems.append(TransferProblem(
                    name: folder.name, reason: "The folder could not be created. \(error.localizedDescription)"
                ))
            }
        }
    }

    private static func stopsTheJob(_ error: Error) -> Bool {
        error is CancellationError || (error as? SftpError)?.isConnectionLost == true
    }

    // MARK: - Files

    private func copyFiles(from source: any WritableFileSide, to destination: any WritableFileSide) async throws {
        let (files, waiting) = lock.withLock {
            (plan?.files ?? [], outcomes.indices.filter { outcomes[$0] == .waiting })
        }
        var position = 0
        var running = 0
        var runningLarge = 0
        var stop: Error?
        let isLarge = { (index: Int) in files[index].info.size > self.settings.smallFileBytes }
        await withTaskGroup(of: (Int, Error?).self) { group in
            // In order; a large file waits for a large file's place.
            func startMore() {
                while stop == nil, position < waiting.count, running < max(settings.smallFilesAtOnce, 1) {
                    let index = waiting[position]
                    let large = isLarge(index)
                    if large, runningLarge >= max(settings.filesAtOnce, 1) { return }
                    position += 1
                    running += 1
                    if large { runningLarge += 1 }
                    group.addTask {
                        do {
                            try await self.copyFile(index, files[index], from: source, to: destination)
                            return (index, nil)
                        } catch {
                            return (index, error)
                        }
                    }
                }
            }
            startMore()
            for await (index, error) in group {
                running -= 1
                if isLarge(index) { runningLarge -= 1 }
                if let error, Self.stopsTheJob(error) {
                    stop = stop ?? error
                } else {
                    finish(index, files[index], error: error)
                }
                startMore()
            }
        }
        if let stop { throw stop }
    }

    private struct Failure: LocalizedError {
        let errorDescription: String?
        init(_ text: String) { errorDescription = text }
    }

    private func copyFile(
        _ index: Int,
        _ file: TransferPlan.File,
        from source: any WritableFileSide,
        to destination: any WritableFileSide
    ) async throws {
        try Task.checkCancellation()
        if lock.withLock({ failedFolders.contains(file.destination.parent) }) {
            throw Failure("Its folder could not be created.")
        }
        report { $0.currentName = file.name }
        guard let info = try await source.info(file.source, followLinks: true), info.kind == .file else {
            throw Failure("It is no longer there.")
        }

        var final = file.destination
        var permissions = info.permissions & 0o755 | 0o600
        if file.replaces, let existing = try await destination.info(final, followLinks: false) {
            // Replace what a link points to and keep the link, as writing to it would.
            if existing.kind == .symlink { final = try await destination.realPath(final) }
            if let target = try await destination.info(final, followLinks: true) {
                guard target.kind == .file else { throw Failure("A folder with this file's name is already there.") }
                permissions = target.permissions & 0o777
            }
        }

        let partial = final.parent.appending(partialName(source: file.source, info: info))
        // The scan listed the destination folders, so only a partial copy seen there, or one
        // this job may have made, needs a look. That saves a round trip for every new file.
        // A link's target may be in a folder that was not listed.
        let mayHaveLeftover = final != file.destination || lock.withLock {
            plan?.partialNames.contains(partial.name) != false || partialFiles.contains(partial) || renameRequested.contains(index)
        }
        let leftover = mayHaveLeftover ? try await destination.info(partial, followLinks: false) : nil
        if leftover == nil, lock.withLock({ renameRequested.contains(index) }),
           let placed = try await destination.info(final, followLinks: false),
           placed.size == info.size, placed.modified == info.modified {
            lock.withLock { _ = partialFiles.remove(partial) }
            return
        }

        var start: UInt64 = 0
        if let leftover {
            // The last stretch may have gaps, because writes can finish out of order, and for a
            // large file on several connections.
            let gaps = info.size >= settings.splitFileBytes
                ? max(settings.windowBytes, settings.splitWindowBytes)
                : settings.windowBytes
            if leftover.kind == .file, leftover.size <= info.size, leftover.size > gaps {
                start = leftover.size - gaps
            } else {
                try await destination.remove(partial)
            }
        }

        do {
            let input = try await source.openForReading(file.source)
            // Before the request: if its answer is lost, the file may exist all the same.
            lock.withLock { _ = partialFiles.insert(partial) }
            let output = try await destination.openForWriting(partial, resuming: start > 0)
            setFileBytes(index, start)
            if isSplit(info.size) {
                try await copySplit(index, source: file.source, partial: partial,
                                    from: input, to: output, start: start, size: info.size)
            } else {
                try await copyBytes(index, from: input, to: output, start: start, size: info.size)
            }
            // Not waited for before the rest: nothing else depends on it.
            async let inputClosed: Void? = try? input.close()
            // Some file systems have no permissions or times; the contents are complete anyway.
            try await output.close(settingPermissions: permissions, modified: info.modified)
            _ = await inputClosed
            lock.withLock { _ = renameRequested.insert(index) }
            do {
                try await destination.move(partial, to: final, replacing: file.replaces)
            } catch where !Self.stopsTheJob(error) && !file.replaces {
                if try await destination.info(final, followLinks: false) != nil {
                    throw Failure("Something with this name appeared there during the transfer.")
                }
                throw error
            }
            lock.withLock { _ = partialFiles.remove(partial) }
        } catch where !Self.stopsTheJob(error) {
            // Only a file that can be continued keeps its partial copy.
            if lock.withLock({ partialFiles.contains(partial) }) {
                try? await destination.remove(partial)
                lock.withLock { _ = partialFiles.remove(partial) }
            }
            throw error
        }
    }

    /// Copies `start..<size`, keeping up to a window of data in flight.
    private func copyBytes(
        _ index: Int, from input: any OpenFile, to output: any OpenFile, start: UInt64, size: UInt64
    ) async throws {
        if size == 0 { return try await copyUnsized(index, from: input, to: output) }
        var reads: [PendingRead] = []
        var writes: [PendingWrite] = []
        var requested = start
        var written = start
        while written < size {
            try Task.checkCancellation()
            while requested < size, requested - written < settings.windowBytes {
                let count = Int(min(UInt64(settings.chunkBytes), size - requested))
                reads.append(input.read(at: requested, count: count))
                requested += UInt64(count)
            }
            if !reads.isEmpty {
                let read = reads.removeFirst()
                let bytes = try await read.wait()
                guard !bytes.isEmpty else { throw Failure("The file became shorter while it was being copied.") }
                if bytes.count < read.count {
                    reads.insert(input.read(at: read.offset + UInt64(bytes.count), count: read.count - bytes.count), at: 0)
                }
                writes.append(output.write(bytes, at: read.offset))
            }
            while let write = writes.first, reads.isEmpty || write.isReady() {
                try await write.wait()
                writes.removeFirst()
                written += UInt64(write.count)
                setFileBytes(index, written, moved: UInt64(write.count))
                if requested < size { break }
            }
        }
    }

    /// Copies `start..<size` over the job's connection and up to `connectionsPerFile - 1` more.
    /// The others join as soon as they are open; the copy does not wait for them.
    private func copySplit(
        _ index: Int, source: TransferPath, partial: TransferPath,
        from input: any OpenFile, to output: any OpenFile, start: UInt64, size: UInt64
    ) async throws {
        let split = SplitCopy(start: start, size: size, piece: settings.chunkBytes, window: settings.splitWindowBytes)
        let direction = direction
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask {
                do {
                    try await self.copyPieces(index, split, from: input, to: output)
                } catch where split.isComplete {
                    // Cancelled while waiting for its turn, after the others wrote the last piece.
                    // Once the file is complete this connection holds nothing unwritten.
                }
            }
            for slot in 1..<max(settings.connectionsPerFile, 1) {
                group.addTask {
                    do {
                        guard let extra = await self.extraConnection(slot, until: { split.isComplete }) else { return }
                        let server = RemoteFiles(extra)
                        let mac = LocalFiles()
                        let from: any WritableFileSide = direction == .upload ? mac : server
                        let to: any WritableFileSide = direction == .upload ? server : mac
                        let extraInput = try await from.openForReading(source)
                        let extraOutput: any OpenFile
                        do {
                            // The partial copy exists already: the job's own connection made it.
                            extraOutput = try await to.openForWriting(partial, resuming: true)
                        } catch {
                            try? await extraInput.close()
                            throw error
                        }
                        do {
                            try await self.copyPieces(index, split, from: extraInput, to: extraOutput)
                        } catch {
                            try? await extraInput.close()
                            try? await extraOutput.close()
                            throw error
                        }
                        try? await extraInput.close()
                        try await extraOutput.close()
                    } catch where split.isComplete {
                        // Stopped because the others finished the file; nothing is missing.
                    }
                }
            }
            // Connections still opening are not waited for once the file is complete.
            for try await _ in group where split.isComplete {
                group.cancelAll()
            }
        }
        guard split.isComplete else { throw Failure("Not all of the file was copied.") }
    }

    /// One connection's share of a split copy: pieces from `split`, up to a window in flight.
    private func copyPieces(_ index: Int, _ split: SplitCopy, from input: any OpenFile, to output: any OpenFile) async throws {
        var reads: [PendingRead] = []
        var writes: [(write: PendingWrite, offset: UInt64)] = []
        var inFlight: UInt64 = 0
        var handedOut = false
        while true {
            try Task.checkCancellation()
            var full = false
            while !handedOut, inFlight < settings.windowBytes {
                switch split.take() {
                case .piece(let offset, let count):
                    reads.append(input.read(at: offset, count: count))
                    inFlight += UInt64(count)
                case .wait:
                    full = true
                case .finished:
                    handedOut = true
                }
                if full { break }
            }
            if reads.isEmpty, writes.isEmpty {
                if handedOut { return }
                // Others hold the first unwritten piece.
                try await Task.sleep(nanoseconds: 5_000_000)
                continue
            }
            if !reads.isEmpty {
                let read = reads.removeFirst()
                let bytes = try await read.wait()
                guard !bytes.isEmpty else { throw Failure("The file became shorter while it was being copied.") }
                if bytes.count < read.count {
                    reads.insert(input.read(at: read.offset + UInt64(bytes.count), count: read.count - bytes.count), at: 0)
                }
                writes.append((output.write(bytes, at: read.offset), read.offset))
            }
            while let first = writes.first, reads.isEmpty || first.write.isReady() {
                try await first.write.wait()
                writes.removeFirst()
                inFlight -= UInt64(first.write.count)
                let done = split.wrote(at: first.offset, count: first.write.count)
                setFileBytes(index, done, moved: UInt64(first.write.count))
                if !reads.isEmpty { break }
            }
        }
    }

    /// Files in places like `/proc` say they are empty but have contents.
    private func copyUnsized(_ index: Int, from input: any OpenFile, to output: any OpenFile) async throws {
        var offset: UInt64 = 0
        while true {
            try Task.checkCancellation()
            let bytes = try await input.read(at: offset, count: settings.chunkBytes).wait()
            if bytes.isEmpty { return }
            try await output.write(bytes, at: offset).wait()
            offset += UInt64(bytes.count)
            report { $0.bytesMoved += UInt64(bytes.count) }
        }
    }

    static let partialPrefix = ".swiftsshvpn-"
    static let partialSuffix = ".part"

    private func partialName(source: TransferPath, info: FileInfo) -> String {
        let way = direction == .upload ? "up" : "down"
        let key = Array("\(way)|\(serverName)|\(info.size)|\(info.modified)|".utf8) + source.bytes
        let hash = key.reduce(0xcbf2_9ce4_8422_2325 as UInt64) { ($0 ^ UInt64($1)) &* 0x100_0000_01b3 }
        return Self.partialPrefix + String(hash, radix: 16) + Self.partialSuffix
    }
}
