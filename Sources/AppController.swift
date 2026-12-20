import AppKit
import CoreGraphics
import Foundation

/// Owns the main window, menu bar status item, dual global hotkeys (Lasso + Highlight),
/// customizable default preset messages, and the active `NitSession`.
final class AppController: NSObject, NSTableViewDataSource, NSTableViewDelegate, NSTextFieldDelegate {

    private enum DefaultsKeys {
        static let outputDir = "outputDirectoryPath"
        static let lassoHotkeyCode = "annotateHotkeyCode"
        static let lassoHotkeyModifiers = "annotateHotkeyModifiers"
        static let highlightHotkeyCode = "highlightHotkeyCode"
        static let highlightHotkeyModifiers = "highlightHotkeyModifiers"
        static let autoCopy = "autoCopyPathOnSave"
    }

    private let hotkeyCenter = HotkeyCenter()
    private var statusItem: NSStatusItem?
    private var statusMenuCopyLatestItem: NSMenuItem?
    private var statusMenuLassoItem: NSMenuItem?
    private var statusMenuHighlightItem: NSMenuItem?

    private var window: NSWindow?
    private var session: NitSession?
    private var toastPanel: SavedToastPanel?

    // Preferences
    private var outputDirectory: URL
    private var lassoHotkeyCode: UInt32
    private var lassoHotkeyModifiers: UInt32
    private var highlightHotkeyCode: UInt32
    private var highlightHotkeyModifiers: UInt32
    private var autoCopyOnSave: Bool
    private var presets: [String]

    // Hotkey capture state
    private var capturingSlot: HotkeyCenter.Slot?
    private var captureMonitor: Any?

    // Main window widgets
    private let lassoButton = NSButton(title: "Lasso Screen", target: nil, action: nil)
    private let highlightButton = NSButton(title: "Highlight Text", target: nil, action: nil)
    private let lassoHotkeyButton = NSButton(title: "", target: nil, action: nil)
    private let highlightHotkeyButton = NSButton(title: "", target: nil, action: nil)
    private let presetsField = NSTextField(string: "")
    private let folderPathLabel = NSTextField(labelWithString: "")
    private let chooseFolderButton = NSButton(title: "Choose…", target: nil, action: nil)
    private let revealFolderButton = NSButton(title: "Reveal", target: nil, action: nil)
    private let copyFolderButton = NSButton(title: "Copy Folder Path", target: nil, action: nil)
    private let copyLatestButton = NSButton(title: "Copy Latest Nit", target: nil, action: nil)
    private let autoCopyCheckbox = NSButton(checkboxWithTitle: "Auto-copy folder path after saving a nit", target: nil, action: nil)
    private let nitsCountLabel = NSTextField(labelWithString: "")
    private let tableView = NSTableView()
    private let statusLabel = NSTextField(labelWithString: "")
    private let privacyButton = NSButton(title: "Open Privacy Settings", target: nil, action: nil)

    private var savedNits: [SavedNitSummary] = []

    init(overrideOutputDir: URL? = nil) {
        let defaults = UserDefaults.standard
        if let overrideOutputDir {
            self.outputDirectory = overrideOutputDir
        } else if let saved = defaults.string(forKey: DefaultsKeys.outputDir), !saved.isEmpty {
            self.outputDirectory = URL(fileURLWithPath: saved, isDirectory: true)
        } else {
            self.outputDirectory = NitStore.defaultOutputDirectory()
        }

        if defaults.object(forKey: DefaultsKeys.lassoHotkeyCode) != nil {
            self.lassoHotkeyCode = UInt32(defaults.integer(forKey: DefaultsKeys.lassoHotkeyCode))
            self.lassoHotkeyModifiers = UInt32(defaults.integer(forKey: DefaultsKeys.lassoHotkeyModifiers))
        } else {
            self.lassoHotkeyCode = HotkeyCenter.defaultLassoKeyCode
            self.lassoHotkeyModifiers = HotkeyCenter.defaultLassoModifiers
        }

        if defaults.object(forKey: DefaultsKeys.highlightHotkeyCode) != nil {
            self.highlightHotkeyCode = UInt32(defaults.integer(forKey: DefaultsKeys.highlightHotkeyCode))
            self.highlightHotkeyModifiers = UInt32(defaults.integer(forKey: DefaultsKeys.highlightHotkeyModifiers))
        } else {
            self.highlightHotkeyCode = HotkeyCenter.defaultHighlightKeyCode
            self.highlightHotkeyModifiers = HotkeyCenter.defaultHighlightModifiers
        }

        if defaults.object(forKey: DefaultsKeys.autoCopy) != nil {
            self.autoCopyOnSave = defaults.bool(forKey: DefaultsKeys.autoCopy)
        } else {
            self.autoCopyOnSave = true
        }

        self.presets = PresetMessages.load()

        super.init()

        hotkeyCenter.onTrigger = { [weak self] slot in
            self?.handleHotkeyTrigger(slot)
        }
        registerAllHotkeys()
        setupStatusBarItem()
        reloadNits()
    }

