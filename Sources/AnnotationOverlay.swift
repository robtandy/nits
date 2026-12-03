import AppKit
import CoreGraphics
import Foundation

/// Manages full-screen transparent annotation overlays across all displays,
/// a draggable floating HUD toolbar, and per-region / overall note editing.
final class AnnotationSession: NSObject {

    var onSaved: ((IssueStore.SavedIssueResult) -> Void)?
    var onError: ((String) -> Void)?
    var onCancel: (() -> Void)?

    private let outputDirectory: URL
    private let frontmostApp: FrontmostAppInfo?

    private var canvases: [CGDirectDisplayID: (window: OverlayCanvasWindow, view: OverlayCanvasView, screen: NSScreen)] = [:]
    private var hudPanel: FloatingHUDPanel?
    private var notePanel: NoteEditorPanel?

    private(set) var regions: [LassoRegion] = []
    private let overallNote = NoteAttachment()
    private var regionCounter = 0
    private var isSaving = false
    private var activeScreen: NSScreen

    init(outputDirectory: URL, frontmostApp: FrontmostAppInfo?) {
        self.outputDirectory = outputDirectory
        self.frontmostApp = frontmostApp
        let mouseLocation = NSEvent.mouseLocation
        self.activeScreen = NSScreen.screens.first(where: { $0.frame.contains(mouseLocation) })
            ?? NSScreen.main
            ?? NSScreen.screens[0]
        super.init()
    }

    func begin() {
        NSCursor.crosshair.push()
        for screen in NSScreen.screens {
            let win = OverlayCanvasWindow(screen: screen)
            let view = OverlayCanvasView(screen: screen, session: self)
            win.contentView = view
            win.orderFrontRegardless()
            canvases[screen.displayID] = (win, view, screen)
        }

        let hud = FloatingHUDPanel(screen: activeScreen)
        hud.onOverallNote = { [weak self] in self?.openOverallNoteEditor() }
        hud.onClear = { [weak self] in self?.clearAll() }
        hud.onCancel = { [weak self] in self?.cancel() }
        hud.onSave = { [weak self] in self?.saveIssue() }
        hud.orderFrontRegardless()
        self.hudPanel = hud

        if let primary = canvases[activeScreen.displayID] {
            primary.window.makeKeyAndOrderFront(nil)
            primary.window.makeFirstResponder(primary.view)
        }
        NSApp.activate(ignoringOtherApps: true)
        updateHUD()
    }

    private func focusActiveCanvas() {
        if let entry = canvases[activeScreen.displayID] {
            entry.window.makeKeyAndOrderFront(nil)
            entry.window.makeFirstResponder(entry.view)
        }
    }

    func cancel() {
        guard !isSaving else { return }
        cleanupTempAudio()
        dismissAll()
        onCancel?()
    }

    private func cleanupTempAudio() {
        overallNote.clearAudio()
        for r in regions { r.note.clearAudio() }
    }

    private func dismissAll() {
        notePanel?.orderOut(nil)
        notePanel = nil
        hudPanel?.orderOut(nil)
        hudPanel = nil
        for entry in canvases.values {
            entry.window.orderOut(nil)
            entry.window.close()
        }
        canvases.removeAll()
        NSCursor.pop()
    }

    // MARK: - Region operations (called by OverlayCanvasView)

    func regionsForDisplay(_ displayID: CGDirectDisplayID) -> [(number: Int, region: LassoRegion)] {
        regions.enumerated().compactMap { idx, r in
            r.displayID == displayID ? (idx + 1, r) : nil
        }
    }

    func addRegion(points: [CGPoint], on screen: NSScreen) {
        regionCounter += 1
        let region = LassoRegion(
            id: "r-\(regionCounter)",
            displayID: screen.displayID,
            screenSize: screen.frame.size,
            scale: screen.backingScaleFactor,
            points: points
        )
        regions.append(region)
        activeScreen = screen
        redrawAll()
        updateHUD()
    }

    func deleteRegion(id: String) {
        if let idx = regions.firstIndex(where: { $0.id == id }) {
            regions[idx].note.clearAudio()
            regions.remove(at: idx)
            redrawAll()
            updateHUD()
        }
    }

