import Combine
import CommandLineControl
import FileTransfer
import Foundation

/// Serves `swiftsshvpnctl` while Preferences > Allow command-line control is on. It can connect,
/// disconnect, report, export a support bundle and start transfers; it cannot change profiles,
/// credentials or settings.
@MainActor
final class CommandLineControlService {
    private let store: ProfileStore
    private let vpn: VPNManager
    private let files: FileTransferModel
    private var server: ControlServer?
    private var setting: AnyCancellable?

    init(store: ProfileStore, vpn: VPNManager, files: FileTransferModel) {
        self.store = store
        self.vpn = vpn
        self.files = files
        // `$` publishes before the stored value changes; the value it sends is the new one.
        setting = store.$allowCommandLineControl
            .removeDuplicates()
            .sink { [weak self] on in
                Task { @MainActor [weak self] in self?.apply(on) }
            }
    }

    func stop() {
        guard let server else { return }
        self.server = nil
        server.stop()
    }

    private func apply(_ on: Bool) {
        guard on else {
            if server != nil { vpn.appendLog("[CLI] command-line control is off") }
            return stop()
        }
        guard server == nil else { return }
        let path = ControlPaths.socket(supportDirectory: ProfileStore.supportDirectory)
        let server = ControlServer(path: path) { [weak self] request in
            await self?.handle(request) ?? .failure("SwiftSshVPN is quitting.")
        }
        do {
            try server.start()
            self.server = server
            vpn.appendLog("[CLI] command-line control is on: \(path)")
        } catch {
            vpn.appendLog("[CLI] command-line control could not start: \(error.localizedDescription)")
        }
    }

    func handle(_ request: ControlRequest) async -> ControlResponse {
        guard store.allowCommandLineControl else {
            return .failure("Command-line control is off. Turn it on in the app: Preferences > Allow command-line control.")
        }
        switch request.command {
        case .status:
            return ControlResponse(ok: true, status: status())
        case .profiles:
            let selected = store.selectedProfile?.id
            let active = vpn.activeProfileID
            let list = store.profiles.map { profile in
                ControlProfile(
                    name: profile.name,
                    host: FileTransferModel.serverName(profile),
                    mode: profile.vpnAllowed ? profile.proxyMode.rawValue : VPNProfile.sshOnlyLabel,
                    selected: profile.id == selected,
                    active: profile.id == active
                )
            }
            return ControlResponse(ok: true, profiles: list)
        case .connect:
            return connect(request.profile)
        case .disconnect:
            vpn.appendLog("[CLI] disconnect")
            if vpn.state.isConnected || vpn.state.isBusy { vpn.disconnect() }
            return ControlResponse(ok: true, message: "Disconnected.", status: status())
        case .bundle:
            return writeBundle(request.paths?.first)
        case .log:
            let count = max(1, min(request.count ?? 50, 1000))
            return ControlResponse(ok: true, lines: Array(vpn.currentLogLines.suffix(count)))
        case .upload, .download:
            return transfer(request)
        case .exportProfiles:
            return exportProfiles(request)
        case .importProfiles:
            return importProfiles(request)
        }
    }

    // MARK: - Commands

    private struct Refusal: Error {
        let message: String
    }

    private func profile(named name: String?) throws -> VPNProfile {
        guard let name, !name.isEmpty else { throw Refusal(message: "No profile name given.") }
        let matches = store.profiles.filter { $0.name.compare(name, options: .caseInsensitive) == .orderedSame }
        switch matches.count {
        case 1: return matches[0]
        case 0:
            let names = store.profiles.map(\.name).joined(separator: ", ")
            throw Refusal(message: "No profile is named \"\(name)\". Profiles: \(names)")
        default: throw Refusal(message: "More than one profile is named \"\(name)\"; rename one in the app.")
        }
    }

