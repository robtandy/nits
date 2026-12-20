import AppKit
import Foundation

/// Floating HUD panel shown above the annotation overlay to pick a quick preset
/// message (e.g. "Delete this."), record a voice note (transcribed on-device
/// via Apple Speech), and/or type a custom note for a region or the overall issue.
final class NoteEditorPanel: NSPanel, NSTextViewDelegate, NSWindowDelegate {

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    private let attachment: NoteAttachment
    private let presets: [String]
    private let voiceRecorder = VoiceNoteRecorder()
    private var recordingTimer: Timer?
    private var didFinish = false

    private let titleLabel = NSTextField(labelWithString: "")
    private let recordButton = NSButton(title: "● Record Voice", target: nil, action: nil)
    private let playButton = NSButton(title: "▶ Play", target: nil, action: nil)
    private let deleteAudioButton = NSButton(title: "Delete Audio", target: nil, action: nil)
    private let voiceStatusLabel = NSTextField(labelWithString: "")
    private let transcriptBox = NSTextField(wrappingLabelWithString: "")
    private let textView = NSTextView()
    private let deleteRegionButton = NSButton(title: "Delete", target: nil, action: nil)
    private let doneButton = NSButton(title: "Done", target: nil, action: nil)

    var onChange: (() -> Void)?
    var onDeleteRegion: (() -> Void)?
    var onClose: (() -> Void)?

    init(
        title: String,
        attachment: NoteAttachment,
        presets: [String],
        deleteButtonTitle: String?,
        anchorPoint: NSPoint,
        on screen: NSScreen
    ) {
        self.attachment = attachment
        self.presets = presets

        let size = NSSize(width: 450, height: 390)
        super.init(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.titled, .closable, .hudWindow, .utilityWindow],
            backing: .buffered,
            defer: false
        )

        self.title = title
        self.isFloatingPanel = true
        self.level = NSWindow.Level(rawValue: NSWindow.Level.screenSaver.rawValue + 2)
        self.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        self.isReleasedWhenClosed = false
        self.hidesOnDeactivate = false
        self.appearance = NSAppearance(named: .darkAqua)
        self.delegate = self

