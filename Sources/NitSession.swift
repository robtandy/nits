import AppKit
import CoreGraphics
import Foundation

/// Owns the active in-progress nit state (marks, overall note, capture scope,
/// default stamp, temporary full-screen drawing canvas, and note editor panel)
/// and notifies `AppController` so the single unified Nits window stays in sync.
final class NitSession: NSObject {

    var onStateChanged: (() -> Void)?
    var onSaved: ((NitStore.SavedNitResult) -> Void)?
    var onError: ((String) -> Void)?

    private var canvases: [CGDirectDisplayID: (window: DrawingCanvasWindow, view: DrawingCanvasView, screen: NSScreen)] = [:]
    private var notePanel: NoteEditorPanel?

    private(set) var marks: [CapturedMark] = []
    private(set) var drawingTool: AnnotationKind? = nil
    private(set) var busyStatus: String? = nil
    var captureScope: CaptureScope = .window
    var defaultStamp: String? = nil
    var presets: [String] = PresetMessages.builtInDefaults

    let overallNote = NoteAttachment()

    private var markCounter = 0
    private var cursorPushed = false
    private var activeScreen: NSScreen

    var hasAnyContent: Bool {
        !marks.isEmpty || overallNote.hasAnyContent
    }

    var isBusy: Bool { busyStatus != nil }

    override init() {
        let mouseLocation = NSEvent.mouseLocation
        self.activeScreen = NSScreen.screens.first(where: { $0.frame.contains(mouseLocation) })
            ?? NSScreen.main
            ?? NSScreen.screens[0]
        super.init()
    }

    // MARK: - Drawing overlay lifecycle

    func triggerTool(_ tool: AnnotationKind) {
        guard !isBusy else { return }
        if drawingTool == tool {
            stopDrawing()
        } else {
            startDrawing(tool: tool)
        }
    }

    private func startDrawing(tool: AnnotationKind) {
        notePanel?.finishAndClose()
        notePanel = nil

        drawingTool = tool

        let mouseLocation = NSEvent.mouseLocation
        activeScreen = NSScreen.screens.first(where: { $0.frame.contains(mouseLocation) })
            ?? activeScreen

        if canvases.isEmpty {
            if !cursorPushed {
                NSCursor.crosshair.push()
                cursorPushed = true
            }
            for screen in NSScreen.screens {
                let win = DrawingCanvasWindow(screen: screen)
                let view = DrawingCanvasView(screen: screen, session: self)
                win.contentView = view
                win.orderFrontRegardless()
                canvases[screen.displayID] = (win, view, screen)
            }
        } else {
            for entry in canvases.values {
                entry.view.needsDisplay = true
            }
        }

        if let primary = canvases[activeScreen.displayID] {
            primary.window.makeKeyAndOrderFront(nil)
            primary.window.makeFirstResponder(primary.view)
        }
        NSApp.activate(ignoringOtherApps: true)
        onStateChanged?()
    }

    func stopDrawing() {
        drawingTool = nil
        for entry in canvases.values {
            entry.window.orderOut(nil)
            entry.window.close()
        }
        canvases.removeAll()
        if cursorPushed {
            NSCursor.pop()
            cursorPushed = false
        }
        onStateChanged?()
    }