    private func connect(_ name: String?) -> ControlResponse {
        let profile: VPNProfile
        do { profile = try self.profile(named: name) } catch let refusal as Refusal {
            return .failure(refusal.message)
        } catch {
            return .failure(error.localizedDescription)
        }
        vpn.appendLog("[CLI] connect \(profile.name)")
        if let refusal = profile.vpnRefusal {
            vpn.appendLog("[CLI] refused: \(refusal)")
            return ControlResponse(ok: false, message: refusal, status: status())
        }
        let inUse = vpn.state.isConnected || vpn.state.isBusy
        if inUse, vpn.activeProfileID == profile.id {
            let word = vpn.state.isConnected ? "Already connected to" : "Already connecting to"
            return ControlResponse(ok: true, message: "\(word) \(profile.name).", status: status())
        }
        let switching = vpn.state.isConnected
        vpn.connectOrSwitch(to: profile)
        if case .error(let message) = vpn.state {
            return ControlResponse(ok: false, message: message, status: status())
        }
        return ControlResponse(ok: true, message: "\(switching ? "Switching" : "Connecting") to \(profile.name).", status: status())
    }

    private func writeBundle(_ path: String?) -> ControlResponse {
        guard let path, path.hasPrefix("/") else { return .failure("bundle needs a file name.") }
        guard !FileManager.default.fileExists(atPath: path) else {
            return .failure("\(path) already exists; choose another name.")
        }
        do {
            let data = try vpn.exportSupportBundleData()
            try data.write(to: URL(fileURLWithPath: path), options: .withoutOverwriting)
        } catch {
            return .failure("The support bundle could not be written: \(error.localizedDescription)")
        }
        vpn.appendLog("[CLI] support bundle written to \(path)")
        return ControlResponse(ok: true, message: "Support bundle written to \(path).")
    }

    private func exportProfiles(_ request: ControlRequest) -> ControlResponse {
        guard let path = request.paths?.first, path.hasPrefix("/") else { return .failure("export needs a file name.") }
        guard !FileManager.default.fileExists(atPath: path) else {
            return .failure("\(path) already exists; choose another name.")
        }
        var selection: [VPNProfile]?
        if let names = request.names {
            do { selection = try names.map { try profile(named: $0) } } catch let refusal as Refusal {
                return .failure(refusal.message)
            } catch {
                return .failure(error.localizedDescription)
            }
        }
        do {
            let data = try store.exportProfiles(selection)
            try data.write(to: URL(fileURLWithPath: path), options: .withoutOverwriting)
        } catch {
            return .failure("The profiles could not be written: \(error.localizedDescription)")
        }
        let count = selection?.count ?? store.profiles.count
        vpn.appendLog("[CLI] \(count) profile(s) exported to \(path)")
        return ControlResponse(ok: true, message: "\(count) profile(s) written to \(path). Passwords, passphrases and key files are not in it.")
    }

    private func importProfiles(_ request: ControlRequest) -> ControlResponse {
        guard let path = request.paths?.first, path.hasPrefix("/") else { return .failure("import needs a file name.") }
        let policy: ProfileImportPolicy
        switch request.existing ?? .skip {
        case .skip: policy = .skip
        case .replace: policy = .replace
        case .keepBoth: policy = .keepBoth
        }
        let plan: ProfileImportPlan
        do {
            plan = try store.planImport([URL(fileURLWithPath: path)], policy: policy)
        } catch {
            return .failure("\(path) could not be imported: \(error.localizedDescription)")
        }
        if let activeId = vpn.activeProfileID, let active = store.profiles.first(where: { $0.id == activeId }),
           vpn.state.isConnected || vpn.state.isBusy,
           plan.replaced.contains(where: { $0.compare(active.name, options: .caseInsensitive) == .orderedSame }) {
            return .failure("\(active.name) is in use; disconnect before replacing it, or import with --existing skip.")
        }
        do {
            try store.applyImport(plan)
        } catch {
            return .failure("The profiles were imported, but the host keys could not be saved: \(error.localizedDescription)")
        }
        vpn.appendLog("[CLI] imported \(path): \(plan.summary)")
        var lines = plan.added.map { "added: \($0)" } + plan.replaced.map { "replaced: \($0)" }
            + plan.skipped.map { "skipped: \($0)" }
        lines += plan.passedOver.map { "not an export, passed over: \($0)" }
        lines += plan.warnings.map { "warning: \($0)" }
        return ControlResponse(ok: true, message: "Imported: \(plan.summary).", lines: lines)
    }