        buildUI(title: title, deleteButtonTitle: deleteButtonTitle)
        positionPanel(near: anchorPoint, on: screen, size: size)
        refreshUI()
    }

    private func buildUI(title: String, deleteButtonTitle: String?) {
        let root = NSVisualEffectView()
        root.material = .hudWindow
        root.blendingMode = .behindWindow
        root.state = .active
        root.translatesAutoresizingMaskIntoConstraints = false

        titleLabel.stringValue = title
        titleLabel.font = .systemFont(ofSize: 15, weight: .bold)
        titleLabel.textColor = .white

        // Quick preset message chips (1-click apply & close)
        let presetHeader = NSTextField(labelWithString: "QUICK MESSAGES (CLICK TO APPLY)")
        presetHeader.font = .systemFont(ofSize: 10, weight: .bold)
        presetHeader.textColor = .secondaryLabelColor

        let presetContainer = buildPresetRows()

        let voiceHeader = NSTextField(labelWithString: "VOICE NOTE (ON-DEVICE SPEECH-TO-TEXT)")
        voiceHeader.font = .systemFont(ofSize: 10, weight: .bold)
        voiceHeader.textColor = .secondaryLabelColor

        recordButton.bezelStyle = .rounded
        recordButton.target = self
        recordButton.action = #selector(toggleRecordClicked)

        playButton.bezelStyle = .rounded
        playButton.controlSize = .small
        playButton.target = self
        playButton.action = #selector(togglePlayClicked)

        deleteAudioButton.bezelStyle = .rounded
        deleteAudioButton.controlSize = .small
        deleteAudioButton.target = self
        deleteAudioButton.action = #selector(deleteAudioClicked)

        let voiceRow = NSStackView(views: [recordButton, playButton, deleteAudioButton])
        voiceRow.orientation = .horizontal
        voiceRow.spacing = 8

        voiceStatusLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .medium)
        voiceStatusLabel.textColor = .secondaryLabelColor
        voiceStatusLabel.lineBreakMode = .byWordWrapping
        voiceStatusLabel.maximumNumberOfLines = 2
        voiceStatusLabel.preferredMaxLayoutWidth = 414

        transcriptBox.font = .systemFont(ofSize: 12)
        transcriptBox.textColor = NSColor(calibratedRed: 0.78, green: 0.96, blue: 0.85, alpha: 1)
        transcriptBox.maximumNumberOfLines = 4
        transcriptBox.lineBreakMode = .byWordWrapping
        transcriptBox.preferredMaxLayoutWidth = 414

        let noteHeader = NSTextField(labelWithString: "TYPED NOTE (OPTIONAL)")
        noteHeader.font = .systemFont(ofSize: 10, weight: .bold)
        noteHeader.textColor = .secondaryLabelColor

        let scrollView = NSScrollView()
        scrollView.hasVerticalScroller = true
        scrollView.borderType = .bezelBorder
        scrollView.drawsBackground = true
        scrollView.backgroundColor = NSColor(white: 0.08, alpha: 0.9)
        scrollView.translatesAutoresizingMaskIntoConstraints = false

        textView.isRichText = false
        textView.font = .systemFont(ofSize: 13)
        textView.textColor = .white
        textView.insertionPointColor = .white
        textView.backgroundColor = NSColor(white: 0.08, alpha: 0.9)
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.textContainerInset = NSSize(width: 6, height: 6)
        textView.string = attachment.textNote
        textView.delegate = self
        scrollView.documentView = textView

        if let deleteTitle = deleteButtonTitle {
            deleteRegionButton.title = deleteTitle
            deleteRegionButton.isHidden = false
        } else {
            deleteRegionButton.isHidden = true
        }
        deleteRegionButton.bezelStyle = .rounded
        deleteRegionButton.controlSize = .small
        deleteRegionButton.contentTintColor = .systemRed
        deleteRegionButton.target = self
        deleteRegionButton.action = #selector(deleteRegionClicked)

        let hint = NSTextField(labelWithString: "⌘↩ Done")
        hint.font = .systemFont(ofSize: 11)
        hint.textColor = .tertiaryLabelColor

        doneButton.bezelStyle = .rounded
        doneButton.keyEquivalent = "\r"
        doneButton.keyEquivalentModifierMask = [.command]
        doneButton.target = self
        doneButton.action = #selector(doneClicked)

        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let footer = NSStackView(views: [deleteRegionButton, spacer, hint, doneButton])
        footer.orientation = .horizontal
        footer.spacing = 8
        footer.alignment = .centerY

        let stack = NSStackView(views: [
            titleLabel,
            presetHeader,
            presetContainer,
            voiceHeader,
            voiceRow,
            voiceStatusLabel,
            transcriptBox,
            noteHeader,
            scrollView,
            footer,
        ])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        stack.edgeInsets = NSEdgeInsets(top: 14, left: 16, bottom: 14, right: 16)
        stack.translatesAutoresizingMaskIntoConstraints = false

        root.addSubview(stack)
        contentView = root

        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            stack.topAnchor.constraint(equalTo: root.topAnchor),
            stack.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            scrollView.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -32),
            scrollView.heightAnchor.constraint(greaterThanOrEqualToConstant: 78),
            footer.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -32),
        ])
    }

    /// Arranges preset buttons into tidy wrapped rows (~410pt wide).
    private func buildPresetRows() -> NSStackView {
        let rowsStack = NSStackView()
        rowsStack.orientation = .vertical
        rowsStack.alignment = .leading
        rowsStack.spacing = 5

        let maxRowWidth: CGFloat = 410
        var currentRowButtons: [NSButton] = []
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

            if !currentRowButtons.isEmpty && currentWidth + w > maxRowWidth {
                let row = NSStackView(views: currentRowButtons)
                row.orientation = .horizontal
                row.spacing = 6
                rowsStack.addArrangedSubview(row)
                currentRowButtons = []
                currentWidth = 0
            }
            currentRowButtons.append(btn)
            currentWidth += w
        }

        if !currentRowButtons.isEmpty {
            let row = NSStackView(views: currentRowButtons)
            row.orientation = .horizontal
            row.spacing = 6
            rowsStack.addArrangedSubview(row)
        }

        return rowsStack
    }

    private func positionPanel(near anchor: NSPoint, on screen: NSScreen, size: NSSize) {
        let visible = screen.visibleFrame
        var x = anchor.x + 24
        if x + size.width > visible.maxX - 16 {
            x = anchor.x - size.width - 24
        }
        x = min(max(x, visible.minX + 16), visible.maxX - size.width - 16)
        var y = anchor.y - size.height * 0.5
        y = min(max(y, visible.minY + 16), visible.maxY - size.height - 16)
        setFrame(NSRect(x: x, y: y, width: size.width, height: size.height), display: true)
    }

    func focusTextField() {
        makeFirstResponder(textView)
    }

    func finishAndClose() {
        guard !didFinish else { return }
        didFinish = true
        if voiceRecorder.isRecording {
            stopAndTranscribe()
        }
        voiceRecorder.stopPlayback()
        recordingTimer?.invalidate()
        recordingTimer = nil
        attachment.textNote = textView.string
        orderOut(nil)
        onChange?()
        onClose?()
    }

    func windowWillClose(_ notification: Notification) {
        finishAndClose()
    }

    override func cancelOperation(_ sender: Any?) {
        finishAndClose()
    }

    // MARK: - Actions

    @objc private func presetButtonClicked(_ sender: NSButton) {
        let idx = sender.tag
        guard idx >= 0, idx < presets.count else { return }
        let msg = presets[idx]
        textView.string = msg
        attachment.textNote = msg
        finishAndClose()
    }

    @objc private func toggleRecordClicked() {
        if voiceRecorder.isRecording {
            stopAndTranscribe()
            return
        }

        voiceStatusLabel.stringValue = "Starting microphone…"
        voiceStatusLabel.textColor = .secondaryLabelColor
        voiceRecorder.startRecording { [weak self] result in
            guard let self else { return }
            switch result {
            case .success:
                self.recordingTimer?.invalidate()
                self.recordingTimer = Timer.scheduledTimer(withTimeInterval: 0.15, repeats: true) { [weak self] _ in
                    self?.updateRecordingTimerLabel()
                }
                self.refreshUI()
            case .failure(let error):
                self.attachment.transcriptError = error.localizedDescription
                self.refreshUI()
            }
        }
    }

    private func stopAndTranscribe() {
        recordingTimer?.invalidate()
        recordingTimer = nil
        guard let (url, duration) = voiceRecorder.stopRecording(discard: false) else {
            refreshUI()
            return
        }
        attachment.clearAudio()
        attachment.audioURL = url
        attachment.audioDuration = duration
        attachment.isTranscribing = true
        attachment.transcriptError = nil
        refreshUI()
        onChange?()

        VoiceNoteRecorder.transcribe(url: url) { [weak self] text, error in
            guard let self else { return }
            guard self.attachment.audioURL == url else { return }
            self.attachment.isTranscribing = false
            self.attachment.transcript = text
            self.attachment.transcriptError = error
            self.refreshUI()
            self.onChange?()
        }
    }

    @objc private func togglePlayClicked() {
        guard let url = attachment.audioURL else { return }
        let playing = voiceRecorder.togglePlayback(url: url) { [weak self] in
            self?.refreshUI()
        }
        playButton.title = playing ? "■ Stop" : "▶ Play"
    }

    @objc private func deleteAudioClicked() {
        voiceRecorder.stopPlayback()
        attachment.clearAudio()
        refreshUI()
        onChange?()
    }

    @objc private func deleteRegionClicked() {
        didFinish = true
        if voiceRecorder.isRecording {
            _ = voiceRecorder.stopRecording(discard: true)
        }
        voiceRecorder.stopPlayback()
        recordingTimer?.invalidate()
        recordingTimer = nil
        orderOut(nil)
        onDeleteRegion?()
    }

    @objc private func doneClicked() {
        finishAndClose()
    }

    func textDidChange(_ notification: Notification) {
        attachment.textNote = textView.string
        onChange?()
    }

    // MARK: - UI state

    private func updateRecordingTimerLabel() {
        let sec = Int(voiceRecorder.elapsedRecordingTime)
        voiceStatusLabel.stringValue = String(format: "● Recording %d:%02d — click Stop when finished", sec / 60, sec % 60)
        voiceStatusLabel.textColor = .systemRed
    }

    private func refreshUI() {
        if voiceRecorder.isRecording {
            recordButton.title = "■ Stop Recording"
            recordButton.contentTintColor = .systemRed
            playButton.isHidden = true
            deleteAudioButton.isHidden = true
            updateRecordingTimerLabel()
        } else {
            recordButton.title = attachment.audioURL != nil ? "● Record Again" : "● Record Voice"
            recordButton.contentTintColor = nil
            let hasAudio = attachment.audioURL != nil
            playButton.isHidden = !hasAudio
            playButton.title = voiceRecorder.isPlaying ? "■ Stop" : "▶ Play"
            deleteAudioButton.isHidden = !hasAudio

            if attachment.isTranscribing {
                voiceStatusLabel.stringValue = "Transcribing voice note on-device…"
                voiceStatusLabel.textColor = .systemYellow
            } else if let err = attachment.transcriptError, !err.isEmpty {
                voiceStatusLabel.stringValue = err
                voiceStatusLabel.textColor = .systemOrange
            } else if hasAudio {
                voiceStatusLabel.stringValue = String(format: "Recorded %.1fs WAV", attachment.audioDuration)
                voiceStatusLabel.textColor = .secondaryLabelColor
            } else {
                voiceStatusLabel.stringValue = "Click Record Voice to dictate a note."
                voiceStatusLabel.textColor = .secondaryLabelColor
            }
        }

        let cleanTranscript = attachment.transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleanTranscript.isEmpty {
            transcriptBox.stringValue = "Transcript: “\(cleanTranscript)”"
            transcriptBox.isHidden = false
        } else {
            transcriptBox.stringValue = ""
            transcriptBox.isHidden = true
        }
    }
}
