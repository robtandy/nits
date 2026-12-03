import AppKit
import CoreGraphics
import Foundation

extension NSScreen {
    var displayID: CGDirectDisplayID {
        (deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
            ?? CGMainDisplayID()
    }
}

/// Optional voice recording + transcript attached to a region or overall issue.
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

/// A freehand lasso drawn on a specific display.
/// Points are stored in display-local AppKit coordinates (bottom-left origin, points).
final class LassoRegion {
    let id: String
    let displayID: CGDirectDisplayID
    let screenSize: CGSize
    let scale: CGFloat
    var points: [CGPoint]
    let note = NoteAttachment()

    init(id: String, displayID: CGDirectDisplayID, screenSize: CGSize, scale: CGFloat, points: [CGPoint]) {
        self.id = id
        self.displayID = displayID
        self.screenSize = screenSize
        self.scale = scale
        self.points = points
    }

    /// Bounding box in AppKit display-local coordinates (bottom-left origin).
    var appKitBounds: CGRect {
        guard let first = points.first else { return .zero }
        var minX = first.x, maxX = first.x
        var minY = first.y, maxY = first.y
        for p in points {
            minX = min(minX, p.x); maxX = max(maxX, p.x)
            minY = min(minY, p.y); maxY = max(maxY, p.y)
        }
        return CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
    }

    /// Bounding box in top-left-origin display coordinates (matches PNG pixel geometry).
    var topLeftBounds: CGRect {
        let b = appKitBounds
        return CGRect(
            x: b.minX,
            y: screenSize.height - b.maxY,
            width: b.width,
            height: b.height
        )
    }

    /// Anchor point for the numbered circular badge (near the top-most point in AppKit coords).
    var badgeAnchorAppKit: CGPoint {
        guard var best = points.first else { return .zero }
        for p in points {
            if p.y > best.y || (p.y == best.y && p.x < best.x) {
                best = p
            }
        }
        return CGPoint(
            x: min(max(best.x, 18), max(18, screenSize.width - 18)),
            y: min(max(best.y, 18), max(18, screenSize.height - 18))
        )
    }

    /// Distance from an AppKit point to the closest segment of this lasso stroke.
    func hitDistance(to point: CGPoint) -> CGFloat {
        guard points.count >= 2 else {
            return points.first.map { hypot($0.x - point.x, $0.y - point.y) } ?? .greatestFiniteMagnitude
        }
        var best = CGFloat.greatestFiniteMagnitude
        for i in 0..<(points.count - 1) {
            let d = Self.pointToSegmentDistance(point, points[i], points[i + 1])
            if d < best { best = d }
        }
        return best
    }

    private static func pointToSegmentDistance(_ p: CGPoint, _ a: CGPoint, _ b: CGPoint) -> CGFloat {
        let dx = b.x - a.x
        let dy = b.y - a.y
        let lenSq = dx * dx + dy * dy
        if lenSq < 0.0001 {
            return hypot(p.x - a.x, p.y - a.y)
        }
        let t = max(0, min(1, ((p.x - a.x) * dx + (p.y - a.y) * dy) / lenSq))
        let projX = a.x + t * dx
        let projY = a.y + t * dy
        return hypot(p.x - projX, p.y - projY)
    }
}

/// Metadata about the app that was frontmost right before annotation started.
struct FrontmostAppInfo: Codable {
    let name: String
    let bundleIdentifier: String?
}

/// Summary of a saved issue loaded from disk for display in the main window.
struct SavedIssueSummary {
    let id: String
    let directoryURL: URL
    let markdownURL: URL
    let createdAt: String
    let regionCount: Int
    let preview: String
}