    private func transfer(_ request: ControlRequest) -> ControlResponse {
        let direction: TransferDirection = request.command == .upload ? .upload : .download
        guard let paths = request.paths, !paths.isEmpty, let destination = request.destination else {
            return .failure("Say what to copy and where to.")
        }
        let profile: VPNProfile
        if let name = request.profile {
            do { profile = try self.profile(named: name) } catch let refusal as Refusal {
                return .failure(refusal.message)
            } catch {
                return .failure(error.localizedDescription)
            }
        } else if let selected = store.selectedProfile {
            profile = selected
        } else {
            return .failure("There is no profile.")
        }
        if direction == .upload, let missing = paths.first(where: { !FileManager.default.fileExists(atPath: $0) }) {
            return .failure("\(missing) does not exist on this Mac.")
        }
        if files.status.isBusy {
            return .failure("Another transfer is running or waiting to be resumed in the Files window.")
        }
        files.choose(profile)
        let choice = Self.conflictChoice(request.existing ?? .skip)
        vpn.appendLog("[CLI] \(request.command.rawValue) \(paths.count) item(s) to \(destination) on \(profile.name)")
        let refused = files.startTransfer(
            direction,
            sources: paths.map { TransferPath($0) },
            destination: TransferPath(destination)
        ) { conflicts in
            Dictionary(uniqueKeysWithValues: conflicts.map { ($0.id, choice) })
        }
        if let refused { return .failure(refused) }
        return ControlResponse(ok: true, message: "Started; follow it with: swiftsshvpnctl wait transfer", status: status())
    }

    nonisolated static func conflictChoice(_ existing: ControlExisting) -> ConflictChoice {
        switch existing {
        case .skip: return .skip
        case .replace: return .replace
        case .keepBoth: return .keepBoth
        }
    }

    // MARK: - Status

    private func status() -> ControlStatus {
        var remoteIP: String?
        var interface: String?
        let state: String
        switch vpn.state {
        case .disconnected: state = "disconnected"
        case .connecting: state = "connecting"
        case .reconnecting: state = "reconnecting"
        case .connected(let utun, let ip, _):
            state = "connected"
            remoteIP = ip
            interface = utun
        case .error: state = "error"
        }
        return ControlStatus(
            state: state,
            detail: vpn.state.statusText,
            profile: vpn.activeProfileName,
            remoteIP: remoteIP,
            interface: interface,
            holdingTunnel: vpn.holdsTunnelForFailover,
            build: BuildInfo.commit,
            transfer: transferStatus()
        )
    }

    private func transferStatus() -> ControlTransfer? {
        let shown = files.status
        let direction = shown.direction == .upload ? "upload" : "download"
        func from(_ progress: TransferProgress, _ state: String, _ detail: String?) -> ControlTransfer {
            ControlTransfer(
                state: state,
                direction: direction,
                filesDone: progress.filesDone,
                filesTotal: progress.filesTotal,
                bytesDone: progress.bytesDone,
                bytesTotal: progress.bytesTotal,
                bytesMoved: progress.bytesMoved,
                detail: detail
            )
        }
        switch shown.state {
        case .idle:
            return nil
        case .running(let progress):
            return from(progress, "running", Self.phaseWord(progress.phase))
        case .interrupted(let progress, let reason):
            return from(progress, "interrupted", reason)
        case .finished(let summary):
            return ControlTransfer(
                state: "finished",
                direction: direction,
                filesDone: summary.copied,
                filesTotal: summary.copied + summary.skipped + summary.problems.count,
                bytesDone: summary.bytesTotal,
                bytesTotal: summary.bytesTotal,
                bytesMoved: summary.bytesMoved,
                filesFailed: summary.problems.count,
                detail: "\(summary.copied) copied, \(summary.skipped) skipped, \(summary.problems.count) not copied"
            )
        case .stopped(let reason):
            return ControlTransfer(state: "stopped", direction: direction, detail: reason)
        }
    }

    nonisolated static func phaseWord(_ phase: TransferProgress.Phase) -> String {
        switch phase {
        case .connecting: return "connecting"
        case .scanning: return "scanning"
        case .copying: return "copying"
        case .reconnecting: return "reconnecting"
        }
    }
}
