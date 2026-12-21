import AVFoundation
import Foundation
import Speech

/// Records voice memos to 16 kHz mono PCM WAV and transcribes them locally.
///
/// Transcription order:
/// 1. Local `whisper-cli` (from `brew install whisper-cpp`) + cached `ggml-*.bin` model
///    — 100% offline, fast (~1s), and works even when macOS Siri & Dictation are disabled.
/// 2. Apple `SFSpeechRecognizer` (on-device when supported) as fallback.
final class VoiceNoteRecorder: NSObject, AVAudioPlayerDelegate {

    enum RecorderError: LocalizedError {
        case microphoneDenied
        case failedToStart(String)

        var errorDescription: String? {
            switch self {
            case .microphoneDenied:
                return "Microphone permission is required. Enable Nits in System Settings → Privacy & Security → Microphone."
            case .failedToStart(let why):
                return "Could not start recording: \(why)"
            }
        }
    }

    private var recorder: AVAudioRecorder?
    private var player: AVAudioPlayer?
    private var activeRecordingURL: URL?
    private var recordingStartTime: Date?
    private var onPlaybackFinished: (() -> Void)?

    var isRecording: Bool { recorder?.isRecording ?? false }
    var isPlaying: Bool { player?.isPlaying ?? false }

    var elapsedRecordingTime: TimeInterval {
        guard isRecording, let start = recordingStartTime else { return 0 }
        return Date().timeIntervalSince(start)
    }

    // MARK: - Recording

