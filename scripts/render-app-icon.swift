#!/usr/bin/env swift
// Renders every size of the app icon, and the website's copies of it, from
// design/AppIcon.png. Usage, from the repo root: swift scripts/render-app-icon.swift
import AppKit
import CoreGraphics
import CoreImage
import ImageIO
import UniformTypeIdentifiers

// The artwork's own colour space. Its greens don't fit in sRGB, so converting
// them would change the colour on every recent Mac display.
let displayP3 = CGColorSpace(name: CGColorSpace.displayP3)!

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("render-app-icon: \(message)\n".utf8))
    exit(1)
}

func load(_ path: String) -> CGImage {
    guard let source = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil),
          let image = CGImageSourceCreateImageAtIndex(source, 0, nil)
    else { fail("can't read \(path); run this from the repo root") }
    return image
}

func canvas(_ side: Int, _ draw: (CGContext) -> Void) -> CGImage {
    guard let context = CGContext(
        data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: 0,
        space: displayP3, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
    else { fail("can't create a \(side)px canvas") }
    context.interpolationQuality = .high
    draw(context)
    return context.makeImage()!
}

func save(_ image: CGImage, _ path: String) {
    guard let destination = CGImageDestinationCreateWithURL(
        URL(fileURLWithPath: path) as CFURL, UTType.png.identifier as CFString, 1, nil)
    else { fail("can't write \(path)") }
    CGImageDestinationAddImage(destination, image, nil)
    guard CGImageDestinationFinalize(destination) else { fail("can't write \(path)") }
    print(path)
}

let master = load("design/AppIcon.png")
guard master.width == 1024, master.height == 1024 else { fail("the master must be 1024x1024") }

let ciContext = CIContext(options: [.workingColorSpace: displayP3, .useSoftwareRenderer: true])

/// The artwork at `side` pixels. Core Graphics' own scaling is visibly soft
/// below half size, so this uses Lanczos, plus a touch of sharpening where a
/// line is only a few pixels wide.
func artwork(_ side: Int) -> CGImage {
    var image = CIImage(cgImage: master).clampedToExtent()
        .applyingFilter("CILanczosScaleTransform", parameters: [
            kCIInputScaleKey: Double(side) / 1024, kCIInputAspectRatioKey: 1])
    if side <= 128 {
        image = image.applyingFilter("CISharpenLuminance", parameters: [
            kCIInputSharpnessKey: 0.3, kCIInputRadiusKey: 0.8])
    }
    let bounds = CGRect(x: 0, y: 0, width: side, height: side)
    guard let result = ciContext.createCGImage(image, from: bounds, format: .RGBA8, colorSpace: displayP3)
    else { fail("can't scale the artwork to \(side)px") }
    return result
}

/// The Mac app icon: an 824pt tile centred in a 1024pt canvas, with the drop
/// shadow from Apple's macOS icon template (12 down, 28 blur, half black).
func macIcon(_ side: Int) -> CGImage {
    canvas(side) { context in
        let unit = CGFloat(side) / 1024
        // Whole pixels, so nothing is scaled a second time.
        let margin = Int((100 * unit).rounded())
        let tile = side - 2 * margin
        context.setShadow(
            offset: CGSize(width: 0, height: -12 * unit), blur: 28 * unit,
            color: CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.5))
        context.draw(artwork(tile), in: CGRect(x: margin, y: margin, width: tile, height: tile))
    }
}

let iconset = "Mila/Assets.xcassets/AppIcon.appiconset"
for points in [16, 32, 128, 256, 512] {
    save(macIcon(points), "\(iconset)/icon_\(points)x\(points).png")
    save(macIcon(points * 2), "\(iconset)/icon_\(points)x\(points)@2x.png")
}

// The website shows the tile edge to edge: it sits among text, not in a Dock.
for (name, side) in [("favicon-64", 64), ("icon-256", 256)] {
    save(canvas(side) { $0.draw(artwork(side), in: CGRect(x: 0, y: 0, width: side, height: side)) }, "site/\(name).png")
}
// iOS cuts the corners itself and paints transparent pixels black, so this one
// gets a solid background in the tile's own colours.
save(canvas(180) { context in
    let gradient = CGGradient(
        colorsSpace: displayP3,
        colors: [CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1), CGColor(srgbRed: 0.92, green: 0.92, blue: 0.92, alpha: 1)] as CFArray,
        locations: [0, 1])!
    context.drawLinearGradient(gradient, start: CGPoint(x: 0, y: 180), end: .zero, options: [])
    context.draw(artwork(180), in: CGRect(x: 0, y: 0, width: 180, height: 180))
}, "site/apple-touch-icon.png")