    /// Called by `DrawingCanvasView` when the user releases the mouse after dragging a stroke.
    func finishStroke(points: [CGPoint], on screen: NSScreen) {
        guard let tool = drawingTool, !isBusy else { return }
        activeScreen = screen
        busyStatus = "Capturing…"

        stopDrawing()
        onStateChanged?()

        let strokeAnchorGlobal: NSPoint
        if let first = points.first {
            strokeAnchorGlobal = NSPoint(x: screen.frame.minX + first.x, y: screen.frame.minY + first.y)
        } else {
            strokeAnchorGlobal = NSPoint(x: screen.frame.midX, y: screen.frame.midY)
        }

        let scope = captureScope
        let stamp = defaultStamp

        Task { @MainActor in
            do {
                let captured = try await ScreenCapture.captureMark(
                    scope: scope,
                    screen: screen,
                    strokePointsAppKit: points,
                    kind: tool
                )

                self.markCounter += 1
                let mark = CapturedMark(
                    id: "m-\(self.markCounter)",
                    kind: tool,
                    scope: captured.actualScope,
                    displayID: screen.displayID,
                    appName: captured.appName,
                    bundleIdentifier: captured.bundleIdentifier,
                    windowTitle: captured.windowTitle,
                    captureSizePoints: captured.captureSizePoints,
                    scale: screen.backingScaleFactor,
                    rawImage: captured.rawImage,
                    localPoints: captured.localPoints
                )

                if let stamp, !stamp.isEmpty {
                    mark.note.textNote = stamp
                }

                self.marks.append(mark)
                self.busyStatus = nil
                self.onStateChanged?()

                if stamp == nil {
                    self.openNoteEditorForMark(id: mark.id, anchor: strokeAnchorGlobal, screen: screen)
                }
            } catch {
                self.busyStatus = nil
                self.onStateChanged?()
                self.onError?(error.localizedDescription)
            }
        }
    }

    func handleCanvasKeyDown(_ event: NSEvent) -> Bool {
        if event.keyCode == 53 { // Esc exits drawing overlay, keeps current nit intact
            stopDrawing()
            return true
        }
        let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let key = event.charactersIgnoringModifiers?.lowercased() ?? ""
        if mods.isEmpty && key == "l" {
            startDrawing(tool: .lasso)
            return true
        }
        if mods.isEmpty && key == "h" {
            startDrawing(tool: .highlight)
            return true
        }
        return false
    }

    // MARK: - Marks, Note Editing, Discard & Save

    func deleteMark(id: String) {
        guard let idx = marks.firstIndex(where: { $0.id == id }) else { return }
        marks[idx].note.clearAudio()
        marks.remove(at: idx)
        onStateChanged?()
    }

    func discardCurrentNit() {
        guard !isBusy else { return }
        stopDrawing()
        notePanel?.finishAndClose()
        notePanel = nil
        overallNote.clearAudio()
        overallNote.textNote = ""
        for m in marks { m.note.clearAudio() }
        marks.removeAll()
        onStateChanged?()
    }

    func openNoteEditorForMark(id: String, anchor: NSPoint?, screen: NSScreen?) {
        notePanel?.finishAndClose()
        notePanel = nil

        guard let idx = marks.firstIndex(where: { $0.id == id }) else { return }
        let mark = marks[idx]
        let number = idx + 1
        let targetScreen = screen ?? activeScreen
        let targetAnchor = anchor ?? NSPoint(x: targetScreen.frame.midX, y: targetScreen.frame.midY)

        let panel = NoteEditorPanel(
            title: "Mark #\(number) · \(mark.kind.displayName) Note",
            attachment: mark.note,
            presets: presets,
            deleteButtonTitle: "Delete \(mark.kind.displayName)",
            anchorPoint: targetAnchor,
            on: targetScreen
        )
        panel.onChange = { [weak self] in self?.onStateChanged?() }
        panel.onDeleteRegion = { [weak self] in
            self?.notePanel = nil
            self?.deleteMark(id: mark.id)
        }
        panel.onClose = { [weak self] in
            self?.notePanel = nil
            self?.onStateChanged?()
        }
        notePanel = panel
        panel.makeKeyAndOrderFront(nil)
        panel.focusTextField()
    }

    func openOverallNoteEditor(near anchor: NSPoint?, on screen: NSScreen?) {
        notePanel?.finishAndClose()
        notePanel = nil

        let targetScreen = screen ?? activeScreen
        let targetAnchor = anchor ?? NSPoint(x: targetScreen.frame.midX, y: targetScreen.frame.midY)
        let panel = NoteEditorPanel(
            title: "Overall Nit Note",
            attachment: overallNote,
            presets: presets,
            deleteButtonTitle: nil,
            anchorPoint: targetAnchor,
            on: targetScreen
        )
        panel.onChange = { [weak self] in self?.onStateChanged?() }
        panel.onClose = { [weak self] in
            self?.notePanel = nil
            self?.onStateChanged?()
        }
        notePanel = panel
        panel.makeKeyAndOrderFront(nil)
        panel.focusTextField()
    }