    func clearAll() {
        notePanel?.finishAndClose()
        notePanel = nil
        cleanupTempAudio()
        regions.removeAll()
        overallNote.textNote = ""
        redrawAll()
        updateHUD()
    }

    func openNoteEditor(for region: LassoRegion, on screen: NSScreen) {
        notePanel?.finishAndClose()
        notePanel = nil

        guard let index = regions.firstIndex(where: { $0.id == region.id }) else { return }
        let number = index + 1
        let localAnchor = region.badgeAnchorAppKit
        let globalAnchor = NSPoint(
            x: screen.frame.minX + localAnchor.x,
            y: screen.frame.minY + localAnchor.y
        )

        let panel = NoteEditorPanel(
            title: "Region #\(number) Note",
            attachment: region.note,
            showDeleteRegion: true,
            anchorPoint: globalAnchor,
            on: screen
        )
        panel.onChange = { [weak self] in
            self?.redrawAll()
            self?.updateHUD()
        }
        panel.onDeleteRegion = { [weak self] in
            self?.notePanel = nil
            self?.deleteRegion(id: region.id)
            self?.focusActiveCanvas()
        }
        panel.onClose = { [weak self] in
            self?.notePanel = nil
            self?.redrawAll()
            self?.updateHUD()
            self?.focusActiveCanvas()
        }
        notePanel = panel
        panel.makeKeyAndOrderFront(nil)
        panel.focusTextField()
    }

    func openOverallNoteEditor() {
        notePanel?.finishAndClose()
        notePanel = nil

        let anchor = NSPoint(x: activeScreen.frame.midX, y: activeScreen.frame.maxY - 120)
        let panel = NoteEditorPanel(
            title: "Overall Issue Note",
            attachment: overallNote,
            showDeleteRegion: false,
            anchorPoint: anchor,
            on: activeScreen
        )
        panel.onChange = { [weak self] in self?.updateHUD() }
        panel.onClose = { [weak self] in
            self?.notePanel = nil
            self?.updateHUD()
            self?.focusActiveCanvas()
        }
        notePanel = panel
        panel.makeKeyAndOrderFront(nil)
        panel.focusTextField()
    }

    func handleKeyDown(_ event: NSEvent) -> Bool {
        if event.keyCode == 53 { // Esc
            if let notePanel {
                notePanel.finishAndClose()
                self.notePanel = nil
            } else {
                cancel()
            }
            return true
        }
        if event.modifierFlags.contains(.command) && event.charactersIgnoringModifiers?.lowercased() == "s" {
            saveIssue()
            return true
        }
        if event.modifierFlags.contains(.command) && event.charactersIgnoringModifiers?.lowercased() == "z" {
            if let last = regions.last {
                deleteRegion(id: last.id)
                return true
            }
        }
        return false
    }

    private func redrawAll() {
        for entry in canvases.values {
            entry.view.needsDisplay = true
        }
    }

    private func updateHUD() {
        hudPanel?.update(
            regionCount: regions.count,
            hasOverallNote: overallNote.hasAnyContent,
            savingStatus: isSaving ? "Saving…" : nil
        )
    }

    // MARK: - Save & Screenshot Capture

