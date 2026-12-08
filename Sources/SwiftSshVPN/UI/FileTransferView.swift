import SwiftUI
import AppKit
import FileTransfer

/// Files on this Mac on the left, files on the VPS on the right, the transfer at the bottom.
struct FileTransferWindowView: View {
    @ObservedObject var model: FileTransferModel
    @ObservedObject private var status: TransferStatusModel

    init(model: FileTransferModel) {
        self.model = model
        status = model.status
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                FilePaneView(
                    pane: model.mac, title: "This Mac", icon: "laptopcomputer",
                    copyTitle: "Copy to VPS", canCopy: !status.isBusy,
                    copy: { model.copySelection(.upload) }
                )
                CopyButtons(model: model, status: status, mac: model.mac, server: model.server)
                FilePaneView(
                    pane: model.server, title: model.profile.map(FileTransferModel.serverName) ?? "No VPS selected",
                    icon: "server.rack", copyTitle: "Copy to This Mac", canCopy: !status.isBusy,
                    copy: { model.copySelection(.download) }
                )
            }
            Divider()
            TransferStatusView(model: model, status: status)
        }
        .frame(minWidth: 900, minHeight: 420)
        .navigationTitle(model.profile.map { "Files — \($0.name)" } ?? "Files")
        .sheet(item: Binding(
            get: { status.question },
            set: { if $0 == nil { status.answerQuestion(nil) } }
        )) { question in
            ConflictSheet(conflicts: question.conflicts) { status.answerQuestion($0) }
        }
    }
}

private struct CopyButtons: View {
    let model: FileTransferModel
    @ObservedObject var status: TransferStatusModel
    @ObservedObject var mac: FilePaneModel
    @ObservedObject var server: FilePaneModel

    private var bothOpen: Bool { mac.folder != nil && server.folder != nil && !status.isBusy }

    var body: some View {
        VStack(spacing: 12) {
            button("arrow.right", "Copy the selected items to the VPS", enabled: !mac.selection.isEmpty) {
                model.copySelection(.upload)
            }
            button("arrow.left", "Copy the selected items to this Mac", enabled: !server.selection.isEmpty) {
                model.copySelection(.download)
            }
        }
        .padding(.horizontal, 8)
    }

    private func button(_ icon: String, _ help: String, enabled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon).frame(width: 22, height: 22)
        }
        .disabled(!enabled || !bothOpen)
        .help(help)
        .accessibilityLabel(help)
    }
}

private struct FilePaneView: View {
    @ObservedObject var pane: FilePaneModel
    let title: String
    let icon: String
    let copyTitle: String
    let canCopy: Bool
    let copy: () -> Void

    var body: some View {
        VStack(spacing: 6) {
            HStack {
                Label(title, systemImage: icon)
                    .font(.headline)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer()
                if pane.isLoading { ProgressView().controlSize(.small) }
            }
            .frame(height: 20)
            HStack(spacing: 4) {
                iconButton("chevron.up", "Open the enclosing folder") { pane.openParent() }
                    .disabled(pane.folder == nil || pane.folder?.parent == pane.folder)
                iconButton("house", "Open the home folder") { pane.openHome() }
                TextField("Folder", text: $pane.pathText)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit { pane.openTypedPath() }
                iconButton(pane.showsHidden ? "eye" : "eye.slash", pane.showsHidden ? "Hide hidden files" : "Show hidden files") {
                    pane.showsHidden.toggle()
                }
                iconButton("arrow.clockwise", "Reload") { pane.refresh() }
            }
            table
            HStack {
                if let error = pane.errorText {
                    Label(error, systemImage: "exclamationmark.triangle")
                        .foregroundColor(.red)
                        .lineLimit(3)
                        .textSelection(.enabled)
                        .help(error)
                } else {
                    Text(summary).foregroundColor(.secondary)
                }
                Spacer()
            }
            .font(.caption)
            .frame(minHeight: 16)
        }
        .padding(10)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var table: some View {
        Table(pane.rows, selection: $pane.selection, sortOrder: $pane.sortOrder) {
            TableColumn("Name", value: \.name, comparator: .localizedStandard) { row in
                HStack(spacing: 5) {
                    Image(systemName: row.isFolder ? "folder.fill" : "doc")
                        .foregroundColor(row.isFolder ? .accentColor : .secondary)
                        .frame(width: 16)
                    Text(row.name).lineLimit(1).truncationMode(.middle)
                }
                .help(row.name)
            }
            .width(min: 110, ideal: 150)
            TableColumn("Size", value: \.size) { row in
                Text(row.isFolder ? "—" : FileFormat.bytes(row.size))
                    .foregroundColor(.secondary)
                    .monospacedDigit()
            }
            .width(min: 55, ideal: 62, max: 100)
            TableColumn("Modified", value: \.modified) { row in
                Text(FileFormat.date(row.modified)).foregroundColor(.secondary)
            }
            .width(min: 80, ideal: 135, max: 170)
        }
        .contextMenu(forSelectionType: FileRow.ID.self) { ids in
            if !ids.isEmpty {
                Button(copyTitle) {
                    pane.selection = ids
                    copy()
                }
                .disabled(!canCopy)
            }
            Button("Reload") { pane.refresh() }
        } primaryAction: { ids in
            pane.activate(ids)
        }
    }

    private var summary: String {
        guard pane.folder != nil else { return pane.isLoading ? "Connecting…" : "" }
        let items = "\(pane.rows.count) item\(pane.rows.count == 1 ? "" : "s")"
        return pane.selection.isEmpty ? items : "\(pane.selection.count) of \(items) selected"
    }

    private func iconButton(_ icon: String, _ help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) { Image(systemName: icon) }
            .controlSize(.small)
            .help(help)
            .accessibilityLabel(help)
    }
}

