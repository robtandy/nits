import AppKit
import CoreGraphics
import Foundation

/// Owns the main window, menu bar status item, global hotkey, and active AnnotationSession.
final class AppController: NSObject, NSTableViewDataSource, NSTableViewDelegate {

    private enum DefaultsKeys {
        static let outputDir = "outputDirectoryPath"
        static let hotkeyCode = "annotateHotkeyCode"
        static let hotkeyModifiers = "annotateHotkeyModifiers"
        static let autoCopy = "autoCopyPathOnSave"
    }

    private let hotkeyCenter = HotkeyCenter()
    private var statusItem: NSStatusItem?
    private var statusMenuCopyLatestItem: NSMenuItem?
    private var statusMenuAnnotateItem: NSMenuItem?

    private var window: NSWindow?
    private var session: AnnotationSession?
    private var toastPanel: SavedToastPanel?

    // Preferences
    private var outputDirectory: URL
    private var hotkeyCode: UInt32
    private var hotkeyModifiers: UInt32
    private var autoCopyOnSave: Bool

    // Hotkey capture state
    private var capturingHotkey = false
    private var captureMonitor: Any?

    // Main window widgets
    private let annotateButton = NSButton(title: "Annotate Screen", target: nil, action: nil)
    private let hotkeyButton = NSButton(title: "", target: nil, action: nil)
    private let folderPathLabel = NSTextField(labelWithString: "")
    private let chooseFolderButton = NSButton(title: "Choose…", target: nil, action: nil)
    private let revealFolderButton = NSButton(title: "Reveal", target: nil, action: nil)
    private let copyFolderButton = NSButton(title: "Copy Folder Path", target: nil, action: nil)
    private let copyLatestButton = NSButton(title: "Copy Latest Issue", target: nil, action: nil)
    private let autoCopyCheckbox = NSButton(checkboxWithTitle: "Auto-copy folder path after saving", target: nil, action: nil)
    private let issuesCountLabel = NSTextField(labelWithString: "")
    private let tableView = NSTableView()
    private let statusLabel = NSTextField(labelWithString: "")
    private let privacyButton = NSButton(title: "Open Privacy Settings", target: nil, action: nil)

    private var issues: [SavedIssueSummary] = []

    init(overrideOutputDir: URL? = nil) {
        let defaults = UserDefaults.standard
        if let overrideOutputDir {
            self.outputDirectory = overrideOutputDir
        } else if let saved = defaults.string(forKey: DefaultsKeys.outputDir), !saved.isEmpty {
            self.outputDirectory = URL(fileURLWithPath: saved, isDirectory: true)
        } else {
            self.outputDirectory = IssueStore.defaultOutputDirectory()
        }

        if defaults.object(forKey: DefaultsKeys.hotkeyCode) != nil {
            self.hotkeyCode = UInt32(defaults.integer(forKey: DefaultsKeys.hotkeyCode))
            self.hotkeyModifiers = UInt32(defaults.integer(forKey: DefaultsKeys.hotkeyModifiers))
        } else {
            self.hotkeyCode = HotkeyCenter.defaultKeyCode
            self.hotkeyModifiers = HotkeyCenter.defaultModifiers
        }

        if defaults.object(forKey: DefaultsKeys.autoCopy) != nil {
            self.autoCopyOnSave = defaults.bool(forKey: DefaultsKeys.autoCopy)
        } else {
            self.autoCopyOnSave = true
        }

        super.init()

        hotkeyCenter.onTrigger = { [weak self] in
            self?.toggleAnnotationAction()
        }
        registerGlobalHotkey()
        setupStatusBarItem()
        reloadIssues()
    }

    var isAnnotating: Bool { session != nil }

    // MARK: - Global hotkey

    private func registerGlobalHotkey() {
        let ok = hotkeyCenter.register(keyCode: hotkeyCode, carbonModifiers: hotkeyModifiers)
        updateHotkeyUI()
        if !ok {
            setStatus("Hotkey \(hotkeyDisplayName) is already in use by another app — click it to rebind.", isError: true)
        }
    }

    private var hotkeyDisplayName: String {
        HotkeyCenter.displayName(keyCode: hotkeyCode, carbonModifiers: hotkeyModifiers)
    }

    private func updateHotkeyUI() {
        let display = hotkeyDisplayName
        hotkeyButton.title = capturingHotkey ? "Press keys…" : display
        annotateButton.title = "Annotate Screen  (\(display))"
        statusMenuAnnotateItem?.title = "Annotate Screen (\(display))"
    }

