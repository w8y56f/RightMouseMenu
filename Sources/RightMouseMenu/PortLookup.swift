import SwiftUI

struct PortSocket: Hashable, Sendable {
    let pid: Int
    let command: String
    let transport: String
    let address: String
    let state: String

    var priority: Int {
        if state == "LISTEN" { return 0 }
        return transport == "TCP" ? 1 : 2
    }

    func displayState(language: String) -> String {
        switch state {
        case "LISTEN": SharedSettings.localized("Listening", language: language)
        case "BOUND": SharedSettings.localized("Bound", language: language)
        case "": SharedSettings.localized("Unknown", language: language)
        default: state
        }
    }
}

enum PortLookup {
    static func query(_ port: Int) throws -> [PortSocket] {
        parse(try LsofQuery.run(["-i:\(port)", "-F0pcfPnT"]), port: port)
    }

    static func parse(_ text: String, port: Int) -> [PortSocket] {
        var pid: Int?
        var command = ""
        var rows = Set<PortSocket>()
        for record in text.split(separator: "\n") {
            let fields = record.split(separator: "\0")
            guard let first = fields.first else { continue }
            if first.first == "p" {
                pid = Int(first.dropFirst())
                command = fields.first { $0.first == "c" }.map { String($0.dropFirst()) } ?? ""
                continue
            }
            guard first.first == "f", let pid,
                  let protocolField = fields.first(where: { $0.first == "P" }),
                  let endpoint = fields.first(where: { $0.first == "n" }) else { continue }
            let transport = String(protocolField.dropFirst())
            guard transport == "TCP" || transport == "UDP" else { continue }
            let address = String(endpoint.dropFirst().components(separatedBy: "->")[0])
            guard let colon = address.lastIndex(of: ":"), Int(address[address.index(after: colon)...]) == port else { continue }
            let state = fields.first { $0.hasPrefix("TST=") }.map { String($0.dropFirst(4)) }
            rows.insert(PortSocket(pid: pid, command: command, transport: transport,
                                   address: address, state: transport == "UDP" ? "BOUND" : state ?? ""))
        }
        return rows.sorted {
            ($0.priority, $0.pid, $0.address, $0.state) < ($1.priority, $1.pid, $1.address, $1.state)
        }
    }
}

@MainActor
enum PortLookupWindow {
    private static var window: NSWindow?

    static func show() {
        if window == nil {
            let window = NSWindow(contentViewController: NSHostingController(rootView: PortLookupView()))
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
        NotificationCenter.default.post(name: .focusPortLookup, object: nil)
    }

    static func updateTitle(language: String? = nil) {
        window?.title = SharedSettings.localized("Port Lookup", language: language)
    }
}

private extension Notification.Name {
    static let focusPortLookup = Notification.Name("RightMouseMenu.focusPortLookup")
}

private struct PortLookupView: View {
    @AppStorage("language", store: SharedSettings.defaults) private var language = "System"
    @State private var input = ""
    @State private var results: [PortSocket] = []
    @State private var selection: PortSocket?
    @State private var queriedPort: Int?
    @State private var querying = false
    @State private var invalidInput = false
    @State private var queryError: Error?
    @FocusState private var focused: Bool

