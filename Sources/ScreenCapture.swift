import AppKit
import CoreGraphics
import CoreText
import Foundation
import ImageIO
import ScreenCaptureKit
import UniformTypeIdentifiers

/// Captures Retina screenshots of either the target window under a stroke or the
/// full display desktop using ScreenCaptureKit (always excluding Nits' own windows),
/// and renders numbered red lassos / yellow coarse highlights onto CGImages.
enum ScreenCapture {

    enum CaptureError: LocalizedError {
        case permissionRequired
        case displayNotFound
        case captureFailed(String)
        case renderFailed
        case encodingFailed

        var errorDescription: String? {
            switch self {
            case .permissionRequired:
                return "Screen Recording permission is required (or stale after a rebuild). If Nits is already enabled in System Settings, run `tccutil reset ScreenCapture com.robtandy.Nits` in Terminal and relaunch Nits."
            case .displayNotFound:
                return "Could not find the target display to capture."
            case .captureFailed(let detail):
                return "Screen capture failed: \(detail)"
            case .renderFailed:
                return "Failed to composite annotation onto the captured screenshot."
            case .encodingFailed:
                return "Failed to encode screenshot as PNG."
            }
        }
    }

    private static func isPermissionDenied(_ error: Error) -> Bool {
        let ns = error as NSError
        return ns.domain == SCStreamErrorDomain && ns.code == SCStreamError.Code.userDeclined.rawValue
    }

    struct MarkCaptureOutput {
        let rawImage: CGImage
        let localPoints: [CGPoint]
        let captureSizePoints: CGSize
        let actualScope: CaptureScope
        let appName: String?
        let bundleIdentifier: String?
        let windowTitle: String?
    }

