import AppKit
import CoreGraphics
import CoreText
import Foundation
import ImageIO
import ScreenCaptureKit
import UniformTypeIdentifiers

/// Captures a clean Retina PNG screenshot of a display using ScreenCaptureKit
/// (excluding Nits' own overlay windows) and composites numbered red lassos on top.
enum ScreenCapture {

    enum CaptureError: LocalizedError {
        case permissionRequired
        case displayNotFound
        case renderFailed
        case encodingFailed

        var errorDescription: String? {
            switch self {
            case .permissionRequired:
                return "Screen Recording permission is required. Enable Nits in System Settings → Privacy & Security → Screen & System Audio Recording, then relaunch Nits."
            case .displayNotFound:
                return "Could not find the target display to capture."
            case .renderFailed:
                return "Failed to composite annotations onto the captured screenshot."
            case .encodingFailed:
                return "Failed to encode screenshot as PNG."
            }
        }
    }

    /// Captures the specified display (excluding all windows owned by Nits),
    /// draws the numbered lassos for that display, and returns PNG bytes.
    static func captureAnnotatedPNG(
        displayID: CGDirectDisplayID,
        screenSize: CGSize,
        scale: CGFloat,
        numberedRegions: [(number: Int, region: LassoRegion)]
    ) async throws -> Data {
        let shareable: SCShareableContent
        do {
            shareable = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        } catch {
            throw CaptureError.permissionRequired
        }

        guard let display = shareable.displays.first(where: { $0.displayID == displayID })
            ?? shareable.displays.first else {
            throw CaptureError.displayNotFound
        }

        let myPID = ProcessInfo.processInfo.processIdentifier
        let excludedApps = shareable.applications.filter { $0.processID == myPID }
        let filter = SCContentFilter(
            display: display,
            excludingApplications: excludedApps,
            exceptingWindows: []
        )

        let config = SCStreamConfiguration()
        config.width = Int(round(CGFloat(display.width) * scale))
        config.height = Int(round(CGFloat(display.height) * scale))
        config.showsCursor = false
        config.capturesAudio = false

        let rawImage: CGImage
        do {
            rawImage = try await SCScreenshotManager.captureImage(
                contentFilter: filter,
                configuration: config
            )
        } catch {
            throw CaptureError.permissionRequired
        }

        let annotated = try compositeRegions(
            onto: rawImage,
            screenSize: screenSize,
            numberedRegions: numberedRegions
        )
        return try encodePNG(annotated)
    }

    /// Draws the numbered red lassos onto a CGImage.
    /// Exposed internally so `--selftest` can exercise rendering without screen capture permissions.
    static func compositeRegions(
        onto image: CGImage,
        screenSize: CGSize,
        numberedRegions: [(number: Int, region: LassoRegion)]
    ) throws -> CGImage {
        let width = image.width
        let height = image.height
        let colorSpace = image.colorSpace ?? CGColorSpace(name: CGColorSpace.sRGB)!
        guard let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            throw CaptureError.renderFailed
        }

        ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))

        let scaleX = CGFloat(width) / max(1, screenSize.width)
        let scaleY = CGFloat(height) / max(1, screenSize.height)
        let avgScale = (scaleX + scaleY) * 0.5

        ctx.saveGState()
        ctx.setLineCap(.round)
        ctx.setLineJoin(.round)

        for (number, region) in numberedRegions {
            guard !region.points.isEmpty else { continue }

            let path = CGMutablePath()
            for (idx, pt) in region.points.enumerated() {
                let scaled = CGPoint(x: pt.x * scaleX, y: pt.y * scaleY)
                if idx == 0 {
                    path.move(to: scaled)
                } else {
                    path.addLine(to: scaled)
                }
            }

            // Wide translucent red glow
            ctx.addPath(path)
            ctx.setStrokeColor(CGColor(srgbRed: 1.0, green: 0.22, blue: 0.28, alpha: 0.30))
            ctx.setLineWidth(18.0 * avgScale)
            ctx.strokePath()

            // Crisp red lasso stroke
            ctx.addPath(path)
            ctx.setStrokeColor(CGColor(srgbRed: 1.0, green: 0.25, blue: 0.33, alpha: 1.0))
            ctx.setLineWidth(2.6 * avgScale)
            ctx.strokePath()

            // Numbered circular badge
            let anchor = region.badgeAnchorAppKit
            let cx = anchor.x * scaleX
            let cy = anchor.y * scaleY
            let r = 13.0 * avgScale
            let circleRect = CGRect(x: cx - r, y: cy - r, width: r * 2, height: r * 2)

            ctx.setFillColor(CGColor(srgbRed: 1.0, green: 0.25, blue: 0.33, alpha: 1.0))
            ctx.fillEllipse(in: circleRect)
            ctx.setStrokeColor(CGColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 1.0))
            ctx.setLineWidth(2.0 * avgScale)
            ctx.strokeEllipse(in: circleRect)

            drawCenteredNumber(number, at: CGPoint(x: cx, y: cy), fontSize: 13.0 * avgScale, in: ctx)
        }

        ctx.restoreGState()

        guard let out = ctx.makeImage() else {
            throw CaptureError.renderFailed
        }
        return out
    }

    private static func drawCenteredNumber(_ number: Int, at center: CGPoint, fontSize: CGFloat, in ctx: CGContext) {
        let font = CTFontCreateWithName("HelveticaNeue-Bold" as CFString, fontSize, nil)
        let attrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1),
        ]
        let attrStr = NSAttributedString(string: "\(number)", attributes: attrs)
        let line = CTLineCreateWithAttributedString(attrStr)
        let bounds = CTLineGetBoundsWithOptions(line, [.useOpticalBounds])

        ctx.saveGState()
        ctx.textMatrix = .identity
        let x = center.x - bounds.width / 2 - bounds.origin.x
        let y = center.y - bounds.height / 2 - bounds.origin.y
        ctx.textPosition = CGPoint(x: x, y: y)
        CTLineDraw(line, ctx)
        ctx.restoreGState()
    }

    static func encodePNG(_ image: CGImage) throws -> Data {
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else {
            throw CaptureError.encodingFailed
        }
        CGImageDestinationAddImage(dest, image, nil)
        guard CGImageDestinationFinalize(dest) else {
            throw CaptureError.encodingFailed
        }
        return data as Data
    }
}