    private func localized(_ key: String) -> String { SharedSettings.localized(key, language: language) }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                TextField(localized("Port Number"), text: $input, prompt: Text("1–65535"))
                    .labelsHidden()
                    .frame(width: 140)
                    .focused($focused)
                    .onSubmit(query)
                    .onChange(of: input) {
                        queriedPort = nil
                        results = []
                        selection = nil
                        invalidInput = false
                        queryError = nil
                    }
                Button(localized("Query"), action: query)
                    .keyboardShortcut(.defaultAction)
                    .disabled(querying)
                Button(localized("Refresh"), action: query)
                .disabled(querying || queriedPort == nil)
                if querying {
                    ProgressView().controlSize(.small)
                    Text(localized("Querying…")).foregroundStyle(.secondary)
                }
            }
            if invalidInput {
                Text(localized("Enter a port number from 1 to 65535.")).foregroundStyle(.red)
            } else if let queryError {
                let failure = queryError as? LsofQuery.Failure
                Text([failure?.portDescription(language: language) ?? queryError.localizedDescription,
                      failure?.failureReason].compactMap { $0 }.joined(separator: " "))
                    .foregroundStyle(.red)
            } else if let queriedPort, !querying {
                Text(results.isEmpty
                     ? localized("No visible process is using this port.")
                     : String(format: localized("Results for port %d"), queriedPort))
                    .foregroundStyle(results.isEmpty ? Color.red : Color.green)
            }
            Table(results, selection: $selection) {
                TableColumn("PID") { Text(String($0.pid)).monospacedDigit() }.width(60)
                TableColumn(localized("Process Name"), value: \.command)
                TableColumn(localized("Protocol"), value: \.transport).width(65)
                TableColumn(localized("Local Address"), value: \.address)
                TableColumn(localized("State")) { Text($0.displayState(language: language)) }.width(min: 80, ideal: 115)
            }
            HStack {
                Text(localized("Some system or other users’ processes may not be visible."))
                    .font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button(localized("Copy PID")) {
                    if let selection { copy(String(selection.pid)) }
                }
                .disabled(selection == nil)
                Button(localized("Copy Row")) {
                    if let selection {
                        copy([String(selection.pid), selection.command, selection.transport,
                              selection.address, selection.displayState(language: language)].joined(separator: " "))
                    }
                }
                .disabled(selection == nil)
            }
        }
        .padding(16)
        .frame(minWidth: 620, minHeight: 300)
        .onAppear { focused = true }
        .onChange(of: language) { PortLookupWindow.updateTitle(language: language) }
        .onReceive(NotificationCenter.default.publisher(for: .focusPortLookup)) { _ in focused = true }
    }

    private func query() {
        guard !querying else { return }
        let value = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty, value.utf8.allSatisfy({ (48...57).contains($0) }),
              let port = Int(value), (1...65535).contains(port) else {
            invalidInput = true
            queryError = nil
            results = []
            selection = nil
            return
        }
        querying = true
        queriedPort = port
        invalidInput = false
        queryError = nil
        results = []
        selection = nil
        Task { @MainActor in
            defer { querying = false }
            do {
                let matches = try await Task.detached(priority: .userInitiated) { try PortLookup.query(port) }.value
                if queriedPort == port { results = matches }
            } catch {
                guard queriedPort == port else { return }
                queryError = error
            }
        }
    }

    private func copy(_ value: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(value, forType: .string)
    }
}

extension PortSocket: Identifiable {
    var id: Self { self }
}

enum LsofQuery {
    enum Failure: Error {
        case timeout
        case tool(String)

        func portDescription(language: String) -> String {
            switch self {
            case .timeout: SharedSettings.localized("The port lookup timed out.", language: language)
            case .tool: SharedSettings.localized("Could not query the port.", language: language)
            }
        }

        var failureReason: String? {
            if case let .tool(detail) = self, !detail.isEmpty { return detail }
            return nil
        }
    }

    static func run(_ arguments: [String]) throws -> String {
        let process = Process()
        let output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/sbin/lsof")
        process.arguments = ["-nP", "-c0"] + arguments
        // Drain both streams through one pipe so a full diagnostic stream cannot stall the lookup.
        process.standardOutput = output
        process.standardError = output
        try process.run()
        defer { try? output.fileHandleForReading.close() }

        let timeout = DispatchWorkItem {
            if process.isRunning { process.terminate() }
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + 8, execute: timeout)
        defer { timeout.cancel() }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        if process.terminationReason == .uncaughtSignal && process.terminationStatus == SIGTERM {
            throw Failure.timeout
        }
        let text = String(decoding: data, as: UTF8.self)
        // macOS lsof can return 1 even when it emitted matching socket records.
        let hasRecords = text.split(separator: "\n").contains {
            $0.first == "p" && $0.contains("\0")
        }
        guard process.terminationStatus == 0
                || (process.terminationStatus == 1 && (data.isEmpty || hasRecords)) else {
            throw Failure.tool(text.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        return text
    }
}
