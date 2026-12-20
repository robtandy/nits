import AppKit
import CoreGraphics
import Foundation

/// Persistent draggable floating Control Bar that stays on screen for the entire
/// duration of a nit until the user clicks "Save Nit" or "Discard".
///
/// Includes:
/// - `+ Lasso` / `+ Highlight` tool triggers
/// - `Capture: Window | Desktop` dropdown
/// - `Default: None | preset messages` dropdown
/// - Inventory badge (`N Lassos · M Highlights ▾`) that expands an inline list + live
///   screenshot preview + Edit Note / Delete controls for every captured mark
/// - `Overall Note`, `Discard`, and `Save Nit` buttons
final class NitControlPanel: NSPanel, NSTableViewDataSource, NSTableViewDelegate {

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    var onStartTool: ((AnnotationKind) -> Void)?
    var onScopeChanged: ((CaptureScope) -> Void)?
    var onDefaultStampChanged: ((String?) -> Void)?
    var onOverallNote: (() -> Void)?
    var onEditMark: ((String) -> Void)?
    var onDeleteMark: ((String) -> Void)?
    var onDiscard: (() -> Void)?
    var onSaveNit: (() -> Void)?

    private let barWidth: CGFloat = 880
    private let collapsedHeight: CGFloat = 54
    private let expandedHeight: CGFloat = 390

    private var isDrawerExpanded = false
    private var marks: [CapturedMark] = []
    private let presets: [String]
    private var selectedMarkID: String?

    // Top bar controls
    private let lassoButton = NSButton(title: "● Lasso", target: nil, action: nil)
    private let highlightButton = NSButton(title: "● Highlight", target: nil, action: nil)
    private let scopePopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let stampPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let inventoryButton = NSButton(title: "0 Lassos · 0 Highlights ▾", target: nil, action: nil)
    private let overallButton = NSButton(title: "Overall Note", target: nil, action: nil)
    private let discardButton = NSButton(title: "Discard", target: nil, action: nil)
    private let saveButton = NSButton(title: "Save Nit", target: nil, action: nil)

    // Drawer controls
    private let drawerContainer = NSView()
    private let tableView = NSTableView()
    private let previewImageView = NSImageView()
    private let previewMetaLabel = NSTextField(labelWithString: "")
    private let previewNoteLabel = NSTextField(wrappingLabelWithString: "")
    private let editSelectedButton = NSButton(title: "Edit Note / Voice", target: nil, action: nil)
    private let deleteSelectedButton = NSButton(title: "Delete Mark", target: nil, action: nil)
    private let emptyDrawerLabel = NSTextField(labelWithString: "No marks captured yet. Click Lasso or Highlight (or use your hotkey) to capture one.")

    private var drawerHeightConstraint: NSLayoutConstraint?

    init(screen: NSScreen, initialScope: CaptureScope, presets: [String]) {
        self.presets = presets
        let visible = screen.visibleFrame
        let width = min(barWidth, visible.width - 32)
        let origin = NSPoint(
            x: visible.midX - width / 2,
            y: visible.maxY - collapsedHeight - 16
        )

        super.init(
            contentRect: NSRect(origin: origin, size: NSSize(width: width, height: collapsedHeight)),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )

        backgroundColor = .clear
        isOpaque = false
        hasShadow = true
        isFloatingPanel = true
        isMovableByWindowBackground = true
        level = NSWindow.Level(rawValue: NSWindow.Level.screenSaver.rawValue + 1)
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        appearance = NSAppearance(named: .darkAqua)

        buildUI(initialScope: initialScope)
    }

