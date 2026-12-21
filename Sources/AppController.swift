import AppKit
import AVFoundation
import CoreGraphics
import Foundation
import Speech

/// Single unified native macOS window + menu bar item + dual global hotkeys.
///
/// Layout:
/// - Left main column (385pt wide): Lasso/Highlight buttons, Capture/Default/Save row,
///   downward-extending Marks list, Copy Path buttons, and collapsible Settings
///   (output folder, auto-copy, hotkeys + Reset, Quick Messages list with +/−).
/// - Right drawer (+420pt when a mark is selected): annotated screenshot preview
///   + concise inline note editor (preset buttons, Record/Play/Delete Audio, text box,
///   Delete button, and `«` collapse button).
final class AppController: NSObject, NSWindowDelegate, NSTableViewDataSource, NSTableViewDelegate, NSTextFieldDelegate, NSTextViewDelegate {

    private enum DefaultsKeys {
        static let outputDir = "outputDirectoryPath"
        static let lassoHotkeyCode = "annotateHotkeyCode"
        static let lassoHotkeyModifiers = "annotateHotkeyModifiers"
        static let highlightHotkeyCode = "highlightHotkeyCode"
        static let highlightHotkeyModifiers = "highlightHotkeyModifiers"
    }

    private let mainColumnWidth: CGFloat = 395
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
    private var presets: [String]

    // UI state
    private var capturingSlot: HotkeyCenter.Slot?
    private var captureMonitor: Any?
    private var selectedMarkID: String? = nil
    private var isSettingsExpanded = false
    private var isProgrammaticallyUpdatingText = false
    private var transcriptionStatusText: String? = nil
    private var savedNits: [SavedNitSummary] = []

    // Dynamic layout constraints
    private var marksScrollHeightConstraint: NSLayoutConstraint?
    private var drawerWidthConstraint: NSLayoutConstraint?
    private var noteScrollHeightConstraint: NSLayoutConstraint?

    // Main column widgets
    private let leftStack = NSStackView()
    private let lassoButton = NSButton(title: "Lasso", target: nil, action: nil)
    private let highlightButton = NSButton(title: "Highlight", target: nil, action: nil)
    private let scopePopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let stampPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let saveButton = NSButton(title: "Save & Copy Folder Path", target: nil, action: nil)

    private let marksTableView = NSTableView()
    private let marksScrollView = NSScrollView()

    // Collapsible Settings
    private let settingsToggleButton = NSButton(title: "Settings", target: nil, action: nil)
    private let settingsContainer = NSStackView()
    private let folderPathLabel = NSTextField(labelWithString: "")
    private let chooseFolderButton = NSButton(title: "Choose…", target: nil, action: nil)
    private let revealFolderButton = NSButton(title: "Reveal", target: nil, action: nil)
    private let lassoHotkeyButton = NSButton(title: "", target: nil, action: nil)
    private let highlightHotkeyButton = NSButton(title: "", target: nil, action: nil)
    private let resetHotkeysButton = NSButton(title: "Reset", target: nil, action: nil)
    private let presetsTableView = NSTableView()
    private let addPresetButton = NSButton(title: "+", target: nil, action: nil)
    private let removePresetButton = NSButton(title: "−", target: nil, action: nil)

    private let errorLabel = NSTextField(labelWithString: "")
    private let privacyButton = NSButton(title: "Open Privacy Settings", target: nil, action: nil)

