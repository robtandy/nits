import AppKit
import CoreGraphics
import Foundation

/// Single unified native macOS window + menu bar item + dual global hotkeys.
///
/// Layout:
/// - Left main column (385pt wide): Lasso/Highlight buttons, Capture (Window/Desktop)
///   and Default preset dropdowns, Current Nit inventory & Save/Discard controls,
///   downward-extending Marks list, Copy Path buttons, and collapsible Settings/Saved Nits.
/// - Right drawer (+420pt when a mark or Overall Note is active): screenshot preview
///   (for marks) + concise inline note editor (preset buttons, voice record/play, text box,
///   Delete button, and an idiomatic `«` collapse button).
final class AppController: NSObject, NSTableViewDataSource, NSTableViewDelegate, NSTextFieldDelegate, NSTextViewDelegate {

    private enum DefaultsKeys {
        static let outputDir = "outputDirectoryPath"
        static let lassoHotkeyCode = "annotateHotkeyCode"
        static let lassoHotkeyModifiers = "annotateHotkeyModifiers"
        static let highlightHotkeyCode = "highlightHotkeyCode"
        static let highlightHotkeyModifiers = "highlightHotkeyModifiers"
        static let autoCopy = "autoCopyPathOnSave"
    }

    private enum DrawerTarget: Equatable {
        case mark(String)
        case overall
    }

    private let mainColumnWidth: CGFloat = 385
    private let drawerWidth: CGFloat = 420
    private let markRowHeight: CGFloat = 38

    private let hotkeyCenter = HotkeyCenter()
    private let session = NitSession()
    private let voiceRecorder = VoiceNoteRecorder()
    private var recordingTimer: Timer?
    private var recordingTargetAttachment: NoteAttachment?

    private var statusItem: NSStatusItem?
    private var statusMenuCopyLatestItem: NSMenuItem?
    private var statusMenuLassoItem: NSMenuItem?
    private var statusMenuHighlightItem: NSMenuItem?

    private var window: NSWindow?

    // Preferences
    private var outputDirectory: URL
    private var lassoHotkeyCode: UInt32
    private var lassoHotkeyModifiers: UInt32
    private var highlightHotkeyCode: UInt32
    private var highlightHotkeyModifiers: UInt32
    private var autoCopyOnSave: Bool
    private var presets: [String]

    // UI state
    private var capturingSlot: HotkeyCenter.Slot?
    private var captureMonitor: Any?
    private var drawerTarget: DrawerTarget? = nil
    private var isSettingsExpanded = false
    private var isProgrammaticallyUpdatingText = false
    private var transcriptionStatusText: String? = nil
    private var savedNits: [SavedNitSummary] = []

    // Dynamic layout constraints
    private var marksScrollHeightConstraint: NSLayoutConstraint?
    private var drawerWidthConstraint: NSLayoutConstraint?

    // Main column widgets
    private let lassoButton = NSButton(title: "Lasso", target: nil, action: nil)
    private let highlightButton = NSButton(title: "Highlight", target: nil, action: nil)
    private let scopePopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let stampPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let inventoryLabel = NSTextField(labelWithString: "Current Nit")
    private let overallButton = NSButton(title: "Overall Note", target: nil, action: nil)
    private let discardButton = NSButton(title: "Discard", target: nil, action: nil)
    private let saveNitButton = NSButton(title: "Save Nit", target: nil, action: nil)

    private let marksTableView = NSTableView()
    private let marksScrollView = NSScrollView()

    private let copyFolderButton = NSButton(title: "Copy Folder Path", target: nil, action: nil)
    private let copyLatestButton = NSButton(title: "Copy Latest Nit", target: nil, action: nil)

    // Collapsible Settings & Saved Nits
    private let settingsToggleButton = NSButton(title: "Settings & Saved Nits", target: nil, action: nil)
    private let settingsContainer = NSStackView()
    private let folderPathLabel = NSTextField(labelWithString: "")
    private let chooseFolderButton = NSButton(title: "Choose…", target: nil, action: nil)
    private let revealFolderButton = NSButton(title: "Reveal", target: nil, action: nil)
    private let autoCopyCheckbox = NSButton(checkboxWithTitle: "Auto-copy folder path after saving a nit", target: nil, action: nil)
    private let lassoHotkeyButton = NSButton(title: "", target: nil, action: nil)
    private let highlightHotkeyButton = NSButton(title: "", target: nil, action: nil)
    private let presetsField = NSTextField(string: "")
    private let savedNitsCountLabel = NSTextField(labelWithString: "")
    private let savedNitsTableView = NSTableView()

    private let statusLabel = NSTextField(labelWithString: "")
    private let privacyButton = NSButton(title: "Open Privacy Settings", target: nil, action: nil)

    // Right-side integrated drawer widgets (screenshot + concise note editor)
    private let drawerContainer = NSView()
    private let drawerStack = NSStackView()
    private let drawerMetaLabel = NSTextField(labelWithString: "")
    private let closeDrawerButton = NSButton(title: "", target: nil, action: nil)
    private let imageFrame = NSView()
    private let previewImageView = NSImageView()
    private let presetRowsContainer = NSStackView()
    private let recordButton = NSButton(title: "● Record", target: nil, action: nil)
    private let playButton = NSButton(title: "▶ Play", target: nil, action: nil)
    private let deleteAudioButton = NSButton(title: "Delete Audio", target: nil, action: nil)
    private let voiceFeedbackLabel = NSTextField(wrappingLabelWithString: "")
    private let noteTextView = NSTextView()
    private let deleteMarkButton = NSButton(title: "Delete", target: nil, action: nil)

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

        session.onStateChanged = { [weak self] in
            self?.syncUIWithSession()
        }
        session.onMarkCaptured = { [weak self] mark, shouldOpenEditor in
            self?.handleMarkCaptured(mark, shouldOpenEditor: shouldOpenEditor)
        }
        session.onSaved = { [weak self] result in
            self?.handleNitSaved(result)
        }
        session.onError = { [weak self] message in
            self?.handleSessionError(message)
        }

