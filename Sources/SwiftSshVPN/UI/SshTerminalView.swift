import SwiftUI
import AppKit
import SwiftTerm

@MainActor
final class SshTerminalController: NSObject, ObservableObject, LocalProcessTerminalViewDelegate {
    @Published var isRunning = false
    @Published var isMultiplexed = false
    @Published var statusText = "Idle"
    @Published var targetDisplay = ""
    @Published var shellPreview = ""
    @Published var windowTitle = "SSH Terminal"

    let terminalView: LocalProcessTerminalView
    private var askpassDir: URL?
    private(set) var activeProfileId: UUID?

    override init() {
        let tv = LocalProcessTerminalView(frame: NSRect(x: 0, y: 0, width: 820, height: 480))
        tv.font = NSFont(name: "Menlo", size: 13) ?? NSFont.monospacedSystemFont(ofSize: 13, weight: .regular)
        tv.nativeBackgroundColor = NSColor(red: 0.08, green: 0.10, blue: 0.13, alpha: 1.0)
        tv.nativeForegroundColor = NSColor(red: 0.90, green: 0.93, blue: 0.96, alpha: 1.0)
        tv.caretColor = NSColor(red: 0.35, green: 0.78, blue: 0.98, alpha: 1.0)
        self.terminalView = tv
        super.init()
        tv.processDelegate = self
    }

    deinit {
        let tv = terminalView
        let dir = askpassDir
        Task { @MainActor in
            if tv.process.running {
                tv.terminate()
            }
            if let dir {
                try? FileManager.default.removeItem(at: dir)
            }
        }
    }

    func connectIfNeeded(using vpn: VPNManager, profile: VPNProfile?) {
        guard let profile else { return }
        if isRunning && activeProfileId == profile.id {
            focusTerminal()
            return
        }
        connect(using: vpn, profile: profile)
    }

    func connect(using vpn: VPNManager, profile: VPNProfile) {
        disconnect()
        guard let spec = vpn.makeSshTerminalLaunchSpec(for: profile) else {
            statusText = "Invalid SSH host or username"
            return
        }

        activeProfileId = spec.profileId
        targetDisplay = spec.displayTarget
        shellPreview = spec.shellCommandPreview
        isMultiplexed = spec.isMultiplexed
        askpassDir = spec.askpassDir
        windowTitle = "SSH — \(spec.displayTarget)"
        statusText = spec.isMultiplexed ? "Connected (shared tunnel)" : "Connected (direct SSH)"
        isRunning = true

        terminalView.startProcess(
            executable: spec.executable,
            args: spec.args,
            environment: spec.environment,
            execName: "ssh"
        )
        focusTerminal()
    }

    func disconnect() {
        if terminalView.process.running {
            terminalView.terminate()
        }
        cleanupAskpass()
        if isRunning {
            isRunning = false
            statusText = "Disconnected"
        }
    }

    func sendCtrlC() {
        guard isRunning else { return }
        terminalView.send(data: [0x03][...])
        focusTerminal()
    }

    func clearScreen() {
        guard isRunning else { return }
        terminalView.send(data: [0x0c][...])
        focusTerminal()
    }

    func focusTerminal() {
        DispatchQueue.main.async { [weak tv = terminalView] in
            guard let tv else { return }
            tv.window?.makeFirstResponder(tv)
        }
    }

    func openInAppleTerminal(profile: VPNProfile, vpn: VPNManager) {
        guard let spec = vpn.makeSshTerminalLaunchSpec(for: profile) else { return }
        if let dir = spec.askpassDir {
            try? FileManager.default.removeItem(at: dir)
        }
        let escaped = spec.shellCommandPreview
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        let script = """
        tell application "Terminal"
            activate
            do script "\(escaped)"
        end tell
        """
        DispatchQueue.global(qos: .userInitiated).async {
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
            proc.arguments = ["-e", script]
            try? proc.run()
        }
    }

    private func cleanupAskpass() {
        if let dir = askpassDir {
            askpassDir = nil
            try? FileManager.default.removeItem(at: dir)
        }
    }

    // MARK: - LocalProcessTerminalViewDelegate