    /// Captures a clean Retina screenshot for one lasso or highlight stroke.
    /// When `scope == .window`, finds the top-most normal app window under the stroke
    /// (including Nits' own main window if lassoed!) while excluding only the transient
    /// drawing overlay windows in `excludedWindowIDs`.
    static func captureMark(
        scope: CaptureScope,
        screen: NSScreen,
        strokePointsAppKit: [CGPoint],
        kind: AnnotationKind,
        excludedWindowIDs: Set<CGWindowID> = []
    ) async throws -> MarkCaptureOutput {
        let shareable: SCShareableContent
        do {
            shareable = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        } catch {
            if isPermissionDenied(error) {
                throw CaptureError.permissionRequired
            }
            throw CaptureError.captureFailed(error.localizedDescription)
        }

        let displayID = screen.displayID
        guard let display = shareable.displays.first(where: { $0.displayID == displayID })
            ?? shareable.displays.first else {
            throw CaptureError.displayNotFound
        }

        let primaryHeight = NSScreen.screens.first?.frame.height ?? screen.frame.height
        let scale = screen.backingScaleFactor

        // Convert stroke points from display-local AppKit (bottom-left origin) -> global CG (top-left origin)
        let cgPoints: [CGPoint] = strokePointsAppKit.map { pt in
            let globalAppX = screen.frame.minX + pt.x
            let globalAppY = screen.frame.minY + pt.y
            return CGPoint(x: globalAppX, y: primaryHeight - globalAppY)
        }

        let strokeBoundsCG: CGRect
        if let first = cgPoints.first {
            var minX = first.x, maxX = first.x
            var minY = first.y, maxY = first.y
            for p in cgPoints {
                minX = min(minX, p.x); maxX = max(maxX, p.x)
                minY = min(minY, p.y); maxY = max(maxY, p.y)
            }
            strokeBoundsCG = CGRect(x: minX, y: minY, width: max(1, maxX - minX), height: max(1, maxY - minY))
        } else {
            strokeBoundsCG = CGRect(x: display.frame.midX, y: display.frame.midY, width: 1, height: 1)
        }

        var captureFrameCG = display.frame
        var actualScope: CaptureScope = .desktop
        var appName: String?
        var bundleIdentifier: String?
        var windowTitle: String?

        if scope == .window,
           let targetWin = findTopWindow(under: strokeBoundsCG, in: shareable.windows, excludingWindowIDs: excludedWindowIDs) {
            let clamped = targetWin.frame.intersection(display.frame)
            if !clamped.isNull && clamped.width >= 40 && clamped.height >= 40 {
                captureFrameCG = clamped
                actualScope = .window
                appName = targetWin.owningApplication?.applicationName
                bundleIdentifier = targetWin.owningApplication?.bundleIdentifier
                windowTitle = targetWin.title
            }
        } else if let topWin = findTopWindow(under: strokeBoundsCG, in: shareable.windows, excludingWindowIDs: excludedWindowIDs) {
            // Even in Desktop mode, record which app/window was underneath for agent context
            appName = topWin.owningApplication?.applicationName
            bundleIdentifier = topWin.owningApplication?.bundleIdentifier
            windowTitle = topWin.title
        }

        // Display-local top-left sourceRect for ScreenCaptureKit (clamped & integral)
        let rawSourceRect = CGRect(
            x: captureFrameCG.minX - display.frame.minX,
            y: captureFrameCG.minY - display.frame.minY,
            width: captureFrameCG.width,
            height: captureFrameCG.height
        ).integral
        let displayBounds = CGRect(origin: .zero, size: display.frame.size)
        let sourceRect = rawSourceRect.intersection(displayBounds)
        guard !sourceRect.isNull && sourceRect.width >= 1 && sourceRect.height >= 1 else {
            throw CaptureError.captureFailed("Target capture rect is empty.")
        }

        let excludedSCWindows = shareable.windows.filter { excludedWindowIDs.contains($0.windowID) }
        let filter = SCContentFilter(
            display: display,
            excludingWindows: excludedSCWindows
        )

        let config = SCStreamConfiguration()
        config.sourceRect = sourceRect
        config.width = max(2, Int(round(sourceRect.width * scale)))
        config.height = max(2, Int(round(sourceRect.height * scale)))
        config.showsCursor = false
        config.capturesAudio = false

        let rawImage: CGImage
        do {
            rawImage = try await SCScreenshotManager.captureImage(
                contentFilter: filter,
                configuration: config
            )
        } catch {
            if isPermissionDenied(error) {
                throw CaptureError.permissionRequired
            }
            throw CaptureError.captureFailed(error.localizedDescription)
        }

        // Map global CG stroke points into capture-local bottom-left-origin points (matches CGContext)
        let clampedOriginCG = CGPoint(x: display.frame.minX + sourceRect.minX, y: display.frame.minY + sourceRect.minY)
        let localPoints: [CGPoint] = cgPoints.map { p in
            let lx = p.x - clampedOriginCG.x
            let lyTop = p.y - clampedOriginCG.y
            return CGPoint(x: lx, y: sourceRect.height - lyTop)
        }

        return MarkCaptureOutput(
            rawImage: rawImage,
            localPoints: localPoints,
            captureSizePoints: sourceRect.size,
            actualScope: actualScope,
            appName: appName,
            bundleIdentifier: bundleIdentifier,
            windowTitle: windowTitle
        )
    }

    /// Uses CGWindowListCopyWindowInfo (strict front-to-back z-order) to find the top-most
    /// visible application window underneath `strokeBoundsCG` (including floating Nits window
    /// if the user draws a nit on Nits itself, while skipping transient drawing overlays).
    private static func findTopWindow(
        under strokeBoundsCG: CGRect,
        in scWindows: [SCWindow],
        excludingWindowIDs: Set<CGWindowID>
    ) -> SCWindow? {
        // Normal windows have layer 0; floating utility/main windows (like Nits while active) have layer 3
        let allowedLayers: Set<Int> = [0, 3]
        let scByID: [CGWindowID: SCWindow] = Dictionary(
            uniqueKeysWithValues: scWindows
                .filter { $0.isOnScreen && allowedLayers.contains($0.windowLayer) && !excludingWindowIDs.contains($0.windowID) }
                .map { ($0.windowID, $0) }
        )

        let center = CGPoint(x: strokeBoundsCG.midX, y: strokeBoundsCG.midY)

        if let infoList = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] {
            // First pass: front-most window containing the stroke center
            for info in infoList {
                guard let layer = info[kCGWindowLayer as String] as? Int, allowedLayers.contains(layer),
                      let num = info[kCGWindowNumber as String] as? CGWindowID,
                      !excludingWindowIDs.contains(num),
                      let scWin = scByID[num] else {
                    continue
                }
                if scWin.frame.width >= 50 && scWin.frame.height >= 50 && scWin.frame.contains(center) {
                    return scWin
                }
            }
            // Second pass: front-most window intersecting the stroke bounds
            for info in infoList {
                guard let layer = info[kCGWindowLayer as String] as? Int, allowedLayers.contains(layer),
                      let num = info[kCGWindowNumber as String] as? CGWindowID,
                      !excludingWindowIDs.contains(num),
                      let scWin = scByID[num] else {
                    continue
                }
                if scWin.frame.width >= 50 && scWin.frame.height >= 50 && scWin.frame.intersects(strokeBoundsCG) {
                    return scWin
                }
            }
        }

