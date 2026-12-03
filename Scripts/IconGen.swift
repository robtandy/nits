// Renders the Nits app icon (1024x1024 PNG) with CoreGraphics.
// Usage: swift IconGen.swift <output.png>
import Foundation
import CoreGraphics
import ImageIO

let args = CommandLine.arguments
guard args.count == 2 else {
    FileHandle.standardError.write("usage: swift IconGen.swift <out.png>\n".data(using: .utf8)!)
    exit(1)
}
let outURL = URL(fileURLWithPath: args[1])

let size = 1024
let sRGB = CGColorSpace(name: CGColorSpace.sRGB)!
guard let ctx = CGContext(
    data: nil,
    width: size,
    height: size,
    bitsPerComponent: 8,
    bytesPerRow: 0,
    space: sRGB,
    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
) else {
    exit(1)
}

let s = CGFloat(size)

// Rounded-square dark background with subtle gradient
let radius = s * 0.2245
let bgPath = CGPath(roundedRect: CGRect(x: 0, y: 0, width: s, height: s),
                    cornerWidth: radius, cornerHeight: radius, transform: nil)
ctx.saveGState()
ctx.addPath(bgPath)
ctx.clip()

let gradientColors = [
    CGColor(srgbRed: 0.16, green: 0.17, blue: 0.22, alpha: 1),
    CGColor(srgbRed: 0.08, green: 0.09, blue: 0.12, alpha: 1),
] as CFArray
let gradient = CGGradient(colorsSpace: sRGB, colors: gradientColors, locations: [0, 1])!
ctx.drawLinearGradient(gradient,
                       start: CGPoint(x: 0, y: s),
                       end: CGPoint(x: 0, y: 0),
                       options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])

// Subtle UI wireframe lines representing a screen/page
ctx.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.08))
let card = CGPath(roundedRect: CGRect(x: s * 0.16, y: s * 0.20, width: s * 0.68, height: s * 0.60),
                  cornerWidth: s * 0.04, cornerHeight: s * 0.04, transform: nil)
ctx.addPath(card)
ctx.fillPath()

ctx.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.14))
ctx.fill(CGRect(x: s * 0.23, y: s * 0.65, width: s * 0.36, height: s * 0.045))
ctx.fill(CGRect(x: s * 0.23, y: s * 0.56, width: s * 0.52, height: s * 0.032))
ctx.fill(CGRect(x: s * 0.23, y: s * 0.49, width: s * 0.44, height: s * 0.032))
ctx.fill(CGRect(x: s * 0.23, y: s * 0.33, width: s * 0.26, height: s * 0.085))

// Freehand red lasso loop around the bottom-left button area
let lasso = CGMutablePath()
lasso.move(to: CGPoint(x: s * 0.20, y: s * 0.44))
lasso.addCurve(to: CGPoint(x: s * 0.58, y: s * 0.46),
               control1: CGPoint(x: s * 0.28, y: s * 0.53),
               control2: CGPoint(x: s * 0.49, y: s * 0.52))
lasso.addCurve(to: CGPoint(x: s * 0.53, y: s * 0.26),
               control1: CGPoint(x: s * 0.66, y: s * 0.40),
               control2: CGPoint(x: s * 0.64, y: s * 0.29))
lasso.addCurve(to: CGPoint(x: s * 0.18, y: s * 0.35),
               control1: CGPoint(x: s * 0.38, y: s * 0.22),
               control2: CGPoint(x: s * 0.16, y: s * 0.26))
lasso.addCurve(to: CGPoint(x: s * 0.24, y: s * 0.46),
               control1: CGPoint(x: s * 0.19, y: s * 0.41),
               control2: CGPoint(x: s * 0.21, y: s * 0.44))

ctx.setLineCap(.round)
ctx.setLineJoin(.round)

// Outer red glow
ctx.addPath(lasso)
ctx.setStrokeColor(CGColor(srgbRed: 1.0, green: 0.25, blue: 0.33, alpha: 0.34))
ctx.setLineWidth(s * 0.085)
ctx.strokePath()

// Crisp red lasso line
ctx.addPath(lasso)
ctx.setStrokeColor(CGColor(srgbRed: 1.0, green: 0.25, blue: 0.33, alpha: 1.0))
ctx.setLineWidth(s * 0.022)
ctx.strokePath()

// Numbered badge circle at top-right of lasso
let badgeCenter = CGPoint(x: s * 0.62, y: s * 0.63)
let badgeR = s * 0.135
ctx.setFillColor(CGColor(srgbRed: 1.0, green: 0.25, blue: 0.33, alpha: 1.0))
ctx.fillEllipse(in: CGRect(x: badgeCenter.x - badgeR, y: badgeCenter.y - badgeR,
                           width: badgeR * 2, height: badgeR * 2))
ctx.setStrokeColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.96))
ctx.setLineWidth(s * 0.022)
ctx.strokeEllipse(in: CGRect(x: badgeCenter.x - badgeR, y: badgeCenter.y - badgeR,
                             width: badgeR * 2, height: badgeR * 2))

// Crisp "1" glyph drawn geometrically inside the badge
ctx.setStrokeColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1))
ctx.setLineWidth(s * 0.036)
ctx.setLineCap(.round)
ctx.setLineJoin(.round)
ctx.beginPath()
ctx.move(to: CGPoint(x: badgeCenter.x - s * 0.036, y: badgeCenter.y + s * 0.038))
ctx.addLine(to: CGPoint(x: badgeCenter.x + s * 0.004, y: badgeCenter.y + s * 0.068))
ctx.addLine(to: CGPoint(x: badgeCenter.x + s * 0.004, y: badgeCenter.y - s * 0.065))
ctx.strokePath()

ctx.restoreGState()

let image = ctx.makeImage()!
guard let dest = CGImageDestinationCreateWithURL(outURL as CFURL, "public.png" as CFString, 1, nil) else {
    exit(1)
}
CGImageDestinationAddImage(dest, image, nil)
CGImageDestinationFinalize(dest)
print("wrote \(outURL.path)")