        hotkeyCenter.onTrigger = { [weak self] slot in
            self?.handleHotkeyTrigger(slot)
        }
        registerAllHotkeys()
        setupStatusBarItem()
        reloadSavedNits()
    }

    // MARK: - Global hotkeys

    private func registerAllHotkeys() {
        let okLasso = hotkeyCenter.register(slot: .lasso, keyCode: lassoHotkeyCode, carbonModifiers: lassoHotkeyModifiers)
        let okHighlight = hotkeyCenter.register(slot: .highlight, keyCode: highlightHotkeyCode, carbonModifiers: highlightHotkeyModifiers)
        updateHotkeyUI()
        if !okLasso {
            setStatus("Lasso hotkey \(lassoHotkeyDisplayName) is already in use — rebind in Settings.", isError: true)
        } else if !okHighlight {
            setStatus("Highlight hotkey \(highlightHotkeyDisplayName) is already in use — rebind in Settings.", isError: true)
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
        lassoButton.title = session.drawingTool == .lasso ? "● Drawing Lasso" : "● Lasso (\(lDisplay))"
        highlightButton.title = session.drawingTool == .highlight ? "● Highlighting" : "● Highlight (\(hDisplay))"
        statusMenuLassoItem?.title = "Lasso (\(lDisplay))"
        statusMenuHighlightItem?.title = "Highlight (\(hDisplay))"
    }

    private func handleHotkeyTrigger(_ slot: HotkeyCenter.Slot) {
        stopActiveRecordingIfNeeded()
        let tool: AnnotationKind = (slot == .lasso) ? .lasso : .highlight
        showMainWindow(activate: false)
        session.triggerTool(tool)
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

    // MARK: - Unified Main Window

    func showMainWindow(activate: Bool = true) {
        if let window {
            reloadSavedNits()
            if activate {
                window.makeKeyAndOrderFront(nil)
                NSApp.activate(ignoringOtherApps: true)
            } else {
                window.orderFrontRegardless()
            }
            return
        }

        let w = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: mainColumnWidth, height: 260),
            styleMask: [.titled, .closable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        w.title = "Nits"
        w.isRestorable = false
        w.center()
        self.window = w

        let leftColumn = buildLeftColumn()
        let rightDrawer = buildDrawer()

        let root = NSView()
        root.addSubview(leftColumn)
        root.addSubview(rightDrawer)
        w.contentView = root

        let dwc = rightDrawer.widthAnchor.constraint(equalToConstant: 0)
        drawerWidthConstraint = dwc

        NSLayoutConstraint.activate([
            leftColumn.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            leftColumn.topAnchor.constraint(equalTo: root.topAnchor),
            leftColumn.bottomAnchor.constraint(lessThanOrEqualTo: root.bottomAnchor),
            leftColumn.widthAnchor.constraint(equalToConstant: mainColumnWidth),

            rightDrawer.leadingAnchor.constraint(equalTo: leftColumn.trailingAnchor),
            rightDrawer.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            rightDrawer.topAnchor.constraint(equalTo: root.topAnchor),
            rightDrawer.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            dwc,
        ])

        rebuildStampPopup()
        rebuildPresetButtons()
        updateHotkeyUI()
        refreshFolderUI()
        reloadSavedNits()
        syncUIWithSession()

        w.makeKeyAndOrderFront(nil)
        if activate {
            NSApp.activate(ignoringOtherApps: true)
        }
    }

    private func buildLeftColumn() -> NSView {
        // 1. Primary Lasso / Highlight buttons
        lassoButton.bezelStyle = .rounded
        lassoButton.controlSize = .large
        lassoButton.font = .systemFont(ofSize: 12, weight: .semibold)
        lassoButton.target = self
        lassoButton.action = #selector(triggerLassoAction)

        highlightButton.bezelStyle = .rounded
        highlightButton.controlSize = .large
        highlightButton.font = .systemFont(ofSize: 12, weight: .semibold)
        highlightButton.target = self
        highlightButton.action = #selector(triggerHighlightAction)

        let toolsRow = NSStackView(views: [lassoButton, highlightButton])
        toolsRow.orientation = .horizontal
        toolsRow.distribution = .fillEqually
        toolsRow.spacing = 8

        // 2. Capture scope + Default message dropdowns
        let captureLabel = NSTextField(labelWithString: "Capture:")
        captureLabel.font = .systemFont(ofSize: 11, weight: .medium)
        captureLabel.textColor = .secondaryLabelColor

        scopePopup.controlSize = .small
        scopePopup.font = .systemFont(ofSize: 11)
        scopePopup.addItems(withTitles: ["Window", "Desktop"])
        scopePopup.selectItem(at: 0)
        scopePopup.target = self
        scopePopup.action = #selector(scopeChangedAction)

        let defaultLabel = NSTextField(labelWithString: "Default:")
        defaultLabel.font = .systemFont(ofSize: 11, weight: .medium)
        defaultLabel.textColor = .secondaryLabelColor

        stampPopup.controlSize = .small
        stampPopup.font = .systemFont(ofSize: 11)
        stampPopup.target = self
        stampPopup.action = #selector(stampChangedAction)

        let optionsRow = NSStackView(views: [captureLabel, scopePopup, defaultLabel, stampPopup])
        optionsRow.orientation = .horizontal
        optionsRow.alignment = .centerY
        optionsRow.spacing = 6

        // 3. Current Nit inventory + actions
        inventoryLabel.font = .systemFont(ofSize: 12, weight: .semibold)
        inventoryLabel.textColor = .labelColor

        overallButton.bezelStyle = .rounded
        overallButton.controlSize = .small
        overallButton.target = self
        overallButton.action = #selector(overallNoteAction)

        discardButton.bezelStyle = .rounded
        discardButton.controlSize = .small
        discardButton.target = self
        discardButton.action = #selector(discardNitAction)

        saveNitButton.bezelStyle = .rounded
        saveNitButton.controlSize = .small
        saveNitButton.font = .systemFont(ofSize: 12, weight: .semibold)
        saveNitButton.keyEquivalent = "s"
        saveNitButton.keyEquivalentModifierMask = [.command]
        saveNitButton.target = self
        saveNitButton.action = #selector(saveNitAction)

        let spacer1 = NSView()
        spacer1.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let nitActionsRow = NSStackView(views: [overallButton, spacer1, discardButton, saveNitButton])
        nitActionsRow.orientation = .horizontal
        nitActionsRow.alignment = .centerY
        nitActionsRow.spacing = 6

        // 4. Downward-extending Marks List
        let markCol = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("CurrentMarkCol"))
        markCol.title = "Marks"
        marksTableView.addTableColumn(markCol)
        marksTableView.headerView = nil
        marksTableView.rowHeight = markRowHeight
        marksTableView.usesAlternatingRowBackgroundColors = true
        marksTableView.dataSource = self
        marksTableView.delegate = self

        marksScrollView.documentView = marksTableView
        marksScrollView.hasVerticalScroller = true
        marksScrollView.borderType = .bezelBorder
        marksScrollView.translatesAutoresizingMaskIntoConstraints = false
        marksScrollView.isHidden = true

        let mhc = marksScrollView.heightAnchor.constraint(equalToConstant: 0)
        marksScrollHeightConstraint = mhc
        mhc.isActive = true

        // 5. Copy Path buttons (always visible)
        copyFolderButton.bezelStyle = .rounded
        copyFolderButton.controlSize = .regular
        copyFolderButton.target = self
        copyFolderButton.action = #selector(copyFolderPathAction)

        copyLatestButton.bezelStyle = .rounded
        copyLatestButton.controlSize = .regular
        copyLatestButton.target = self
        copyLatestButton.action = #selector(copyLatestNitAction)

        let copyRow = NSStackView(views: [copyFolderButton, copyLatestButton])
        copyRow.orientation = .horizontal
        copyRow.distribution = .fillEqually
        copyRow.spacing = 8

        // 6. Collapsible Settings & Saved Nits disclosure
        settingsToggleButton.bezelStyle = .inline
        settingsToggleButton.setButtonType(.pushOnPushOff)
        settingsToggleButton.font = .systemFont(ofSize: 11, weight: .medium)
        settingsToggleButton.imagePosition = .imageLeading
        settingsToggleButton.image = NSImage(systemSymbolName: "chevron.right", accessibilityDescription: "Expand settings")
        settingsToggleButton.target = self
        settingsToggleButton.action = #selector(toggleSettingsAction)

        buildSettingsContainer()
        settingsContainer.isHidden = true

        // 7. Status & Privacy
        statusLabel.font = .systemFont(ofSize: 11)
        statusLabel.textColor = .secondaryLabelColor
        statusLabel.lineBreakMode = .byWordWrapping
        statusLabel.maximumNumberOfLines = 3
        statusLabel.isHidden = true

        privacyButton.bezelStyle = .rounded
        privacyButton.controlSize = .small
        privacyButton.target = self
        privacyButton.action = #selector(openPrivacySettingsAction)
        privacyButton.isHidden = true

        let sep1 = makeSeparator()
        let sep2 = makeSeparator()
        let sep3 = makeSeparator()

        let stack = NSStackView(views: [
            toolsRow,
            optionsRow,
            sep1,
            inventoryLabel,
            nitActionsRow,
            marksScrollView,
            sep2,
            copyRow,
            sep3,
            settingsToggleButton,
            settingsContainer,
            statusLabel,
            privacyButton,
        ])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 9
        stack.edgeInsets = NSEdgeInsets(top: 14, left: 16, bottom: 14, right: 16)
        stack.translatesAutoresizingMaskIntoConstraints = false

        let contentWidth = mainColumnWidth - 32
        NSLayoutConstraint.activate([
            toolsRow.widthAnchor.constraint(equalToConstant: contentWidth),
            optionsRow.widthAnchor.constraint(equalToConstant: contentWidth),
            stampPopup.widthAnchor.constraint(lessThanOrEqualToConstant: 140),
            sep1.widthAnchor.constraint(equalToConstant: contentWidth),
            nitActionsRow.widthAnchor.constraint(equalToConstant: contentWidth),
            marksScrollView.widthAnchor.constraint(equalToConstant: contentWidth),
            sep2.widthAnchor.constraint(equalToConstant: contentWidth),
            copyRow.widthAnchor.constraint(equalToConstant: contentWidth),
            sep3.widthAnchor.constraint(equalToConstant: contentWidth),
            settingsContainer.widthAnchor.constraint(equalToConstant: contentWidth),
            statusLabel.widthAnchor.constraint(equalToConstant: contentWidth),
        ])

        return stack
    }

    private func buildSettingsContainer() {
        let contentWidth = mainColumnWidth - 32

        let folderCaption = NSTextField(labelWithString: "Output folder:")
        folderCaption.font = .systemFont(ofSize: 11, weight: .medium)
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
        folderRow.alignment = .centerY
        folderRow.spacing = 6

        autoCopyCheckbox.state = autoCopyOnSave ? .on : .off
        autoCopyCheckbox.font = .systemFont(ofSize: 11)
        autoCopyCheckbox.target = self
        autoCopyCheckbox.action = #selector(autoCopyToggled)

        let lLabel = NSTextField(labelWithString: "Lasso:")
        lLabel.font = .systemFont(ofSize: 11)
        lLabel.textColor = .secondaryLabelColor

        lassoHotkeyButton.bezelStyle = .rounded
        lassoHotkeyButton.controlSize = .small
        lassoHotkeyButton.font = .monospacedDigitSystemFont(ofSize: 11, weight: .medium)
        lassoHotkeyButton.target = self
        lassoHotkeyButton.action = #selector(lassoHotkeyButtonClicked)

        let hLabel = NSTextField(labelWithString: "Highlight:")
        hLabel.font = .systemFont(ofSize: 11)
        hLabel.textColor = .secondaryLabelColor

        highlightHotkeyButton.bezelStyle = .rounded
        highlightHotkeyButton.controlSize = .small
        highlightHotkeyButton.font = .monospacedDigitSystemFont(ofSize: 11, weight: .medium)
        highlightHotkeyButton.target = self
        highlightHotkeyButton.action = #selector(highlightHotkeyButtonClicked)

        let hotkeysRow = NSStackView(views: [lLabel, lassoHotkeyButton, hLabel, highlightHotkeyButton])
        hotkeysRow.orientation = .horizontal
        hotkeysRow.alignment = .centerY
        hotkeysRow.spacing = 6

        let presetsCaption = NSTextField(labelWithString: "Quick messages (comma-separated):")
        presetsCaption.font = .systemFont(ofSize: 11, weight: .medium)
        presetsCaption.textColor = .secondaryLabelColor

        presetsField.stringValue = presets.joined(separator: ", ")
        presetsField.placeholderString = PresetMessages.builtInDefaults.joined(separator: ", ")
        presetsField.font = .systemFont(ofSize: 11)
        presetsField.delegate = self

        savedNitsCountLabel.font = .systemFont(ofSize: 11, weight: .semibold)
        savedNitsCountLabel.textColor = .secondaryLabelColor

        let col = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("SavedNitCol"))
        col.title = "Saved Nits"
        savedNitsTableView.addTableColumn(col)
        savedNitsTableView.headerView = nil
        savedNitsTableView.rowHeight = 28
        savedNitsTableView.usesAlternatingRowBackgroundColors = true
        savedNitsTableView.dataSource = self
        savedNitsTableView.delegate = self
        savedNitsTableView.doubleAction = #selector(savedNitsDoubleClicked)
        savedNitsTableView.target = self

        let savedScroll = NSScrollView()
        savedScroll.documentView = savedNitsTableView
        savedScroll.hasVerticalScroller = true
        savedScroll.borderType = .bezelBorder
        savedScroll.translatesAutoresizingMaskIntoConstraints = false

        settingsContainer.orientation = .vertical
        settingsContainer.alignment = .leading
        settingsContainer.spacing = 7
        settingsContainer.translatesAutoresizingMaskIntoConstraints = false
        for v in [folderCaption, folderRow, autoCopyCheckbox, hotkeysRow, presetsCaption, presetsField, savedNitsCountLabel, savedScroll] as [NSView] {
            settingsContainer.addArrangedSubview(v)
        }

        NSLayoutConstraint.activate([
            folderRow.widthAnchor.constraint(equalToConstant: contentWidth),
            presetsField.widthAnchor.constraint(equalToConstant: contentWidth),
            savedScroll.widthAnchor.constraint(equalToConstant: contentWidth),
            savedScroll.heightAnchor.constraint(equalToConstant: 96),
        ])
    }

    /// Builds the concise right-side drawer:
    /// - Compact top bar: context metadata + `«` collapse button
    /// - Screenshot preview (hidden for Overall Note)
    /// - Quick preset buttons (no header text)
    /// - Voice buttons row (`● Record`, `▶ Play`, `Delete Audio`) + inline status/transcript only when active
    /// - Clean text box (no header text)
    /// - `Delete` button (for marks)
    private func buildDrawer() -> NSView {
        drawerContainer.translatesAutoresizingMaskIntoConstraints = false
        drawerContainer.wantsLayer = true
        drawerContainer.layer?.masksToBounds = true
        drawerContainer.isHidden = true

        let vDivider = NSBox()
        vDivider.boxType = .separator
        vDivider.translatesAutoresizingMaskIntoConstraints = false

        let drawerContentWidth = drawerWidth - 28

        drawerMetaLabel.font = .systemFont(ofSize: 11)
        drawerMetaLabel.textColor = .secondaryLabelColor
        drawerMetaLabel.lineBreakMode = .byTruncatingTail
        drawerMetaLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        closeDrawerButton.bezelStyle = .accessoryBarAction
        closeDrawerButton.isBordered = false
        closeDrawerButton.image = NSImage(systemSymbolName: "chevron.backward.2", accessibilityDescription: "Close drawer")
            ?? NSImage(systemSymbolName: "chevron.left.2", accessibilityDescription: "Close drawer")
        closeDrawerButton.title = closeDrawerButton.image == nil ? "«" : ""
        closeDrawerButton.toolTip = "Close drawer"
        closeDrawerButton.target = self
        closeDrawerButton.action = #selector(closeDrawerAction)

        let headSpacer = NSView()
        headSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let headerRow = NSStackView(views: [drawerMetaLabel, headSpacer, closeDrawerButton])
        headerRow.orientation = .horizontal
        headerRow.alignment = .centerY
        headerRow.spacing = 8

        // Screenshot preview box
        imageFrame.wantsLayer = true
        imageFrame.layer?.cornerRadius = 8
        imageFrame.layer?.backgroundColor = NSColor.controlBackgroundColor.cgColor
        imageFrame.layer?.borderWidth = 1
        imageFrame.layer?.borderColor = NSColor.separatorColor.cgColor
        imageFrame.translatesAutoresizingMaskIntoConstraints = false

        previewImageView.imageScaling = .scaleProportionallyUpOrDown
        previewImageView.imageAlignment = .alignCenter
        previewImageView.translatesAutoresizingMaskIntoConstraints = false
        previewImageView.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        previewImageView.setContentCompressionResistancePriority(.init(1), for: .vertical)
        previewImageView.setContentHuggingPriority(.init(1), for: .horizontal)
        previewImageView.setContentHuggingPriority(.init(1), for: .vertical)
        imageFrame.addSubview(previewImageView)
        NSLayoutConstraint.activate([
            previewImageView.leadingAnchor.constraint(equalTo: imageFrame.leadingAnchor, constant: 6),
            previewImageView.trailingAnchor.constraint(equalTo: imageFrame.trailingAnchor, constant: -6),
            previewImageView.topAnchor.constraint(equalTo: imageFrame.topAnchor, constant: 6),
            previewImageView.bottomAnchor.constraint(equalTo: imageFrame.bottomAnchor, constant: -6),
        ])

        // Quick preset buttons (concise — no header label)
        presetRowsContainer.orientation = .vertical
        presetRowsContainer.alignment = .leading
        presetRowsContainer.spacing = 5

        // Voice buttons row (concise — no header label)
        recordButton.bezelStyle = .rounded
        recordButton.controlSize = .small
        recordButton.target = self
        recordButton.action = #selector(toggleRecordAction)

        playButton.bezelStyle = .rounded
        playButton.controlSize = .small
        playButton.target = self
        playButton.action = #selector(togglePlayAction)

        deleteAudioButton.bezelStyle = .rounded
        deleteAudioButton.controlSize = .small
        deleteAudioButton.target = self
        deleteAudioButton.action = #selector(deleteAudioAction)

        deleteMarkButton.bezelStyle = .rounded
        deleteMarkButton.controlSize = .small
        deleteMarkButton.contentTintColor = .systemRed
        deleteMarkButton.target = self
        deleteMarkButton.action = #selector(deleteSelectedMarkAction)

        let voiceSpacer = NSView()
        voiceSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let voiceRow = NSStackView(views: [recordButton, playButton, deleteAudioButton, voiceSpacer, deleteMarkButton])
        voiceRow.orientation = .horizontal
        voiceRow.alignment = .centerY
        voiceRow.spacing = 6

        voiceFeedbackLabel.font = .systemFont(ofSize: 11)
        voiceFeedbackLabel.textColor = .secondaryLabelColor
        voiceFeedbackLabel.maximumNumberOfLines = 3
        voiceFeedbackLabel.lineBreakMode = .byWordWrapping
        voiceFeedbackLabel.preferredMaxLayoutWidth = drawerContentWidth
        voiceFeedbackLabel.isHidden = true

        // Clean text box (no header label)
        let noteScroll = NSScrollView()
        noteScroll.hasVerticalScroller = true
        noteScroll.borderType = .bezelBorder
        noteScroll.drawsBackground = true
        noteScroll.backgroundColor = .textBackgroundColor
        noteScroll.translatesAutoresizingMaskIntoConstraints = false

        noteTextView.isRichText = false
        noteTextView.font = .systemFont(ofSize: 12)
        noteTextView.textColor = .textColor
        noteTextView.insertionPointColor = .controlAccentColor
        noteTextView.backgroundColor = .textBackgroundColor
        noteTextView.isVerticallyResizable = true
        noteTextView.isHorizontallyResizable = false
        noteTextView.autoresizingMask = [.width]
        noteTextView.textContainerInset = NSSize(width: 6, height: 5)
        noteTextView.delegate = self
        noteScroll.documentView = noteTextView

        drawerStack.orientation = .vertical
        drawerStack.alignment = .leading
        drawerStack.spacing = 8
        drawerStack.edgeInsets = NSEdgeInsets(top: 12, left: 14, bottom: 14, right: 14)
        drawerStack.translatesAutoresizingMaskIntoConstraints = false
        for v in [headerRow, imageFrame, presetRowsContainer, voiceRow, voiceFeedbackLabel, noteScroll] as [NSView] {
            drawerStack.addArrangedSubview(v)
        }

        drawerContainer.addSubview(vDivider)
        drawerContainer.addSubview(drawerStack)

        NSLayoutConstraint.activate([
            vDivider.leadingAnchor.constraint(equalTo: drawerContainer.leadingAnchor),
            vDivider.topAnchor.constraint(equalTo: drawerContainer.topAnchor),
            vDivider.bottomAnchor.constraint(equalTo: drawerContainer.bottomAnchor),
            vDivider.widthAnchor.constraint(equalToConstant: 1),

            drawerStack.leadingAnchor.constraint(equalTo: vDivider.trailingAnchor),
            drawerStack.widthAnchor.constraint(equalToConstant: drawerWidth - 1),
            drawerStack.topAnchor.constraint(equalTo: drawerContainer.topAnchor),
            drawerStack.bottomAnchor.constraint(lessThanOrEqualTo: drawerContainer.bottomAnchor),

            headerRow.widthAnchor.constraint(equalToConstant: drawerContentWidth),
            imageFrame.widthAnchor.constraint(equalToConstant: drawerContentWidth),
            imageFrame.heightAnchor.constraint(equalToConstant: 205),
            voiceRow.widthAnchor.constraint(equalToConstant: drawerContentWidth),
            voiceFeedbackLabel.widthAnchor.constraint(equalToConstant: drawerContentWidth),
            noteScroll.widthAnchor.constraint(equalToConstant: drawerContentWidth),
            noteScroll.heightAnchor.constraint(equalToConstant: 68),
        ])

        return drawerContainer
    }

    private func rebuildPresetButtons() {
        for sub in presetRowsContainer.arrangedSubviews {
            presetRowsContainer.removeArrangedSubview(sub)
            sub.removeFromSuperview()
        }

        let maxRowWidth = drawerWidth - 28
        var currentRow: [NSButton] = []
        var currentWidth: CGFloat = 0

        for (index, message) in presets.enumerated() {
            let btn = NSButton(title: message, target: self, action: #selector(presetButtonClicked(_:)))
            btn.bezelStyle = .rounded
            btn.controlSize = .small
            btn.font = .systemFont(ofSize: 11, weight: .medium)
            btn.tag = index
            if message.lowercased().contains("delete") {
                btn.contentTintColor = .systemRed
            }
            btn.sizeToFit()
            let w = btn.frame.width + 6

            if !currentRow.isEmpty && currentWidth + w > maxRowWidth {
                let row = NSStackView(views: currentRow)
                row.orientation = .horizontal
                row.spacing = 6
                presetRowsContainer.addArrangedSubview(row)
                currentRow = []
                currentWidth = 0
            }
            currentRow.append(btn)
            currentWidth += w
        }

        if !currentRow.isEmpty {
            let row = NSStackView(views: currentRow)
            row.orientation = .horizontal
            row.spacing = 6
            presetRowsContainer.addArrangedSubview(row)
        }
    }

    private func makeSeparator() -> NSBox {
        let box = NSBox()
        box.boxType = .separator
        box.translatesAutoresizingMaskIntoConstraints = false
        return box
    }

    // MARK: - Active Drawer Attachment Helper

    private func activeDrawerAttachment() -> NoteAttachment? {
        switch drawerTarget {
        case .none:
            return nil
        case .overall:
            return session.overallNote
        case .mark(let id):
            return session.marks.first(where: { $0.id == id })?.note
        }
    }

    // MARK: - Sync UI & Dynamic Window Sizing

    private func syncUIWithSession() {
        let marks = session.marks
        let lassoCount = marks.filter { $0.kind == .lasso }.count
        let highlightCount = marks.filter { $0.kind == .highlight }.count

        if marks.isEmpty {
            inventoryLabel.stringValue = "Current Nit"
        } else {
            let lWord = lassoCount == 1 ? "Lasso" : "Lassos"
            let hWord = highlightCount == 1 ? "Highlight" : "Highlights"
            inventoryLabel.stringValue = "Current Nit · \(lassoCount) \(lWord), \(highlightCount) \(hWord)"
        }

        lassoButton.contentTintColor = session.drawingTool == .lasso
            ? NSColor(calibratedRed: 1.0, green: 0.25, blue: 0.33, alpha: 1)
            : nil
        highlightButton.contentTintColor = session.drawingTool == .highlight
            ? NSColor(calibratedRed: 0.96, green: 0.72, blue: 0.04, alpha: 1)
            : nil
        updateHotkeyUI()

        scopePopup.selectItem(at: session.captureScope == .window ? 0 : 1)
        overallButton.title = session.overallNote.hasAnyContent ? "Overall Note ✓" : "Overall Note"

        let busy = session.isBusy
        let hasContent = session.hasAnyContent
        lassoButton.isEnabled = !busy
        highlightButton.isEnabled = !busy
        scopePopup.isEnabled = !busy
        stampPopup.isEnabled = !busy
        overallButton.isEnabled = !busy
        discardButton.isEnabled = hasContent && !busy
        saveNitButton.isEnabled = hasContent && !busy

        if let status = session.busyStatus {
            saveNitButton.title = status
        } else if !marks.isEmpty {
            saveNitButton.title = "Save Nit (\(marks.count))"
        } else {
            saveNitButton.title = "Save Nit"
        }

        // Keep window floating above other apps while a nit is active until Save Nit / Discard
        if let w = window {
            if hasContent || session.drawingTool != nil {
                w.level = .floating
                w.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
            } else {
                w.level = .normal
                w.collectionBehavior = []
            }
        }

        // Downward-extending Marks list
        marksScrollView.isHidden = marks.isEmpty
        let visibleRows = min(marks.count, 6)
        let targetListHeight: CGFloat = marks.isEmpty ? 0 : (CGFloat(visibleRows) * markRowHeight + 4)
        marksScrollHeightConstraint?.constant = targetListHeight
        marksTableView.reloadData()

        // Validate drawer target still exists
        if case .mark(let id) = drawerTarget {
            if let idx = marks.firstIndex(where: { $0.id == id }) {
                marksTableView.selectRowIndexes(IndexSet(integer: idx), byExtendingSelection: false)
                refreshDrawerContent()
            } else {
                setDrawerTarget(nil, animated: true)
                return
            }
        } else if case .overall = drawerTarget {
            marksTableView.deselectAll(nil)
            refreshDrawerContent()
        }

        resizeWindowToFit(animated: true)
    }

    private func setDrawerTarget(_ target: DrawerTarget?, animated: Bool, focusText: Bool = false) {
        if drawerTarget != target {
            stopActiveRecordingIfNeeded()
            voiceRecorder.stopPlayback()
        }
        drawerTarget = target
        let open = (target != nil)
        drawerContainer.isHidden = !open
        drawerWidthConstraint?.constant = open ? drawerWidth : 0
        if open {
            refreshDrawerContent()
        }
        resizeWindowToFit(animated: animated)

        if open && focusText, let w = window {
            w.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            w.makeFirstResponder(noteTextView)
        }
    }

    private func refreshDrawerContent() {
        guard let target = drawerTarget else { return }

        switch target {
        case .mark(let id):
            guard let idx = session.marks.firstIndex(where: { $0.id == id }) else { return }
            let mark = session.marks[idx]
            let number = idx + 1
            drawerMetaLabel.stringValue = "#\(number) \(mark.kind.displayName) · \(mark.contextSummary)"
            imageFrame.isHidden = false
            deleteMarkButton.isHidden = false

            if let cg = try? ScreenCapture.renderAnnotatedImage(for: mark, number: number) {
                previewImageView.image = NSImage(cgImage: cg, size: mark.captureSizePoints)
            } else {
                previewImageView.image = NSImage(cgImage: mark.rawImage, size: mark.captureSizePoints)
            }

            syncNoteWidgets(for: mark.note)

        case .overall:
            drawerMetaLabel.stringValue = "Overall Note"
            imageFrame.isHidden = true
            previewImageView.image = nil
            deleteMarkButton.isHidden = true
            syncNoteWidgets(for: session.overallNote)
        }
    }

    private func syncNoteWidgets(for attachment: NoteAttachment) {
        if noteTextView.string != attachment.textNote {
            isProgrammaticallyUpdatingText = true
            noteTextView.string = attachment.textNote
            isProgrammaticallyUpdatingText = false
        }

        let isRecForThis = voiceRecorder.isRecording && (recordingTargetAttachment === attachment)
        if isRecForThis {
            let sec = Int(voiceRecorder.elapsedRecordingTime)
            recordButton.title = String(format: "■ Stop (%d:%02d)", sec / 60, sec % 60)
            recordButton.contentTintColor = .systemRed
            playButton.isHidden = true
            deleteAudioButton.isHidden = true
            voiceFeedbackLabel.isHidden = true
        } else {
            let hasAudio = attachment.audioURL != nil
            recordButton.title = hasAudio ? "● Re-record" : "● Record"
            recordButton.contentTintColor = nil
            playButton.isHidden = !hasAudio
            playButton.title = voiceRecorder.isPlaying ? "■ Stop" : "▶ Play"
            deleteAudioButton.isHidden = !hasAudio

            if attachment.isTranscribing {
                voiceFeedbackLabel.stringValue = transcriptionStatusText ?? "Transcribing…"
                voiceFeedbackLabel.textColor = .secondaryLabelColor
                voiceFeedbackLabel.isHidden = false
            } else if let err = attachment.transcriptError, !err.isEmpty {
                voiceFeedbackLabel.stringValue = err
                voiceFeedbackLabel.textColor = .systemOrange
                voiceFeedbackLabel.isHidden = false
            } else {
                voiceFeedbackLabel.stringValue = ""
                voiceFeedbackLabel.isHidden = true
            }
        }
    }

    /// Resizes the window cleanly while pinning the TOP-LEFT corner so controls never jump.
    private func resizeWindowToFit(animated: Bool) {
        guard let w = window, let contentView = w.contentView else { return }
        contentView.layoutSubtreeIfNeeded()

        let isOpen = (drawerTarget != nil)
        let targetWidth = mainColumnWidth + (isOpen ? drawerWidth : 0)

        let leftFitting = contentView.subviews.first?.fittingSize.height ?? 250
        let drawerFitting = isOpen ? drawerStack.fittingSize.height : 0
        let targetContentHeight = max(leftFitting, drawerFitting)

        w.contentMinSize = NSSize(width: targetWidth, height: targetContentHeight)
        w.contentMaxSize = NSSize(width: targetWidth, height: targetContentHeight)
        let newFrameSize = w.frameRect(forContentRect: NSRect(x: 0, y: 0, width: targetWidth, height: targetContentHeight)).size
        let oldFrame = w.frame

        var newOriginX = oldFrame.minX
        var newOriginY = oldFrame.maxY - newFrameSize.height

        if let screen = w.screen ?? NSScreen.main {
            let visible = screen.visibleFrame
            if newOriginX + newFrameSize.width > visible.maxX - 10 {
                newOriginX = max(visible.minX + 10, visible.maxX - newFrameSize.width - 10)
            }
            if newOriginY < visible.minY + 10 {
                newOriginY = visible.minY + 10
            }
        }

        let targetFrame = NSRect(origin: NSPoint(x: newOriginX, y: newOriginY), size: newFrameSize)
        if abs(targetFrame.width - oldFrame.width) > 1 || abs(targetFrame.height - oldFrame.height) > 1
            || abs(targetFrame.minX - oldFrame.minX) > 1 || abs(targetFrame.minY - oldFrame.minY) > 1 {
            w.setFrame(targetFrame, display: true, animate: animated)
        }
    }

    // MARK: - Voice Recording Inside Drawer

    @objc private func toggleRecordAction() {
        guard let attachment = activeDrawerAttachment() else { return }
        if voiceRecorder.isRecording {
            stopActiveRecordingIfNeeded()
            return
        }

        recordingTargetAttachment = attachment
        voiceRecorder.startRecording { [weak self] result in
            guard let self else { return }
            switch result {
            case .success:
                self.recordingTimer?.invalidate()
                self.recordingTimer = Timer.scheduledTimer(withTimeInterval: 0.2, repeats: true) { [weak self] _ in
                    guard let self, let att = self.recordingTargetAttachment else { return }
                    if self.activeDrawerAttachment() === att {
                        self.syncNoteWidgets(for: att)
                    }
                }
                self.syncNoteWidgets(for: attachment)
            case .failure(let error):
                self.recordingTargetAttachment = nil
                attachment.transcriptError = error.localizedDescription
                self.syncNoteWidgets(for: attachment)
                self.resizeWindowToFit(animated: true)
            }
        }
    }

    private func stopActiveRecordingIfNeeded() {
        recordingTimer?.invalidate()
        recordingTimer = nil
        guard voiceRecorder.isRecording, let targetAtt = recordingTargetAttachment else {
            recordingTargetAttachment = nil
            return
        }
        recordingTargetAttachment = nil

        guard let (url, duration) = voiceRecorder.stopRecording(discard: false) else {
            if activeDrawerAttachment() === targetAtt {
                syncNoteWidgets(for: targetAtt)
            }
            return
        }

        targetAtt.clearAudio()
        targetAtt.audioURL = url
        targetAtt.audioDuration = duration
        targetAtt.isTranscribing = true
        targetAtt.transcriptError = nil
        transcriptionStatusText = "Transcribing…"
        syncUIWithSession()

        VoiceNoteRecorder.transcribe(
            url: url,
            onStatus: { [weak self] status in
                DispatchQueue.main.async {
                    guard let self, targetAtt.audioURL == url else { return }
                    self.transcriptionStatusText = status
                    self.syncUIWithSession()
                }
            },
            completion: { [weak self] text, error in
                guard let self else { return }
                guard targetAtt.audioURL == url else { return }
                targetAtt.isTranscribing = false
                targetAtt.transcript = text
                targetAtt.transcriptError = error
                self.transcriptionStatusText = nil
                if !text.isEmpty {
                    let existing = targetAtt.textNote.trimmingCharacters(in: .whitespacesAndNewlines)
                    if existing.isEmpty {
                        targetAtt.textNote = text
                    } else {
                        targetAtt.textNote = existing + "\n" + text
                    }
                }
                self.syncUIWithSession()
            }
        )
    }

    @objc private func togglePlayAction() {
        guard let attachment = activeDrawerAttachment(), let url = attachment.audioURL else { return }
        let playing = voiceRecorder.togglePlayback(url: url) { [weak self] in
            if let att = self?.activeDrawerAttachment() {
                self?.syncNoteWidgets(for: att)
            }
        }
        playButton.title = playing ? "■ Stop" : "▶ Play"
    }

    @objc private func deleteAudioAction() {
        guard let attachment = activeDrawerAttachment() else { return }
        voiceRecorder.stopPlayback()
        attachment.clearAudio()
        syncUIWithSession()
    }

    // MARK: - Presets & Text Editing

    @objc private func presetButtonClicked(_ sender: NSButton) {
        let idx = sender.tag
        guard idx >= 0, idx < presets.count, let attachment = activeDrawerAttachment() else { return }
        attachment.textNote = presets[idx]
        syncUIWithSession()
    }

    func textDidChange(_ notification: Notification) {
        guard !isProgrammaticallyUpdatingText,
              (notification.object as? NSTextView) === noteTextView,
              let attachment = activeDrawerAttachment() else { return }
        attachment.textNote = noteTextView.string
        marksTableView.reloadData()
        if case .mark(let id) = drawerTarget,
           let idx = session.marks.firstIndex(where: { $0.id == id }) {
            marksTableView.selectRowIndexes(IndexSet(integer: idx), byExtendingSelection: false)
        }
        overallButton.title = session.overallNote.hasAnyContent ? "Overall Note ✓" : "Overall Note"
        let hasContent = session.hasAnyContent
        discardButton.isEnabled = hasContent && !session.isBusy
        saveNitButton.isEnabled = hasContent && !session.isBusy
    }

    func controlTextDidChange(_ obj: Notification) {
        guard (obj.object as? NSTextField) === presetsField else { return }
        let parsed = PresetMessages.parseCSV(presetsField.stringValue)
        if !parsed.isEmpty {
            presets = parsed
            PresetMessages.save(parsed)
            rebuildStampPopup()
            rebuildPresetButtons()
        }
    }

    func controlTextDidEndEditing(_ obj: Notification) {
        guard (obj.object as? NSTextField) === presetsField else { return }
        let parsed = PresetMessages.parseCSV(presetsField.stringValue)
        presets = parsed.isEmpty ? PresetMessages.builtInDefaults : parsed
        PresetMessages.save(presets)
        presetsField.stringValue = presets.joined(separator: ", ")
        rebuildStampPopup()
        rebuildPresetButtons()
    }

    private func rebuildStampPopup() {
        let currentTitle = stampPopup.titleOfSelectedItem
        stampPopup.removeAllItems()
        stampPopup.addItem(withTitle: "None (prompt)")
        for p in presets {
            stampPopup.addItem(withTitle: p)
        }
        if let currentTitle, let idx = stampPopup.itemTitles.firstIndex(of: currentTitle) {
            stampPopup.selectItem(at: idx)
        } else {
            stampPopup.selectItem(at: 0)
            session.defaultStamp = nil
        }
    }

    private func refreshFolderUI() {
        folderPathLabel.stringValue = outputDirectory.path
        folderPathLabel.toolTip = outputDirectory.path
    }

    private func reloadSavedNits() {
        savedNits = NitStore.listNits(in: outputDirectory)
        let count = savedNits.count
        savedNitsCountLabel.stringValue = count == 0
            ? "No saved nits yet in \(outputDirectory.lastPathComponent)/"
            : "\(count) saved nit\(count == 1 ? "" : "s") in \(outputDirectory.lastPathComponent)/"
        copyLatestButton.isEnabled = !savedNits.isEmpty
        statusMenuCopyLatestItem?.isEnabled = !savedNits.isEmpty
        savedNitsTableView.reloadData()
    }

    private func setStatus(_ message: String, isError: Bool = false, showPrivacy: Bool = false) {
        statusLabel.stringValue = message
        statusLabel.textColor = isError ? .systemRed : .secondaryLabelColor
        statusLabel.isHidden = message.isEmpty
        privacyButton.isHidden = !showPrivacy
        resizeWindowToFit(animated: true)
    }

    // MARK: - Session Callbacks

    private func handleMarkCaptured(_ mark: CapturedMark, shouldOpenEditor: Bool) {
        if shouldOpenEditor {
            if let idx = session.marks.firstIndex(where: { $0.id == mark.id }) {
                marksTableView.selectRowIndexes(IndexSet(integer: idx), byExtendingSelection: false)
            }
            setDrawerTarget(.mark(mark.id), animated: true, focusText: true)
        } else if drawerTarget != nil {
            if let idx = session.marks.firstIndex(where: { $0.id == mark.id }) {
                marksTableView.selectRowIndexes(IndexSet(integer: idx), byExtendingSelection: false)
            }
            setDrawerTarget(.mark(mark.id), animated: true, focusText: false)
        }
    }

    private func handleNitSaved(_ result: NitStore.SavedNitResult) {
        setDrawerTarget(nil, animated: true)
        reloadSavedNits()
        if autoCopyOnSave {
            copyToClipboard(outputDirectory.path)
            setStatus("Saved nit \(result.id) — folder path copied.")
        } else {
            setStatus("Saved nit \(result.id)")
        }
    }

    private func handleSessionError(_ message: String) {
        let needsPrivacy = message.lowercased().contains("permission")
        setStatus(message, isError: true, showPrivacy: needsPrivacy)
        if needsPrivacy {
            showMainWindow(activate: true)
        }
    }

    // MARK: - Actions

    @objc func showMainWindowAction() {
        showMainWindow(activate: true)
    }

    @objc func triggerLassoAction() {
        stopActiveRecordingIfNeeded()
        showMainWindow(activate: false)
        session.triggerTool(.lasso)
    }

    @objc func triggerHighlightAction() {
        stopActiveRecordingIfNeeded()
        showMainWindow(activate: false)
        session.triggerTool(.highlight)
    }

    @objc private func scopeChangedAction() {
        session.captureScope = (scopePopup.indexOfSelectedItem == 0) ? .window : .desktop
    }

    @objc private func stampChangedAction() {
        let idx = stampPopup.indexOfSelectedItem
        if idx <= 0 {
            session.defaultStamp = nil
        } else if idx - 1 < presets.count {
            session.defaultStamp = presets[idx - 1]
        }
    }

    @objc private func overallNoteAction() {
        if drawerTarget == .overall {
            setDrawerTarget(nil, animated: true)
        } else {
            marksTableView.deselectAll(nil)
            setDrawerTarget(.overall, animated: true, focusText: true)
        }
    }

    @objc private func discardNitAction() {
        stopActiveRecordingIfNeeded()
        voiceRecorder.stopPlayback()
        setDrawerTarget(nil, animated: true)
        session.discardCurrentNit()
    }

    @objc private func saveNitAction() {
        stopActiveRecordingIfNeeded()
        voiceRecorder.stopPlayback()
        session.saveNit(to: outputDirectory)
    }

    @objc private func closeDrawerAction() {
        marksTableView.deselectAll(nil)
        setDrawerTarget(nil, animated: true)
    }

    @objc private func deleteSelectedMarkAction() {
        guard case .mark(let selID) = drawerTarget else { return }
        stopActiveRecordingIfNeeded()
        voiceRecorder.stopPlayback()
        let oldIndex = session.marks.firstIndex(where: { $0.id == selID })
        session.deleteMark(id: selID)
        if session.marks.isEmpty {
            setDrawerTarget(nil, animated: true)
        } else if let oldIndex {
            let nextIdx = min(oldIndex, session.marks.count - 1)
            let nextID = session.marks[nextIdx].id
            marksTableView.selectRowIndexes(IndexSet(integer: nextIdx), byExtendingSelection: false)
            setDrawerTarget(.mark(nextID), animated: true)
        }
    }

    @objc private func toggleSettingsAction() {
        isSettingsExpanded.toggle()
        settingsContainer.isHidden = !isSettingsExpanded
        let sym = isSettingsExpanded ? "chevron.down" : "chevron.right"
        settingsToggleButton.image = NSImage(systemSymbolName: sym, accessibilityDescription: "Toggle settings")
        resizeWindowToFit(animated: true)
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
            try? NitStore.ensureDirectoryReadme(in: outputDirectory)
            UserDefaults.standard.set(url.path, forKey: DefaultsKeys.outputDir)
            refreshFolderUI()
            reloadSavedNits()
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
        setStatus("Copied: \(outputDirectory.path)")
    }

    @objc func copyLatestNitAction() {
        reloadSavedNits()
        guard let latest = savedNits.first else {
            setStatus("No saved nits yet.", isError: true)
            return
        }
        copyToClipboard(latest.directoryURL.path)
        setStatus("Copied: \(latest.directoryURL.path)")
    }

    @objc private func autoCopyToggled() {
        autoCopyOnSave = (autoCopyCheckbox.state == .on)
        UserDefaults.standard.set(autoCopyOnSave, forKey: DefaultsKeys.autoCopy)
    }

    @objc private func savedNitsDoubleClicked() {
        let row = savedNitsTableView.clickedRow
        guard row >= 0, row < savedNits.count else { return }
        let nit = savedNits[row]
        copyToClipboard(nit.directoryURL.path)
        setStatus("Copied: \(nit.directoryURL.path)")
    }

    @objc private func openPrivacySettingsAction() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
            NSWorkspace.shared.open(url)
        }
    }

    // MARK: - Hotkey Rebinding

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
        setStatus("Press a new \(label) hotkey (e.g. ⌃⌘1, ⌃⌘2, or F13). Esc cancels.")

        captureMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, let activeSlot = self.capturingSlot else { return event }
            if event.keyCode == 53 {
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

    private func copyToClipboard(_ text: String) {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(text, forType: .string)
    }

    // MARK: - NSTableViewDataSource & Delegate (Current Marks + Saved Nits)

    func numberOfRows(in tableView: NSTableView) -> Int {
        if tableView === marksTableView {
            return session.marks.count
        }
        return savedNits.count
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        if tableView === marksTableView {
            guard row >= 0, row < session.marks.count else { return nil }
            let mark = session.marks[row]
            let number = row + 1
            let cellID = NSUserInterfaceItemIdentifier("CurrentMarkCell")
            let cell: MarkRowCellView
            if let reused = tableView.makeView(withIdentifier: cellID, owner: self) as? MarkRowCellView {
                cell = reused
            } else {
                cell = MarkRowCellView()
                cell.identifier = cellID
            }

            cell.dotView.layer?.backgroundColor = (mark.kind == .lasso
                ? NSColor(calibratedRed: 1.0, green: 0.25, blue: 0.33, alpha: 1)
                : NSColor(calibratedRed: 0.96, green: 0.72, blue: 0.04, alpha: 1)).cgColor

            let noteText = mark.note.isTranscribing
                ? "Transcribing…"
                : (mark.note.shortLabel ?? "(no note)")
            cell.titleLabel.stringValue = "#\(number) \(mark.kind.displayName) — \(noteText)"
            cell.subtitleLabel.stringValue = mark.contextSummary
            return cell
        }

        guard row >= 0, row < savedNits.count else { return nil }
        let nit = savedNits[row]
        let cellID = NSUserInterfaceItemIdentifier("SavedNitCell")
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
        cell.textField?.font = .systemFont(ofSize: 11)
        cell.toolTip = nit.directoryURL.path
        return cell
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        guard let tv = notification.object as? NSTableView, tv === marksTableView else { return }
        let row = marksTableView.selectedRow
        guard row >= 0, row < session.marks.count else {
            if case .mark = drawerTarget {
                setDrawerTarget(nil, animated: true)
            }
            return
        }
        setDrawerTarget(.mark(session.marks[row].id), animated: true, focusText: false)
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
            assert(fm.fileExists(atPath: saved.directoryURL.appendingPathComponent("README.md").path))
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

            let listed = NitStore.listNits(in: tmpDir)
            assert(listed.count == 1 && listed[0].id == saved.id && listed[0].lassoCount == 1 && listed[0].highlightCount == 1)

            print("SELFTEST-OK (\(saved.id), 1 lasso + 1 highlight, integrated drawer)")
            exit(0)
        } catch {
            FileHandle.standardError.write("SELFTEST-FAIL: \(error)\n".data(using: .utf8)!)
            exit(1)
        }
    }
}

