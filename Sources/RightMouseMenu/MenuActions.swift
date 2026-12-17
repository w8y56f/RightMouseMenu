import AppKit
import ApplicationServices
import Carbon.HIToolbox
import CryptoKit

enum MenuActions {
    private static let digestQueue = DispatchQueue(label: "RightMouseMenu.file-digests")
    @MainActor private static let digestProgress = DigestProgressPanel()
    @MainActor
    static func perform(_ request: FinderRequest) {
        guard request.directory.isFileURL, request.items.allSatisfy(\.isFileURL) else { return }
        do {
            let parts = request.action.split(separator: ":", maxSplits: 1)
            switch parts.first {
            case "copy":
                guard !request.items.isEmpty else { return }
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(request.items.map(\.path).joined(separator: "\n"), forType: .string)
            case "info":
                guard !request.items.isEmpty else { return }
                try showInfo(request.items)
            case "create":
                guard parts.count == 2, let ext = SharedSettings.fileExtension(from: String(parts[1])) else { return }
                try createFile(in: request.directory, extension: ext, useTemplate: true)
            case "create-custom":
                if let ext = promptForFileExtension() {
                    try createFile(in: request.directory, extension: ext, useTemplate: false)
                }
            case "symbolic-link", "hard-link":
                guard request.items.count == 1, let source = request.items.first else { return }
                try createLink(to: source, hard: parts[0] == "hard-link")
            case "md5", "sha1":
                guard (1...ContextCommand.digestFileLimit).contains(request.items.count) else { return }
                copyDigests(of: request.items, md5: parts[0] == "md5")
            case "airdrop":
                guard !request.items.isEmpty else { return }
                guard let service = NSSharingService(named: .sendViaAirDrop),
                      service.canPerform(withItems: request.items) else {
                    throw failure("AirDrop is unavailable for the selected items.")
                }
                NSApp.activate()
                service.perform(withItems: request.items)
            case "toggle-hidden-files":
                try toggleHiddenFiles()
            case "port-lookup":
                PortLookupWindow.show()
            case "file-usage":
                guard request.items.count == 1, let source = request.items.first else { return }
                try FileUsageWindow.show(source)
            case "open", "tab":
                guard parts.count == 2 else { return }
                try open(String(parts[1]), tab: parts[0] == "tab", directory: request.directory, items: request.items)
            default: return
            }
        } catch { report(error) }
    }

