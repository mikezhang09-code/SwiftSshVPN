import Foundation

public enum ConflictChoice: Sendable, CaseIterable {
    case replace
    case skip
    case keepBoth
}

/// A file to copy whose name is already used in the destination folder.
public struct TransferConflict: Identifiable, Sendable {
    /// The file's position in the plan.
    public let id: Int
    public let name: String
    public let source: FileInfo
    public let existing: FileInfo

    public init(id: Int, name: String, source: FileInfo, existing: FileInfo) {
        self.id = id
        self.name = name
        self.source = source
        self.existing = existing
    }
}

/// Something that was not copied, and why.
public struct TransferProblem: Sendable, Equatable {
    public let name: String
    public let reason: String

    public init(name: String, reason: String) {
        self.name = name
        self.reason = reason
    }
}

/// Everything a transfer will create, worked out before anything is written.
struct TransferPlan: Sendable {
    struct Folder: Sendable {
        let destination: TransferPath
        let name: String
        let permissions: UInt32
        let depth: Int
    }

    struct File: Sendable {
        let source: TransferPath
        var destination: TransferPath
        let name: String
        let info: FileInfo
        /// The file that already has this name, if any.
        let existing: FileInfo?
        var replaces = false
    }

    /// Folders that do not exist yet, parents before children.
    private(set) var folders: [Folder] = []
    private(set) var files: [File] = []
    private(set) var problems: [TransferProblem] = []
    private(set) var skippedCount = 0
    /// Names of the partial copies that the destination folders held when they were listed.
    /// Each name has the source file in it, so the folder does not matter.
    private(set) var partialNames: Set<[UInt8]> = []
    private let ignoresCase: Bool
    /// The names in use in each destination folder, including those this plan adds.
    private var usedNames: [TransferPath: Set<[UInt8]>] = [:]
    /// Existing files and folders that an item of this plan is already matched with. Two source
    /// names that differ only in case match the same one on a Mac; the second gets its own name.
    private var matched: Set<TransferPath> = []

    var conflicts: [TransferConflict] {
        files.enumerated().compactMap { index, file in
            file.existing.map { TransferConflict(id: index, name: file.name, source: file.info, existing: $0) }
        }
    }

    /// Applies the user's choices. A conflict without a choice is skipped.
    mutating func resolve(_ choices: [Int: ConflictChoice]) {
        var kept: [File] = []
        for (index, original) in files.enumerated() {
            var file = original
            if file.existing != nil {
                switch choices[index] ?? .skip {
                case .skip:
                    skippedCount += 1
                    continue
                case .replace:
                    file.replaces = true
                case .keepBoth:
                    let folder = file.destination.parent
                    file.destination = folder.appending(claimFreeName(file.destination.name, in: folder))
                }
            }
            kept.append(file)
        }
        files = kept
    }

    // MARK: - Building

    private struct PendingFolder {
        let source: TransferPath
        let destination: TransferPath
        let destinationExists: Bool
        let name: String
        let depth: Int
    }

    private struct Listing: Sendable {
        let source: Result<[DirectoryEntry], Error>
        let destination: Result<[DirectoryEntry], Error>
    }

    /// Looks through `sources` and the destination. `onFound` gets the number of files so far.
    static func scan(
        sources: [TransferPath],
        from source: any WritableFileSide,
        to destinationFolder: TransferPath,
        on destination: any WritableFileSide,
        onFound: @Sendable (Int) -> Void
    ) async throws -> TransferPlan {
        var plan = TransferPlan(ignoresCase: destination.ignoresCase(in: destinationFolder))
        var queue: [PendingFolder] = []
        let existing = plan.claim(try await destination.list(destinationFolder), in: destinationFolder)
        for path in sources {
            let name = path.name
            let label = String(decoding: name, as: UTF8.self)
            do {
                let info = try await source.info(path, followLinks: true)
                plan.add(
                    path, storedName: destination.storedName(name), label: label, info: info,
                    isChosen: true, isLink: false, into: destinationFolder, existing: existing, depth: 0, queue: &queue
                )
            } catch {
                try plan.record(error, for: label)
            }
        }

        while !queue.isEmpty {
            try Task.checkCancellation()
            // Several folders at once: each takes a few round trips to list.
            let batch = Array(queue.prefix(8))
            queue.removeFirst(batch.count)
            let listings = await withTaskGroup(of: (Int, Listing).self) { group in
                for (index, folder) in batch.enumerated() {
                    group.addTask {
                        (index, Listing(
                            source: await Self.capture { try await source.list(folder.source) },
                            destination: await Self.capture {
                                folder.destinationExists ? try await destination.list(folder.destination) : []
                            }
                        ))
                    }
                }
                var results: [Int: Listing] = [:]
                for await (index, listing) in group { results[index] = listing }
                return results
            }
            for (index, folder) in batch.enumerated() {
                guard let listing = listings[index] else { continue }
                do {
                    let entries = try listing.source.get()
                    let existing = plan.claim(try listing.destination.get(), in: folder.destination)
                    for entry in entries.sorted(by: { $0.name.lexicographicallyPrecedes($1.name) }) {
                        plan.add(
                            folder.source.appending(entry.name),
                            storedName: destination.storedName(entry.name),
                            label: folder.name + "/" + entry.displayName,
                            info: entry.resolved,
                            isChosen: false,
                            isLink: entry.info.kind == .symlink,
                            into: folder.destination,
                            existing: existing,
                            depth: folder.depth,
                            queue: &queue
                        )
                    }
                } catch {
                    try plan.record(error, for: folder.name)
                }
            }
            onFound(plan.files.count)
        }
        return plan
    }