    // MARK: - Global hotkeys

    private func registerAllHotkeys() {
        let okLasso = hotkeyCenter.register(slot: .lasso, keyCode: lassoHotkeyCode, carbonModifiers: lassoHotkeyModifiers)
        let okHighlight = hotkeyCenter.register(slot: .highlight, keyCode: highlightHotkeyCode, carbonModifiers: highlightHotkeyModifiers)
        updateHotkeyUI()
        if !okLasso {
            setStatus("Lasso hotkey \(lassoHotkeyDisplayName) is already in use — click it to rebind.", isError: true)
        } else if !okHighlight {
            setStatus("Highlight hotkey \(highlightHotkeyDisplayName) is already in use — click it to rebind.", isError: true)
        }
    }

    private var lassoHotkeyDisplayName: String {
        HotkeyCenter.displayName(keyCode: lassoHotkeyCode, carbonModifiers: lassoHotkeyModifiers)
    }

    private var highlightHotkeyDisplayName: String {
        HotkeyCenter.displayName(keyCode: highlightHotkeyCode, carbonModifiers: highlightHotkeyModifiers)
    }

    private func updateHotkeyUI() {
        let lDisplay = lassoHotkeyDisplayName
        let hDisplay = highlightHotkeyDisplayName
        lassoHotkeyButton.title = capturingSlot == .lasso ? "Press keys…" : lDisplay
        highlightHotkeyButton.title = capturingSlot == .highlight ? "Press keys…" : hDisplay
        lassoButton.title = "Lasso  (\(lDisplay))"
        highlightButton.title = "Highlight  (\(hDisplay))"
        statusMenuLassoItem?.title = "Lasso (\(lDisplay))"
        statusMenuHighlightItem?.title = "Highlight (\(hDisplay))"
    }

    private func handleHotkeyTrigger(_ slot: HotkeyCenter.Slot) {
        let tool: AnnotationKind = (slot == .lasso) ? .lasso : .highlight
        if let active = session {
            active.triggerTool(tool)
            return
        }
        startNewNit(initialTool: tool)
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
        let lassoItem = NSMenuItem(
            title: "Lasso (\(lassoHotkeyDisplayName))",
            action: #selector(triggerLassoAction),
            keyEquivalent: ""
        )
        lassoItem.target = self
        menu.addItem(lassoItem)
        self.statusMenuLassoItem = lassoItem

        let highlightItem = NSMenuItem(
            title: "Highlight (\(highlightHotkeyDisplayName))",
            action: #selector(triggerHighlightAction),
            keyEquivalent: ""
        )
        highlightItem.target = self
        menu.addItem(highlightItem)
        self.statusMenuHighlightItem = highlightItem

        menu.addItem(.separator())

        let copyFolderItem = NSMenuItem(
            title: "Copy Folder Path",
            action: #selector(copyFolderPathAction),
            keyEquivalent: ""
        )
        copyFolderItem.target = self
        menu.addItem(copyFolderItem)

        let copyLatestItem = NSMenuItem(
            title: "Copy Latest Nit Path",
            action: #selector(copyLatestNitAction),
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
            reloadNits()
            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }

        let w = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 510, height: 550),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        w.title = "Nits"
        w.minSize = NSSize(width: 470, height: 480)
        w.isRestorable = false
        w.center()
        self.window = w

