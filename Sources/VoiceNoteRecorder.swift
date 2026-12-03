import AVFoundation
import Foundation
import Speech

/// Records voice memos to 16 kHz mono PCM WAV and transcribes them via macOS
/// Apple Speech (`SFSpeechRecognizer`, preferring on-device recognition).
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

    // MARK: - On-device Apple Speech Transcription

    static func transcribe(url: URL, completion: @escaping (_ text: String, _ error: String?) -> Void) {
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
                    completion("", "Speech recognizer is currently unavailable.")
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
                    // Common benign "no speech detected" code -> empty transcript without scary error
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
                        completion(
                            "",
                            "Speech Recognition permission denied (enable Nits in Privacy & Security → Speech Recognition)."
                        )
                    }
                }
            }
        case .denied, .restricted:
            DispatchQueue.main.async {
                completion(
                    "",
                    "Speech Recognition permission denied (enable Nits in Privacy & Security → Speech Recognition)."
                )
            }
        @unknown default:
            DispatchQueue.main.async {
                completion("", "Speech Recognition authorization unavailable.")
            }
        }
    }
}