    // MARK: - Menu bar item

    private func setupStatusBarItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = item.button {
            if let img = NSImage(systemSymbolName: "lasso", accessibilityDescription: "Nits") {
                img.isTemplate = true
                button.image = img
            } else {
                button.title = "Nits"
            }
            button.toolTip = "Nits — Screen annotations for coding agents"
        }

        let menu = NSMenu()
        let annotateItem = NSMenuItem(
            title: "Annotate Screen (\(hotkeyDisplayName))",
            action: #selector(toggleAnnotationAction),
            keyEquivalent: ""
        )
        annotateItem.target = self
        menu.addItem(annotateItem)
        self.statusMenuAnnotateItem = annotateItem

        menu.addItem(.separator())

        let copyFolderItem = NSMenuItem(
            title: "Copy Folder Path",
            action: #selector(copyFolderPathAction),
            keyEquivalent: ""
        )
        copyFolderItem.target = self
        menu.addItem(copyFolderItem)

        let copyLatestItem = NSMenuItem(
            title: "Copy Latest Issue Path",
            action: #selector(copyLatestIssueAction),
            keyEquivalent: ""
        )
        copyLatestItem.target = self
        menu.addItem(copyLatestItem)
        self.statusMenuCopyLatestItem = copyLatestItem

        let openFolderItem = NSMenuItem(
            title: "Reveal Output Folder in Finder",
            action: #selector(revealFolderAction),
            keyEquivalent: ""
        )
        openFolderItem.target = self
        menu.addItem(openFolderItem)

        menu.addItem(.separator())

        let showWindowItem = NSMenuItem(
            title: "Show Nits Window",
            action: #selector(showMainWindowAction),
            keyEquivalent: ""
        )
        showWindowItem.target = self
        menu.addItem(showWindowItem)

        let quitItem = NSMenuItem(
            title: "Quit Nits",
            action: #selector(NSApplication.terminate(_:)),
            keyEquivalent: "q"
        )
        menu.addItem(quitItem)

