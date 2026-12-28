import Foundation

/// Hands out the pieces of one file to the connections that copy it together.
///
/// Pieces go out in order, and none starts more than `window` bytes after the first piece that is
/// not written yet. So however the connections finish, everything before
/// `partial size - window` has been written, and a later attempt can continue from there.
final class SplitCopy: @unchecked Sendable {
    let start: UInt64
    let size: UInt64
    private let piece: UInt64
    private let window: UInt64

    private let lock = NSLock()
    private var next: UInt64
    /// Pieces handed out and not fully written: start → bytes still to write.
    private var unwritten: [UInt64: UInt64] = [:]
    private var written: UInt64 = 0

    init(start: UInt64, size: UInt64, piece: Int, window: UInt64) {
        self.start = start
        self.size = size
        self.piece = UInt64(max(piece, 1))
        self.window = max(window, UInt64(max(piece, 1)))
        next = start
    }

    enum Next: Equatable {
        case piece(offset: UInt64, count: Int)
        /// The window is full: wait for other connections to finish theirs.
        case wait
        /// Every piece has been handed out.
        case finished
    }

    func take() -> Next {
        lock.withLock {
            guard next < size else { return .finished }
            let count = min(piece, size - next)
            let first = unwritten.keys.min() ?? next
            guard next + count <= first + window else { return .wait }
            let offset = next
            unwritten[offset] = count
            next += count
            return .piece(offset: offset, count: Int(count))
        }
    }

    /// Records `count` bytes written at `offset`, all inside one piece. Returns how much of the
    /// file is written now, `start` included.
    @discardableResult
    func wrote(at offset: UInt64, count: Int) -> UInt64 {
        lock.withLock {
            let pieceStart = start + (offset - start) / piece * piece
            if let left = unwritten[pieceStart] {
                let remaining = left - min(left, UInt64(count))
                unwritten[pieceStart] = remaining == 0 ? nil : remaining
                written += UInt64(count)
            }
            return start + written
        }
    }

    var isComplete: Bool { lock.withLock { next >= size && unwritten.isEmpty } }
}