    private static func toggleHiddenFiles() throws {
        guard let finder = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.finder").first else {
            throw failure("Finder is unavailable.")
        }
        guard CGPreflightPostEventAccess() else {
            throw failure("Open RightMouseMenu Settings → Permissions to grant Accessibility access for the hidden files menu.")
        }
        let key = CGKeyCode(kVK_ANSI_Period)
        guard let down = CGEvent(keyboardEventSource: nil, virtualKey: key, keyDown: true),
              let up = CGEvent(keyboardEventSource: nil, virtualKey: key, keyDown: false) else {
            throw failure("Could not send the hidden files shortcut to Finder.")
        }
        for event in [down, up] {
            event.flags = [.maskCommand, .maskShift]
            event.postToPid(finder.processIdentifier)
        }
    }

    private static func copyDigests(of sources: [URL], md5: Bool) {
        digestQueue.async {
            let id = UUID()
            DispatchQueue.main.async {
                digestProgress.begin(id, md5: md5)
            }
            do {
                let lines = try sources.enumerated().map { index, source in
                    DispatchQueue.main.async {
                        digestProgress.update(id, filename: source.lastPathComponent,
                                              index: index + 1, total: sources.count)
                    }
                    do {
                        let digest = md5
                            ? try fileDigest(of: source, using: Insecure.MD5())
                            : try fileDigest(of: source, using: Insecure.SHA1())
                        return "\(source.lastPathComponent) \(digest)"
                    } catch {
                        let message = String(format: SharedSettings.localized("Could not calculate the checksum for “%@”."), source.lastPathComponent)
                        throw NSError(domain: "RightMouseMenu", code: 1, userInfo: [
                            NSLocalizedDescriptionKey: message,
                            NSLocalizedFailureReasonErrorKey: error.localizedDescription
                        ])
                    }
                }
                let clipboardText = lines.joined(separator: "\n")
                DispatchQueue.main.async {
                    NSPasteboard.general.clearContents()
                    let copied = NSPasteboard.general.setString(clipboardText, forType: .string)
                    digestProgress.finish(id, copied: copied)
                    if !copied { report(failure("Could not copy the checksums to the clipboard.")) }
                }
            } catch {
                DispatchQueue.main.async { digestProgress.finish(id, copied: false) }
                report(error)
            }
        }
    }

    private static func fileDigest<H: HashFunction>(of source: URL, using hasher: H) throws -> String {
        guard LinkSource.mode(at: source) == S_IFREG else {
            throw failure("The selected file is unavailable or is not a regular file.")
        }
        let file = try FileHandle(forReadingFrom: source)
        defer { try? file.close() }
        var hasher = hasher
        while let chunk = try file.read(upToCount: 1024 * 1024), !chunk.isEmpty {
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", Int($0)) }.joined()
    }

    @MainActor
    private static func createLink(to source: URL, hard: Bool) throws {
        let panel = NSSavePanel()
        panel.title = (hard ? ContextCommand.hardLink : .symbolicLink).title()
        panel.prompt = SharedSettings.localized("Create")
        panel.directoryURL = source.deletingLastPathComponent()
        panel.nameFieldStringValue = source.lastPathComponent + " " + SharedSettings.localized(hard ? "Hard Link" : "Symbolic Link")

        while runForegroundModal(for: panel, panel.runModal) == .OK, let destination = panel.url {
            guard let mode = LinkSource.mode(at: source),
                  mode == S_IFREG || (!hard && mode == S_IFDIR) else {
                throw failure("The source is no longer available or cannot be linked.")
            }
            let result = hard ? link(source.path, destination.path) : symlink(source.path, destination.path)
            if result == 0 {
                NSWorkspace.shared.activateFileViewerSelecting([destination])
                return
            }
            let code = errno
            if code == EEXIST {
                let alert = NSAlert(error: failure("An item with that name already exists. Choose another name."))
                runForegroundModal(alert)
                continue
            }
            if hard && code == EXDEV {
                throw failure("A hard link must be created on the same file system as the source.")
            }
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(code), userInfo: [NSFilePathErrorKey: destination.path])
        }
    }

    @MainActor
    private static func promptForFileExtension() -> String? {
        let alert = NSAlert()
        alert.messageText = SharedSettings.localized("Custom File…")
        alert.informativeText = SharedSettings.localized("Enter a file extension, such as log or .log.")
        alert.addButton(withTitle: SharedSettings.localized("Create"))
        alert.addButton(withTitle: SharedSettings.localized("Cancel")).keyEquivalent = "\u{1b}"
        let input = NSTextField(frame: NSRect(x: 0, y: 0, width: 245, height: 24))
        input.placeholderString = "log"
        alert.accessoryView = input
        alert.window.initialFirstResponder = input

        while runForegroundModal(alert) == .alertFirstButtonReturn {
            if let ext = SharedSettings.fileExtension(from: input.stringValue) { return ext }
            alert.informativeText = SharedSettings.localized("Use 1–32 letters (A–Z), numbers, hyphens, or underscores.")
            input.selectText(nil)
        }
        return nil
    }

    private static func createFile(in directory: URL, extension ext: String, useTemplate: Bool) throws {
        var name = "Untitled"
        var index = 2
        while true {
            let destination = directory.appendingPathComponent(name).appendingPathExtension(ext)
            do {
                if useTemplate {
                    try OfficeDocument.create(at: destination)
                } else {
                    try Data().write(to: destination, options: .withoutOverwriting)
                }
                NSWorkspace.shared.activateFileViewerSelecting([destination])
                return
            } catch let error as CocoaError where error.code == .fileWriteFileExists {
                name = "Untitled \(index)"
                index += 1
            }
        }
    }

    private static func failure(_ message: String) -> NSError {
        NSError(domain: "RightMouseMenu", code: 1, userInfo: [NSLocalizedDescriptionKey: SharedSettings.localized(message)])
    }

    static func report(_ error: Error) {
        DispatchQueue.main.async {
            let alert = NSAlert(error: error)
            runForegroundModal(alert)
        }
    }

    @MainActor
    @discardableResult
    private static func runForegroundModal(_ alert: NSAlert) -> NSApplication.ModalResponse {
        alert.layout()
        if let input = alert.accessoryView as? NSTextField {
            RunLoop.main.perform(inModes: [.modalPanel]) {
                MainActor.assumeIsolated {
                    _ = input.window?.makeFirstResponder(input)
                }
            }
        }
        return runForegroundModal(for: alert.window, alert.runModal)
    }

    // AppKit can lower a modal window to normal level when the app resigns active.
    @MainActor
    private final class ModalLevelGuard: NSObject {
        private let window: NSWindow
        private var timer: Timer?

        init(window: NSWindow) {
            self.window = window
            super.init()
            NotificationCenter.default.addObserver(
                self, selector: #selector(didResignActive(_:)),
                name: NSApplication.didResignActiveNotification, object: NSApp
            )
        }

        @objc private func didResignActive(_ notification: Notification) {
            timer?.invalidate()
            // Let AppKit finish deactivation while runModal is driving the event loop.
            let check = Timer(timeInterval: 0.1, repeats: false) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let window = self?.window, window.isVisible,
                          window.level.rawValue < NSWindow.Level.modalPanel.rawValue else { return }
                    window.level = .modalPanel
                }
            }
            timer = check
            RunLoop.main.add(check, forMode: .modalPanel)
        }

        func stop() {
            NotificationCenter.default.removeObserver(self)
            timer?.invalidate()
        }
    }

    @MainActor
    @discardableResult
    private static func runForegroundModal(
        for window: NSWindow,
        _ runModal: () -> NSApplication.ModalResponse
    ) -> NSApplication.ModalResponse {
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { $0.frame.contains(mouse) } ?? NSScreen.main
        window.contentView?.layoutSubtreeIfNeeded()
        if let area = screen?.visibleFrame {
            window.setFrameOrigin(NSPoint(
                x: (area.midX - window.frame.width / 2).rounded(),
                y: (area.midY - window.frame.height / 2).rounded()
            ))
        } else {
            window.center()
        }
        let previousLevel = window.level
        let levelGuard = ModalLevelGuard(window: window)
        defer {
            levelGuard.stop()
            window.level = previousLevel
        }
        window.level = .modalPanel
        window.makeKeyAndOrderFront(nil)
        window.orderFrontRegardless()
        if !NSApp.isActive {
            let config = NSWorkspace.OpenConfiguration()
            config.addsToRecentItems = false
            config.allowsRunningApplicationSubstitution = false
            NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL, configuration: config) { @Sendable _, error in
                if error != nil { DispatchQueue.main.async { NSApp.activate() } }
            }
        }
        return runModal()
    }

    static func automationStatus(_ bundleID: String, prompt: Bool) -> OSStatus {
        let target = NSAppleEventDescriptor(bundleIdentifier: bundleID)
        return AEDeterminePermissionToAutomateTarget(target.aeDesc, typeWildCard, typeWildCard, prompt)
    }

    private static func windowIDs(of pid: pid_t, options: CGWindowListOption) -> Set<CGWindowID> {
        let windows = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] ?? []
        return Set(windows.compactMap { window in
            guard window[kCGWindowOwnerPID as String] as? pid_t == pid,
                  window[kCGWindowLayer as String] as? Int == 0 else { return nil }
            return window[kCGWindowNumber as String] as? CGWindowID
        })
    }

    private static func showInfo(_ items: [URL]) throws {
        let aliases = items.map { "(POSIX file " + literal($0.path) + ") as alias" }.joined(separator: ", ")
        try run("""
        set selectedItems to {\(aliases)}
        tell application id "com.apple.finder"
            activate
            repeat with selectedItem in selectedItems
                open information window of (contents of selectedItem)
            end repeat
        end tell
        """)
    }

    static func open(_ bundleID: String, tab: Bool, directory: URL, items: [URL]) throws {
        guard ["com.microsoft.VSCode", "org.tabby", "com.apple.Terminal", "com.googlecode.iterm2"].contains(bundleID) else { return }
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else {
            throw failure("The selected application is not installed.")
        }
        func openURLs(_ urls: [URL]) {
            NSWorkspace.shared.open(urls, withApplicationAt: url, configuration: .init()) { _, error in
                if let error { DispatchQueue.main.async { report(error) } }
            }
        }
        // Opening the folder at launch avoids racing the terminal's default window.
        if bundleID == "com.apple.Terminal" || bundleID == "com.googlecode.iterm2" {
            let instances = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
            guard instances.contains(where: { $0.isFinishedLaunching && !$0.isTerminated }) else {
                openURLs([directory])
                return
            }
        }
        switch bundleID {
        case "com.microsoft.VSCode":
            openURLs(items)
        case "org.tabby":
            guard let executable = Bundle(url: url)?.executableURL else { throw failure("Tabby’s launcher was not found.") }
            Task { @MainActor in
                do {
                    if !tab, let app = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first {
                        let pid = app.processIdentifier
                        let previous = windowIDs(of: pid, options: .optionAll)
                        if !previous.isEmpty {
                            // A second Tabby invocation without arguments requests a new window.
                            _ = try Process.run(executable, arguments: [])
                            let deadline = ContinuousClock.now + .seconds(8)
                            while windowIDs(of: pid, options: .optionOnScreenOnly).subtracting(previous).isEmpty {
                                guard ContinuousClock.now < deadline else {
                                    throw failure("Tabby did not open a new window.")
                                }
                                try await Task.sleep(for: .milliseconds(100))
                            }
                            // Electron shows the window before Tabby registers its CLI handler.
                            try await Task.sleep(for: .seconds(1))
                        }
                    }
                    try Process.run(executable, arguments: ["open", directory.path]) { task in
                        if task.terminationStatus != 0 {
                            report(failure("Tabby could not open the selected folder."))
                        }
                    }
                } catch { report(error) }
            }
        case "com.apple.Terminal":
            if tab {
                let pasteboard = NSPasteboard.withUniqueName()
                defer { pasteboard.releaseGlobally() }
                pasteboard.writeObjects([directory as NSURL])
                pasteboard.setString(directory.path, forType: .string)
                guard NSPerformService("New Terminal Tab at Folder", pasteboard) else {
                    throw failure("Terminal could not open a tab at the selected folder.")
                }
                return
            }
            let command = "cd -- " + shellQuote(directory.path)
            try run("""
            tell application id "com.apple.Terminal"
                do script \(literal(command))
                activate
            end tell
            """)
        case "com.googlecode.iterm2":
            let command = literal("cd -- " + shellQuote(directory.path))
            try run("""
            tell application id "com.googlecode.iterm2"
                activate
                if \(tab) and (count of windows) > 0 then
                    tell current window to set newTab to (create tab with default profile)
                    tell current session of newTab to write text \(command)
                else
                    set newWindow to (create window with default profile)
                    tell current session of newWindow to write text \(command)
                end if
            end tell
            """)
        default: break
        }
    }

    private static func run(_ source: String) throws {
        var error: NSDictionary?
        NSAppleScript(source: source)?.executeAndReturnError(&error)
        if let error {
            if error[NSAppleScript.errorNumber] as? Int == -1743 {
                throw failure("Allow RightMouseMenu to control the requested app in System Settings → Privacy & Security → Automation, then try again.")
            }
            throw failure(error[NSAppleScript.errorMessage] as? String ?? "The application could not complete the command.")
        }
    }

    private static func shellQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\"'\"'") + "'"
    }

    private static func literal(_ value: String) -> String {
        "\"" + value.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }
}