    private func buildUI(initialScope: CaptureScope) {
        let visual = NSVisualEffectView()
        visual.material = .hudWindow
        visual.blendingMode = .behindWindow
        visual.state = .active
        visual.wantsLayer = true
        visual.layer?.cornerRadius = 14
        visual.layer?.masksToBounds = true
        visual.layer?.borderWidth = 1
        visual.layer?.borderColor = NSColor.white.withAlphaComponent(0.18).cgColor
        visual.translatesAutoresizingMaskIntoConstraints = false

        // --- Top Control Bar ---
        let topBar = NSView()
        topBar.translatesAutoresizingMaskIntoConstraints = false

        for b in [lassoButton, highlightButton, inventoryButton, overallButton, discardButton, saveButton] {
            b.bezelStyle = .rounded
            b.controlSize = .small
            b.target = self
        }
        lassoButton.action = #selector(lassoClicked)
        highlightButton.action = #selector(highlightClicked)
        inventoryButton.action = #selector(toggleDrawerClicked)
        overallButton.action = #selector(overallClicked)
        discardButton.action = #selector(discardClicked)
        saveButton.action = #selector(saveClicked)
        saveButton.contentTintColor = NSColor(calibratedRed: 0.96, green: 0.62, blue: 0.04, alpha: 1)

        let captureLabel = NSTextField(labelWithString: "Capture:")
        captureLabel.font = .systemFont(ofSize: 11, weight: .medium)
        captureLabel.textColor = .secondaryLabelColor

        scopePopup.controlSize = .small
        scopePopup.font = .systemFont(ofSize: 11)
        scopePopup.addItems(withTitles: ["Window", "Desktop"])
        scopePopup.selectItem(at: initialScope == .window ? 0 : 1)
        scopePopup.target = self
        scopePopup.action = #selector(scopeChanged)

        let defaultLabel = NSTextField(labelWithString: "Default:")
        defaultLabel.font = .systemFont(ofSize: 11, weight: .medium)
        defaultLabel.textColor = .secondaryLabelColor

        stampPopup.controlSize = .small
        stampPopup.font = .systemFont(ofSize: 11)
        stampPopup.addItem(withTitle: "None (prompt)")
        for p in presets {
            stampPopup.addItem(withTitle: p)
        }
        stampPopup.selectItem(at: 0)
        stampPopup.target = self
        stampPopup.action = #selector(stampChanged)

        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)

        let barStack = NSStackView(views: [
            lassoButton,
            highlightButton,
            captureLabel,
            scopePopup,
            defaultLabel,
            stampPopup,
            inventoryButton,
            spacer,
            overallButton,
            discardButton,
            saveButton,
        ])
        barStack.orientation = .horizontal
        barStack.alignment = .centerY
        barStack.spacing = 7
        barStack.edgeInsets = NSEdgeInsets(top: 0, left: 12, bottom: 0, right: 12)
        barStack.translatesAutoresizingMaskIntoConstraints = false

        topBar.addSubview(barStack)
        NSLayoutConstraint.activate([
            topBar.heightAnchor.constraint(equalToConstant: collapsedHeight),
            barStack.leadingAnchor.constraint(equalTo: topBar.leadingAnchor),
            barStack.trailingAnchor.constraint(equalTo: topBar.trailingAnchor),
            barStack.topAnchor.constraint(equalTo: topBar.topAnchor),
            barStack.bottomAnchor.constraint(equalTo: topBar.bottomAnchor),
            stampPopup.widthAnchor.constraint(lessThanOrEqualToConstant: 125),
        ])

        // --- Inventory & Preview Drawer ---
        drawerContainer.translatesAutoresizingMaskIntoConstraints = false
        drawerContainer.isHidden = true

        let divider = NSBox()
        divider.boxType = .separator
        divider.translatesAutoresizingMaskIntoConstraints = false