    func saveIssue() {
        guard !isSaving else { return }
        notePanel?.finishAndClose()
        notePanel = nil

        isSaving = true
        hudPanel?.update(
            regionCount: regions.count,
            hasOverallNote: overallNote.hasAnyContent,
            savingStatus: anyTranscribing ? "Finishing STT…" : "Capturing…"
        )

        Task { @MainActor in
            // Give any in-flight on-device transcription up to 6 seconds to finish cleanly
            let deadline = Date().addingTimeInterval(6.0)
            while self.anyTranscribing && Date() < deadline {
                try? await Task.sleep(nanoseconds: 100_000_000)
            }

            self.hudPanel?.update(
                regionCount: self.regions.count,
                hasOverallNote: self.overallNote.hasAnyContent,
                savingStatus: "Capturing…"
            )

            // Choose which displays to capture
            var displayOrder: [CGDirectDisplayID] = []
            for r in self.regions {
                if !displayOrder.contains(r.displayID) {
                    displayOrder.append(r.displayID)
                }
            }
            if displayOrder.isEmpty {
                displayOrder.append(self.activeScreen.displayID)
            }

            do {
                var shots: [IssueStore.ScreenshotInput] = []
                var nameByDisplay: [CGDirectDisplayID: String] = [:]

                for (idx, dispID) in displayOrder.enumerated() {
                    let screen = self.canvases[dispID]?.screen ?? self.activeScreen
                    let filename = idx == 0 ? "screenshot.png" : "screenshot-\(idx + 1).png"
                    let numbered = self.regionsForDisplay(dispID)
                    let pngData = try await ScreenCapture.captureAnnotatedPNG(
                        displayID: dispID,
                        screenSize: screen.frame.size,
                        scale: screen.backingScaleFactor,
                        numberedRegions: numbered
                    )
                    shots.append(
                        IssueStore.ScreenshotInput(
                            filename: filename,
                            displayID: dispID,
                            widthPoints: Int(round(screen.frame.width)),
                            heightPoints: Int(round(screen.frame.height)),
                            scale: screen.backingScaleFactor,
                            pngData: pngData
                        )
                    )
                    nameByDisplay[dispID] = filename
                }

                let saved = try IssueStore.saveIssue(
                    to: self.outputDirectory,
                    frontmostApp: self.frontmostApp,
                    screenshots: shots,
                    screenshotNameByDisplay: nameByDisplay,
                    overall: self.overallNote,
                    regions: self.regions
                )

                self.cleanupTempAudio()
                self.isSaving = false
                self.dismissAll()
                self.onSaved?(saved)
            } catch {
                self.isSaving = false
                self.updateHUD()
                self.onError?(error.localizedDescription)
            }
        }
    }

    private var anyTranscribing: Bool {
        overallNote.isTranscribing || regions.contains(where: { $0.note.isTranscribing })
    }
}

// MARK: - Full-screen overlay window & drawing view

private final class OverlayCanvasWindow: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    init(screen: NSScreen) {
        super.init(
            contentRect: screen.frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        backgroundColor = .clear
        isOpaque = false
        hasShadow = false
        level = .screenSaver
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        isReleasedWhenClosed = false
        hidesOnDeactivate = false
    }
}

private final class OverlayCanvasView: NSView {
    private let screen: NSScreen
    private weak var session: AnnotationSession?
    private var draftPoints: [CGPoint] = []

    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    init(screen: NSScreen, session: AnnotationSession) {
        self.screen = screen
        self.session = session
        super.init(frame: NSRect(origin: .zero, size: screen.frame.size))
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) not supported") }

    override func draw(_ dirtyRect: NSRect) {
        // Subtle translucent tint so user knows annotation mode is active
        NSColor.black.withAlphaComponent(0.09).setFill()
        bounds.fill()

        guard let session else { return }
        let items = session.regionsForDisplay(screen.displayID)

        for (number, region) in items {
            drawStroke(region.points, highlighted: true)
            drawBadge(number: number, region: region)
        }

        if draftPoints.count >= 2 {
            drawStroke(draftPoints, highlighted: false)
        }
    }

    private func drawStroke(_ points: [CGPoint], highlighted: Bool) {
        guard points.count >= 2 else { return }
        let path = NSBezierPath()
        path.lineCapStyle = .round
        path.lineJoinStyle = .round
        path.move(to: points[0])
        for pt in points.dropFirst() {
            path.line(to: pt)
        }

        if highlighted {
            NSColor(calibratedRed: 1.0, green: 0.22, blue: 0.28, alpha: 0.28).setStroke()
            path.lineWidth = 18
            path.stroke()
        }

        NSColor(calibratedRed: 1.0, green: 0.25, blue: 0.33, alpha: 1.0).setStroke()
        path.lineWidth = 2.6
        path.stroke()
    }