@MainActor
private final class DigestProgressPanel {
    private let panel = NSPanel(
        contentRect: NSRect(x: 0, y: 0, width: 370, height: 112),
        styleMask: [.titled, .nonactivatingPanel], backing: .buffered, defer: false
    )
    private let spinner = NSProgressIndicator()
    private let heading = NSTextField(labelWithString: "")
    private let filename = NSTextField(labelWithString: "")
    private let count = NSTextField(labelWithString: "")
    private var activeRequest: UUID?

    init() {
        panel.title = "RightMouseMenu"
        panel.level = .floating
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.translatesAutoresizingMaskIntoConstraints = false
        heading.font = .boldSystemFont(ofSize: NSFont.systemFontSize)
        filename.lineBreakMode = .byTruncatingMiddle
        count.textColor = .secondaryLabelColor

        let labels = NSStackView(views: [heading, filename, count])
        labels.orientation = .vertical
        labels.alignment = .leading
        labels.spacing = 4
        labels.translatesAutoresizingMaskIntoConstraints = false
        let content = NSView()
        panel.contentView = content
        content.addSubview(spinner)
        content.addSubview(labels)
        NSLayoutConstraint.activate([
            spinner.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 18),
            spinner.widthAnchor.constraint(equalToConstant: 16),
            spinner.heightAnchor.constraint(equalToConstant: 16),
            spinner.centerYAnchor.constraint(equalTo: heading.centerYAnchor),
            labels.leadingAnchor.constraint(equalTo: spinner.trailingAnchor, constant: 12),
            labels.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -18),
            labels.topAnchor.constraint(equalTo: content.topAnchor, constant: 18),
            filename.widthAnchor.constraint(lessThanOrEqualTo: labels.widthAnchor)
        ])
    }

    func begin(_ id: UUID, md5: Bool) {
        panel.orderOut(nil)
        activeRequest = id
        heading.stringValue = SharedSettings.localized(md5 ? "Calculating MD5…" : "Calculating SHA-1…")
        filename.stringValue = ""
        count.stringValue = ""
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            guard let self, activeRequest == id else { return }
            spinner.startAnimation(nil)
            panel.center()
            panel.orderFrontRegardless()
        }
    }

    func update(_ id: UUID, filename name: String, index: Int, total: Int) {
        guard activeRequest == id else { return }
        filename.stringValue = name
        count.stringValue = total > 1
            ? String(format: SharedSettings.localized("Processing %d of %d"), index, total)
            : ""
    }

    func finish(_ id: UUID, copied: Bool) {
        guard activeRequest == id else { return }
        activeRequest = nil
        spinner.stopAnimation(nil)
        guard copied, panel.isVisible else {
            panel.orderOut(nil)
            return
        }
        heading.stringValue = SharedSettings.localized("Copied to Clipboard")
        filename.stringValue = ""
        count.stringValue = ""
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
            guard let self, activeRequest == nil, completionRequest == id else { return }
            panel.orderOut(nil)
        }
        completionRequest = id
    }

    private var completionRequest: UUID?
}
