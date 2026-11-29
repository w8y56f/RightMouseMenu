import SwiftUI

struct FileUsageTarget: Equatable, Sendable {
    let url: URL
    private let device: dev_t
    private let inode: ino_t

    init(_ url: URL) throws {
        var info = stat()
        guard url.isFileURL, lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
            throw FileUsage.Failure.changedFile
        }
        self.url = url
        device = info.st_dev
        inode = info.st_ino
    }

    func verify() throws {
        guard try FileUsageTarget(url) == self else { throw FileUsage.Failure.changedFile }
    }
}

struct FileUsageProcess: Identifiable, Sendable {
    struct Identity: Equatable, Sendable {
        let uid: uid_t
        let startSeconds: UInt64
        let startMicroseconds: UInt64

        init?(_ pid: pid_t) {
            var info = proc_bsdinfo()
            let size = Int32(MemoryLayout<proc_bsdinfo>.size)
            guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
            uid = info.pbi_uid
            startSeconds = info.pbi_start_tvsec
            startMicroseconds = info.pbi_start_tvusec
        }
    }

    let id: pid_t
    let name: String
    var access: Set<String> = []
    var locks: Set<String> = []
    let identity: Identity?

    var canTerminate: Bool { id > 1 && id != getpid() && identity?.uid == getuid() }
}

enum FileUsage {
    enum Failure: LocalizedError {
        case changedFile, changedProcess, queryFailed, timedOut, permissionDenied, signalFailed

        var key: String {
            switch self {
            case .changedFile: "The file is no longer available or has been replaced."
            case .changedProcess: "The process has changed or no longer uses this file."
            case .queryFailed: "Could not look up file usage."
            case .timedOut: "The file usage lookup timed out."
            case .permissionDenied: "You do not have permission to end this process."
            case .signalFailed: "Could not request that the process exit."
            }
        }

        var errorDescription: String? { SharedSettings.localized(key) }
    }

    static func query(_ target: FileUsageTarget) throws -> [FileUsageProcess] {
        try target.verify()
        let output: String
        do {
            output = try LsofQuery.run(["-F0pcfal", "--", target.url.path])
        } catch LsofQuery.Failure.timeout {
            throw Failure.timedOut
        } catch {
            throw Failure.queryFailed
        }
        try target.verify()

        var processes: [pid_t: FileUsageProcess] = [:]
        var current: pid_t?
        for record in output.split(separator: "\n") {
            let fields = record.split(separator: "\0")
            guard let first = fields.first else { continue }
            if first.first == "p" {
                current = pid_t(first.dropFirst())
                if let current {
                    let name = fields.first { $0.first == "c" }.map { String($0.dropFirst()) } ?? ""
                    processes[current] = FileUsageProcess(id: current, name: name, identity: .init(current))
                }
            } else if first.first == "f", let current {
                if let access = fields.first(where: { $0.first == "a" }) {
                    processes[current]?.access.insert(String(access.dropFirst()))
                }
                if let lock = fields.first(where: { $0.first == "l" }) {
                    let mode = lock.dropFirst().trimmingCharacters(in: .whitespaces)
                    if !mode.isEmpty { processes[current]?.locks.insert(mode.lowercased()) }
                }
            }
        }
        return processes.values.sorted { $0.id < $1.id }
    }

    static func terminate(_ selected: FileUsageProcess, using target: FileUsageTarget) throws -> Bool {
        guard selected.canTerminate, let identity = selected.identity else { throw Failure.permissionDenied }
        let current = try query(target)
        guard current.contains(where: { $0.id == selected.id && $0.identity == identity }) else {
            throw Failure.changedProcess
        }
        try target.verify()
        guard FileUsageProcess.Identity(selected.id) == identity else { throw Failure.changedProcess }
        guard kill(selected.id, SIGTERM) == 0 else {
            if errno == EPERM { throw Failure.permissionDenied }
            if errno == ESRCH { throw Failure.changedProcess }
            throw Failure.signalFailed
        }
        for _ in 0..<10 {
            if kill(selected.id, 0) == -1 && errno == ESRCH { return true }
            if let current = FileUsageProcess.Identity(selected.id), current != identity { return true }
            Thread.sleep(forTimeInterval: 0.1)
        }
        return false
    }
}

@MainActor
enum FileUsageWindow {
    private static var window: NSWindow?