    private func drawBadge(number: Int, region: LassoRegion) {
        let anchor = region.badgeAnchorAppKit
        let r: CGFloat = 13
        let circle = NSRect(x: anchor.x - r, y: anchor.y - r, width: r * 2, height: r * 2)

        NSColor(calibratedRed: 1.0, green: 0.25, blue: 0.33, alpha: 1.0).setFill()
        NSBezierPath(ovalIn: circle).fill()

        NSColor.white.setStroke()
        let ring = NSBezierPath(ovalIn: circle)
        ring.lineWidth = 2
        ring.stroke()

        let label = "\(number)" as NSString
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 12, weight: .bold),
            .foregroundColor: NSColor.white,
        ]
        let sz = label.size(withAttributes: attrs)
        label.draw(at: NSPoint(x: anchor.x - sz.width / 2, y: anchor.y - sz.height / 2), withAttributes: attrs)

        // Small status chip to the right of the badge showing note status or "+ Note"
        let hasNote = region.note.hasAnyContent
        let chipText: NSString = region.note.isTranscribing ? "Transcribing…" : (hasNote ? "✓ Note" : "+ Note")
        let chipAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 11, weight: .semibold),
            .foregroundColor: hasNote
                ? NSColor(calibratedRed: 0.65, green: 0.95, blue: 0.78, alpha: 1)
                : NSColor.white.withAlphaComponent(0.92),
        ]
        let chipSize = chipText.size(withAttributes: chipAttrs)
        let chipRect = NSRect(
            x: anchor.x + r + 5,
            y: anchor.y - (chipSize.height + 6) / 2,
            width: chipSize.width + 12,
            height: chipSize.height + 6
        )
        NSColor(white: 0.08, alpha: 0.85).setFill()
        NSBezierPath(roundedRect: chipRect, xRadius: 6, yRadius: 6).fill()
        NSColor.white.withAlphaComponent(hasNote ? 0.35 : 0.22).setStroke()
        let border = NSBezierPath(roundedRect: chipRect, xRadius: 6, yRadius: 6)
        border.lineWidth = 1
        border.stroke()
        chipText.draw(at: NSPoint(x: chipRect.minX + 6, y: chipRect.minY + 3), withAttributes: chipAttrs)
    }

    private func hitTestRegion(at point: CGPoint) -> LassoRegion? {
        guard let session else { return nil }
        for (_, region) in session.regionsForDisplay(screen.displayID).reversed() {
            let anchor = region.badgeAnchorAppKit
            // Check badge or "+ Note" chip rect
            let chipHit = NSRect(x: anchor.x - 16, y: anchor.y - 16, width: 110, height: 32)
            if chipHit.contains(point) {
                return region
            }
            if region.hitDistance(to: point) <= 14 {
                return region
            }
        }
        return nil
    }

    override func mouseDown(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        if let hit = hitTestRegion(at: pt) {
            session?.openNoteEditor(for: hit, on: screen)
            return
        }
        draftPoints = [pt]
        needsDisplay = true
    }

    override func mouseDragged(with event: NSEvent) {
        guard !draftPoints.isEmpty else { return }
        let pt = convert(event.locationInWindow, from: nil)
        if let last = draftPoints.last, hypot(pt.x - last.x, pt.y - last.y) < 2.0 {
            return
        }
        draftPoints.append(pt)
        needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) {
        let pts = draftPoints
        draftPoints = []
        guard pts.count >= 2 else {
            needsDisplay = true
            return
        }
        let xs = pts.map(\.x), ys = pts.map(\.y)
        let span = hypot((xs.max() ?? 0) - (xs.min() ?? 0), (ys.max() ?? 0) - (ys.min() ?? 0))
        if span >= 6 {
            session?.addRegion(points: pts, on: screen)
        } else {
            needsDisplay = true
        }
    }

    override func rightMouseDown(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        if let hit = hitTestRegion(at: pt) {
            session?.deleteRegion(id: hit.id)
        }
    }

    override func keyDown(with event: NSEvent) {
        if session?.handleKeyDown(event) != true {
            super.keyDown(with: event)
        }
    }
}

// MARK: - Draggable floating HUD bar

private final class FloatingHUDPanel: NSPanel {
    override var canBecomeKey: Bool { false }

    var onOverallNote: (() -> Void)?
    var onClear: (() -> Void)?
    var onCancel: (() -> Void)?
    var onSave: (() -> Void)?

