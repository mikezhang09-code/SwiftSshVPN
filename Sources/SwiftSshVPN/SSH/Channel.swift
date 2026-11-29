import Foundation
import CSSH

/// A raw libssh2 channel pointer being handed out of `SessionActor`.
///
/// `OpaquePointer` is not `Sendable`, so returning one directly from an actor method is a
/// concurrency violation. The pointer is safe to move between contexts here only because every
/// libssh2 call made on it is serialized back through `SessionActor`; the wrapper exists to make
/// that reasoning explicit rather than to add safety the raw pointer lacks.
public struct LibsshChannelHandle: @unchecked Sendable {
    public let raw: OpaquePointer

    public init(_ raw: OpaquePointer) {
        self.raw = raw
    }
}

public final class Channel: Equatable, @unchecked Sendable {
    var channelHandle: OpaquePointer
    weak var sessionActor: SessionActor?
    weak var session: Session?
    var buffer: UnsafeMutablePointer<Int8>
    var bufferError: UnsafeMutablePointer<Int8>
    let bufferSize = 64 * 1024
    var readCallback: (Channel, Data?, Data?, Bool) async -> Void
    var type: String

    init(
        session: Session,
        channelHandle: OpaquePointer,
        readCallback: @escaping (Channel, Data?, Data?, Bool) async -> Void,
        type: String
    ) {
        self.channelHandle = channelHandle
        self.sessionActor = session.sessionActor
        self.session = session
        self.readCallback = readCallback
        self.type = type
        self.buffer = UnsafeMutablePointer<Int8>.allocate(capacity: bufferSize)
        self.bufferError = UnsafeMutablePointer<Int8>.allocate(capacity: bufferSize)
        libssh2_channel_set_blocking(channelHandle, 0)
    }

    deinit {
        buffer.deallocate()
        bufferError.deallocate()
        if let s = sessionActor {
            let t = channelHandle
            Task {
                await s.free(channelHandle: t)
            }
        }
    }

    public static func == (lhs: Channel, rhs: Channel) -> Bool {
        lhs.channelHandle == rhs.channelHandle
    }

    func ping() async -> Bool {
        guard let sessionActor else {
            await readCallback(self, nil, nil, true)
            return false
        }
        var eof = true
        let pair = await sessionActor.ping(channel: self, eofDetected: &eof)
        if pair != nil || eof {
            await readCallback(self, pair?.0, pair?.1, eof)
        }
        return !eof
    }

    func close() async {
        await sessionActor?.close(channel: self)
    }

    func send(_ data: Data, callback: @escaping (Int) -> Void) async {
        guard let sessionActor else {
            callback(-1)
            return
        }
        await sessionActor.send(channel: self, data: data, callback: callback)
    }
}