        item.menu = menu
        self.statusItem = item
    }

    // MARK: - Main window

    func showMainWindow() {
        if let window {
            reloadIssues()
            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }

        let w = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 470, height: 480),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        w.title = "Nits"
        w.minSize = NSSize(width: 430, height: 420)
        w.isRestorable = false
        w.center()
        self.window = w

        let titleLabel = NSTextField(labelWithString: "Nits")
        titleLabel.font = .systemFont(ofSize: 20, weight: .bold)

        let subtitleLabel = NSTextField(labelWithString: "Draw lassos on any screen, add voice/text notes, and copy the path for a coding agent.")
        subtitleLabel.font = .systemFont(ofSize: 12)
        subtitleLabel.textColor = .secondaryLabelColor
        subtitleLabel.lineBreakMode = .byWordWrapping
        subtitleLabel.maximumNumberOfLines = 2

        annotateButton.bezelStyle = .rounded
        annotateButton.controlSize = .large
        annotateButton.font = .systemFont(ofSize: 13, weight: .semibold)
        annotateButton.keyEquivalent = "\r"
        annotateButton.target = self
        annotateButton.action = #selector(startAnnotationFromWindowAction)

        let hotkeyCaption = NSTextField(labelWithString: "Global hotkey:")
        hotkeyCaption.font = .systemFont(ofSize: 12)
        hotkeyCaption.textColor = .secondaryLabelColor

        hotkeyButton.bezelStyle = .rounded
        hotkeyButton.controlSize = .small
        hotkeyButton.font = .monospacedDigitSystemFont(ofSize: 12, weight: .medium)
        hotkeyButton.target = self
        hotkeyButton.action = #selector(hotkeyButtonClicked)

        let hotkeyRow = NSStackView(views: [hotkeyCaption, hotkeyButton])
        hotkeyRow.orientation = .horizontal
        hotkeyRow.spacing = 8
        hotkeyRow.alignment = .centerY

        // Output folder controls
        let folderCaption = NSTextField(labelWithString: "Output folder:")
        folderCaption.font = .systemFont(ofSize: 12, weight: .medium)
        folderCaption.textColor = .secondaryLabelColor

        folderPathLabel.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        folderPathLabel.lineBreakMode = .byTruncatingMiddle
        folderPathLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        chooseFolderButton.bezelStyle = .rounded
        chooseFolderButton.controlSize = .small
        chooseFolderButton.target = self
        chooseFolderButton.action = #selector(chooseFolderAction)

        revealFolderButton.bezelStyle = .rounded
        revealFolderButton.controlSize = .small
        revealFolderButton.target = self
        revealFolderButton.action = #selector(revealFolderAction)

        let folderRow = NSStackView(views: [folderPathLabel, chooseFolderButton, revealFolderButton])
        folderRow.orientation = .horizontal
        folderRow.spacing = 6
        folderRow.alignment = .centerY

        // Copy Path controls
        copyFolderButton.bezelStyle = .rounded
        copyFolderButton.target = self
        copyFolderButton.action = #selector(copyFolderPathAction)

        copyLatestButton.bezelStyle = .rounded
        copyLatestButton.target = self
        copyLatestButton.action = #selector(copyLatestIssueAction)

        let copyRow = NSStackView(views: [copyFolderButton, copyLatestButton])
        copyRow.orientation = .horizontal
        copyRow.spacing = 8

        autoCopyCheckbox.state = autoCopyOnSave ? .on : .off
        autoCopyCheckbox.font = .systemFont(ofSize: 12)
        autoCopyCheckbox.target = self
        autoCopyCheckbox.action = #selector(autoCopyToggled)

        // Saved issues list
        issuesCountLabel.font = .systemFont(ofSize: 11, weight: .semibold)
        issuesCountLabel.textColor = .secondaryLabelColor

        let col = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("IssueCol"))
        col.title = "Saved Issues (double-click to copy path)"
        tableView.addTableColumn(col)
        tableView.headerView = NSTableHeaderView()
        tableView.rowHeight = 36
        tableView.usesAlternatingRowBackgroundColors = true
        tableView.dataSource = self
        tableView.delegate = self
        tableView.doubleAction = #selector(tableDoubleClicked)
        tableView.target = self

        let tableScroll = NSScrollView()
        tableScroll.documentView = tableView
        tableScroll.hasVerticalScroller = true
        tableScroll.borderType = .bezelBorder
        tableScroll.translatesAutoresizingMaskIntoConstraints = false

        statusLabel.font = .systemFont(ofSize: 11)
        statusLabel.textColor = .secondaryLabelColor
        statusLabel.lineBreakMode = .byWordWrapping
        statusLabel.maximumNumberOfLines = 3

        privacyButton.bezelStyle = .rounded
        privacyButton.controlSize = .small
        privacyButton.target = self
        privacyButton.action = #selector(openPrivacySettingsAction)
        privacyButton.isHidden = true

        let sep1 = makeSeparator()
        let sep2 = makeSeparator()

        let stack = NSStackView(views: [
            titleLabel,
            subtitleLabel,
            annotateButton,
            hotkeyRow,
            sep1,
            folderCaption,
            folderRow,
            copyRow,
            autoCopyCheckbox,
            sep2,
            issuesCountLabel,
            tableScroll,
            statusLabel,
            privacyButton,
        ])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 9
        stack.edgeInsets = NSEdgeInsets(top: 16, left: 18, bottom: 16, right: 18)
        stack.translatesAutoresizingMaskIntoConstraints = false

        let container = NSView()
        container.addSubview(stack)
        w.contentView = container

        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            stack.topAnchor.constraint(equalTo: container.topAnchor),
            stack.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            annotateButton.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -36),
            sep1.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -36),
            sep2.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -36),
            folderRow.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -36),
            tableScroll.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -36),
            tableScroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 120),
            subtitleLabel.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -36),
            statusLabel.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -36),
        ])

        updateHotkeyUI()
        refreshFolderUI()
        reloadIssues()
        w.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    private func makeSeparator() -> NSBox {
        let box = NSBox()
        box.boxType = .separator
        box.translatesAutoresizingMaskIntoConstraints = false
        return box
    }

    private func refreshFolderUI() {
        folderPathLabel.stringValue = outputDirectory.path
        folderPathLabel.toolTip = outputDirectory.path
    }

    private func reloadIssues() {
        issues = IssueStore.listIssues(in: outputDirectory)
        let count = issues.count
        issuesCountLabel.stringValue = count == 0
            ? "No saved issues yet in \(outputDirectory.lastPathComponent)/"
            : "\(count) saved issue\(count == 1 ? "" : "s") in \(outputDirectory.lastPathComponent)/"
        copyLatestButton.isEnabled = !issues.isEmpty
        statusMenuCopyLatestItem?.isEnabled = !issues.isEmpty
        tableView.reloadData()
    }

    private func setStatus(_ message: String, isError: Bool = false, showPrivacy: Bool = false) {
        statusLabel.stringValue = message
        statusLabel.textColor = isError ? .systemRed : .secondaryLabelColor
        privacyButton.isHidden = !showPrivacy
    }

    // MARK: - Actions

    @objc func showMainWindowAction() {
        showMainWindow()
    }

    @objc func startAnnotationFromWindowAction() {
        // Hide our own window briefly so the user can annotate whatever is behind it
        window?.orderOut(nil)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { [weak self] in
            self?.beginAnnotation(captureFrontmost: true)
        }
    }

    @objc func toggleAnnotationAction() {
        if let active = session {
            active.cancel()
            return
        }
        beginAnnotation(captureFrontmost: true)
    }

    private func beginAnnotation(captureFrontmost: Bool) {
        guard session == nil else { return }

        var appInfo: FrontmostAppInfo?
        if captureFrontmost, let front = NSWorkspace.shared.frontmostApplication,
           front.processIdentifier != ProcessInfo.processInfo.processIdentifier {
            appInfo = FrontmostAppInfo(
                name: front.localizedName ?? "Unknown App",
                bundleIdentifier: front.bundleIdentifier
            )
        }

        let newSession = AnnotationSession(outputDirectory: outputDirectory, frontmostApp: appInfo)
        newSession.onSaved = { [weak self] result in
            guard let self else { return }
            self.session = nil
            self.reloadIssues()
            if self.autoCopyOnSave {
                self.copyToClipboard(self.outputDirectory.path)
                self.setStatus("Saved \(result.id) — folder path copied to clipboard.")
                self.showToast("Saved \(result.id) · Copied \(self.outputDirectory.lastPathComponent)/ path")
            } else {
                self.setStatus("Saved \(result.id) to \(self.outputDirectory.path)")
                self.showToast("Saved \(result.id)")
            }
        }
        newSession.onError = { [weak self] message in
            guard let self else { return }
            let needsPrivacy = message.lowercased().contains("permission")
            self.setStatus(message, isError: true, showPrivacy: needsPrivacy)
            self.showToast(message, isError: true)
            if needsPrivacy {
                self.showMainWindow()
            }
        }
        newSession.onCancel = { [weak self] in
            self?.session = nil
        }

        self.session = newSession
        newSession.begin()
    }

    @objc private func chooseFolderAction() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.directoryURL = outputDirectory.deletingLastPathComponent()
        panel.prompt = "Select Output Folder"

        if panel.runModal() == .OK, let url = panel.url {
            outputDirectory = url
            UserDefaults.standard.set(url.path, forKey: DefaultsKeys.outputDir)
            refreshFolderUI()
            reloadIssues()
            setStatus("Output folder set to \(url.path)")
        }
    }

    @objc private func revealFolderAction() {
        try? IssueStore.ensureDirectoryReadme(in: outputDirectory)
        NSWorkspace.shared.open(outputDirectory)
    }

    @objc func copyFolderPathAction() {
        try? IssueStore.ensureDirectoryReadme(in: outputDirectory)
        copyToClipboard(outputDirectory.path)
        setStatus("Copied folder path: \(outputDirectory.path)")
        showToast("Copied \(outputDirectory.path)")
    }

    @objc func copyLatestIssueAction() {
        reloadIssues()
        guard let latest = issues.first else {
            setStatus("No saved issues yet.", isError: true)
            return
        }
        copyToClipboard(latest.directoryURL.path)
        setStatus("Copied latest issue path: \(latest.directoryURL.path)")
        showToast("Copied \(latest.id) path")
    }

    @objc private func autoCopyToggled() {
        autoCopyOnSave = (autoCopyCheckbox.state == .on)
        UserDefaults.standard.set(autoCopyOnSave, forKey: DefaultsKeys.autoCopy)
    }

    @objc private func tableDoubleClicked() {
        let row = tableView.clickedRow
        guard row >= 0, row < issues.count else { return }
        let issue = issues[row]
        copyToClipboard(issue.directoryURL.path)
        setStatus("Copied issue path: \(issue.directoryURL.path)")
        showToast("Copied \(issue.id) path")
    }

    @objc private func openPrivacySettingsAction() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
            NSWorkspace.shared.open(url)
        }
    }

    // MARK: - Hotkey rebinding

    @objc private func hotkeyButtonClicked() {
        if capturingHotkey {
            stopCapturingHotkey()
            return
        }
        capturingHotkey = true
        hotkeyCenter.unregister()
        updateHotkeyUI()
        setStatus("Press a new key combination (e.g. ⌘⇧-, ⌃⌥N, or F13). Press Esc to cancel.")

        captureMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return event }
            if event.keyCode == 53 { // Esc cancels capture
                self.stopCapturingHotkey()
                self.registerGlobalHotkey()
                self.setStatus("Hotkey unchanged.")
                return nil
            }
            let code = UInt32(event.keyCode)
            let mods = HotkeyCenter.carbonFlags(from: event.modifierFlags)
            guard HotkeyCenter.isValidHotkey(keyCode: code, carbonModifiers: mods) else {
                NSSound.beep()
                self.setStatus("Use a modifier key (⌘/⌥/⌃/⇧) or a function key.", isError: true)
                return nil
            }
            self.hotkeyCode = code
            self.hotkeyModifiers = mods
            UserDefaults.standard.set(Int(code), forKey: DefaultsKeys.hotkeyCode)
            UserDefaults.standard.set(Int(mods), forKey: DefaultsKeys.hotkeyModifiers)
            self.stopCapturingHotkey()
            self.registerGlobalHotkey()
            self.setStatus("Global hotkey set to \(self.hotkeyDisplayName).")
            return nil
        }
    }

    private func stopCapturingHotkey() {
        capturingHotkey = false
        if let monitor = captureMonitor {
            NSEvent.removeMonitor(monitor)
            captureMonitor = nil
        }
        updateHotkeyUI()
    }

    // MARK: - Clipboard & Toast

    private func copyToClipboard(_ text: String) {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(text, forType: .string)
    }

    private func showToast(_ text: String, isError: Bool = false) {
        toastPanel?.dismiss()
        let panel = SavedToastPanel(message: text, isError: isError)
        toastPanel = panel
        panel.showBriefly()
    }

    // MARK: - NSTableViewDataSource & Delegate

    func numberOfRows(in tableView: NSTableView) -> Int {
        issues.count
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard row >= 0, row < issues.count else { return nil }
        let issue = issues[row]
        let cellID = NSUserInterfaceItemIdentifier("IssueCell")
        let cell: NSTableCellView
        if let reused = tableView.makeView(withIdentifier: cellID, owner: self) as? NSTableCellView {
            cell = reused
        } else {
            cell = NSTableCellView()
            cell.identifier = cellID
            let tf = NSTextField(labelWithString: "")
            tf.lineBreakMode = .byTruncatingTail
            tf.translatesAutoresizingMaskIntoConstraints = false
            cell.addSubview(tf)
            cell.textField = tf
            NSLayoutConstraint.activate([
                tf.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 6),
                tf.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -6),
                tf.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
            ])
        }

        let summary = "\(issue.id)  (\(issue.regionCount) lasso\(issue.regionCount == 1 ? "" : "s")) — \(issue.preview)"
        cell.textField?.stringValue = summary
        cell.textField?.font = .systemFont(ofSize: 12)
        cell.toolTip = issue.directoryURL.path
        return cell
    }

    // MARK: - Automated self-test (`--selftest`)

    func runSelfTest() {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("nits-selftest-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        do {
            let width = 800, height = 600
            let sRGB = CGColorSpace(name: CGColorSpace.sRGB)!
            guard let ctx = CGContext(
                data: nil,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: 0,
                space: sRGB,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else {
                fatalError("Could not allocate test CGContext")
            }
            ctx.setFillColor(CGColor(srgbRed: 0.12, green: 0.14, blue: 0.18, alpha: 1))
            ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
            guard let baseImage = ctx.makeImage() else {
                fatalError("Could not create test CGImage")
            }

            let r1 = LassoRegion(
                id: "r-1",
                displayID: 1,
                screenSize: CGSize(width: 400, height: 300),
                scale: 2.0,
                points: [CGPoint(x: 50, y: 200), CGPoint(x: 160, y: 200), CGPoint(x: 160, y: 120), CGPoint(x: 50, y: 120), CGPoint(x: 50, y: 200)]
            )
            r1.note.transcript = "Make this button wider and green."
            r1.note.textNote = "Use #22c55e"

            let overall = NoteAttachment()
            overall.textNote = "Check spacing on desktop."

            let composited = try ScreenCapture.compositeRegions(
                onto: baseImage,
                screenSize: CGSize(width: 400, height: 300),
                numberedRegions: [(1, r1)]
            )
            let png = try ScreenCapture.encodePNG(composited)
            assert(png.count > 1000, "PNG unexpectedly tiny")

            let saved = try IssueStore.saveIssue(
                to: tmpDir,
                frontmostApp: FrontmostAppInfo(name: "Safari", bundleIdentifier: "com.apple.Safari"),
                screenshots: [
                    IssueStore.ScreenshotInput(
                        filename: "screenshot.png",
                        displayID: 1,
                        widthPoints: 400,
                        heightPoints: 300,
                        scale: 2.0,
                        pngData: png
                    )
                ],
                screenshotNameByDisplay: [1: "screenshot.png"],
                overall: overall,
                regions: [r1]
            )

            let fm = FileManager.default
            assert(fm.fileExists(atPath: tmpDir.appendingPathComponent("README.md").path))
            assert(fm.fileExists(atPath: saved.markdownURL.path))
            assert(fm.fileExists(atPath: saved.directoryURL.appendingPathComponent("issue.json").path))
            assert(fm.fileExists(atPath: saved.directoryURL.appendingPathComponent("screenshot.png").path))

            let md = try String(contentsOf: saved.markdownURL, encoding: .utf8)
            assert(md.contains("Make this button wider and green."))
            assert(md.contains("Use #22c55e"))
            assert(md.contains("Safari"))

            let listed = IssueStore.listIssues(in: tmpDir)
            assert(listed.count == 1 && listed[0].id == saved.id)

            print("SELFTEST-OK (\(saved.id), \(png.count) bytes PNG)")
            exit(0)
        } catch {
            FileHandle.standardError.write("SELFTEST-FAIL: \(error)\n".data(using: .utf8)!)
            exit(1)
        }
    }
}