    private let overallButton = NSButton(title: "Overall Note", target: nil, action: nil)
    private let clearButton = NSButton(title: "Clear", target: nil, action: nil)
    private let cancelButton = NSButton(title: "Cancel", target: nil, action: nil)
    private let saveButton = NSButton(title: "Save Issue", target: nil, action: nil)
    private let hintLabel = NSTextField(labelWithString: "Drag to lasso · Click lasso for voice/text note · Right-click deletes")

    init(screen: NSScreen) {
        let size = NSSize(width: 660, height: 52)
        let visible = screen.visibleFrame
        let origin = NSPoint(
            x: visible.midX - size.width / 2,
            y: visible.maxY - size.height - 16
        )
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
        isMovableByWindowBackground = true
        level = NSWindow.Level(rawValue: NSWindow.Level.screenSaver.rawValue + 1)
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        appearance = NSAppearance(named: .darkAqua)

        buildContent(size: size)
    }

    private func buildContent(size: NSSize) {
        let visual = NSVisualEffectView(frame: NSRect(origin: .zero, size: size))
        visual.material = .hudWindow
        visual.blendingMode = .behindWindow
        visual.state = .active
        visual.wantsLayer = true
        visual.layer?.cornerRadius = 14
        visual.layer?.masksToBounds = true
        visual.layer?.borderWidth = 1
        visual.layer?.borderColor = NSColor.white.withAlphaComponent(0.18).cgColor

        let dot = NSView(frame: NSRect(x: 0, y: 0, width: 10, height: 10))
        dot.wantsLayer = true
        dot.layer?.cornerRadius = 5
        dot.layer?.backgroundColor = NSColor(calibratedRed: 1, green: 0.25, blue: 0.33, alpha: 1).cgColor
        dot.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            dot.widthAnchor.constraint(equalToConstant: 10),
            dot.heightAnchor.constraint(equalToConstant: 10),
        ])

        let title = NSTextField(labelWithString: "Nits")
        title.font = .systemFont(ofSize: 13, weight: .bold)
        title.textColor = .white

        hintLabel.font = .systemFont(ofSize: 11)
        hintLabel.textColor = .secondaryLabelColor
        hintLabel.lineBreakMode = .byTruncatingTail

        for b in [overallButton, clearButton, cancelButton, saveButton] {
            b.bezelStyle = .rounded
            b.controlSize = .small
            b.target = self
        }
        overallButton.action = #selector(overallClicked)
        clearButton.action = #selector(clearClicked)
        cancelButton.action = #selector(cancelClicked)
        saveButton.action = #selector(saveClicked)
        saveButton.contentTintColor = .systemAmberOrOrange

        let stack = NSStackView(views: [dot, title, hintLabel, overallButton, clearButton, cancelButton, saveButton])
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 8
        stack.edgeInsets = NSEdgeInsets(top: 0, left: 14, bottom: 0, right: 12)
        stack.translatesAutoresizingMaskIntoConstraints = false

        visual.addSubview(stack)
        contentView = visual

        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: visual.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: visual.trailingAnchor),
            stack.topAnchor.constraint(equalTo: visual.topAnchor),
            stack.bottomAnchor.constraint(equalTo: visual.bottomAnchor),
        ])
    }

    func update(regionCount: Int, hasOverallNote: Bool, savingStatus: String?) {
        overallButton.title = hasOverallNote ? "Overall Note ✓" : "Overall Note"
        let hasAnything = regionCount > 0 || hasOverallNote
        let busy = savingStatus != nil
        clearButton.isEnabled = hasAnything && !busy
        cancelButton.isEnabled = !busy
        overallButton.isEnabled = !busy
        saveButton.isEnabled = !busy
        if let status = savingStatus {
            saveButton.title = status
        } else if regionCount > 0 {
            saveButton.title = "Save Issue (\(regionCount))"
        } else {
            saveButton.title = "Save Issue"
        }
    }

    @objc private func overallClicked() { onOverallNote?() }
    @objc private func clearClicked() { onClear?() }
    @objc private func cancelClicked() { onCancel?() }
    @objc private func saveClicked() { onSave?() }
}

private extension NSColor {
    static var systemAmberOrOrange: NSColor {
        NSColor(calibratedRed: 0.96, green: 0.62, blue: 0.04, alpha: 1)
    }
}