    func startRecording(completion: @escaping (Result<Void, Error>) -> Void) {
        stopPlayback()

        let startBlock: () -> Void = { [weak self] in
            DispatchQueue.main.async {
                guard let self else { return }
                let tmpURL = FileManager.default.temporaryDirectory
                    .appendingPathComponent("nits-memo-\(UUID().uuidString).wav")
                let settings: [String: Any] = [
                    AVFormatIDKey: Int(kAudioFormatLinearPCM),
                    AVSampleRateKey: 16_000.0,
                    AVNumberOfChannelsKey: 1,
                    AVLinearPCMBitDepthKey: 16,
                    AVLinearPCMIsBigEndianKey: false,
                    AVLinearPCMIsFloatKey: false,
                ]
                do {
                    let rec = try AVAudioRecorder(url: tmpURL, settings: settings)
                    rec.prepareToRecord()
                    guard rec.record() else {
                        completion(.failure(RecorderError.failedToStart("AVAudioRecorder failed to start.")))
                        return
                    }
                    self.recorder = rec
                    self.activeRecordingURL = tmpURL
                    self.recordingStartTime = Date()
                    completion(.success(()))
                } catch {
                    completion(.failure(RecorderError.failedToStart(error.localizedDescription)))
                }
            }
        }

        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            startBlock()
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .audio) { granted in
                if granted {
                    startBlock()
                } else {
                    DispatchQueue.main.async {
                        completion(.failure(RecorderError.microphoneDenied))
                    }
                }
            }
        case .denied, .restricted:
            completion(.failure(RecorderError.microphoneDenied))
        @unknown default:
            completion(.failure(RecorderError.microphoneDenied))
        }
    }

    /// Stops recording and returns `(wavURL, durationSeconds)`.
    func stopRecording(discard: Bool = false) -> (URL, TimeInterval)? {
        guard let rec = recorder else { return nil }
        let duration = elapsedRecordingTime
        rec.stop()
        recorder = nil
        recordingStartTime = nil

        let url = activeRecordingURL
        activeRecordingURL = nil

        guard let url else { return nil }
        if discard || duration < 0.15 {
            try? FileManager.default.removeItem(at: url)
            return nil
        }
        return (url, duration)
    }

    // MARK: - Playback

    func togglePlayback(url: URL, onFinish: @escaping () -> Void) -> Bool {
        if isPlaying {
            stopPlayback()
            return false
        }
        do {
            let p = try AVAudioPlayer(contentsOf: url)
            p.delegate = self
            p.prepareToPlay()
            onPlaybackFinished = onFinish
            player = p
            p.play()
            return true
        } catch {
            return false
        }
    }

    func stopPlayback() {
        player?.stop()
        player = nil
        onPlaybackFinished = nil
    }

    func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        let cb = onPlaybackFinished
        self.player = nil
        onPlaybackFinished = nil
        DispatchQueue.main.async { cb?() }
    }

    // MARK: - Transcription (whisper-cli preferred, Apple Speech fallback)

    static func transcribe(url: URL, completion: @escaping (_ text: String, _ error: String?) -> Void) {
        if let cli = findWhisperCLI(), let model = findWhisperModel() {
            transcribeWithWhisperCLI(cliURL: cli, modelURL: model, audioURL: url, completion: completion)
            return
        }
        transcribeWithAppleSpeech(url: url, completion: completion)
    }

    // MARK: - Local whisper-cli

    static func findWhisperCLI() -> URL? {
        let fm = FileManager.default
        if let envBin = ProcessInfo.processInfo.environment["NITS_WHISPER_CLI"],
           !envBin.isEmpty,
           fm.isExecutableFile(atPath: envBin) {
            return URL(fileURLWithPath: envBin)
        }
        let candidates = [
            "/opt/homebrew/bin/whisper-cli",
            "/usr/local/bin/whisper-cli",
            "/opt/homebrew/bin/whisper-cpp",
            "/usr/local/bin/whisper-cpp",
        ]
        for path in candidates where fm.isExecutableFile(atPath: path) {
            return URL(fileURLWithPath: path)
        }
        if let pathEnv = ProcessInfo.processInfo.environment["PATH"] {
            for dir in pathEnv.split(separator: ":") {
                let candidate = URL(fileURLWithPath: String(dir)).appendingPathComponent("whisper-cli")
                if fm.isExecutableFile(atPath: candidate.path) {
                    return candidate
                }
            }
        }
        return nil
    }

    static func findWhisperModel() -> URL? {
        let fm = FileManager.default
        if let envModel = ProcessInfo.processInfo.environment["NITS_WHISPER_MODEL"], !envModel.isEmpty {
            let expanded = (envModel as NSString).expandingTildeInPath
            if fm.fileExists(atPath: expanded) {
                return URL(fileURLWithPath: expanded)
            }
        }

        let home = fm.homeDirectoryForCurrentUser
        let searchDirs: [URL] = [
            home.appendingPathComponent("Library/Application Support/nits/models", isDirectory: true),
            home.appendingPathComponent("Library/Application Support/pywhispercpp/models", isDirectory: true),
            home.appendingPathComponent(".cache/whisper", isDirectory: true),
            home.appendingPathComponent(".cache/whisper.cpp", isDirectory: true),
            URL(fileURLWithPath: "/opt/homebrew/share/whisper-cpp", isDirectory: true),
            URL(fileURLWithPath: "/usr/local/share/whisper-cpp", isDirectory: true),
        ]

        // Prefer fast English models first for snappy short voice notes
        let preferredNames = [
            "ggml-base.en.bin",
            "ggml-small.en.bin",
            "ggml-tiny.en.bin",
            "ggml-base.bin",
            "ggml-small.bin",
            "ggml-tiny.bin",
            "ggml-medium.en.bin",
            "ggml-large-v3-turbo.bin",
        ]

        for name in preferredNames {
            for dir in searchDirs {
                let candidate = dir.appendingPathComponent(name)
                if fm.fileExists(atPath: candidate.path) {
                    return candidate
                }
            }
        }

        // Fall back to any ggml-*.bin model found
        for dir in searchDirs {
            if let files = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) {
                if let match = files.first(where: { $0.lastPathComponent.hasPrefix("ggml-") && $0.pathExtension == "bin" }) {
                    return match
                }
            }
        }
        return nil
    }

    private static func transcribeWithWhisperCLI(
        cliURL: URL,
        modelURL: URL,
        audioURL: URL,
        completion: @escaping (_ text: String, _ error: String?) -> Void
    ) {
        DispatchQueue.global(qos: .userInitiated).async {
            let proc = Process()
            proc.executableURL = cliURL
            let threads = min(8, max(2, ProcessInfo.processInfo.activeProcessorCount))
            proc.arguments = [
                "-ng",
                "-t", "\(threads)",
                "-m", modelURL.path,
                "-f", audioURL.path,
                "--no-timestamps",
                "--no-prints",
            ]

            let outPipe = Pipe()
            let errPipe = Pipe()
            proc.standardOutput = outPipe
            proc.standardError = errPipe

            do {
                try proc.run()
                let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
                _ = errPipe.fileHandleForReading.readDataToEndOfFile()
                proc.waitUntilExit()

                guard proc.terminationStatus == 0 else {
                    DispatchQueue.main.async {
                        completion("", "whisper-cli failed (exit \(proc.terminationStatus)).")
                    }
                    return
                }

                let raw = String(data: outData, encoding: .utf8) ?? ""
                let cleaned = raw
                    .replacingOccurrences(of: "[BLANK_AUDIO]", with: "")
                    .split(whereSeparator: \.isNewline)
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty }
                    .joined(separator: " ")
                    .trimmingCharacters(in: .whitespacesAndNewlines)

                DispatchQueue.main.async {
                    completion(cleaned, nil)
                }
            } catch {
                DispatchQueue.main.async {
                    completion("", "whisper-cli error: \(error.localizedDescription)")
                }
            }
        }
    }

    // MARK: - Apple Speech fallback

    private static func transcribeWithAppleSpeech(
        url: URL,
        completion: @escaping (_ text: String, _ error: String?) -> Void
    ) {
        let runRecognition: () -> Void = {
            let recognizer = SFSpeechRecognizer(locale: Locale.current)
                ?? SFSpeechRecognizer(locale: Locale(identifier: "en-US"))
            guard let recognizer else {
                DispatchQueue.main.async {
                    completion("", "Speech recognizer is unavailable for the current locale.")
                }
                return
            }
            guard recognizer.isAvailable else {
                DispatchQueue.main.async {
                    completion("", "Speech recognizer is unavailable. Enable Dictation in System Settings → Keyboard, or install whisper-cpp (`brew install whisper-cpp`).")
                }
                return
            }

            let request = SFSpeechURLRecognitionRequest(url: url)
            request.shouldReportPartialResults = false
            if recognizer.supportsOnDeviceRecognition {
                request.requiresOnDeviceRecognition = true
            }

            var finished = false
            var task: SFSpeechRecognitionTask?
            task = recognizer.recognitionTask(with: request) { result, error in
                guard !finished else { return }
                if let error {
                    finished = true
                    task?.cancel()
                    task = nil
                    let msg = error.localizedDescription
                    let lower = msg.lowercased()
                    if lower.contains("no speech") {
                        DispatchQueue.main.async { completion("", nil) }
                    } else if lower.contains("siri") || lower.contains("dictation") {
                        DispatchQueue.main.async {
                            completion("", "Siri & Dictation are disabled. Enable Dictation in System Settings → Keyboard, or install whisper-cpp (`brew install whisper-cpp`).")
                        }
                    } else {
                        DispatchQueue.main.async { completion("", msg) }
                    }
                    return
                }
                if let result, result.isFinal {
                    finished = true
                    let transcript = result.bestTranscription.formattedString
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    task = nil
                    DispatchQueue.main.async { completion(transcript, nil) }
                }
            }
        }

        switch SFSpeechRecognizer.authorizationStatus() {
        case .authorized:
            runRecognition()
        case .notDetermined:
            SFSpeechRecognizer.requestAuthorization { status in
                if status == .authorized {
                    runRecognition()
                } else {
                    DispatchQueue.main.async {
                        completion(
                            "",
                            "Speech Recognition permission denied (enable Dictation/Speech Recognition, or install whisper-cpp)."
                        )
                    }
                }
            }
        case .denied, .restricted:
            DispatchQueue.main.async {
                completion(
                    "",
                    "Speech Recognition permission denied (enable Dictation/Speech Recognition, or install whisper-cpp)."
                )
            }
        @unknown default:
            DispatchQueue.main.async {
                completion("", "Speech Recognition authorization unavailable.")
            }
        }
    }
}