// MARK: - Brief floating toast

private final class SavedToastPanel: NSPanel {
    private var dismissWork: DispatchWorkItem?

    init(message: String, isError: Bool) {
        let size = NSSize(width: 460, height: 42)
        let screen = NSScreen.main ?? NSScreen.screens[0]
        let visible = screen.visibleFrame
        let origin = NSPoint(x: visible.midX - size.width / 2, y: visible.maxY - size.height - 28)
        super.init(
            contentRect: NSRect(origin: origin, size: size),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        backgroundColor = .clear
        isOpaque = false
        hasShadow = true
        isFloatingPanel = true
        ignoresMouseEvents = true
        level = NSWindow.Level(rawValue: NSWindow.Level.screenSaver.rawValue + 3)
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        isReleasedWhenClosed = false

        let visual = NSVisualEffectView(frame: NSRect(origin: .zero, size: size))
        visual.material = .hudWindow
        visual.blendingMode = .behindWindow
        visual.state = .active
        visual.wantsLayer = true
        visual.layer?.cornerRadius = 11
        visual.layer?.masksToBounds = true
        visual.layer?.borderWidth = 1
        visual.layer?.borderColor = (isError ? NSColor.systemRed : NSColor.systemGreen)
            .withAlphaComponent(0.6).cgColor

        let label = NSTextField(labelWithString: message)
        label.font = .systemFont(ofSize: 12, weight: .semibold)
        label.textColor = isError
            ? NSColor(calibratedRed: 1.0, green: 0.78, blue: 0.80, alpha: 1)
            : NSColor(calibratedRed: 0.80, green: 0.98, blue: 0.86, alpha: 1)
        label.alignment = .center
        label.lineBreakMode = .byTruncatingMiddle
        label.translatesAutoresizingMaskIntoConstraints = false

        visual.addSubview(label)
        contentView = visual

        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: visual.leadingAnchor, constant: 14),
            label.trailingAnchor.constraint(equalTo: visual.trailingAnchor, constant: -14),
            label.centerYAnchor.constraint(equalTo: visual.centerYAnchor),
        ])
    }

    func showBriefly(seconds: TimeInterval = 3.0) {
        orderFrontRegardless()
        let work = DispatchWorkItem { [weak self] in self?.dismiss() }
        dismissWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: work)
    }

    func dismiss() {
        dismissWork?.cancel()
        dismissWork = nil
        orderOut(nil)
    }
}