        // Left: Marks table
        let col = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("MarkCol"))
        col.title = "Marks in Current Nit"
        tableView.addTableColumn(col)
        tableView.headerView = nil
        tableView.rowHeight = 36
        tableView.backgroundColor = .clear
        tableView.usesAlternatingRowBackgroundColors = false
        tableView.dataSource = self
        tableView.delegate = self

        let tableScroll = NSScrollView()
        tableScroll.documentView = tableView
        tableScroll.hasVerticalScroller = true
        tableScroll.drawsBackground = true
        tableScroll.backgroundColor = NSColor(white: 0.06, alpha: 0.65)
        tableScroll.borderType = .bezelBorder
        tableScroll.translatesAutoresizingMaskIntoConstraints = false

        // Right: Preview pane
        let previewBox = NSView()
        previewBox.wantsLayer = true
        previewBox.layer?.cornerRadius = 8
        previewBox.layer?.backgroundColor = NSColor(white: 0.05, alpha: 0.78).cgColor
        previewBox.layer?.borderWidth = 1
        previewBox.layer?.borderColor = NSColor.white.withAlphaComponent(0.12).cgColor
        previewBox.translatesAutoresizingMaskIntoConstraints = false

        previewImageView.imageScaling = .scaleProportionallyUpOrDown
        previewImageView.imageAlignment = .alignCenter
        previewImageView.translatesAutoresizingMaskIntoConstraints = false
        previewBox.addSubview(previewImageView)
        NSLayoutConstraint.activate([
            previewImageView.leadingAnchor.constraint(equalTo: previewBox.leadingAnchor, constant: 6),
            previewImageView.trailingAnchor.constraint(equalTo: previewBox.trailingAnchor, constant: -6),
            previewImageView.topAnchor.constraint(equalTo: previewBox.topAnchor, constant: 6),
            previewImageView.bottomAnchor.constraint(equalTo: previewBox.bottomAnchor, constant: -6),
        ])

        previewMetaLabel.font = .systemFont(ofSize: 11, weight: .semibold)
        previewMetaLabel.textColor = .secondaryLabelColor
        previewMetaLabel.lineBreakMode = .byTruncatingTail

        previewNoteLabel.font = .systemFont(ofSize: 12)
        previewNoteLabel.textColor = .white
        previewNoteLabel.maximumNumberOfLines = 2
        previewNoteLabel.lineBreakMode = .byTruncatingTail

        editSelectedButton.bezelStyle = .rounded
        editSelectedButton.controlSize = .small
        editSelectedButton.target = self
        editSelectedButton.action = #selector(editSelectedClicked)

        deleteSelectedButton.bezelStyle = .rounded
        deleteSelectedButton.controlSize = .small
        deleteSelectedButton.contentTintColor = .systemRed
        deleteSelectedButton.target = self
        deleteSelectedButton.action = #selector(deleteSelectedClicked)

        let previewActionsSpacer = NSView()
        previewActionsSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let previewActions = NSStackView(views: [editSelectedButton, previewActionsSpacer, deleteSelectedButton])
        previewActions.orientation = .horizontal
        previewActions.spacing = 8

        let rightStack = NSStackView(views: [previewBox, previewMetaLabel, previewNoteLabel, previewActions])
        rightStack.orientation = .vertical
        rightStack.alignment = .leading
        rightStack.spacing = 6
        rightStack.translatesAutoresizingMaskIntoConstraints = false

        let splitRow = NSStackView(views: [tableScroll, rightStack])
        splitRow.orientation = .horizontal
        splitRow.alignment = .top
        splitRow.spacing = 12
        splitRow.translatesAutoresizingMaskIntoConstraints = false

        emptyDrawerLabel.font = .systemFont(ofSize: 12)
        emptyDrawerLabel.textColor = .secondaryLabelColor
        emptyDrawerLabel.alignment = .center
        emptyDrawerLabel.translatesAutoresizingMaskIntoConstraints = false

        drawerContainer.addSubview(divider)
        drawerContainer.addSubview(splitRow)
        drawerContainer.addSubview(emptyDrawerLabel)

        NSLayoutConstraint.activate([
            divider.leadingAnchor.constraint(equalTo: drawerContainer.leadingAnchor, constant: 12),
            divider.trailingAnchor.constraint(equalTo: drawerContainer.trailingAnchor, constant: -12),
            divider.topAnchor.constraint(equalTo: drawerContainer.topAnchor),

            splitRow.leadingAnchor.constraint(equalTo: drawerContainer.leadingAnchor, constant: 12),
            splitRow.trailingAnchor.constraint(equalTo: drawerContainer.trailingAnchor, constant: -12),
            splitRow.topAnchor.constraint(equalTo: divider.bottomAnchor, constant: 10),
            splitRow.bottomAnchor.constraint(equalTo: drawerContainer.bottomAnchor, constant: -12),

            tableScroll.widthAnchor.constraint(equalToConstant: 280),
            tableScroll.heightAnchor.constraint(equalTo: splitRow.heightAnchor),
            rightStack.heightAnchor.constraint(equalTo: splitRow.heightAnchor),
            previewBox.widthAnchor.constraint(equalTo: rightStack.widthAnchor),
            previewBox.heightAnchor.constraint(greaterThanOrEqualToConstant: 215),
            previewActions.widthAnchor.constraint(equalTo: rightStack.widthAnchor),
            previewMetaLabel.widthAnchor.constraint(equalTo: rightStack.widthAnchor),
            previewNoteLabel.widthAnchor.constraint(equalTo: rightStack.widthAnchor),

            emptyDrawerLabel.centerXAnchor.constraint(equalTo: drawerContainer.centerXAnchor),
            emptyDrawerLabel.centerYAnchor.constraint(equalTo: drawerContainer.centerYAnchor),
        ])

        visual.addSubview(topBar)
        visual.addSubview(drawerContainer)

        let dhc = drawerContainer.heightAnchor.constraint(equalToConstant: 0)
        drawerHeightConstraint = dhc

        NSLayoutConstraint.activate([
            topBar.leadingAnchor.constraint(equalTo: visual.leadingAnchor),
            topBar.trailingAnchor.constraint(equalTo: visual.trailingAnchor),
            topBar.topAnchor.constraint(equalTo: visual.topAnchor),

            drawerContainer.leadingAnchor.constraint(equalTo: visual.leadingAnchor),
            drawerContainer.trailingAnchor.constraint(equalTo: visual.trailingAnchor),
            drawerContainer.topAnchor.constraint(equalTo: topBar.bottomAnchor),
            drawerContainer.bottomAnchor.constraint(equalTo: visual.bottomAnchor),
            dhc,
        ])

        contentView = visual
    }

    // MARK: - State updates

    func update(
        marks: [CapturedMark],
        drawingTool: AnnotationKind?,
        scope: CaptureScope,
        hasOverallNote: Bool,
        statusOverride: String?
    ) {
        self.marks = marks

        let lassoCount = marks.filter { $0.kind == .lasso }.count
        let highlightCount = marks.filter { $0.kind == .highlight }.count
        let lWord = lassoCount == 1 ? "Lasso" : "Lassos"
        let hWord = highlightCount == 1 ? "Highlight" : "Highlights"
        let arrow = isDrawerExpanded ? "▴" : "▾"
        inventoryButton.title = "\(lassoCount) \(lWord) · \(highlightCount) \(hWord) \(arrow)"

        // Highlight active drawing button
        lassoButton.contentTintColor = (drawingTool == .lasso)
            ? NSColor(calibratedRed: 1.0, green: 0.25, blue: 0.33, alpha: 1)
            : nil
        lassoButton.title = (drawingTool == .lasso) ? "● Drawing Lasso" : "● Lasso"

        highlightButton.contentTintColor = (drawingTool == .highlight)
            ? NSColor(calibratedRed: 0.98, green: 0.78, blue: 0.08, alpha: 1)
            : nil
        highlightButton.title = (drawingTool == .highlight) ? "● Highlighting" : "● Highlight"

        scopePopup.selectItem(at: scope == .window ? 0 : 1)
        overallButton.title = hasOverallNote ? "Overall Note ✓" : "Overall Note"

        let busy = statusOverride != nil
        for ctrl in [lassoButton, highlightButton, scopePopup, stampPopup, inventoryButton, overallButton, discardButton, saveButton] as [NSControl] {
            ctrl.isEnabled = !busy
        }

        if let status = statusOverride {
            saveButton.title = status
        } else if !marks.isEmpty {
            saveButton.title = "Save Nit (\(marks.count))"
        } else {
            saveButton.title = "Save Nit"
        }

        // Maintain valid selection for preview
        if let sel = selectedMarkID, !marks.contains(where: { $0.id == sel }) {
            selectedMarkID = marks.last?.id
        } else if selectedMarkID == nil {
            selectedMarkID = marks.last?.id
        }

        tableView.reloadData()
        if let sel = selectedMarkID, let idx = marks.firstIndex(where: { $0.id == sel }) {
            tableView.selectRowIndexes(IndexSet(integer: idx), byExtendingSelection: false)
        }
        refreshPreviewPane()
    }

    func setDrawerExpanded(_ expanded: Bool) {
        guard isDrawerExpanded != expanded else { return }
        isDrawerExpanded = expanded

        let newHeight = expanded ? expandedHeight : collapsedHeight
        let oldFrame = frame
        // Keep the top edge pinned so the bar doesn't jump vertically
        var newOriginY = oldFrame.maxY - newHeight
        if let screen = self.screen ?? NSScreen.main {
            newOriginY = max(screen.visibleFrame.minY + 12, newOriginY)
        }

        drawerContainer.isHidden = !expanded
        drawerHeightConstraint?.constant = expanded ? (expandedHeight - collapsedHeight) : 0
        setFrame(NSRect(x: oldFrame.minX, y: newOriginY, width: oldFrame.width, height: newHeight), display: true, animate: true)

        // Update arrow glyph
        let lassoCount = marks.filter { $0.kind == .lasso }.count
        let highlightCount = marks.filter { $0.kind == .highlight }.count
        let lWord = lassoCount == 1 ? "Lasso" : "Lassos"
        let hWord = highlightCount == 1 ? "Highlight" : "Highlights"
        inventoryButton.title = "\(lassoCount) \(lWord) · \(highlightCount) \(hWord) \(expanded ? "▴" : "▾")"
        if expanded {
            refreshPreviewPane()
        }
    }

    private func refreshPreviewPane() {
        let hasMarks = !marks.isEmpty
        emptyDrawerLabel.isHidden = hasMarks
        tableView.enclosingScrollView?.isHidden = !hasMarks
        previewImageView.superview?.isHidden = !hasMarks
        previewMetaLabel.isHidden = !hasMarks
        previewNoteLabel.isHidden = !hasMarks
        editSelectedButton.isHidden = !hasMarks
        deleteSelectedButton.isHidden = !hasMarks

        guard let selID = selectedMarkID,
              let idx = marks.firstIndex(where: { $0.id == selID }) else {
            previewImageView.image = nil
            return
        }

        let mark = marks[idx]
        let number = idx + 1
        if let cg = try? ScreenCapture.renderAnnotatedImage(for: mark, number: number) {
            previewImageView.image = NSImage(cgImage: cg, size: mark.captureSizePoints)
        } else {
            previewImageView.image = NSImage(cgImage: mark.rawImage, size: mark.captureSizePoints)
        }

        previewMetaLabel.stringValue = "#\(number) \(mark.kind.displayName) · \(mark.contextSummary)"
        if mark.note.isTranscribing {
            previewNoteLabel.stringValue = "Transcribing voice note…"
            previewNoteLabel.textColor = .systemYellow
        } else if let label = mark.note.shortLabel {
            previewNoteLabel.stringValue = "Note: \(label)"
            previewNoteLabel.textColor = NSColor(calibratedRed: 0.78, green: 0.96, blue: 0.85, alpha: 1)
        } else {
            previewNoteLabel.stringValue = "(No note attached — click Edit Note / Voice to add one)"
            previewNoteLabel.textColor = .secondaryLabelColor
        }
    }

    // MARK: - NSTableViewDataSource & Delegate

    func numberOfRows(in tableView: NSTableView) -> Int {
        marks.count
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard row >= 0, row < marks.count else { return nil }
        let mark = marks[row]
        let number = row + 1
        let cellID = NSUserInterfaceItemIdentifier("NitMarkCell")

        let cell: MarkCellView
        if let reused = tableView.makeView(withIdentifier: cellID, owner: self) as? MarkCellView {
            cell = reused
        } else {
            cell = MarkCellView()
            cell.identifier = cellID
        }

        cell.dotView.layer?.backgroundColor = (mark.kind == .lasso
            ? NSColor(calibratedRed: 1.0, green: 0.25, blue: 0.33, alpha: 1)
            : NSColor(calibratedRed: 0.98, green: 0.78, blue: 0.08, alpha: 1)).cgColor

        let noteText = mark.note.isTranscribing
            ? "Transcribing…"
            : (mark.note.shortLabel ?? "(no note)")
        cell.titleLabel.stringValue = "#\(number) \(mark.kind.displayName) — \(noteText)"
        cell.subtitleLabel.stringValue = mark.contextSummary
        return cell
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        let row = tableView.selectedRow
        guard row >= 0, row < marks.count else { return }
        selectedMarkID = marks[row].id
        refreshPreviewPane()
    }

    // MARK: - Actions

    @objc private func lassoClicked() { onStartTool?(.lasso) }
    @objc private func highlightClicked() { onStartTool?(.highlight) }
    @objc private func scopeChanged() {
        onScopeChanged?(scopePopup.indexOfSelectedItem == 0 ? .window : .desktop)
    }
    @objc private func stampChanged() {
        let idx = stampPopup.indexOfSelectedItem
        if idx <= 0 {
            onDefaultStampChanged?(nil)
        } else if idx - 1 < presets.count {
            onDefaultStampChanged?(presets[idx - 1])
        }
    }
    @objc private func toggleDrawerClicked() { setDrawerExpanded(!isDrawerExpanded) }
    @objc private func overallClicked() { onOverallNote?() }
    @objc private func discardClicked() { onDiscard?() }
    @objc private func saveClicked() { onSaveNit?() }

    @objc private func editSelectedClicked() {
        if let id = selectedMarkID {
            onEditMark?(id)
        }
    }

    @objc private func deleteSelectedClicked() {
        if let id = selectedMarkID {
            onDeleteMark?(id)
        }
    }
}

private final class MarkCellView: NSTableCellView {
    let dotView = NSView()
    let titleLabel = NSTextField(labelWithString: "")
    let subtitleLabel = NSTextField(labelWithString: "")

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        dotView.wantsLayer = true
        dotView.layer?.cornerRadius = 5
        dotView.translatesAutoresizingMaskIntoConstraints = false

        titleLabel.font = .systemFont(ofSize: 12, weight: .semibold)
        titleLabel.textColor = .white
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
            titleLabel.topAnchor.constraint(equalTo: topAnchor, constant: 3),

            subtitleLabel.leadingAnchor.constraint(equalTo: titleLabel.leadingAnchor),
            subtitleLabel.trailingAnchor.constraint(equalTo: titleLabel.trailingAnchor),
            subtitleLabel.topAnchor.constraint(equalTo: titleLabel.bottomAnchor, constant: 1),
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) not supported") }
}
