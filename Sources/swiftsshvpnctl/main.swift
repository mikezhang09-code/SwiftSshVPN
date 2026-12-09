import CommandLineControl
import Foundation

// Controls a running SwiftSshVPN. The app must have Preferences > Allow command-line control on.
// SWIFTSSHVPN_CONTROL_SOCKET names another socket, for tests.

setvbuf(stdout, nil, _IOLBF, 0)

let socketPath = ProcessInfo.processInfo.environment["SWIFTSSHVPN_CONTROL_SOCKET"] ?? ControlPaths.defaultSocket

func fail(_ message: String, _ code: Int32) -> Never {
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(code)
}

func parseArguments() -> ControlInvocation {
    do {
        return try ControlArguments.parse(
            Array(CommandLine.arguments.dropFirst()),
            currentDirectory: FileManager.default.currentDirectoryPath
        )
    } catch let error as ControlUsageError {
        if error.message.isEmpty {
            print(ControlArguments.usage)
            exit(0)
        }
        fail("\(error.message)\n\n\(ControlArguments.usage)", 2)
    } catch {
        fail(error.localizedDescription, 2)
    }
}

let invocation = parseArguments()

func send(_ request: ControlRequest) -> ControlResponse {
    do {
        return try ControlClient.send(request, to: socketPath)
    } catch ControlSocketError.notListening {
        fail(ControlSocketError.notListening.localizedDescription, 3)
    } catch {
        fail(error.localizedDescription, 1)
    }
}

func printJSON<T: Encodable>(_ value: T) {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    if let data = try? encoder.encode(value) { print(String(decoding: data, as: UTF8.self)) }
}

func size(_ bytes: UInt64) -> String {
    ByteCountFormatter.string(fromByteCount: Int64(clamping: bytes), countStyle: .file)
}

func describe(_ status: ControlStatus) -> String {
    var lines = ["state: \(status.state)"]
    if let profile = status.profile { lines.append("profile: \(profile)") }
    if let remote = status.remoteIP { lines.append("vps: \(remote)") }
    if let interface = status.interface { lines.append("interface: \(interface)") }
    if status.holdingTunnel { lines.append("holding tunnel: yes (failover; traffic is blocked)") }
    lines.append("detail: \(status.detail)")
    if let transfer = status.transfer {
        var line = "transfer: \(transfer.state)"
        if let direction = transfer.direction { line += " \(direction)" }
        if transfer.filesTotal > 0 { line += ", \(transfer.filesDone)/\(transfer.filesTotal) files" }
        if transfer.bytesTotal > 0 { line += ", \(size(transfer.bytesDone)) of \(size(transfer.bytesTotal))" }
        if let detail = transfer.detail { line += " (\(detail))" }
        lines.append(line)
    }
    lines.append("build: \(status.build)")
    return lines.joined(separator: "\n")
}

func show(_ response: ControlResponse) {
    if invocation.json { return printJSON(response) }
    if let profiles = response.profiles {
        for profile in profiles {
            let mark = profile.active ? "*" : " "
            let selected = profile.selected ? "  (selected)" : ""
            print("\(mark) \(profile.name)  \(profile.host)  \(profile.mode)\(selected)")
        }
    }
    if let lines = response.lines { lines.forEach { print($0) } }
    if let message = response.message { print(message) }
    if response.profiles == nil, response.lines == nil, response.message == nil, let status = response.status {
        print(describe(status))
    }
}

if let request = invocation.request {
    let response = send(request)
    guard response.ok else {
        if invocation.json { printJSON(response) }
        fail(response.message ?? "The app refused.", 1)
    }
    guard invocation.wait != nil else {
        show(response)
        exit(0)
    }
    if !invocation.json, let message = response.message { print(message) }
}

guard let target = invocation.wait else { exit(0) }
let start = Date()
let deadline = start.addingTimeInterval(invocation.waitSeconds)
// A state that cannot be reached must be seen three times in a row: a failover can pass
// through an error on its way to the next VPS.
var failedInARow = 0
while true {
    let response = send(ControlRequest(command: .status))
    guard let status = response.status else { fail(response.message ?? "The app sent no status.", 1) }
    let waited = String(format: "%.0f s", Date().timeIntervalSince(start))
    switch ControlWait.outcome(target, status) {
    case .reached:
        if invocation.json { printJSON(response) } else { print(describe(status) + "\nwaited: \(waited)") }
        exit(0)
    case .failed(let reason):
        failedInARow += 1
        if failedInARow >= 3 {
            if invocation.json { printJSON(response) } else { print(describe(status)) }
            fail("Gave up after \(waited): \(reason)", 1)
        }
    case .keepWaiting:
        failedInARow = 0
    }
    if Date() >= deadline {
        if invocation.json { printJSON(response) } else { print(describe(status)) }
        fail("Still not there after \(waited); the state is \(status.state).", 4)
    }
    Thread.sleep(forTimeInterval: 1)
}