    static func show(_ source: URL) throws {
        let target = try FileUsageTarget(source)
        let controller = NSHostingController(rootView: FileUsageView(target: target))
        if let window {
            window.contentViewController = controller
        } else {
            let window = NSWindow(contentViewController: controller)
            window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
            window.level = .floating
            window.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
            window.isReleasedWhenClosed = false
            window.setContentSize(NSSize(width: 680, height: 400))
            window.center()
            self.window = window
        }
        updateTitle()
        NSApp.activate()
        window?.deminiaturize(nil)
        window?.orderFrontRegardless()
        window?.makeKeyAndOrderFront(nil)
    }

    static func updateTitle(language: String? = nil) {
        window?.title = SharedSettings.localized("File Usage", language: language)
    }
}

private struct FileUsageView: View {
    let target: FileUsageTarget
    @AppStorage("language", store: SharedSettings.defaults) private var language = "System"
    @State private var processes: [FileUsageProcess] = []
    @State private var selection: pid_t?
    @State private var confirmation: FileUsageProcess?
    @State private var busy = true
    @State private var processExited: Bool?
    @State private var error: FileUsage.Failure?

    private var selected: FileUsageProcess? { processes.first { $0.id == selection } }
    private func text(_ key: String) -> String { SharedSettings.localized(key, language: language) }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(target.url.lastPathComponent).font(.headline).lineLimit(1).truncationMode(.middle)
            if busy {
                HStack { ProgressView().controlSize(.small); Text(text("Querying…")) }
            }
            if let processExited {
                Text(text(processExited ? "The process exited." : "Exit requested. The process is still running."))
                    .foregroundStyle(processExited ? Color.green : Color.secondary)
            }
            if let error { Text(text(error.key)).foregroundStyle(.red) }
            if !busy && processes.isEmpty && error == nil {
                Text(text("No visible process is using this file."))
                    .foregroundStyle(processExited == true ? Color.green : Color.red)
            }
            Table(processes, selection: $selection) {
                TableColumn("PID") { Text(String($0.id)).monospacedDigit() }.width(60)
                TableColumn(text("Process Name"), value: \.name)
                TableColumn(text("File Access")) { Text(modes($0.access, fallback: "Unknown")) }
                TableColumn(text("Reported Lock")) { Text(modes($0.locks, fallback: "None reported")) }
            }
            Text(text("Some system or other users’ processes may not be visible."))
                .font(.caption).foregroundStyle(.secondary)
            HStack {
                Button(text("Refresh")) { Task { await refresh() } }.disabled(busy)
                Spacer()
                Button(text("Copy PID")) {
                    guard let selected else { return }
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(String(selected.id), forType: .string)
                }.disabled(selected == nil || busy)
                Button(text("End Process…")) { confirmation = selected }
                    .disabled(busy || selected?.canTerminate != true)
            }
        }
        .padding(16)
        .frame(minWidth: 600, minHeight: 300)
        .onChange(of: language) { FileUsageWindow.updateTitle(language: language) }
        .task { await refresh() }
        .alert(text("End Process…"), isPresented: Binding(
            get: { confirmation != nil },
            set: { if !$0 { confirmation = nil } }
        ), presenting: confirmation) { process in
            Button(text("End Process"), role: .destructive) { Task { await terminate(process) } }
            Button(text("Cancel"), role: .cancel) {}
        } message: { process in
            Text(String(format: text("Ask %@ (PID %d) to exit? Unsaved work may be lost."), process.name, process.id))
        }
    }

    private func modes(_ values: Set<String>, fallback: String) -> String {
        guard !values.isEmpty else { return text(fallback) }
        return values.sorted().map {
            switch $0 {
            case "r": text("Read")
            case "w": text("Write")
            case "u": text("Read / Write")
            default: text("Unknown")
            }
        }.joined(separator: ", ")
    }

    private func refresh(clearMessage: Bool = true) async {
        busy = true
        defer { busy = false }
        if clearMessage { processExited = nil }
        error = nil
        do {
            let target = target
            processes = try await Task.detached(priority: .userInitiated) { try FileUsage.query(target) }.value
            selection = nil
        } catch {
            processes = []
            selection = nil
            self.error = error as? FileUsage.Failure ?? .queryFailed
        }
    }

    private func terminate(_ process: FileUsageProcess) async {
        guard !busy else { return }
        busy = true
        error = nil
        processExited = nil
        do {
            let target = target
            let exited = try await Task.detached(priority: .userInitiated) {
                try FileUsage.terminate(process, using: target)
            }.value
            processExited = exited
            await refresh(clearMessage: false)
        } catch {
            await refresh()
            self.error = error as? FileUsage.Failure ?? .signalFailed
        }
    }
}