    func saveNit(to outputDirectory: URL) {
        guard !isBusy else { return }
        stopDrawing()
        notePanel?.finishAndClose()
        notePanel = nil

        busyStatus = anyTranscribing ? "Finishing STT…" : "Saving…"
        onStateChanged?()

        Task { @MainActor in
            let deadline = Date().addingTimeInterval(6.0)
            while self.anyTranscribing && Date() < deadline {
                try? await Task.sleep(nanoseconds: 100_000_000)
            }

            self.busyStatus = "Saving…"
            self.onStateChanged?()

            do {
                if self.marks.isEmpty {
                    let captured = try await ScreenCapture.captureMark(
                        scope: self.captureScope,
                        screen: self.activeScreen,
                        strokePointsAppKit: [],
                        kind: .lasso
                    )
                    self.markCounter += 1
                    let contextMark = CapturedMark(
                        id: "m-\(self.markCounter)",
                        kind: .lasso,
                        scope: captured.actualScope,
                        displayID: self.activeScreen.displayID,
                        appName: captured.appName,
                        bundleIdentifier: captured.bundleIdentifier,
                        windowTitle: captured.windowTitle,
                        captureSizePoints: captured.captureSizePoints,
                        scale: self.activeScreen.backingScaleFactor,
                        rawImage: captured.rawImage,
                        localPoints: []
                    )
                    self.marks.append(contextMark)
                }

                let saved = try NitStore.saveNit(
                    to: outputDirectory,
                    overall: self.overallNote,
                    marks: self.marks
                )

                self.overallNote.clearAudio()
                self.overallNote.textNote = ""
                for m in self.marks { m.note.clearAudio() }
                self.marks.removeAll()
                self.busyStatus = nil
                self.onStateChanged?()
                self.onSaved?(saved)
            } catch {
                self.busyStatus = nil
                self.onStateChanged?()
                self.onError?(error.localizedDescription)
            }
        }
    }

    private var anyTranscribing: Bool {
        overallNote.isTranscribing || marks.contains(where: { $0.note.isTranscribing })
    }
}

// MARK: - Full-screen temporary drawing canvas

private final class DrawingCanvasWindow: NSPanel {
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

private final class DrawingCanvasView: NSView {
    private let screen: NSScreen
    private weak var session: NitSession?
    private var draftPoints: [CGPoint] = []

    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    init(screen: NSScreen, session: NitSession) {
        self.screen = screen
        self.session = session
        super.init(frame: NSRect(origin: .zero, size: screen.frame.size))
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) not supported") }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.black.withAlphaComponent(0.07).setFill()
        bounds.fill()

        guard let session, let tool = session.drawingTool else { return }

        if draftPoints.count >= 2 {
            let path = NSBezierPath()
            path.lineCapStyle = .round
            path.lineJoinStyle = .round
            path.move(to: draftPoints[0])
            for pt in draftPoints.dropFirst() {
                path.line(to: pt)
            }

            switch tool {
            case .lasso:
                NSColor(calibratedRed: 1.0, green: 0.22, blue: 0.28, alpha: 0.26).setStroke()
                path.lineWidth = 18
                path.stroke()
                NSColor(calibratedRed: 1.0, green: 0.25, blue: 0.33, alpha: 1.0).setStroke()
                path.lineWidth = 2.6
                path.stroke()

            case .highlight:
                NSColor(calibratedRed: 1.0, green: 0.88, blue: 0.14, alpha: 0.45).setStroke()
                path.lineWidth = 28
                path.stroke()
            }
        }
    }

    override func mouseDown(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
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
            session?.finishStroke(points: pts, on: screen)
        } else {
            needsDisplay = true
        }
    }

    override func rightMouseDown(with event: NSEvent) {
        session?.stopDrawing()
    }

    override func keyDown(with event: NSEvent) {
        if session?.handleCanvasKeyDown(event) != true {
            super.keyDown(with: event)
        }
    }
}
