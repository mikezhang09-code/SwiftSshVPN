import Foundation
import CSSH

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