    nonisolated func sizeChanged(source: LocalProcessTerminalView, newCols: Int, newRows: Int) {}

    nonisolated func setTerminalTitle(source: LocalProcessTerminalView, title: String) {
        let clean = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return }
        Task { @MainActor [weak self] in
            self?.windowTitle = clean
        }
    }

    nonisolated func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}

    nonisolated func processTerminated(source: TerminalView, exitCode: Int32?) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.cleanupAskpass()
            self.isRunning = false
            self.isMultiplexed = false
            if let exitCode {
                self.statusText = exitCode == 0 ? "Session closed" : "Exited (code \(exitCode))"
            } else {
                self.statusText = "Session ended"
            }
        }
    }
}

private struct SwiftTermHostView: NSViewRepresentable {
    let terminalView: LocalProcessTerminalView

    func makeNSView(context: Context) -> LocalProcessTerminalView {
        terminalView
    }

    func updateNSView(_ nsView: LocalProcessTerminalView, context: Context) {}
}

struct SshTerminalWindowView: View {
    @ObservedObject var store: ProfileStore
    @ObservedObject var vpn: VPNManager
    let files: FileTransferModel

    @StateObject private var controller = SshTerminalController()
    @Environment(\.openWindow) private var openWindow

    /// The VPS the shell is on, or the selected one while no shell runs.
    private var filesProfile: VPNProfile? {
        if controller.isRunning, let id = controller.activeProfileId,
           let profile = store.profiles.first(where: { $0.id == id }) {
            return profile
        }
        return store.selectedProfile
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Circle()
                    .fill(controller.isRunning ? (controller.isMultiplexed ? Color.green : Color.blue) : Color.secondary)
                    .frame(width: 8, height: 8)

                VStack(alignment: .leading, spacing: 1) {
                    Text(controller.targetDisplay.isEmpty ? (store.selectedProfile.map { "\($0.username)@\($0.hostname):\(String($0.port))" } ?? "No VPS Selected") : controller.targetDisplay)
                        .font(.system(.subheadline, design: .monospaced).bold())
                    Text(controller.statusText)
                        .font(.caption)
                        .foregroundColor(.secondary)
                }

                Spacer()

                if controller.isRunning {
                    Button("Ctrl+C") {
                        controller.sendCtrlC()
                    }
                    .controlSize(.small)

                    Button("Clear") {
                        controller.clearScreen()
                    }
                    .controlSize(.small)
                }

                if let filesProfile {
                    Button {
                        files.choose(filesProfile)
                        openWindow(id: "ssh-files")
                    } label: {
                        Label("Files", systemImage: "folder")
                    }
                    .help("Copy files between this Mac and the VPS")
                    .controlSize(.small)
                }

                if let profile = store.selectedProfile {
                    if !controller.shellPreview.isEmpty {
                        Button {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(controller.shellPreview, forType: .string)
                        } label: {
                            Image(systemName: "doc.on.doc")
                        }
                        .help("Copy SSH command")
                        .controlSize(.small)
                    }

                    Button {
                        controller.openInAppleTerminal(profile: profile, vpn: vpn)
                    } label: {
                        Label("Terminal.app", systemImage: "macwindow")
                    }
                    .controlSize(.small)

                    Button(controller.isRunning ? "Reconnect" : "Connect Shell") {
                        controller.connect(using: vpn, profile: profile)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)

                    if controller.isRunning {
                        Button("Close Shell") {
                            controller.disconnect()
                        }
                        .controlSize(.small)
                    }
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(Color(NSColor.windowBackgroundColor))

            Divider()

            if store.selectedProfile == nil {
                VStack(spacing: 10) {
                    Text("No VPS profile selected")
                        .font(.headline)
                    Text("Add and select a VPS profile in the main window first.")
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                SwiftTermHostView(terminalView: controller.terminalView)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Color(red: 0.08, green: 0.10, blue: 0.13))
            }
        }
        .frame(minWidth: 640, minHeight: 400)
        .navigationTitle(controller.windowTitle)
        .onAppear {
            controller.connectIfNeeded(using: vpn, profile: store.selectedProfile)
        }
        .onDisappear {
            controller.disconnect()
        }
    }
}
