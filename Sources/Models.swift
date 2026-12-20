import AppKit
import CoreGraphics
import Foundation

extension NSScreen {
    var displayID: CGDirectDisplayID {
        (deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
            ?? CGMainDisplayID()
    }
}

/// Visual annotation tool used to create a mark inside a nit.
enum AnnotationKind: String, Codable {
    case lasso
    case highlight

    var displayName: String {
        switch self {
        case .lasso: return "Lasso"
        case .highlight: return "Highlight"
        }
    }
}

/// Whether each lasso/highlight captures its target window or the full display desktop.
enum CaptureScope: String, Codable {
    case window
    case desktop

    var displayName: String {
        switch self {
        case .window: return "Window"
        case .desktop: return "Desktop"
        }
    }
}

/// Configurable quick-preset messages persisted in UserDefaults.
enum PresetMessages {
    private static let defaultsKey = "quickPresetMessages"

    static let builtInDefaults: [String] = [
        "Delete this.",
        "Fix typo",
        "Rewrite / tighten",
        "Fix layout",
        "Make clearer",
    ]

    static func load() -> [String] {
        guard let stored = UserDefaults.standard.stringArray(forKey: defaultsKey) else {
            return builtInDefaults
        }
        let cleaned = stored
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        return cleaned.isEmpty ? builtInDefaults : cleaned
    }

    static func save(_ presets: [String]) {
        let cleaned = presets
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        UserDefaults.standard.set(cleaned.isEmpty ? builtInDefaults : cleaned, forKey: defaultsKey)
    }

    static func parseCSV(_ raw: String) -> [String] {
        raw.split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }
}

/// Optional voice recording + transcript + typed note attached to a mark or overall nit.
final class NoteAttachment {
    var textNote: String = ""
    var audioURL: URL?
    var audioDuration: TimeInterval = 0
    var transcript: String = ""
    var transcriptError: String?
    var isTranscribing: Bool = false

    var hasAnyContent: Bool {
        audioURL != nil || !textNote.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || !transcript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var shortLabel: String? {
        let t = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        if !t.isEmpty { return t }
        let n = textNote.trimmingCharacters(in: .whitespacesAndNewlines)
        if !n.isEmpty { return n }
        if audioURL != nil { return "Voice note" }
        return nil
    }

    func clearAudio() {
        if let url = audioURL {
            try? FileManager.default.removeItem(at: url)
        }
        audioURL = nil
        audioDuration = 0
        transcript = ""
        transcriptError = nil
        isTranscribing = false
    }
}

/// A single captured lasso or highlight belonging to the current nit,
/// holding its own captured screenshot (`rawImage`) and capture-local stroke points.
final class CapturedMark {
    let id: String
    let kind: AnnotationKind
    let scope: CaptureScope
    let displayID: CGDirectDisplayID
    let appName: String?
    let bundleIdentifier: String?
    let windowTitle: String?
    let captureSizePoints: CGSize
    let scale: CGFloat
    let rawImage: CGImage
    /// Stroke points in capture-local bottom-left-origin points (matches CGContext space).
    let localPoints: [CGPoint]
    let capturedAt: Date
    let note = NoteAttachment()

    init(
        id: String,
        kind: AnnotationKind,
        scope: CaptureScope,
        displayID: CGDirectDisplayID,
        appName: String?,
        bundleIdentifier: String?,
        windowTitle: String?,
        captureSizePoints: CGSize,
        scale: CGFloat,
        rawImage: CGImage,
        localPoints: [CGPoint],
        capturedAt: Date = Date()
    ) {
        self.id = id
        self.kind = kind
        self.scope = scope
        self.displayID = displayID
        self.appName = appName
        self.bundleIdentifier = bundleIdentifier
        self.windowTitle = windowTitle
        self.captureSizePoints = captureSizePoints
        self.scale = scale
        self.rawImage = rawImage
        self.localPoints = localPoints
        self.capturedAt = capturedAt
    }

    /// Bounding box in capture-local top-left-origin points (matches PNG pixel geometry).
    var topLeftBounds: CGRect {
        guard let first = localPoints.first else { return .zero }
        var minX = first.x, maxX = first.x
        var minY = first.y, maxY = first.y
        for p in localPoints {
            minX = min(minX, p.x); maxX = max(maxX, p.x)
            minY = min(minY, p.y); maxY = max(maxY, p.y)
        }
        let pad: CGFloat = kind == .highlight ? 14 : 0
        let x0 = max(0, minX - pad)
        let x1 = min(captureSizePoints.width, maxX + pad)
        let yBottom0 = max(0, minY - pad)
        let yBottom1 = min(captureSizePoints.height, maxY + pad)
        return CGRect(
            x: x0,
            y: max(0, captureSizePoints.height - yBottom1),
            width: max(0, x1 - x0),
            height: max(0, yBottom1 - yBottom0)
        )
    }

    /// Anchor point for the numbered circular badge in capture-local bottom-left-origin points.
    var badgeAnchorBottomLeft: CGPoint {
        guard var best = localPoints.first else {
            return CGPoint(x: 24, y: max(24, captureSizePoints.height - 24))
        }
        switch kind {
        case .lasso:
            for p in localPoints {
                if p.y > best.y || (p.y == best.y && p.x < best.x) {
                    best = p
                }
            }
        case .highlight:
            for p in localPoints {
                if p.x < best.x || (p.x == best.x && p.y > best.y) {
                    best = p
                }
            }
            best = CGPoint(x: best.x - 6, y: best.y + 18)
        }
        return CGPoint(
            x: min(max(best.x, 18), max(18, captureSizePoints.width - 18)),
            y: min(max(best.y, 18), max(18, captureSizePoints.height - 18))
        )
    }

    var contextSummary: String {
        var parts: [String] = []
        parts.append(scope.displayName)
        if let appName, !appName.isEmpty {
            parts.append(appName)
        }
        if let windowTitle, !windowTitle.isEmpty {
            let trimmed = windowTitle.count > 36 ? String(windowTitle.prefix(35)) + "…" : windowTitle
            parts.append("“\(trimmed)”")
        }
        parts.append("\(Int(round(captureSizePoints.width)))×\(Int(round(captureSizePoints.height)))")
        return parts.joined(separator: " · ")
    }
}

/// Summary of a saved nit loaded from disk for display in the main window.
struct SavedNitSummary {
    let id: String
    let directoryURL: URL
    let markdownURL: URL
    let createdAt: String
    let lassoCount: Int
    let highlightCount: Int
    let preview: String
}
