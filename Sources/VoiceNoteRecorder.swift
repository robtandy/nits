import AVFoundation
import Foundation
import Speech

/// Records voice memos to 16 kHz mono PCM WAV and transcribes them locally.
///
/// Transcription order:
/// 1. Bundled `whisper-cli` inside `Nits.app/Contents/Resources/whisper/` (or system
///    `whisper-cli` on PATH) + local `ggml-base.en.bin` model (auto-downloaded once on
///    first use into `~/Library/Application Support/nits/models/` if not already cached).
/// 2. Apple `SFSpeechRecognizer` as fallback if no `whisper-cli` is available.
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

    struct WhisperBinary {
        let cliURL: URL
        let backendDir: URL?
    }

    private static let defaultModelFilename = "ggml-base.en.bin"
    private static let defaultModelDownloadURL = URL(
        string: "https://huggingface.co/ggerganov/whisper.cpp/resolve/main/ggml-base.en.bin"
    )!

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

    // MARK: - Transcription (Bundled/Local whisper-cli preferred, Apple Speech fallback)

    static func transcribe(
        url: URL,
        onStatus: ((String) -> Void)? = nil,
        completion: @escaping (_ text: String, _ error: String?) -> Void
    ) {
        if let binary = findWhisperBinary() {
            if let model = findWhisperModel() {
                onStatus?("Transcribing…")
                transcribeWithWhisperCLI(binary: binary, modelURL: model, audioURL: url, completion: completion)
                return
            }
            // No local model cached yet — download open-source ggml-base.en.bin once
            downloadDefaultModel(onStatus: onStatus) { result in
                switch result {
                case .success(let modelURL):
                    onStatus?("Transcribing…")
                    transcribeWithWhisperCLI(binary: binary, modelURL: modelURL, audioURL: url, completion: completion)
                case .failure(let err):
                    DispatchQueue.main.async {
                        completion("", "Could not download Whisper model: \(err.localizedDescription)")
                    }
                }
            }
            return
        }

        onStatus?("Transcribing…")
        transcribeWithAppleSpeech(url: url, completion: completion)
    }

    // MARK: - Bundled / System whisper-cli Discovery

    static func findWhisperBinary() -> WhisperBinary? {
        let fm = FileManager.default

        // 1. Embedded self-contained binary inside Nits.app/Contents/Resources/whisper/
        if let resURL = Bundle.main.resourceURL {
            let bundledCLI = resURL.appendingPathComponent("whisper/bin/whisper-cli")
            if fm.isExecutableFile(atPath: bundledCLI.path) {
                let backends = resURL.appendingPathComponent("whisper/backends", isDirectory: true)
                let backendDir = fm.fileExists(atPath: backends.path) ? backends : nil
                return WhisperBinary(cliURL: bundledCLI, backendDir: backendDir)
            }
        }

        // 2. Explicit env override
        if let envBin = ProcessInfo.processInfo.environment["NITS_WHISPER_CLI"],
           !envBin.isEmpty,
           fm.isExecutableFile(atPath: envBin) {
            return WhisperBinary(cliURL: URL(fileURLWithPath: envBin), backendDir: nil)
        }

        // 3. System / Homebrew install
        let candidates = [
            "/opt/homebrew/bin/whisper-cli",
            "/usr/local/bin/whisper-cli",
            "/opt/homebrew/bin/whisper-cpp",
            "/usr/local/bin/whisper-cpp",
        ]
        for path in candidates where fm.isExecutableFile(atPath: path) {
            return WhisperBinary(cliURL: URL(fileURLWithPath: path), backendDir: nil)
        }
        if let pathEnv = ProcessInfo.processInfo.environment["PATH"] {
            for dir in pathEnv.split(separator: ":") {
                let candidate = URL(fileURLWithPath: String(dir)).appendingPathComponent("whisper-cli")
                if fm.isExecutableFile(atPath: candidate.path) {
                    return WhisperBinary(cliURL: candidate, backendDir: nil)
                }
            }
        }
        return nil
    }

    static func modelsCacheDirectory() -> URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/nits/models", isDirectory: true)
    }

    static func findWhisperModel() -> URL? {
        let fm = FileManager.default
        if let envModel = ProcessInfo.processInfo.environment["NITS_WHISPER_MODEL"], !envModel.isEmpty {
            let expanded = (envModel as NSString).expandingTildeInPath
            if fm.fileExists(atPath: expanded) {
                return URL(fileURLWithPath: expanded)
            }
        }

        var searchDirs: [URL] = []
        if let resURL = Bundle.main.resourceURL {
            searchDirs.append(resURL.appendingPathComponent("whisper/models", isDirectory: true))
        }
        let home = fm.homeDirectoryForCurrentUser
        searchDirs.append(contentsOf: [
            modelsCacheDirectory(),
            home.appendingPathComponent("Library/Application Support/pywhispercpp/models", isDirectory: true),
            home.appendingPathComponent(".cache/whisper", isDirectory: true),
            home.appendingPathComponent(".cache/whisper.cpp", isDirectory: true),
            URL(fileURLWithPath: "/opt/homebrew/share/whisper-cpp", isDirectory: true),
            URL(fileURLWithPath: "/usr/local/share/whisper-cpp", isDirectory: true),
        ])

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

        for dir in searchDirs {
            if let files = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) {
                if let match = files.first(where: { $0.lastPathComponent.hasPrefix("ggml-") && $0.pathExtension == "bin" }) {
                    return match
                }
            }
        }
        return nil
    }

    private static func downloadDefaultModel(
        onStatus: ((String) -> Void)?,
        completion: @escaping (Result<URL, Error>) -> Void
    ) {
        let dir = modelsCacheDirectory()
        let dest = dir.appendingPathComponent(defaultModelFilename)
        let part = dir.appendingPathComponent("\(defaultModelFilename).part")

        DispatchQueue.main.async {
            onStatus?("Downloading Whisper model (~148 MB, one-time)…")
        }

        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        } catch {
            completion(.failure(error))
            return
        }

        let task = URLSession.shared.downloadTask(with: defaultModelDownloadURL) { tmpURL, response, error in
            if let error {
                completion(.failure(error))
                return
            }
            if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                let err = NSError(
                    domain: "NitsWhisperDownload",
                    code: http.statusCode,
                    userInfo: [NSLocalizedDescriptionKey: "HTTP \(http.statusCode) downloading Whisper model."]
                )
                completion(.failure(err))
                return
            }
            guard let tmpURL else {
                let err = NSError(
                    domain: "NitsWhisperDownload",
                    code: -1,
                    userInfo: [NSLocalizedDescriptionKey: "Download finished without a file."]
                )
                completion(.failure(err))
                return
            }
            do {
                let fm = FileManager.default
                try? fm.removeItem(at: part)
                try fm.moveItem(at: tmpURL, to: part)
                try? fm.removeItem(at: dest)
                try fm.moveItem(at: part, to: dest)
                completion(.success(dest))
            } catch {
                completion(.failure(error))
            }
        }
        task.resume()
    }

    private static func transcribeWithWhisperCLI(
        binary: WhisperBinary,
        modelURL: URL,
        audioURL: URL,
        completion: @escaping (_ text: String, _ error: String?) -> Void
    ) {
        DispatchQueue.global(qos: .userInitiated).async {
            let proc = Process()
            proc.executableURL = binary.cliURL
            let threads = min(8, max(2, ProcessInfo.processInfo.activeProcessorCount))
            proc.arguments = [
                "-ng",
                "-t", "\(threads)",
                "-m", modelURL.path,
                "-f", audioURL.path,
                "--no-timestamps",
                "--no-prints",
            ]

            if let backendDir = binary.backendDir {
                var env = ProcessInfo.processInfo.environment
                env["GGML_BACKEND_PATH"] = backendDir.path
                proc.environment = env
            }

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
            guard let recognizer, recognizer.isAvailable else {
                DispatchQueue.main.async {
                    completion("", "Speech recognition unavailable.")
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
                    if msg.lowercased().contains("no speech") {
                        DispatchQueue.main.async { completion("", nil) }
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
                        completion("", "Speech Recognition permission denied.")
                    }
                }
            }
        case .denied, .restricted:
            DispatchQueue.main.async {
                completion("", "Speech Recognition permission denied.")
            }
        @unknown default:
            DispatchQueue.main.async {
                completion("", "Speech Recognition unavailable.")
            }
        }
    }
}
