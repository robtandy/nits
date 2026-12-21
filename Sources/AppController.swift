import AppKit
import CoreGraphics
import Foundation

/// Single unified native macOS window + menu bar item + dual global hotkeys.
///
/// Layout:
/// - Left main column (~380pt wide): Lasso/Highlight buttons, Capture (Window/Desktop)
///   and Default preset dropdowns, Current Nit inventory & Save/Discard controls,
///   downward-extending Marks list, Copy Path buttons, and collapsible Settings/Saved Nits.
/// - Right preview drawer (+420pt when a mark is clicked): live annotated screenshot
///   preview, note summary, Edit Note / Delete buttons, and an idiomatic `«`
///   (`chevron.backward.2`) button to collapse the drawer.
final class AppController: NSObject, NSTableViewDataSource, NSTableViewDelegate, NSTextFieldDelegate {

    private enum DefaultsKeys {
        static let outputDir = "outputDirectoryPath"
        static let lassoHotkeyCode = "annotateHotkeyCode"
        static let lassoHotkeyModifiers = "annotateHotkeyModifiers"
        static let highlightHotkeyCode = "highlightHotkeyCode"
        static let highlightHotkeyModifiers = "highlightHotkeyModifiers"
        static let autoCopy = "autoCopyPathOnSave"
    }

    private let mainColumnWidth: CGFloat = 385
    private let previewDrawerWidth: CGFloat = 430
    private let markRowHeight: CGFloat = 38

    private let hotkeyCenter = HotkeyCenter()
    private let session = NitSession()

    private var statusItem: NSStatusItem?
    private var statusMenuCopyLatestItem: NSMenuItem?
    private var statusMenuLassoItem: NSMenuItem?
    private var statusMenuHighlightItem: NSMenuItem?

    private var window: NSWindow?
    private var toastPanel: SavedToastPanel?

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
    private var selectedMarkID: String?
    private var isPreviewDrawerOpen = false
    private var isSettingsExpanded = false
    private var savedNits: [SavedNitSummary] = []

    // Dynamic layout constraints
    private var marksScrollHeightConstraint: NSLayoutConstraint?
    private var previewWidthConstraint: NSLayoutConstraint?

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

    // Right-side preview drawer widgets
    private let previewDrawerContainer = NSView()
    private let previewTitleLabel = NSTextField(labelWithString: "")
    private let previewMetaLabel = NSTextField(labelWithString: "")
    private let closeDrawerButton = NSButton(title: "", target: nil, action: nil)
    private let previewImageView = NSImageView()
    private let previewNoteLabel = NSTextField(wrappingLabelWithString: "")
    private let editSelectedButton = NSButton(title: "Edit Note / Voice", target: nil, action: nil)
    private let deleteSelectedButton = NSButton(title: "Delete Mark", target: nil, action: nil)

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