    private init(ignoresCase: Bool) {
        self.ignoresCase = ignoresCase
    }

    private static func capture<T>(_ body: () async throws -> T) async -> Result<T, Error> {
        do { return .success(try await body()) } catch { return .failure(error) }
    }

    /// Notes a problem with one item. A lost connection or a cancelled job is not about the item.
    private mutating func record(_ error: Error, for name: String) throws {
        if error is CancellationError { throw error }
        if let sftpError = error as? SftpError, sftpError.isConnectionLost { throw error }
        problems.append(TransferProblem(name: name, reason: error.localizedDescription))
    }

    private mutating func add(
        _ path: TransferPath,
        storedName: [UInt8],
        label: String,
        info: FileInfo?,
        isChosen: Bool,
        isLink: Bool,
        into folder: TransferPath,
        existing: [[UInt8]: DirectoryEntry],
        depth: Int,
        queue: inout [PendingFolder]
    ) {
        func problem(_ reason: String) {
            problems.append(TransferProblem(name: label, reason: reason))
        }
        guard let info else {
            return problem(isChosen ? "It is no longer there." : "The link points to something that does not exist.")
        }
        let present = existing[key(storedName)]
        switch info.kind {
        case .directory:
            // Following links to folders inside a folder could copy the same files many times,
            // or never end.
            if isLink { return problem("Links to folders are not copied.") }
            var destination: TransferPath?
            if let present {
                guard present.resolved?.kind == .directory else {
                    return problem("A file with this folder's name is already there.")
                }
                let existingFolder = folder.appending(present.name)
                if matched.insert(existingFolder).inserted { destination = existingFolder }
            }
            let exists = destination != nil
            let target = destination ?? folder.appending(claimFreeName(storedName, in: folder))
            if !exists {
                folders.append(Folder(
                    destination: target, name: label, permissions: info.permissions & 0o755 | 0o700, depth: depth
                ))
            }
            queue.append(PendingFolder(
                source: path, destination: target, destinationExists: exists, name: label, depth: depth + 1
            ))
        case .file:
            if let present {
                guard let target = present.resolved else {
                    return problem("A broken link with this name is already there.")
                }
                guard target.kind == .file else {
                    return problem("A folder with this file's name is already there.")
                }
                let destination = folder.appending(present.name)
                if matched.insert(destination).inserted {
                    files.append(File(source: path, destination: destination, name: label, info: info, existing: target))
                    return
                }
            }
            let name = claimFreeName(storedName, in: folder)
            files.append(File(source: path, destination: folder.appending(name), name: label, info: info, existing: nil))
        case .symlink, .other:
            problem("It is not a regular file or folder.")
        }
    }

    /// Marks the names in an existing folder as used and returns its entries by name.
    private mutating func claim(_ entries: [DirectoryEntry], in folder: TransferPath) -> [[UInt8]: DirectoryEntry] {
        let byName = Dictionary(entries.map { (key($0.name), $0) }, uniquingKeysWith: { first, _ in first })
        usedNames[folder, default: []].formUnion(byName.keys)
        let prefix = Array(TransferJob.partialPrefix.utf8), suffix = Array(TransferJob.partialSuffix.utf8)
        for entry in entries where entry.name.starts(with: prefix) && entry.name.reversed().starts(with: suffix.reversed()) {
            partialNames.insert(entry.name)
        }
        return byName
    }

    /// `name`, or `name 2`, `name 3` and so on if it is taken. The result is marked as used.
    private mutating func claimFreeName(_ name: [UInt8], in folder: TransferPath) -> [UInt8] {
        var candidate = name
        var number = 2
        while usedNames[folder, default: []].contains(key(candidate)) {
            candidate = Self.numbered(name, number)
            number += 1
        }
        usedNames[folder, default: []].insert(key(candidate))
        return candidate
    }

    /// `photo.jpg` becomes `photo 2.jpg`; `.profile` becomes `.profile 2`.
    static func numbered(_ name: [UInt8], _ number: Int) -> [UInt8] {
        let suffix = Array(" \(number)".utf8)
        guard let dot = name.lastIndex(of: UInt8(ascii: ".")), dot > 0 else { return name + suffix }
        return Array(name[..<dot]) + suffix + Array(name[dot...])
    }

    private func key(_ name: [UInt8]) -> [UInt8] {
        guard ignoresCase else { return name }
        return Array(String(decoding: name, as: UTF8.self).precomposedStringWithCanonicalMapping.lowercased().utf8)
    }
}