        let titleLabel = NSTextField(labelWithString: "Nits")
        titleLabel.font = .systemFont(ofSize: 20, weight: .bold)

        let subtitleLabel = NSTextField(labelWithString: "Capture window or desktop screenshots with numbered lassos and coarse text highlights, attach quick or voice notes, and copy the path for a coding agent.")
        subtitleLabel.font = .systemFont(ofSize: 12)
        subtitleLabel.textColor = .secondaryLabelColor
        subtitleLabel.lineBreakMode = .byWordWrapping
        subtitleLabel.maximumNumberOfLines = 2

        lassoButton.bezelStyle = .rounded
        lassoButton.controlSize = .large
        lassoButton.font = .systemFont(ofSize: 13, weight: .semibold)
        lassoButton.keyEquivalent = "\r"
        lassoButton.target = self
        lassoButton.action = #selector(startLassoFromWindowAction)

        highlightButton.bezelStyle = .rounded
        highlightButton.controlSize = .large
        highlightButton.font = .systemFont(ofSize: 13, weight: .semibold)
        highlightButton.target = self
        highlightButton.action = #selector(startHighlightFromWindowAction)

        let primaryRow = NSStackView(views: [lassoButton, highlightButton])
        primaryRow.orientation = .horizontal
        primaryRow.distribution = .fillEqually
        primaryRow.spacing = 10

        let lassoHKLabel = NSTextField(labelWithString: "Lasso hotkey:")
        lassoHKLabel.font = .systemFont(ofSize: 12)
        lassoHKLabel.textColor = .secondaryLabelColor

        lassoHotkeyButton.bezelStyle = .rounded
        lassoHotkeyButton.controlSize = .small
        lassoHotkeyButton.font = .monospacedDigitSystemFont(ofSize: 12, weight: .medium)
        lassoHotkeyButton.target = self
        lassoHotkeyButton.action = #selector(lassoHotkeyButtonClicked)

        let highlightHKLabel = NSTextField(labelWithString: "Highlight hotkey:")
        highlightHKLabel.font = .systemFont(ofSize: 12)
        highlightHKLabel.textColor = .secondaryLabelColor

        highlightHotkeyButton.bezelStyle = .rounded
        highlightHotkeyButton.controlSize = .small
        highlightHotkeyButton.font = .monospacedDigitSystemFont(ofSize: 12, weight: .medium)
        highlightHotkeyButton.target = self
        highlightHotkeyButton.action = #selector(highlightHotkeyButtonClicked)

        let hotkeyRow = NSStackView(views: [lassoHKLabel, lassoHotkeyButton, highlightHKLabel, highlightHotkeyButton])
        hotkeyRow.orientation = .horizontal
        hotkeyRow.spacing = 8
        hotkeyRow.alignment = .centerY

        // Default quick messages editor
        let presetsCaption = NSTextField(labelWithString: "Default quick messages (comma-separated):")
        presetsCaption.font = .systemFont(ofSize: 12, weight: .medium)
        presetsCaption.textColor = .secondaryLabelColor

        presetsField.stringValue = presets.joined(separator: ", ")
        presetsField.placeholderString = PresetMessages.builtInDefaults.joined(separator: ", ")
        presetsField.font = .systemFont(ofSize: 12)
        presetsField.delegate = self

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
        copyLatestButton.action = #selector(copyLatestNitAction)

        let copyRow = NSStackView(views: [copyFolderButton, copyLatestButton])
        copyRow.orientation = .horizontal
        copyRow.spacing = 8

        autoCopyCheckbox.state = autoCopyOnSave ? .on : .off
        autoCopyCheckbox.font = .systemFont(ofSize: 12)
        autoCopyCheckbox.target = self
        autoCopyCheckbox.action = #selector(autoCopyToggled)

        // Saved nits list
        nitsCountLabel.font = .systemFont(ofSize: 11, weight: .semibold)
        nitsCountLabel.textColor = .secondaryLabelColor