        session.presets = presets
        session.onStateChanged = { [weak self] in
            self?.syncUIWithSession()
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
            setStatus("Lasso hotkey \(lassoHotkeyDisplayName) is already in use — click it in Settings to rebind.", isError: true)
        } else if !okHighlight {
            setStatus("Highlight hotkey \(highlightHotkeyDisplayName) is already in use — click it in Settings to rebind.", isError: true)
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
        let rightDrawer = buildPreviewDrawer()

        let root = NSView()
        root.addSubview(leftColumn)
        root.addSubview(rightDrawer)
        w.contentView = root

        let pwc = rightDrawer.widthAnchor.constraint(equalToConstant: 0)
        previewWidthConstraint = pwc

        NSLayoutConstraint.activate([
            leftColumn.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            leftColumn.topAnchor.constraint(equalTo: root.topAnchor),
            leftColumn.bottomAnchor.constraint(lessThanOrEqualTo: root.bottomAnchor),
            leftColumn.widthAnchor.constraint(equalToConstant: mainColumnWidth),

            rightDrawer.leadingAnchor.constraint(equalTo: leftColumn.trailingAnchor),
            rightDrawer.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            rightDrawer.topAnchor.constraint(equalTo: root.topAnchor),
            rightDrawer.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            pwc,
        ])

        rebuildStampPopup()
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
        col.title = "Saved Nits (double-click to copy path)"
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

    private func buildPreviewDrawer() -> NSView {
        previewDrawerContainer.translatesAutoresizingMaskIntoConstraints = false
        previewDrawerContainer.wantsLayer = true
        previewDrawerContainer.layer?.masksToBounds = true
        previewDrawerContainer.isHidden = true

        let vDivider = NSBox()
        vDivider.boxType = .separator
        vDivider.translatesAutoresizingMaskIntoConstraints = false

        previewTitleLabel.font = .systemFont(ofSize: 13, weight: .bold)
        previewTitleLabel.textColor = .labelColor
        previewTitleLabel.lineBreakMode = .byTruncatingTail
        previewTitleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        previewMetaLabel.font = .systemFont(ofSize: 11)
        previewMetaLabel.textColor = .secondaryLabelColor
        previewMetaLabel.lineBreakMode = .byTruncatingTail
        previewMetaLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let titleStack = NSStackView(views: [previewTitleLabel, previewMetaLabel])
        titleStack.orientation = .vertical
        titleStack.alignment = .leading
        titleStack.spacing = 1
        titleStack.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        closeDrawerButton.bezelStyle = .accessoryBarAction
        closeDrawerButton.isBordered = false
        closeDrawerButton.image = NSImage(systemSymbolName: "chevron.backward.2", accessibilityDescription: "Close preview")
            ?? NSImage(systemSymbolName: "chevron.left.2", accessibilityDescription: "Close preview")
        closeDrawerButton.title = closeDrawerButton.image == nil ? "«" : ""
        closeDrawerButton.toolTip = "Close preview drawer"
        closeDrawerButton.target = self
        closeDrawerButton.action = #selector(closePreviewDrawerAction)

        let headSpacer = NSView()
        headSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let headerRow = NSStackView(views: [titleStack, headSpacer, closeDrawerButton])
        headerRow.orientation = .horizontal
        headerRow.alignment = .centerY
        headerRow.spacing = 8

        let imageFrame = NSView()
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

        let drawerContentWidth = previewDrawerWidth - 28

        previewNoteLabel.font = .systemFont(ofSize: 12)
        previewNoteLabel.textColor = .labelColor
        previewNoteLabel.maximumNumberOfLines = 3
        previewNoteLabel.lineBreakMode = .byWordWrapping
        previewNoteLabel.preferredMaxLayoutWidth = drawerContentWidth
        previewNoteLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        editSelectedButton.bezelStyle = .rounded
        editSelectedButton.controlSize = .small
        editSelectedButton.target = self
        editSelectedButton.action = #selector(editSelectedMarkAction)

        deleteSelectedButton.bezelStyle = .rounded
        deleteSelectedButton.controlSize = .small
        deleteSelectedButton.contentTintColor = .systemRed
        deleteSelectedButton.target = self
        deleteSelectedButton.action = #selector(deleteSelectedMarkAction)

        let footSpacer = NSView()
        footSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let footerRow = NSStackView(views: [editSelectedButton, footSpacer, deleteSelectedButton])
        footerRow.orientation = .horizontal
        footerRow.alignment = .centerY
        footerRow.spacing = 8

        let stack = NSStackView(views: [headerRow, imageFrame, previewNoteLabel, footerRow])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        stack.edgeInsets = NSEdgeInsets(top: 14, left: 14, bottom: 14, right: 14)
        stack.translatesAutoresizingMaskIntoConstraints = false

        previewDrawerContainer.addSubview(vDivider)
        previewDrawerContainer.addSubview(stack)

        NSLayoutConstraint.activate([
            vDivider.leadingAnchor.constraint(equalTo: previewDrawerContainer.leadingAnchor),
            vDivider.topAnchor.constraint(equalTo: previewDrawerContainer.topAnchor),
            vDivider.bottomAnchor.constraint(equalTo: previewDrawerContainer.bottomAnchor),
            vDivider.widthAnchor.constraint(equalToConstant: 1),

            stack.leadingAnchor.constraint(equalTo: vDivider.trailingAnchor),
            stack.widthAnchor.constraint(equalToConstant: previewDrawerWidth - 1),
            stack.topAnchor.constraint(equalTo: previewDrawerContainer.topAnchor),
            stack.bottomAnchor.constraint(lessThanOrEqualTo: previewDrawerContainer.bottomAnchor),

            headerRow.widthAnchor.constraint(equalToConstant: drawerContentWidth),
            imageFrame.widthAnchor.constraint(equalToConstant: drawerContentWidth),
            imageFrame.heightAnchor.constraint(equalToConstant: 230),
            previewNoteLabel.widthAnchor.constraint(equalToConstant: drawerContentWidth),
            footerRow.widthAnchor.constraint(equalToConstant: drawerContentWidth),
        ])

        return previewDrawerContainer
    }

    private func makeSeparator() -> NSBox {
        let box = NSBox()
        box.boxType = .separator
        box.translatesAutoresizingMaskIntoConstraints = false
        return box
    }

    // MARK: - Sync UI & Dynamic Window Sizing

    private func syncUIWithSession() {
        let marks = session.marks
        let lassoCount = marks.filter { $0.kind == .lasso }.count
        let highlightCount = marks.filter { $0.kind == .highlight }.count

        if marks.isEmpty {
            inventoryLabel.stringValue = "Current Nit (no marks yet)"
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

        // Keep window floating above other apps while a nit is in progress so it stays visible until Save Nit
        if let w = window {
            if hasContent || session.drawingTool != nil {
                w.level = .floating
                w.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
            } else {
                w.level = .normal
                w.collectionBehavior = []
            }
        }

        // Update downward-extending Marks list
        marksScrollView.isHidden = marks.isEmpty
        let visibleRows = min(marks.count, 6)
        let targetListHeight: CGFloat = marks.isEmpty ? 0 : (CGFloat(visibleRows) * markRowHeight + 4)
        marksScrollHeightConstraint?.constant = targetListHeight
        marksTableView.reloadData()

        // Maintain preview drawer selection
        if let selID = selectedMarkID, let idx = marks.firstIndex(where: { $0.id == selID }) {
            marksTableView.selectRowIndexes(IndexSet(integer: idx), byExtendingSelection: false)
            refreshPreviewDrawerContent()
        } else {
            selectedMarkID = nil
            if isPreviewDrawerOpen {
                setPreviewDrawerOpen(false, animated: true)
            }
        }

        resizeWindowToFit(animated: true)
    }

    private func setPreviewDrawerOpen(_ open: Bool, animated: Bool) {
        isPreviewDrawerOpen = open
        previewDrawerContainer.isHidden = !open
        previewWidthConstraint?.constant = open ? previewDrawerWidth : 0
        if open {
            refreshPreviewDrawerContent()
        }
        resizeWindowToFit(animated: animated)
    }

    /// Resizes the window cleanly while pinning the TOP-LEFT corner so controls never jump
    /// when the marks list extends downward or the preview drawer slides out to the right.
    private func resizeWindowToFit(animated: Bool) {
        guard let w = window, let contentView = w.contentView else { return }
        contentView.layoutSubtreeIfNeeded()

        let targetWidth = mainColumnWidth + (isPreviewDrawerOpen ? previewDrawerWidth : 0)

        // Compute ideal content height from the left column (plus comfortable fixed minimum if preview drawer is open)
        let leftView = contentView.subviews.first
        let leftFitting = leftView?.fittingSize.height ?? 260
        let minHeightForPreview: CGFloat = isPreviewDrawerOpen ? 365 : 0
        let targetContentHeight = max(leftFitting, minHeightForPreview)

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

    private func refreshPreviewDrawerContent() {
        guard let selID = selectedMarkID,
              let idx = session.marks.firstIndex(where: { $0.id == selID }) else {
            previewImageView.image = nil
            return
        }
        let mark = session.marks[idx]
        let number = idx + 1

        previewTitleLabel.stringValue = "#\(number) \(mark.kind.displayName)"
        previewMetaLabel.stringValue = mark.contextSummary

        if let cg = try? ScreenCapture.renderAnnotatedImage(for: mark, number: number) {
            previewImageView.image = NSImage(cgImage: cg, size: mark.captureSizePoints)
        } else {
            previewImageView.image = NSImage(cgImage: mark.rawImage, size: mark.captureSizePoints)
        }

        if mark.note.isTranscribing {
            previewNoteLabel.stringValue = "Transcribing voice note…"
            previewNoteLabel.textColor = .systemOrange
        } else if let label = mark.note.shortLabel {
            previewNoteLabel.stringValue = label
            previewNoteLabel.textColor = .labelColor
        } else {
            previewNoteLabel.stringValue = "No note attached. Click Edit Note / Voice to add one."
            previewNoteLabel.textColor = .secondaryLabelColor
        }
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

    private func handleNitSaved(_ result: NitStore.SavedNitResult) {
        selectedMarkID = nil
        setPreviewDrawerOpen(false, animated: true)
        reloadSavedNits()
        if autoCopyOnSave {
            copyToClipboard(outputDirectory.path)
            setStatus("Saved nit \(result.id) — folder path copied.")
            showToast("Saved nit \(result.id) · Copied \(outputDirectory.lastPathComponent)/ path")
        } else {
            setStatus("Saved nit \(result.id) to \(outputDirectory.path)")
            showToast("Saved nit \(result.id)")
        }
    }

    private func handleSessionError(_ message: String) {
        let needsPrivacy = message.lowercased().contains("permission")
        setStatus(message, isError: true, showPrivacy: needsPrivacy)
        showToast(message, isError: true)
        if needsPrivacy {
            showMainWindow(activate: true)
        }
    }

    // MARK: - Presets Editing

    func controlTextDidChange(_ obj: Notification) {
        guard (obj.object as? NSTextField) === presetsField else { return }
        let parsed = PresetMessages.parseCSV(presetsField.stringValue)
        if !parsed.isEmpty {
            presets = parsed
            session.presets = parsed
            PresetMessages.save(parsed)
            rebuildStampPopup()
        }
    }

    func controlTextDidEndEditing(_ obj: Notification) {
        guard (obj.object as? NSTextField) === presetsField else { return }
        let parsed = PresetMessages.parseCSV(presetsField.stringValue)
        presets = parsed.isEmpty ? PresetMessages.builtInDefaults : parsed
        session.presets = presets
        PresetMessages.save(presets)
        presetsField.stringValue = presets.joined(separator: ", ")
        rebuildStampPopup()
    }

    // MARK: - Actions

    @objc func showMainWindowAction() {
        showMainWindow(activate: true)
    }

    @objc func triggerLassoAction() {
        showMainWindow(activate: false)
        session.triggerTool(.lasso)
    }

    @objc func triggerHighlightAction() {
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
        let anchor = window.map { NSPoint(x: $0.frame.maxX + 12, y: $0.frame.midY) }
        session.openOverallNoteEditor(near: anchor, on: window?.screen)
    }

    @objc private func discardNitAction() {
        selectedMarkID = nil
        setPreviewDrawerOpen(false, animated: true)
        session.discardCurrentNit()
    }

    @objc private func saveNitAction() {
        session.saveNit(to: outputDirectory)
    }

    @objc private func closePreviewDrawerAction() {
        selectedMarkID = nil
        marksTableView.deselectAll(nil)
        setPreviewDrawerOpen(false, animated: true)
    }

    @objc private func editSelectedMarkAction() {
        guard let selID = selectedMarkID else { return }
        let anchor = window.map { NSPoint(x: $0.frame.midX, y: $0.frame.midY) }
        session.openNoteEditorForMark(id: selID, anchor: anchor, screen: window?.screen)
    }

    @objc private func deleteSelectedMarkAction() {
        guard let selID = selectedMarkID else { return }
        let oldIndex = session.marks.firstIndex(where: { $0.id == selID })
        session.deleteMark(id: selID)
        if session.marks.isEmpty {
            selectedMarkID = nil
            setPreviewDrawerOpen(false, animated: true)
        } else if let oldIndex {
            let nextIdx = min(oldIndex, session.marks.count - 1)
            selectedMarkID = session.marks[nextIdx].id
            marksTableView.selectRowIndexes(IndexSet(integer: nextIdx), byExtendingSelection: false)
            refreshPreviewDrawerContent()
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
        setStatus("Copied folder path: \(outputDirectory.path)")
        showToast("Copied \(outputDirectory.path)")
    }

    @objc func copyLatestNitAction() {
        reloadSavedNits()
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

    @objc private func savedNitsDoubleClicked() {
        let row = savedNitsTableView.clickedRow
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
        setStatus("Press a new \(label) hotkey (e.g. ⌘⇧-, ⌘⇧H, or F13). Press Esc to cancel.")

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
            selectedMarkID = nil
            if isPreviewDrawerOpen {
                setPreviewDrawerOpen(false, animated: true)
            }
            return
        }
        selectedMarkID = session.marks[row].id
        if isPreviewDrawerOpen {
            refreshPreviewDrawerContent()
        } else {
            setPreviewDrawerOpen(true, animated: true)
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

            print("SELFTEST-OK (\(saved.id), 1 lasso + 1 highlight, unified window build)")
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

// MARK: - Brief Floating Toast

private final class SavedToastPanel: NSPanel {
    private var dismissWork: DispatchWorkItem?

    init(message: String, isError: Bool) {
        let size = NSSize(width: 440, height: 40)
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
        visual.layer?.cornerRadius = 10
        visual.layer?.masksToBounds = true
        visual.layer?.borderWidth = 1
        visual.layer?.borderColor = (isError ? NSColor.systemRed : NSColor.systemGreen)
            .withAlphaComponent(0.6).cgColor

        let label = NSTextField(labelWithString: message)
        label.font = .systemFont(ofSize: 12, weight: .semibold)
        label.textColor = isError ? .systemRed : .labelColor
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
