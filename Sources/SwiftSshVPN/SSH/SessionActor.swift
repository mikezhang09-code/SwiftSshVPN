import Foundation
import CSSH

typealias socketCbType = @convention(c) (libssh2_socket_t, UnsafeRawPointer, size_t, CInt, UnsafeRawPointer) -> ssize_t
typealias debugCbType = @convention(c) (libssh2_socket_t, CInt, UnsafeRawPointer, CInt, UnsafeRawPointer, CInt, UnsafeRawPointer) -> ()
typealias disconnectCbType = @convention(c) (UnsafeRawPointer, CInt, UnsafePointer<CChar>, CInt, UnsafePointer<CChar>, CInt, UnsafeRawPointer) -> Void

/// Serializes all libssh2 calls for a single SSH session.
actor SessionActor {
    private struct PendingTask {
        let retry: (_ handle: OpaquePointer) -> Bool
        let abort: () -> Void
    }

    var sessionHandle: OpaquePointer?
    private let callbackContext: SessionCallbackContext
    private var aborted = false
    private var tasks: [PendingTask] = []
    private var openInProgress = false
    private var openWaiters: [CheckedContinuation<Void, Never>] = []
    private(set) var lastTunnelError = ""

    init(fakeSetup: Bool) {
        _ = fakeSetup
        self.callbackContext = SessionCallbackContext()
    }

    init(
        send: @escaping socketCbType,
        recv: @escaping socketCbType,
        disconnect: @escaping disconnectCbType,
        debug: @escaping debugCbType,
        callbackContext: SessionCallbackContext,
        opaque: UnsafeMutableRawPointer,
        retHandle: inout OpaquePointer?
    ) {
        self.callbackContext = callbackContext
        libssh2_init(0)
        let handle = libssh2_session_init_ex(nil, nil, nil, opaque)
        sessionHandle = handle
        retHandle = handle

        if let handle {
            libssh2_session_callback_set(handle, LIBSSH2_CALLBACK_DISCONNECT, unsafeBitCast(disconnect, to: UnsafeMutableRawPointer.self))
            libssh2_session_set_blocking(handle, 0)
            libssh2_session_callback_set(handle, LIBSSH2_CALLBACK_SEND, unsafeBitCast(send, to: UnsafeMutableRawPointer.self))
            libssh2_session_callback_set(handle, LIBSSH2_CALLBACK_RECV, unsafeBitCast(recv, to: UnsafeMutableRawPointer.self))
            libssh2_session_callback_set(handle, LIBSSH2_CALLBACK_DEBUG, unsafeBitCast(debug, to: UnsafeMutableRawPointer.self))
            libssh2_keepalive_config(handle, 1, 15)
        }
    }

    deinit {
        if let handle = sessionHandle {
            libssh2_session_free(handle)
            sessionHandle = nil
        }
    }

    private func enqueue(_ task: PendingTask) {
        guard !aborted, let handle = sessionHandle else {
            task.abort()
            return
        }
        if task.retry(handle) {
            tasks.append(task)
        }
    }

    func callSsh(_ callback: @escaping () -> Int32) async -> Int32 {
        await withUnsafeContinuation { c in
            var resumed = false
            let task = PendingTask(
                retry: { _ in
                    let ret = callback()
                    if ret == LIBSSH2_ERROR_EAGAIN {
                        return true
                    }
                    if !resumed {
                        resumed = true
                        c.resume(returning: ret)
                    }
                    return false
                },
                abort: {
                    if !resumed {
                        resumed = true
                        c.resume(returning: LIBSSH2_ERROR_SOCKET_DISCONNECT)
                    }
                }
            )
            enqueue(task)
        }
    }

    func callSshPtr<T>(_ callback: @escaping () -> T?) async -> T? {
        await withUnsafeContinuation { c in
            var resumed = false
            let task = PendingTask(
                retry: { handle in
                    let ret = callback()
                    if ret == nil {
                        let code = libssh2_session_last_errno(handle)
                        if code == LIBSSH2_ERROR_EAGAIN {
                            return true
                        }
                    }
                    if !resumed {
                        resumed = true
                        c.resume(returning: ret)
                    }
                    return false
                },
                abort: {
                    if !resumed {
                        resumed = true
                        c.resume(returning: nil)
                    }
                }
            )
            enqueue(task)
        }
    }

    public func pingTasks() {
        guard !aborted, sessionHandle != nil else {
            abortPendingTasks()
            return
        }
        let copy = tasks
        tasks = []
        for task in copy {
            guard !aborted, let handle = sessionHandle else {
                task.abort()
                continue
            }
            if task.retry(handle) {
                tasks.append(task)
            }
        }
    }

    public func abortPendingTasks() {
        aborted = true
        let pending = tasks
        tasks = []
        for task in pending {
            task.abort()
        }
        openInProgress = false
        let waiters = openWaiters
        openWaiters = []
        for waiter in waiters {
            waiter.resume()
        }
    }

    public func hostKey() -> (key: [Int8], type: Int32)? {
        guard let sessionHandle else { return nil }
        var len = 0
        var type: Int32 = 0
        guard let ptr = libssh2_session_hostkey(sessionHandle, &len, &type) else {
            return nil
        }
        let data = UnsafeBufferPointer(start: ptr, count: len)
        return (data.map { $0 }, type)
    }

    public func handshake() async -> Int32 {
        await callSsh {
            guard let handle = self.sessionHandle else { return LIBSSH2_ERROR_SOCKET_DISCONNECT }
            return libssh2_session_handshake(handle, 0)
        }
    }

    public func userAuthenticationList(username: String) async -> String {
        let ptr = await callSshPtr {
            guard let handle = self.sessionHandle else { return nil as UnsafeMutablePointer<CChar>? }
            return libssh2_userauth_list(handle, username, UInt32(username.utf8.count))
        }
        guard let ptr else { return "" }
        return String(validatingUTF8: ptr) ?? ""
    }

    public var authenticated: Bool {
        guard let sessionHandle else { return false }
        return libssh2_userauth_authenticated(sessionHandle) == 1
    }

    public var lastError: String {
        guard let sessionHandle else { return "Session closed" }
        var dataBuffer: UnsafeMutablePointer<CChar>?
        libssh2_session_last_error(sessionHandle, &dataBuffer, nil, 0)
        if let cstr = dataBuffer {
            return String(validatingUTF8: cstr) ?? "Invalid UTF-8 error string"
        }
        return "No detail provided"
    }

    public func userAuthPassword(username: String, password: String) async -> String? {
        let code = await callSsh {
            guard let handle = self.sessionHandle else { return LIBSSH2_ERROR_SOCKET_DISCONNECT }
            return libssh2_userauth_password_ex(
                handle,
                username,
                UInt32(username.utf8.count),
                password,
                UInt32(password.utf8.count),
                nil
            )
        }
        return authErrorToString(code: code)
    }

    public func userAuthPublicKeyFromFile(
        username: String,
        passPhrase: String,
        publicKeyPath: String?,
        privateKeyPath: String
    ) async -> String? {
        let code = await callSsh {
            guard let handle = self.sessionHandle else { return LIBSSH2_ERROR_SOCKET_DISCONNECT }
            let passPtr = passPhrase.isEmpty ? nil : passPhrase
            return libssh2_userauth_publickey_fromfile_ex(
                handle,
                username,
                UInt32(username.utf8.count),
                publicKeyPath,
                privateKeyPath,
                passPtr
            )
        }
        return authErrorToString(code: code)
    }

    public func userAuthPublicKeyFromMemory(
        username: String,
        passPhrase: String,
        publicKey: String,
        privateKey: String
    ) async -> String? {
        let code = await callSsh {
            guard let handle = self.sessionHandle else { return LIBSSH2_ERROR_SOCKET_DISCONNECT }
            return privateKey.withCString { privPtr in
                publicKey.withCString { pubPtr in
                    libssh2_userauth_publickey_frommemory(
                        handle,
                        username,
                        username.utf8.count,
                        pubPtr,
                        strlen(pubPtr),
                        privPtr,
                        strlen(privPtr),
                        passPhrase
                    )
                }
            }
        }
        return authErrorToString(code: code)
    }

    public func userAuthKeyboardInteractive(username: String) async -> String? {
        let code = await callSsh {
            guard let handle = self.sessionHandle else { return LIBSSH2_ERROR_SOCKET_DISCONNECT }
            return libssh2_userauth_keyboard_interactive_ex(
                handle,
                username,
                UInt32(username.utf8.count)
            ) { _, _, _, _, numPrompts, prompts, responses, abstract in
                guard let abstract, let session = Session.getSession(from: abstract) else { return }
                for i in 0..<Int(numPrompts) {
                    guard let promptI = prompts?[i], let text = promptI.text else { continue }
                    let data = Data(bytes: UnsafeRawPointer(text), count: Int(promptI.length))
                    guard let challenge = String(data: data, encoding: .utf8) else { continue }
                    let answer = session.promptFunc?(challenge) ?? ""
                    let response = answer.withCString {
                        LIBSSH2_USERAUTH_KBDINT_RESPONSE(text: strdup($0), length: UInt32(strlen(answer)))
                    }
                    responses?[i] = response
                }
            }
        }
        return authErrorToString(code: code)
    }

    public func makeKnownHost() -> LibsshKnownHost? {
        guard let sessionHandle, let kh = libssh2_knownhost_init(sessionHandle) else {
            return nil
        }
        return LibsshKnownHost(sessionActor: self, knownHost: kh)
    }

    public func getFingerprintBytes() -> [UInt8]? {
        guard let sessionHandle,
              let hashPointer = libssh2_hostkey_hash(sessionHandle, LIBSSH2_HOSTKEY_HASH_SHA256) else {
            return nil
        }
        let hash = UnsafeRawPointer(hashPointer).assumingMemoryBound(to: UInt8.self)
        return (0..<32).map { hash[$0] }
    }

    public func getBanner() -> String {
        guard let sessionHandle, let banner = libssh2_session_banner_get(sessionHandle) else {
            return ""
        }
        return String(cString: banner)
    }

    public func readFile(knownHost: LibsshKnownHost, filename: String) -> String? {
        let ret = libssh2_knownhost_readfile(knownHost.khHandle, filename, LIBSSH2_KNOWNHOST_FILE_OPENSSH)
        return ret < 0 ? libSsh2ErrorToString(error: ret) : nil
    }

    public func writeFile(knownHost: LibsshKnownHost, filename: String) -> String? {
        let ret = libssh2_knownhost_writefile(knownHost.khHandle, filename, LIBSSH2_KNOWNHOST_FILE_OPENSSH)
        return ret < 0 ? libSsh2ErrorToString(error: ret) : nil
    }

    public func checkKnownHost(
        _ knownHost: LibsshKnownHost,
        hostName: String,
        port: Int32,
        key: [Int8]
    ) -> (status: KnownHostStatus, key: String?) {
        knownHost.check(hostName: hostName, port: port, key: key)
    }

    public func add(
        knownHost: LibsshKnownHost,
        fullhostname: String,
        key: [Int8],
        keyTypeCode: Int32,
        comment: String
    ) async -> String? {
        let empty = ""
        var kcopy = key
        let ret = await callSsh {
            libssh2_knownhost_addc(
                knownHost.khHandle,
                fullhostname,
                empty,
                &kcopy,
                kcopy.count,
                comment,
                comment.utf8.count,
                LIBSSH2_KNOWNHOST_TYPE_PLAIN | LIBSSH2_KNOWNHOST_KEYENC_RAW | keyTypeCode,
                nil
            )
        }
        return ret == 0 ? nil : libSsh2ErrorToString(error: ret)
    }

    @discardableResult
    public func sendKeepalive() -> Int32 {
        guard let sessionHandle, !aborted else { return LIBSSH2_ERROR_SOCKET_DISCONNECT }
        var secondsToNext: Int32 = 0
        return libssh2_keepalive_send(sessionHandle, &secondsToNext)
    }

    public func disconnect(reason: Int32 = SSH_DISCONNECT_BY_APPLICATION, description: String) async {
        if let handle = sessionHandle, !aborted {
            _ = libssh2_session_disconnect_ex(handle, reason, description, "")
        }
        abortPendingTasks()
    }

    public func tunnelTcp(host: String, port: Int32, originatingHost: String, originatingPort: Int32) async -> LibsshChannelHandle? {
        guard !aborted, sessionHandle != nil else {
            return nil
        }
        // libssh2 tracks direct-tcpip open progress on session->open_state (one open at a time per session).
        if openInProgress {
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                openWaiters.append(cont)
            }
        }
        guard !aborted, sessionHandle != nil else {
            return nil
        }
        openInProgress = true
        defer {
            if !openWaiters.isEmpty {
                let next = openWaiters.removeFirst()
                next.resume()
            } else {
                openInProgress = false
            }
        }
        let result = await callSshPtr {
            guard let handle = self.sessionHandle else { return nil as OpaquePointer? }
            return libssh2_channel_direct_tcpip_ex(handle, host, port, originatingHost, originatingPort)
        }
        guard let result else {
            lastTunnelError = lastError
            return nil
        }
        return LibsshChannelHandle(result)
    }

    public func ping(channel: Channel, eofDetected: inout Bool) async -> (Data?, Data?)? {
        guard sessionHandle != nil, !aborted else {
            eofDetected = true
            return nil
        }
        let channelHandle = channel.channelHandle
        let bufferSize = channel.bufferSize
        var data: Data?
        var error: Data?

        func drain(streamId: Int32, buffer: UnsafeMutablePointer<Int8>, into accumulator: inout Data?) {
            while true {
                let ret = libssh2_channel_read_ex(channelHandle, streamId, buffer, bufferSize)
                if ret < 0 {
                    return
                }
                if accumulator == nil {
                    accumulator = Data()
                }
                accumulator?.append(contentsOf: UnsafeRawBufferPointer(start: buffer, count: ret))
                if ret == 0 {
                    return
                }
            }
        }

        drain(streamId: 0, buffer: channel.buffer, into: &data)
        drain(streamId: SSH_EXTENDED_DATA_STDERR, buffer: channel.bufferError, into: &error)
        eofDetected = libssh2_channel_eof(channelHandle) != 0
        if data != nil || error != nil {
            return (data, error)
        }
        return nil
    }

    public func close(channel: Channel) async {
        guard sessionHandle != nil, !aborted else { return }
        _ = await callSsh {
            libssh2_channel_close(channel.channelHandle)
        }
    }

    public func send(channel: Channel, data: Data, callback: @escaping (Int) -> Void) async {
        guard !data.isEmpty, sessionHandle != nil, !aborted else {
            callback(0)
            return
        }
        // Write the full slice cleanly even if libssh2 only accepts a partial chunk before EAGAIN.
        var offset = 0
        while offset < data.count {
            let chunk = data[offset...]
            let ret = await callSsh {
                guard self.sessionHandle != nil, !self.aborted else {
                    return LIBSSH2_ERROR_SOCKET_DISCONNECT
                }
                return chunk.withUnsafeBytes { unsafeBytes in
                    guard let bytes = unsafeBytes.bindMemory(to: CChar.self).baseAddress else {
                        return LIBSSH2_ERROR_INVAL
                    }
                    return Int32(libssh2_channel_write_ex(channel.channelHandle, 0, bytes, chunk.count))
                }
            }
            if ret < 0 {
                callback(Int(ret))
                return
            }
            if ret == 0 {
                break
            }
            offset += Int(ret)
        }
        callback(offset)
    }

    public func free(channelHandle: OpaquePointer) {
        guard sessionHandle != nil else { return }
        libssh2_channel_free(channelHandle)
    }
}

public func authErrorToString(code: CInt) -> String? {
    switch code {
    case 0:
        return nil
    case LIBSSH2_ERROR_ALLOC:
        return "Memory allocation failure"
    case LIBSSH2_ERROR_SOCKET_SEND:
        return "Unable to send data to remote host"
    case LIBSSH2_ERROR_SOCKET_DISCONNECT:
        return "Connection closed during authentication"
    case LIBSSH2_ERROR_PASSWORD_EXPIRED:
        return "Password expired"
    case LIBSSH2_ERROR_AUTHENTICATION_FAILED, LIBSSH2_ERROR_PUBLICKEY_UNVERIFIED:
        return "Authentication failed"
    case LIBSSH2_ERROR_KEYFILE_AUTH_FAILED:
        return "Key file authentication failed (check passphrase or key format)"
    default:
        return "Authentication error (\(libSsh2ErrorToString(error: code)))"
    }
}
