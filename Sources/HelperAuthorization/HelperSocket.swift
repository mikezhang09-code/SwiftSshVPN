import Foundation
import Darwin

/// Socket-level request framing for the privileged helper's `AF_UNIX` control socket.
///
/// The helper's socket is reachable by more than one local process, so a peer that connects
/// and then stalls must never be able to pin a handler thread. Every accepted descriptor gets
/// kernel-level send/receive timeouts, reads are bounded by both a byte ceiling and a wall-clock
/// deadline, and the daemon caps how many handlers may run at once.
public enum HelperSocket {
    /// Maximum handlers running concurrently. Beyond this the daemon sheds new connections
    /// instead of queueing threads that a stalled peer could hold indefinitely.
    public static let maxConcurrentClients = 16

    /// Per-`read`/`write` kernel timeout. A stalled peer trips this and yields `EAGAIN`.
    public static let ioTimeoutSeconds: Double = 2.0

    /// Wall-clock ceiling for assembling one request, across however many reads it takes.
    public static let requestDeadlineSeconds: Double = 5.0

    /// How long a `move_vps` request waits for `vpn-helper.sh`, which answers within a second
    /// unless it is in the middle of a network change.
    public static let vpsMoveWaitSeconds: Double = 10.0

    /// `start` requests can carry the bundled China IPv4 bypass list (~5,500 CIDRs, >100 KB as JSON)
    /// plus custom CIDRs, so the ceiling must comfortably exceed that while still bounding memory.
    public static let maxRequestBytes = 2_097_152

    /// Applies `SO_RCVTIMEO`/`SO_SNDTIMEO` so a blocking `read`/`write` on `fd` cannot wait
    /// forever, plus `SO_NOSIGPIPE` so writing to a peer that has gone away fails with `EPIPE`
    /// rather than raising a signal.
    ///
    /// Returns whether both timeouts were accepted; `SO_NOSIGPIPE` is best-effort.
    @discardableResult
    public static func applyIoTimeouts(fd: Int32, seconds: Double = ioTimeoutSeconds) -> Bool {
        var noSigPipe: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))

        let whole = seconds < 0 ? 0 : floor(seconds)
        var tv = timeval(
            tv_sec: Int(whole),
            tv_usec: suseconds_t(((seconds < 0 ? 0 : seconds) - whole) * 1_000_000)
        )
        let size = socklen_t(MemoryLayout<timeval>.size)
        let rcv = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, size)
        let snd = setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, size)
        return rcv == 0 && snd == 0
    }

    /// Reads one newline-terminated request from `fd`, returning the payload without its newline.
    ///
    /// Returns `nil` when the deadline passes, the byte ceiling is exceeded, the peer disconnects
    /// without sending anything, or the descriptor errors. Requires `applyIoTimeouts(fd:)` to have
    /// been applied first, otherwise a silent peer blocks in `read` and the deadline is never
    /// re-checked.
    public static func readRequestLine(
        fd: Int32,
        maxBytes: Int = maxRequestBytes,
        deadline: Date
    ) -> Data? {
        var accumulated = Data()
        var buf = [UInt8](repeating: 0, count: 4096)

        while Date() < deadline {
            let n = buf.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, $0.count) }
            if n > 0 {
                accumulated.append(contentsOf: buf[..<n])
                if let newline = accumulated.firstIndex(of: 0x0a) {
                    return Data(accumulated[..<newline])
                }
                if accumulated.count >= maxBytes {
                    return nil
                }
                continue
            }
            if n == 0 {
                // Peer closed cleanly; accept a final request that omitted its newline.
                return accumulated.isEmpty ? nil : accumulated
            }
            let err = errno
            if err == EINTR || err == EAGAIN || err == EWOULDBLOCK {
                // `EAGAIN` is the receive timeout firing: fall through to the deadline check.
                continue
            }
            return nil
        }
        return nil
    }

    /// Writes `payload` followed by a newline, giving up on error. Partial writes are retried
    /// within the descriptor's send timeout.
    public static func writeResponseLine(fd: Int32, payload: Data) {
        var out = payload
        out.append(0x0a)
        var sent = 0
        out.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            while sent < out.count {
                let w = Darwin.write(fd, base.advanced(by: sent), out.count - sent)
                if w > 0 {
                    sent += w
                    continue
                }
                let err = errno
                if err == EINTR { continue }
                return
            }
        }
    }
}