// MARK: - Current Mark Table Cell

private final class MarkRowCellView: NSTableCellView {
    let dotView = NSView()
    let titleLabel = NSTextField(labelWithString: "")
    let subtitleLabel = NSTextField(labelWithString: "")

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        dotView.wantsLayer = true
        dotView.layer?.cornerRadius = 5
        dotView.translatesAutoresizingMaskIntoConstraints = false

        titleLabel.font = .systemFont(ofSize: 12, weight: .semibold)
        titleLabel.textColor = .labelColor
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.translatesAutoresizingMaskIntoConstraints = false

        subtitleLabel.font = .systemFont(ofSize: 10)
        subtitleLabel.textColor = .secondaryLabelColor
        subtitleLabel.lineBreakMode = .byTruncatingTail
        subtitleLabel.translatesAutoresizingMaskIntoConstraints = false

        addSubview(dotView)
        addSubview(titleLabel)
        addSubview(subtitleLabel)

        NSLayoutConstraint.activate([
            dotView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            dotView.centerYAnchor.constraint(equalTo: centerYAnchor),
            dotView.widthAnchor.constraint(equalToConstant: 10),
            dotView.heightAnchor.constraint(equalToConstant: 10),

            titleLabel.leadingAnchor.constraint(equalTo: dotView.trailingAnchor, constant: 8),
            titleLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            titleLabel.topAnchor.constraint(equalTo: topAnchor, constant: 4),

            subtitleLabel.leadingAnchor.constraint(equalTo: titleLabel.leadingAnchor),
            subtitleLabel.trailingAnchor.constraint(equalTo: titleLabel.trailingAnchor),
            subtitleLabel.topAnchor.constraint(equalTo: titleLabel.bottomAnchor, constant: 1),
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) not supported") }
}