private struct TransferStatusView: View {
    let model: FileTransferModel
    @ObservedObject var status: TransferStatusModel
    @State private var showsProblems = false

    var body: some View {
        HStack(spacing: 12) {
            content
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .frame(minHeight: 50)
        .background(Color(NSColor.windowBackgroundColor))
    }

    @ViewBuilder
    private var content: some View {
        switch status.state {
        case .idle:
            Text("Select files or folders, then use an arrow to copy them to the folder on the other side.")
                .font(.callout)
                .foregroundColor(.secondary)
            Spacer()
        case .running(let progress):
            progressView(progress, title: Self.title(progress, status.direction), detail: detail(progress))
            Button("Cancel") { model.cancel() }
        case .interrupted(let progress, let reason):
            progressView(progress, title: "Transfer interrupted", detail: reason)
            Button("Resume") { model.resume() }.buttonStyle(.borderedProminent)
            Button("Cancel") { model.cancel() }
        case .finished(let summary):
            Image(systemName: summary.problems.isEmpty ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                .foregroundColor(summary.problems.isEmpty ? .green : .orange)
            Text(Self.text(summary))
            if !summary.problems.isEmpty {
                Button("Show Details") { showsProblems = true }
                    .popover(isPresented: $showsProblems) { ProblemList(problems: summary.problems) }
            }
            Spacer()
            Button("OK") { model.dismissResult() }
        case .stopped(let text):
            Image(systemName: "xmark.circle").foregroundColor(.secondary)
            Text(text).lineLimit(3).textSelection(.enabled)
            Spacer()
            Button("OK") { model.dismissResult() }
        }
    }

    private func progressView(_ progress: TransferProgress, title: String, detail: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack {
                Text(title).lineLimit(1).truncationMode(.middle)
                Spacer()
                Text(detail).foregroundColor(.secondary).monospacedDigit().lineLimit(1).help(detail)
            }
            .font(.callout)
            if progress.bytesTotal > 0 {
                ProgressView(value: min(1, Double(progress.bytesDone) / Double(progress.bytesTotal)))
            } else {
                ProgressView().progressViewStyle(.linear)
            }
        }
    }

    static func title(_ progress: TransferProgress, _ direction: TransferDirection) -> String {
        switch progress.phase {
        case .connecting: return "Connecting…"
        case .scanning: return progress.filesTotal == 0 ? "Looking through the files…" : "Looking through the files… \(progress.filesTotal) found"
        case .reconnecting: return "Connection lost. Reconnecting…"
        case .copying: return (direction == .upload ? "To VPS: " : "To this Mac: ") + progress.currentName
        }
    }

    private func detail(_ progress: TransferProgress) -> String {
        guard progress.phase == .copying || progress.phase == .reconnecting else { return "" }
        var parts = [
            "\(min(progress.filesDone + 1, progress.filesTotal)) of \(progress.filesTotal)",
            "\(FileFormat.bytes(progress.bytesDone)) of \(FileFormat.bytes(progress.bytesTotal))"
        ]
        if progress.phase == .copying, let speed = status.bytesPerSecond {
            parts.append("\(FileFormat.bytes(UInt64(speed)))/s")
            if let left = FileFormat.timeLeft(progress, bytesPerSecond: speed) { parts.append(left) }
        }
        return parts.joined(separator: " · ")
    }

    static func text(_ summary: TransferSummary) -> String {
        var parts = ["\(summary.copied) file\(summary.copied == 1 ? "" : "s") copied"]
        if summary.skipped > 0 { parts.append("\(summary.skipped) skipped") }
        if !summary.problems.isEmpty { parts.append("\(summary.problems.count) not copied") }
        return parts.joined(separator: ", ")
    }
}

private struct ProblemList: View {
    let problems: [TransferProblem]