        return scWindows.first {
            $0.isOnScreen && allowedLayers.contains($0.windowLayer)
                && !excludingWindowIDs.contains($0.windowID)
                && $0.frame.width >= 50 && $0.frame.height >= 50
                && $0.frame.intersects(strokeBoundsCG)
        }
    }

    /// Composites a single mark's red lasso or yellow coarse highlighter + numbered badge onto its raw CGImage.
    static func renderAnnotatedImage(for mark: CapturedMark, number: Int) throws -> CGImage {
        let image = mark.rawImage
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

        let scaleX = CGFloat(width) / max(1, mark.captureSizePoints.width)
        let scaleY = CGFloat(height) / max(1, mark.captureSizePoints.height)
        let avgScale = (scaleX + scaleY) * 0.5

        if !mark.localPoints.isEmpty {
            ctx.saveGState()
            ctx.setLineCap(.round)
            ctx.setLineJoin(.round)

            let path = CGMutablePath()
            for (idx, pt) in mark.localPoints.enumerated() {
                let scaled = CGPoint(x: pt.x * scaleX, y: pt.y * scaleY)
                if idx == 0 {
                    path.move(to: scaled)
                } else {
                    path.addLine(to: scaled)
                }
            }

            switch mark.kind {
            case .lasso:
                ctx.addPath(path)
                ctx.setStrokeColor(CGColor(srgbRed: 1.0, green: 0.22, blue: 0.28, alpha: 0.30))
                ctx.setLineWidth(18.0 * avgScale)
                ctx.strokePath()

                ctx.addPath(path)
                ctx.setStrokeColor(CGColor(srgbRed: 1.0, green: 0.25, blue: 0.33, alpha: 1.0))
                ctx.setLineWidth(2.6 * avgScale)
                ctx.strokePath()

            case .highlight:
                ctx.addPath(path)
                ctx.setStrokeColor(CGColor(srgbRed: 1.0, green: 0.88, blue: 0.14, alpha: 0.48))
                ctx.setLineWidth(28.0 * avgScale)
                ctx.strokePath()
            }

            // Numbered badge
            let anchor = mark.badgeAnchorBottomLeft
            let cx = anchor.x * scaleX
            let cy = anchor.y * scaleY
            let r = 13.0 * avgScale
            let circleRect = CGRect(x: cx - r, y: cy - r, width: r * 2, height: r * 2)

            let badgeFill: CGColor
            let textColor: CGColor
            switch mark.kind {
            case .lasso:
                badgeFill = CGColor(srgbRed: 1.0, green: 0.25, blue: 0.33, alpha: 1.0)
                textColor = CGColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 1.0)
            case .highlight:
                badgeFill = CGColor(srgbRed: 0.96, green: 0.68, blue: 0.05, alpha: 1.0)
                textColor = CGColor(srgbRed: 0.09, green: 0.09, blue: 0.11, alpha: 1.0)
            }

            ctx.setFillColor(badgeFill)
            ctx.fillEllipse(in: circleRect)
            ctx.setStrokeColor(CGColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 1.0))
            ctx.setLineWidth(2.0 * avgScale)
            ctx.strokeEllipse(in: circleRect)

            drawCenteredNumber(number, at: CGPoint(x: cx, y: cy), fontSize: 13.0 * avgScale, color: textColor, in: ctx)
            ctx.restoreGState()
        }

        guard let out = ctx.makeImage() else {
            throw CaptureError.renderFailed
        }
        return out
    }

    private static func drawCenteredNumber(
        _ number: Int,
        at center: CGPoint,
        fontSize: CGFloat,
        color: CGColor,
        in ctx: CGContext
    ) {
        let font = CTFontCreateWithName("HelveticaNeue-Bold" as CFString, fontSize, nil)
        let attrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: color,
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