        let col = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("NitCol"))
        col.title = "Saved Nits (double-click to copy path)"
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
            primaryRow,
            hotkeyRow,
            presetsCaption,
            presetsField,
            sep1,
            folderCaption,
            folderRow,
            copyRow,
            autoCopyCheckbox,
            sep2,
            nitsCountLabel,
            tableScroll,
            statusLabel,
            privacyButton,
        ])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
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
            primaryRow.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -36),
            presetsField.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -36),
            sep1.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -36),
            sep2.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -36),
            folderRow.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -36),
            tableScroll.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -36),
            tableScroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 110),
            subtitleLabel.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -36),
            statusLabel.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -36),
        ])

        updateHotkeyUI()
        refreshFolderUI()
        reloadNits()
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

    private func reloadNits() {
        savedNits = NitStore.listNits(in: outputDirectory)
        let count = savedNits.count
        nitsCountLabel.stringValue = count == 0
            ? "No saved nits yet in \(outputDirectory.lastPathComponent)/"
            : "\(count) saved nit\(count == 1 ? "" : "s") in \(outputDirectory.lastPathComponent)/"
        copyLatestButton.isEnabled = !savedNits.isEmpty
        statusMenuCopyLatestItem?.isEnabled = !savedNits.isEmpty
        tableView.reloadData()
    }

    private func setStatus(_ message: String, isError: Bool = false, showPrivacy: Bool = false) {
        statusLabel.stringValue = message
        statusLabel.textColor = isError ? .systemRed : .secondaryLabelColor
        privacyButton.isHidden = !showPrivacy
    }

    // MARK: - Presets editing

    func controlTextDidChange(_ obj: Notification) {
        guard (obj.object as? NSTextField) === presetsField else { return }
        let parsed = PresetMessages.parseCSV(presetsField.stringValue)
        if !parsed.isEmpty {
            presets = parsed
            PresetMessages.save(parsed)
        }
    }

    func controlTextDidEndEditing(_ obj: Notification) {
        guard (obj.object as? NSTextField) === presetsField else { return }
        let parsed = PresetMessages.parseCSV(presetsField.stringValue)
        presets = parsed.isEmpty ? PresetMessages.builtInDefaults : parsed
        PresetMessages.save(presets)
        presetsField.stringValue = presets.joined(separator: ", ")
    }

    // MARK: - Actions

    @objc func showMainWindowAction() {
        showMainWindow()
    }

    @objc func startLassoFromWindowAction() {
        window?.orderOut(nil)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { [weak self] in
            self?.triggerToolOrStart(.lasso)
        }
    }

    @objc func startHighlightFromWindowAction() {
        window?.orderOut(nil)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { [weak self] in
            self?.triggerToolOrStart(.highlight)
        }
    }

    @objc func triggerLassoAction() {
        triggerToolOrStart(.lasso)
    }

    @objc func triggerHighlightAction() {
        triggerToolOrStart(.highlight)
    }

    private func triggerToolOrStart(_ tool: AnnotationKind) {
        if let active = session {
            active.triggerTool(tool)
        } else {
            startNewNit(initialTool: tool)
        }
    }

    private func startNewNit(initialTool: AnnotationKind) {
        let newSession = NitSession(
            outputDirectory: outputDirectory,
            initialScope: .window,
            presets: presets
        )
        newSession.onSaved = { [weak self] result in
            guard let self else { return }
            self.session = nil
            self.reloadNits()
            if self.autoCopyOnSave {
                self.copyToClipboard(self.outputDirectory.path)
                self.setStatus("Saved nit \(result.id) — folder path copied to clipboard.")
                self.showToast("Saved nit \(result.id) · Copied \(self.outputDirectory.lastPathComponent)/ path")
            } else {
                self.setStatus("Saved nit \(result.id) to \(self.outputDirectory.path)")
                self.showToast("Saved nit \(result.id)")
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
        newSession.onDiscard = { [weak self] in
            self?.session = nil
        }

        self.session = newSession
        newSession.begin(initialTool: initialTool)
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
            reloadNits()
            setStatus("Output folder set to \(url.path)")
        }
    }

    @objc private func revealFolderAction() {
        try? NitStore.ensureDirectoryReadme(in: outputDirectory)
        NSWorkspace.shared.open(outputDirectory)
    }

    @objc func copyFolderPathAction() {
        try? NitStore.ensureDirectoryReadme(in: outputDirectory)
        copyToClipboard(outputDirectory.path)
        setStatus("Copied folder path: \(outputDirectory.path)")
        showToast("Copied \(outputDirectory.path)")
    }

    @objc func copyLatestNitAction() {
        reloadNits()
        guard let latest = savedNits.first else {
            setStatus("No saved nits yet.", isError: true)
            return
        }
        copyToClipboard(latest.directoryURL.path)
        setStatus("Copied latest nit path: \(latest.directoryURL.path)")
        showToast("Copied nit \(latest.id) path")
    }

    @objc private func autoCopyToggled() {
        autoCopyOnSave = (autoCopyCheckbox.state == .on)
        UserDefaults.standard.set(autoCopyOnSave, forKey: DefaultsKeys.autoCopy)
    }

    @objc private func tableDoubleClicked() {
        let row = tableView.clickedRow
        guard row >= 0, row < savedNits.count else { return }
        let nit = savedNits[row]
        copyToClipboard(nit.directoryURL.path)
        setStatus("Copied nit path: \(nit.directoryURL.path)")
        showToast("Copied nit \(nit.id) path")
    }

    @objc private func openPrivacySettingsAction() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
            NSWorkspace.shared.open(url)
        }
    }

    // MARK: - Hotkey rebinding

    @objc private func lassoHotkeyButtonClicked() {
        beginCapturingHotkey(for: .lasso)
    }

    @objc private func highlightHotkeyButtonClicked() {
        beginCapturingHotkey(for: .highlight)
    }

    private func beginCapturingHotkey(for slot: HotkeyCenter.Slot) {
        if capturingSlot == slot {
            stopCapturingHotkey()
            registerAllHotkeys()
            return
        }
        stopCapturingHotkey()
        capturingSlot = slot
        hotkeyCenter.unregisterAll()
        updateHotkeyUI()
        let label = (slot == .lasso) ? "Lasso" : "Highlight"
        setStatus("Press a new \(label) hotkey (e.g. ⌘⇧-, ⌘⇧H, or F13). Press Esc to cancel.")

        captureMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, let activeSlot = self.capturingSlot else { return event }
            if event.keyCode == 53 { // Esc cancels capture
                self.stopCapturingHotkey()
                self.registerAllHotkeys()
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
            switch activeSlot {
            case .lasso:
                if code == self.highlightHotkeyCode && mods == self.highlightHotkeyModifiers {
                    NSSound.beep()
                    self.setStatus("That shortcut is already assigned to Highlight.", isError: true)
                    return nil
                }
                self.lassoHotkeyCode = code
                self.lassoHotkeyModifiers = mods
                UserDefaults.standard.set(Int(code), forKey: DefaultsKeys.lassoHotkeyCode)
                UserDefaults.standard.set(Int(mods), forKey: DefaultsKeys.lassoHotkeyModifiers)
            case .highlight:
                if code == self.lassoHotkeyCode && mods == self.lassoHotkeyModifiers {
                    NSSound.beep()
                    self.setStatus("That shortcut is already assigned to Lasso.", isError: true)
                    return nil
                }
                self.highlightHotkeyCode = code
                self.highlightHotkeyModifiers = mods
                UserDefaults.standard.set(Int(code), forKey: DefaultsKeys.highlightHotkeyCode)
                UserDefaults.standard.set(Int(mods), forKey: DefaultsKeys.highlightHotkeyModifiers)
            }
            self.stopCapturingHotkey()
            self.registerAllHotkeys()
            let updatedName = (activeSlot == .lasso) ? self.lassoHotkeyDisplayName : self.highlightHotkeyDisplayName
            self.setStatus("\(activeSlot == .lasso ? "Lasso" : "Highlight") hotkey set to \(updatedName).")
            return nil
        }
    }

    private func stopCapturingHotkey() {
        capturingSlot = nil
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
        savedNits.count
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard row >= 0, row < savedNits.count else { return nil }
        let nit = savedNits[row]
        let cellID = NSUserInterfaceItemIdentifier("NitCell")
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

        let counts = "\(nit.lassoCount)L/\(nit.highlightCount)H"
        cell.textField?.stringValue = "\(nit.id)  [\(counts)] — \(nit.preview)"
        cell.textField?.font = .systemFont(ofSize: 12)
        cell.toolTip = nit.directoryURL.path
        return cell
    }

    // MARK: - Automated self-test (`--selftest`)

    func runSelfTest() {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("nits-selftest-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        do {
            func makeBaseImage(r: CGFloat, g: CGFloat, b: CGFloat) -> CGImage {
                let sRGB = CGColorSpace(name: CGColorSpace.sRGB)!
                let ctx = CGContext(
                    data: nil,
                    width: 800,
                    height: 600,
                    bitsPerComponent: 8,
                    bytesPerRow: 0,
                    space: sRGB,
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                )!
                ctx.setFillColor(CGColor(srgbRed: r, green: g, blue: b, alpha: 1))
                ctx.fill(CGRect(x: 0, y: 0, width: 800, height: 600))
                return ctx.makeImage()!
            }

            let m1 = CapturedMark(
                id: "m-1",
                kind: .lasso,
                scope: .window,
                displayID: 1,
                appName: "Safari",
                bundleIdentifier: "com.apple.Safari",
                windowTitle: "Landing Page",
                captureSizePoints: CGSize(width: 400, height: 300),
                scale: 2.0,
                rawImage: makeBaseImage(r: 0.12, g: 0.14, b: 0.18),
                localPoints: [CGPoint(x: 50, y: 200), CGPoint(x: 160, y: 200), CGPoint(x: 160, y: 120), CGPoint(x: 50, y: 120), CGPoint(x: 50, y: 200)]
            )
            m1.note.transcript = "Make this button wider and green."
            m1.note.textNote = "Use #22c55e"

            let m2 = CapturedMark(
                id: "m-2",
                kind: .highlight,
                scope: .desktop,
                displayID: 1,
                appName: "Safari",
                bundleIdentifier: "com.apple.Safari",
                windowTitle: "Docs",
                captureSizePoints: CGSize(width: 400, height: 300),
                scale: 2.0,
                rawImage: makeBaseImage(r: 0.96, g: 0.96, b: 0.97),
                localPoints: [CGPoint(x: 60, y: 70), CGPoint(x: 320, y: 70)]
            )
            m2.note.textNote = "Delete this."

            let overall = NoteAttachment()
            overall.textNote = "Check spacing on desktop."

            let saved = try NitStore.saveNit(
                to: tmpDir,
                overall: overall,
                marks: [m1, m2]
            )

            let fm = FileManager.default
            assert(fm.fileExists(atPath: tmpDir.appendingPathComponent("README.md").path))
            assert(fm.fileExists(atPath: saved.markdownURL.path))
            assert(fm.fileExists(atPath: saved.directoryURL.appendingPathComponent("nit.json").path))
            assert(fm.fileExists(atPath: saved.directoryURL.appendingPathComponent("mark-01-lasso.png").path))
            assert(fm.fileExists(atPath: saved.directoryURL.appendingPathComponent("mark-02-highlight.png").path))

            let md = try String(contentsOf: saved.markdownURL, encoding: .utf8)
            assert(md.contains("# Nit \(saved.id)"))
            assert(md.contains("### Mark 1 (Lasso)"))
            assert(md.contains("mark-01-lasso.png"))
            assert(md.contains("### Mark 2 (Highlight)"))
            assert(md.contains("mark-02-highlight.png"))
            assert(md.contains("Make this button wider and green."))
            assert(md.contains("Delete this."))
            assert(md.contains("Window capture"))
            assert(md.contains("Desktop capture"))

            let listed = NitStore.listNits(in: tmpDir)
            assert(listed.count == 1 && listed[0].id == saved.id && listed[0].lassoCount == 1 && listed[0].highlightCount == 1)

            print("SELFTEST-OK (\(saved.id), 1 lasso + 1 highlight, per-mark screenshots verified)")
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