    var body: some View {
        List(Array(problems.enumerated()), id: \.offset) { _, problem in
            VStack(alignment: .leading, spacing: 1) {
                Text(problem.name)
                Text(problem.reason).font(.caption).foregroundColor(.secondary)
            }
            .textSelection(.enabled)
        }
        .frame(width: 460, height: 260)
    }
}

/// Asks what to do with files whose name is already used at the destination.
struct ConflictSheet: View {
    let conflicts: [TransferConflict]
    let onAnswer: ([Int: ConflictChoice]?) -> Void
    @State private var choices: [Int: ConflictChoice] = [:]

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(conflicts.count == 1 ? "A file with this name already exists" : "\(conflicts.count) files already exist at the destination")
                .font(.headline)
            if conflicts.count > 1 {
                HStack {
                    Text("For all files:")
                    ForEach(ConflictChoice.allCases, id: \.self) { choice in
                        Button(Self.label(choice)) {
                            choices = Dictionary(uniqueKeysWithValues: conflicts.map { ($0.id, choice) })
                        }
                    }
                }
            }
            List(conflicts) { conflict in
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(conflict.name).lineLimit(1).truncationMode(.middle).help(conflict.name)
                        Text("New: \(Self.describe(conflict.source))").font(.caption).foregroundColor(.secondary)
                        Text("Existing: \(Self.describe(conflict.existing))").font(.caption).foregroundColor(.secondary)
                    }
                    Spacer()
                    Picker("", selection: Binding(
                        get: { choices[conflict.id] ?? .skip },
                        set: { choices[conflict.id] = $0 }
                    )) {
                        ForEach(ConflictChoice.allCases, id: \.self) { Text(Self.label($0)).tag($0) }
                    }
                    .labelsHidden()
                    .frame(width: 120)
                }
            }
            .frame(minHeight: 120)
            HStack {
                Spacer()
                Button("Cancel Transfer") { onAnswer(nil) }.keyboardShortcut(.cancelAction)
                Button("Continue") { onAnswer(choices) }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(16)
        .frame(width: 560, height: conflicts.count == 1 ? 240 : 400)
    }

    private static func label(_ choice: ConflictChoice) -> String {
        switch choice {
        case .replace: return "Replace"
        case .skip: return "Skip"
        case .keepBoth: return "Keep Both"
        }
    }

    private static func describe(_ info: FileInfo) -> String {
        "\(FileFormat.bytes(info.size)), \(FileFormat.date(Date(timeIntervalSince1970: TimeInterval(info.modified))))"
    }
}

enum FileFormat {
    /// Decimal units, like Finder.
    static func bytes(_ count: UInt64) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(clamping: count), countStyle: .file)
    }

    static func date(_ date: Date) -> String {
        date.formatted(date: .numeric, time: .shortened)
    }

    static func timeLeft(_ progress: TransferProgress, bytesPerSecond: Double) -> String? {
        guard bytesPerSecond > 1, progress.bytesTotal > progress.bytesDone else { return nil }
        let seconds = Double(progress.bytesTotal - progress.bytesDone) / bytesPerSecond
        if seconds < 60 { return "\(max(1, Int(seconds.rounded()))) s left" }
        if seconds < 3_600 { return "\(Int((seconds / 60).rounded(.up))) min left" }
        return String(format: "%.1f h left", seconds / 3_600)
    }
}