    // Right-side integrated drawer widgets
    private let drawerContainer = NSView()
    private let drawerStack = NSStackView()
    private let drawerMetaLabel = NSTextField(labelWithString: "")
    private let closeDrawerButton = NSButton(title: "", target: nil, action: nil)
    private let imageFrame = NSView()
    private let previewImageView = NSImageView()
    private let presetRowsContainer = NSStackView()
    private let recordButton = NSButton(title: "● Record", target: nil, action: nil)
    private let voiceFeedbackLabel = NSTextField(wrappingLabelWithString: "")
    private let noteScrollView = NSScrollView()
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

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(applicationDidBecomeActive),
            name: NSApplication.didBecomeActiveNotification,
            object: nil
        )
    }

    @objc private func applicationDidBecomeActive() {
        if !privacyButton.isHidden && CGPreflightScreenCaptureAccess() {
            clearError()
        }
    }

    // MARK: - Global hotkeys

    private func registerAllHotkeys() {
        let okLasso = hotkeyCenter.register(slot: .lasso, keyCode: lassoHotkeyCode, carbonModifiers: lassoHotkeyModifiers)
        let okHighlight = hotkeyCenter.register(slot: .highlight, keyCode: highlightHotkeyCode, carbonModifiers: highlightHotkeyModifiers)
        updateHotkeyUI()
        if !okLasso {
            showError("Lasso hotkey \(lassoHotkeyDisplayName) is already in use — rebind in Settings.")
        } else if !okHighlight {
            showError("Highlight hotkey \(highlightHotkeyDisplayName) is already in use — rebind in Settings.")
        } else {
            clearError()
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
            contentRect: NSRect(x: 0, y: 0, width: mainColumnWidth, height: 170),
            styleMask: [.titled, .closable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        w.title = "Nits"
        w.isRestorable = false
        w.isReleasedWhenClosed = false
        w.delegate = self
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

        // 2. Capture + Default dropdowns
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

        // 3. Downward-extending Marks List (appears as soon as marks are added)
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

        // 4. Primary Save & Copy Folder Path button
        saveButton.bezelStyle = .rounded
        saveButton.controlSize = .large
        saveButton.font = .systemFont(ofSize: 12, weight: .semibold)
        saveButton.keyEquivalent = "s"
        saveButton.keyEquivalentModifierMask = [.command]
        saveButton.target = self
        saveButton.action = #selector(saveNitAction)

        // 5. Collapsible Settings disclosure
        settingsToggleButton.bezelStyle = .inline
        settingsToggleButton.setButtonType(.pushOnPushOff)
        settingsToggleButton.font = .systemFont(ofSize: 11, weight: .medium)
        settingsToggleButton.imagePosition = .imageLeading
        settingsToggleButton.image = NSImage(systemSymbolName: "chevron.right", accessibilityDescription: "Expand settings")
        settingsToggleButton.target = self
        settingsToggleButton.action = #selector(toggleSettingsAction)

        buildSettingsContainer()
        settingsContainer.isHidden = true

        // 6. Error & Privacy (hidden unless an error occurs)
        errorLabel.font = .systemFont(ofSize: 11)
        errorLabel.textColor = .systemRed
        errorLabel.lineBreakMode = .byWordWrapping
        errorLabel.maximumNumberOfLines = 3
        errorLabel.isHidden = true

        privacyButton.bezelStyle = .rounded
        privacyButton.controlSize = .small
        privacyButton.target = self
        privacyButton.action = #selector(openPrivacySettingsAction)
        privacyButton.isHidden = true

        let sep1 = makeSeparator()
        let sep2 = makeSeparator()

        leftStack.orientation = .vertical
        leftStack.alignment = .leading
        leftStack.spacing = 9
        leftStack.detachesHiddenViews = true
        leftStack.edgeInsets = NSEdgeInsets(top: 14, left: 16, bottom: 14, right: 16)
        leftStack.translatesAutoresizingMaskIntoConstraints = false

        for view in [
            toolsRow,
            optionsRow,
            marksScrollView,
            sep1,
            saveButton,
            sep2,
            settingsToggleButton,
            settingsContainer,
            errorLabel,
            privacyButton,
        ] as [NSView] {
            leftStack.addArrangedSubview(view)
        }

        let contentWidth = mainColumnWidth - 32
        NSLayoutConstraint.activate([
            toolsRow.widthAnchor.constraint(equalToConstant: contentWidth),
            optionsRow.widthAnchor.constraint(equalToConstant: contentWidth),
            stampPopup.widthAnchor.constraint(lessThanOrEqualToConstant: 165),
            marksScrollView.widthAnchor.constraint(equalToConstant: contentWidth),
            sep1.widthAnchor.constraint(equalToConstant: contentWidth),
            saveButton.widthAnchor.constraint(equalToConstant: contentWidth),
            sep2.widthAnchor.constraint(equalToConstant: contentWidth),
            settingsContainer.widthAnchor.constraint(equalToConstant: contentWidth),
            errorLabel.widthAnchor.constraint(equalToConstant: contentWidth),
        ])

        return leftStack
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

        // Hotkeys row with Reset button right beside them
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

        resetHotkeysButton.bezelStyle = .rounded
        resetHotkeysButton.controlSize = .small
        resetHotkeysButton.font = .systemFont(ofSize: 11)
        resetHotkeysButton.target = self
        resetHotkeysButton.action = #selector(resetHotkeysAction)

        let hkSpacer = NSView()
        hkSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let hotkeysRow = NSStackView(views: [lLabel, lassoHotkeyButton, hLabel, highlightHotkeyButton, hkSpacer, resetHotkeysButton])
        hotkeysRow.orientation = .horizontal
        hotkeysRow.alignment = .centerY
        hotkeysRow.spacing = 6

        // Quick messages editable list + "+" / "−" buttons
        let presetsCaption = NSTextField(labelWithString: "Quick messages:")
        presetsCaption.font = .systemFont(ofSize: 11, weight: .medium)
        presetsCaption.textColor = .secondaryLabelColor

        addPresetButton.bezelStyle = .rounded
        addPresetButton.controlSize = .small
        addPresetButton.font = .systemFont(ofSize: 12, weight: .semibold)
        addPresetButton.toolTip = "Add quick message"
        addPresetButton.target = self
        addPresetButton.action = #selector(addPresetAction)

        removePresetButton.bezelStyle = .rounded
        removePresetButton.controlSize = .small
        removePresetButton.font = .systemFont(ofSize: 12, weight: .semibold)
        removePresetButton.toolTip = "Remove selected message"
        removePresetButton.target = self
        removePresetButton.action = #selector(removePresetAction)
        removePresetButton.isEnabled = false

        let presetsSpacer = NSView()
        presetsSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let presetsHeaderRow = NSStackView(views: [presetsCaption, presetsSpacer, addPresetButton, removePresetButton])
        presetsHeaderRow.orientation = .horizontal
        presetsHeaderRow.alignment = .centerY
        presetsHeaderRow.spacing = 4

        let pCol = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("PresetCol"))
        pCol.title = "Quick Messages"
        presetsTableView.addTableColumn(pCol)
        presetsTableView.headerView = nil
        presetsTableView.rowHeight = 24
        presetsTableView.usesAlternatingRowBackgroundColors = true
        presetsTableView.dataSource = self
        presetsTableView.delegate = self

        let presetsScroll = NSScrollView()
        presetsScroll.documentView = presetsTableView
        presetsScroll.hasVerticalScroller = true
        presetsScroll.borderType = .bezelBorder
        presetsScroll.translatesAutoresizingMaskIntoConstraints = false

        settingsContainer.orientation = .vertical
        settingsContainer.alignment = .leading
        settingsContainer.spacing = 7
        settingsContainer.translatesAutoresizingMaskIntoConstraints = false
        for v in [folderCaption, folderRow, hotkeysRow, presetsHeaderRow, presetsScroll] as [NSView] {
            settingsContainer.addArrangedSubview(v)
        }

        NSLayoutConstraint.activate([
            folderRow.widthAnchor.constraint(equalToConstant: contentWidth),
            hotkeysRow.widthAnchor.constraint(equalToConstant: contentWidth),
            presetsHeaderRow.widthAnchor.constraint(equalToConstant: contentWidth),
            presetsScroll.widthAnchor.constraint(equalToConstant: contentWidth),
            presetsScroll.heightAnchor.constraint(equalToConstant: 112),
        ])
    }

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

        presetRowsContainer.orientation = .vertical
        presetRowsContainer.alignment = .leading
        presetRowsContainer.spacing = 5

        recordButton.bezelStyle = .rounded
        recordButton.controlSize = .small
        recordButton.target = self
        recordButton.action = #selector(toggleRecordAction)

        deleteMarkButton.bezelStyle = .rounded
        deleteMarkButton.controlSize = .small
        deleteMarkButton.contentTintColor = .systemRed
        deleteMarkButton.target = self
        deleteMarkButton.action = #selector(deleteSelectedMarkAction)

        let voiceSpacer = NSView()
        voiceSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let voiceRow = NSStackView(views: [recordButton, voiceSpacer, deleteMarkButton])
        voiceRow.orientation = .horizontal
        voiceRow.alignment = .centerY
        voiceRow.spacing = 6

        voiceFeedbackLabel.font = .systemFont(ofSize: 11)
        voiceFeedbackLabel.textColor = .secondaryLabelColor
        voiceFeedbackLabel.maximumNumberOfLines = 3
        voiceFeedbackLabel.lineBreakMode = .byWordWrapping
        voiceFeedbackLabel.preferredMaxLayoutWidth = drawerContentWidth
        voiceFeedbackLabel.isHidden = true

        noteScrollView.hasVerticalScroller = false
        noteScrollView.autohidesScrollers = false
        noteScrollView.borderType = .bezelBorder
        noteScrollView.drawsBackground = true
        noteScrollView.backgroundColor = .textBackgroundColor
        noteScrollView.translatesAutoresizingMaskIntoConstraints = false

        noteTextView.isRichText = false
        noteTextView.font = .systemFont(ofSize: 12)
        noteTextView.textColor = .textColor
        noteTextView.insertionPointColor = .controlAccentColor
        noteTextView.backgroundColor = .textBackgroundColor
        noteTextView.isVerticallyResizable = true
        noteTextView.isHorizontallyResizable = false
        noteTextView.autoresizingMask = [.width]
        noteTextView.textContainerInset = NSSize(width: 6, height: 5)
        noteTextView.textContainer?.widthTracksTextView = true
        noteTextView.textContainer?.containerSize = NSSize(width: drawerContentWidth - 16, height: .greatestFiniteMagnitude)
        noteTextView.delegate = self
        noteScrollView.documentView = noteTextView

        drawerStack.orientation = .vertical
        drawerStack.alignment = .leading
        drawerStack.spacing = 8
        drawerStack.detachesHiddenViews = true
        drawerStack.edgeInsets = NSEdgeInsets(top: 12, left: 14, bottom: 14, right: 14)
        drawerStack.translatesAutoresizingMaskIntoConstraints = false
        for v in [headerRow, imageFrame, presetRowsContainer, voiceRow, voiceFeedbackLabel, noteScrollView] as [NSView] {
            drawerStack.addArrangedSubview(v)
        }

        drawerContainer.addSubview(vDivider)
        drawerContainer.addSubview(drawerStack)

        let nshc = noteScrollView.heightAnchor.constraint(equalToConstant: 68)
        noteScrollHeightConstraint = nshc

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
            noteScrollView.widthAnchor.constraint(equalToConstant: drawerContentWidth),
            nshc,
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

    // MARK: - Active Mark Helper

    private func activeMark() -> (index: Int, mark: CapturedMark)? {
        guard let id = selectedMarkID,
              let idx = session.marks.firstIndex(where: { $0.id == id }) else {
            return nil
        }
        return (idx, session.marks[idx])
    }

    // MARK: - Sync UI & Dynamic Window Sizing

    private func syncUIWithSession() {
        let marks = session.marks

        lassoButton.contentTintColor = session.drawingTool == .lasso
            ? NSColor(calibratedRed: 1.0, green: 0.25, blue: 0.33, alpha: 1)
            : nil
        highlightButton.contentTintColor = session.drawingTool == .highlight
            ? NSColor(calibratedRed: 0.96, green: 0.72, blue: 0.04, alpha: 1)
            : nil
        updateHotkeyUI()

        scopePopup.selectItem(at: session.captureScope == .window ? 0 : 1)

        let busy = session.isBusy
        let hasContent = session.hasAnyContent
        lassoButton.isEnabled = !busy
        highlightButton.isEnabled = !busy
        scopePopup.isEnabled = !busy
        stampPopup.isEnabled = !busy
        saveButton.isEnabled = hasContent && !busy
        saveButton.title = session.busyStatus ?? "Save & Copy Folder Path"

        // Keep window floating above other apps while a nit is active until Save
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

        // Validate selected mark still exists
        if let selID = selectedMarkID {
            if let idx = marks.firstIndex(where: { $0.id == selID }) {
                marksTableView.selectRowIndexes(IndexSet(integer: idx), byExtendingSelection: false)
                refreshDrawerContent()
            } else {
                setSelectedMark(nil, animated: true)
                return
            }
        }

        resizeWindowToFit(animated: true)
    }

    private func setSelectedMark(_ markID: String?, animated: Bool, focusText: Bool = false) {
        if selectedMarkID != markID {
            stopActiveRecordingIfNeeded()
        }
        selectedMarkID = markID
        let open = (markID != nil)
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
        guard let (idx, mark) = activeMark() else { return }
        let number = idx + 1
        drawerMetaLabel.stringValue = "#\(number) \(mark.kind.displayName) · \(mark.contextSummary)"

        if let cg = try? ScreenCapture.renderAnnotatedImage(for: mark, number: number) {
            previewImageView.image = NSImage(cgImage: cg, size: mark.captureSizePoints)
        } else {
            previewImageView.image = NSImage(cgImage: mark.rawImage, size: mark.captureSizePoints)
        }

        syncNoteWidgets(for: mark.note)
    }

    private func syncNoteWidgets(for attachment: NoteAttachment) {
        if noteTextView.string != attachment.textNote {
            isProgrammaticallyUpdatingText = true
            noteTextView.string = attachment.textNote
            isProgrammaticallyUpdatingText = false
        }
        updateNoteTextBoxHeight(resizeWindow: false)

        let isRecForThis = voiceRecorder.isRecording && (recordingTargetAttachment === attachment)
        if isRecForThis {
            let sec = Int(voiceRecorder.elapsedRecordingTime)
            recordButton.title = String(format: "■ Stop (%d:%02d)", sec / 60, sec % 60)
            recordButton.contentTintColor = .systemRed
            voiceFeedbackLabel.isHidden = true
        } else {
            recordButton.title = "● Record"
            recordButton.contentTintColor = nil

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

    /// Resizes the window snugly to fit visible content while pinning the TOP-LEFT corner.
    private func resizeWindowToFit(animated: Bool) {
        guard let w = window, let contentView = w.contentView else { return }
        contentView.layoutSubtreeIfNeeded()

        let isOpen = (selectedMarkID != nil)
        let targetWidth = mainColumnWidth + (isOpen ? drawerWidth : 0)

        let leftFitting = leftStack.fittingSize.height
        let drawerFitting = isOpen ? drawerStack.fittingSize.height : 0
        let targetContentHeight = ceil(max(leftFitting, drawerFitting))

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
        guard let (_, mark) = activeMark() else { return }
        let attachment = mark.note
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
                    if self.activeMark()?.mark.note === att {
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
            if activeMark()?.mark.note === targetAtt {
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
                // Temp WAV is no longer needed once transcribed into the text box
                try? FileManager.default.removeItem(at: url)
                guard let self else { return }
                guard targetAtt.audioURL == url else { return }
                targetAtt.audioURL = nil
                targetAtt.audioDuration = 0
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

    // MARK: - Presets List Management & Text Editing

    @objc private func presetButtonClicked(_ sender: NSButton) {
        let idx = sender.tag
        guard idx >= 0, idx < presets.count, let (_, mark) = activeMark() else { return }
        mark.note.textNote = presets[idx]
        syncUIWithSession()
    }

    @objc private func addPresetAction() {
        presets.append("New message")
        PresetMessages.save(presets)
        rebuildStampPopup()
        rebuildPresetButtons()
        presetsTableView.reloadData()
        let newRow = presets.count - 1
        presetsTableView.selectRowIndexes(IndexSet(integer: newRow), byExtendingSelection: false)
        presetsTableView.scrollRowToVisible(newRow)
        removePresetButton.isEnabled = presets.count > 1
        if let cell = presetsTableView.view(atColumn: 0, row: newRow, makeIfNecessary: true) as? NSTableCellView,
           let tf = cell.textField {
            window?.makeFirstResponder(tf)
            tf.selectText(nil)
        }
    }

    @objc private func removePresetAction() {
        let row = presetsTableView.selectedRow
        guard row >= 0, row < presets.count, presets.count > 1 else { return }
        presets.remove(at: row)
        PresetMessages.save(presets)
        rebuildStampPopup()
        rebuildPresetButtons()
        presetsTableView.reloadData()
        let nextRow = min(row, presets.count - 1)
        presetsTableView.selectRowIndexes(IndexSet(integer: nextRow), byExtendingSelection: false)
        removePresetButton.isEnabled = presets.count > 1
    }

    func controlTextDidEndEditing(_ obj: Notification) {
        guard let tf = obj.object as? NSTextField else { return }
        let row = presetsTableView.row(for: tf)
        guard row >= 0, row < presets.count else { return }
        let trimmed = tf.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            if presets.count > 1 {
                presets.remove(at: row)
            } else {
                tf.stringValue = presets[row]
                return
            }
        } else {
            presets[row] = trimmed
        }
        PresetMessages.save(presets)
        rebuildStampPopup()
        rebuildPresetButtons()
        presetsTableView.reloadData()
        removePresetButton.isEnabled = (presetsTableView.selectedRow >= 0 && presets.count > 1)
    }

    private func updateNoteTextBoxHeight(resizeWindow: Bool, animated: Bool = false) {
        guard let layoutManager = noteTextView.layoutManager,
              let textContainer = noteTextView.textContainer else { return }

        let screenHeight = (window?.screen ?? NSScreen.main ?? NSScreen.screens[0]).visibleFrame.height
        let minHeight: CGFloat = 68
        let maxHeight: CGFloat = max(minHeight, floor(screenHeight * 0.5))

        // Ensure text container width matches current scroll clip width
        let clipWidth = noteScrollView.contentView.bounds.width
        let targetTextWidth = clipWidth > 40 ? clipWidth : (drawerWidth - 44)
        if abs(textContainer.containerSize.width - targetTextWidth) > 1 {
            textContainer.containerSize = NSSize(width: targetTextWidth, height: .greatestFiniteMagnitude)
        }

        layoutManager.ensureLayout(for: textContainer)
        let used = layoutManager.usedRect(for: textContainer)
        let insets = noteTextView.textContainerInset.height * 2
        let neededHeight = ceil(used.height + insets + 8)

        let clampedHeight = min(max(minHeight, neededHeight), maxHeight)
        let needsScroll = neededHeight > maxHeight

        if noteScrollView.hasVerticalScroller != needsScroll {
            noteScrollView.hasVerticalScroller = needsScroll
        }

        let changed = abs((noteScrollHeightConstraint?.constant ?? minHeight) - clampedHeight) > 0.5
        if changed {
            noteScrollHeightConstraint?.constant = clampedHeight
            if resizeWindow {
                resizeWindowToFit(animated: animated)
            }
        }
        if needsScroll {
            noteTextView.scrollRangeToVisible(noteTextView.selectedRange())
        }
    }

    func textDidChange(_ notification: Notification) {
        guard !isProgrammaticallyUpdatingText,
              (notification.object as? NSTextView) === noteTextView,
              let (idx, mark) = activeMark() else { return }
        mark.note.textNote = noteTextView.string
        marksTableView.reloadData(forRowIndexes: IndexSet(integer: idx), columnIndexes: IndexSet(integer: 0))
        updateNoteTextBoxHeight(resizeWindow: true, animated: false)
    }

    private func rebuildStampPopup() {
        let currentTitle = stampPopup.titleOfSelectedItem
        stampPopup.removeAllItems()
        stampPopup.addItem(withTitle: "None")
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
        statusMenuCopyLatestItem?.isEnabled = !savedNits.isEmpty
    }

    private func showError(_ message: String, showPrivacy: Bool = false) {
        errorLabel.stringValue = message
        errorLabel.isHidden = message.isEmpty
        privacyButton.isHidden = !showPrivacy
        resizeWindowToFit(animated: true)
    }

    private func clearError() {
        let wasVisible = !errorLabel.isHidden || !privacyButton.isHidden
        errorLabel.stringValue = ""
        errorLabel.isHidden = true
        privacyButton.isHidden = true
        if wasVisible {
            resizeWindowToFit(animated: true)
        }
    }

    /// Checks and requests Screen Recording and Microphone permissions up front at startup
    /// (plus Speech Recognition only if bundled/system whisper-cli isn't present).
    func requestStartupPermissions() {
        // 1. Microphone
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .audio) { [weak self] granted in
                if !granted {
                    DispatchQueue.main.async {
                        self?.showError(
                            "Microphone permission is denied. Enable Nits in System Settings → Privacy & Security → Microphone.",
                            showPrivacy: true
                        )
                    }
                }
            }
        case .denied, .restricted:
            showError(
                "Microphone permission is denied. Enable Nits in System Settings → Privacy & Security → Microphone.",
                showPrivacy: true
            )
        case .authorized:
            break
        @unknown default:
            break
        }

        // 2. Speech Recognition (only if bundled/system whisper-cli is unavailable)
        if VoiceNoteRecorder.findWhisperBinary() == nil {
            if SFSpeechRecognizer.authorizationStatus() == .notDetermined {
                SFSpeechRecognizer.requestAuthorization { _ in }
            }
        }

        // 3. Screen Recording — check silently without spawning macOS's sticky
        // universalAccessAuthWarn dialog (which stays stuck open if you grant
        // access directly in an already-open System Settings window).
        if !CGPreflightScreenCaptureAccess() {
            showError(
                "Screen Recording permission is required. Enable Nits in System Settings → Privacy & Security → Screen & System Audio Recording.",
                showPrivacy: true
            )
        }
    }

    // MARK: - Session Callbacks

    private func handleMarkCaptured(_ mark: CapturedMark, shouldOpenEditor: Bool) {
        clearError()
        if shouldOpenEditor {
            if let idx = session.marks.firstIndex(where: { $0.id == mark.id }) {
                marksTableView.selectRowIndexes(IndexSet(integer: idx), byExtendingSelection: false)
            }
            setSelectedMark(mark.id, animated: true, focusText: true)
        } else if selectedMarkID != nil {
            if let idx = session.marks.firstIndex(where: { $0.id == mark.id }) {
                marksTableView.selectRowIndexes(IndexSet(integer: idx), byExtendingSelection: false)
            }
            setSelectedMark(mark.id, animated: true, focusText: false)
        }
    }

    private func handleNitSaved(_ result: NitStore.SavedNitResult) {
        clearError()
        setSelectedMark(nil, animated: false)
        reloadSavedNits()
        copyToClipboard(result.directoryURL.path)
        window?.orderOut(nil)
    }

    private func handleSessionError(_ message: String) {
        let needsPrivacy = message.lowercased().contains("permission")
        showError(message, showPrivacy: needsPrivacy)
        if needsPrivacy {
            showMainWindow(activate: true)
        }
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard sender === window else { return true }
        stopActiveRecordingIfNeeded()
        session.stopDrawing()
        sender.orderOut(nil)
        return false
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

    @objc private func saveNitAction() {
        stopActiveRecordingIfNeeded()
        session.saveNit(to: outputDirectory)
    }

    @objc private func closeDrawerAction() {
        marksTableView.deselectAll(nil)
        setSelectedMark(nil, animated: true)
    }

    @objc private func deleteSelectedMarkAction() {
        guard let selID = selectedMarkID else { return }
        stopActiveRecordingIfNeeded()
        let oldIndex = session.marks.firstIndex(where: { $0.id == selID })
        session.deleteMark(id: selID)
        if session.marks.isEmpty {
            setSelectedMark(nil, animated: true)
        } else if let oldIndex {
            let nextIdx = min(oldIndex, session.marks.count - 1)
            let nextID = session.marks[nextIdx].id
            marksTableView.selectRowIndexes(IndexSet(integer: nextIdx), byExtendingSelection: false)
            setSelectedMark(nextID, animated: true)
        }
    }

    @objc private func toggleSettingsAction() {
        isSettingsExpanded.toggle()
        settingsContainer.isHidden = !isSettingsExpanded
        let sym = isSettingsExpanded ? "chevron.down" : "chevron.right"
        settingsToggleButton.image = NSImage(systemSymbolName: sym, accessibilityDescription: "Toggle settings")
        if isSettingsExpanded {
            presetsTableView.reloadData()
        }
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
        }
    }

    @objc private func revealFolderAction() {
        try? NitStore.ensureDirectoryReadme(in: outputDirectory)
        NSWorkspace.shared.open(outputDirectory)
    }

    @objc func copyFolderPathAction() {
        try? NitStore.ensureDirectoryReadme(in: outputDirectory)
        copyToClipboard(outputDirectory.path)
    }

    @objc func copyLatestNitAction() {
        reloadSavedNits()
        guard let latest = savedNits.first else { return }
        copyToClipboard(latest.directoryURL.path)
    }

    @objc private func openPrivacySettingsAction() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
            NSWorkspace.shared.open(url)
        }
    }

    // MARK: - Hotkey Rebinding & Reset

    @objc private func lassoHotkeyButtonClicked() {
        beginCapturingHotkey(for: .lasso)
    }

    @objc private func highlightHotkeyButtonClicked() {
        beginCapturingHotkey(for: .highlight)
    }

    @objc private func resetHotkeysAction() {
        stopCapturingHotkey()
        lassoHotkeyCode = HotkeyCenter.defaultLassoKeyCode
        lassoHotkeyModifiers = HotkeyCenter.defaultLassoModifiers
        highlightHotkeyCode = HotkeyCenter.defaultHighlightKeyCode
        highlightHotkeyModifiers = HotkeyCenter.defaultHighlightModifiers
        let defaults = UserDefaults.standard
        defaults.removeObject(forKey: DefaultsKeys.lassoHotkeyCode)
        defaults.removeObject(forKey: DefaultsKeys.lassoHotkeyModifiers)
        defaults.removeObject(forKey: DefaultsKeys.highlightHotkeyCode)
        defaults.removeObject(forKey: DefaultsKeys.highlightHotkeyModifiers)
        registerAllHotkeys()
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

        captureMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, let activeSlot = self.capturingSlot else { return event }
            if event.keyCode == 53 {
                self.stopCapturingHotkey()
                self.registerAllHotkeys()
                return nil
            }
            let code = UInt32(event.keyCode)
            let mods = HotkeyCenter.carbonFlags(from: event.modifierFlags)
            guard HotkeyCenter.isValidHotkey(keyCode: code, carbonModifiers: mods) else {
                NSSound.beep()
                self.showError("Use a modifier key (⌘/⌥/⌃/⇧) or a function key.")
                return nil
            }
            switch activeSlot {
            case .lasso:
                if code == self.highlightHotkeyCode && mods == self.highlightHotkeyModifiers {
                    NSSound.beep()
                    self.showError("That shortcut is already assigned to Highlight.")
                    return nil
                }
                self.lassoHotkeyCode = code
                self.lassoHotkeyModifiers = mods
                UserDefaults.standard.set(Int(code), forKey: DefaultsKeys.lassoHotkeyCode)
                UserDefaults.standard.set(Int(mods), forKey: DefaultsKeys.lassoHotkeyModifiers)
            case .highlight:
                if code == self.lassoHotkeyCode && mods == self.lassoHotkeyModifiers {
                    NSSound.beep()
                    self.showError("That shortcut is already assigned to Lasso.")
                    return nil
                }
                self.highlightHotkeyCode = code
                self.highlightHotkeyModifiers = mods
                UserDefaults.standard.set(Int(code), forKey: DefaultsKeys.highlightHotkeyCode)
                UserDefaults.standard.set(Int(mods), forKey: DefaultsKeys.highlightHotkeyModifiers)
            }
            self.stopCapturingHotkey()
            self.registerAllHotkeys()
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

    // MARK: - NSTableViewDataSource & Delegate (Current Marks + Quick Messages)

    func numberOfRows(in tableView: NSTableView) -> Int {
        if tableView === marksTableView {
            return session.marks.count
        }
        if tableView === presetsTableView {
            return presets.count
        }
        return 0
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

        if tableView === presetsTableView {
            guard row >= 0, row < presets.count else { return nil }
            let cellID = NSUserInterfaceItemIdentifier("PresetCell")
            let cell: NSTableCellView
            if let reused = tableView.makeView(withIdentifier: cellID, owner: self) as? NSTableCellView {
                cell = reused
            } else {
                cell = NSTableCellView()
                cell.identifier = cellID
                let tf = NSTextField(string: "")
                tf.isBordered = false
                tf.drawsBackground = false
                tf.isEditable = true
                tf.isSelectable = true
                tf.font = .systemFont(ofSize: 11)
                tf.lineBreakMode = .byTruncatingTail
                tf.delegate = self
                tf.translatesAutoresizingMaskIntoConstraints = false
                cell.addSubview(tf)
                cell.textField = tf
                NSLayoutConstraint.activate([
                    tf.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 6),
                    tf.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -6),
                    tf.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
                ])
            }
            cell.textField?.stringValue = presets[row]
            return cell
        }

        return nil
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        guard let tv = notification.object as? NSTableView else { return }
        if tv === marksTableView {
            let row = marksTableView.selectedRow
            guard row >= 0, row < session.marks.count else {
                if selectedMarkID != nil {
                    setSelectedMark(nil, animated: true)
                }
                return
            }
            setSelectedMark(session.marks[row].id, animated: true, focusText: false)
        } else if tv === presetsTableView {
            removePresetButton.isEnabled = (presetsTableView.selectedRow >= 0 && presets.count > 1)
        }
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
            m1.note.textNote = "Make this button wider and green."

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

            print("SELFTEST-OK (\(saved.id), 1 lasso + 1 highlight)")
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
