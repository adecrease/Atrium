#!/usr/bin/env swift
import AppKit
import CoreGraphics
import Foundation

// Generates a 1024x1024 macOS icon for Atrium modeled faithfully after Apple's Icon Composer:
// Deep obsidian-black squircle + three identical thick, smoothly beveled isometric glass slabs
// with feathered optical inner rim highlights (no harsh chalk outlines), refracted translucent
// overlaps, and vibrant Apple Home warm apricot -> golden-amber -> tangerine-orange layers.

let outPath = CommandLine.arguments.count > 1
    ? CommandLine.arguments[1]
    : "Resources/AppIcon-1024.png"

let size: CGFloat = 1024
let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!

guard let ctx = CGContext(
    data: nil,
    width: Int(size),
    height: Int(size),
    bitsPerComponent: 8,
    bytesPerRow: 0,
    space: colorSpace,
    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
) else {
    fputs("Failed to create CGContext\n", stderr)
    exit(1)
}

ctx.setAllowsAntialiasing(true)
ctx.setShouldAntialias(true)
ctx.interpolationQuality = .high

func rgba(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat, _ a: CGFloat = 1.0) -> CGColor {
    CGColor(colorSpace: colorSpace, components: [r / 255.0, g / 255.0, b / 255.0, a])!
}

let iconRect = CGRect(x: 100, y: 100, width: 824, height: 824)
let iconCorner: CGFloat = 188
let squircle = NSBezierPath(roundedRect: iconRect, xRadius: iconCorner, yRadius: iconCorner).cgPath

// 1. Soft macOS elevation shadow + deep obsidian-black squircle (exact Apple Icon Composer tile)
ctx.saveGState()
ctx.setShadow(offset: CGSize(width: 0, height: -18), blur: 36, color: rgba(0, 0, 0, 0.45))
ctx.addPath(squircle)
ctx.setFillColor(rgba(18, 18, 20, 1.0))
ctx.fillPath()
ctx.restoreGState()

ctx.saveGState()
ctx.addPath(squircle)
ctx.clip()

let bgGradient = CGGradient(
    colorsSpace: colorSpace,
    colors: [
        rgba(38, 39, 42, 1.0),  // satin charcoal top
        rgba(22, 23, 25, 1.0),  // carbon mid
        rgba(10, 10, 12, 1.0),  // obsidian bottom
    ] as CFArray,
    locations: [0.0, 0.50, 1.0]
)!
ctx.drawLinearGradient(
    bgGradient,
    start: CGPoint(x: 512, y: 924),
    end: CGPoint(x: 512, y: 100),
    options: []
)

// Subtle soft glass rim halo around the dark squircle edge (matching Apple Icon Composer)
ctx.saveGState()
ctx.addPath(squircle)
ctx.setStrokeColor(rgba(255, 255, 255, 0.14))
ctx.setLineWidth(8.0)
ctx.strokePath()
ctx.restoreGState()

// 2. Exact Apple Icon Composer Isometric Rounded-Square Geometry
let cx: CGFloat = 512
let squareHalf: CGFloat = 206
let squareCornerR: CGFloat = 46
let isoScaleY: CGFloat = 0.505
let slabThickness: CGFloat = 34

func sampleIsoSquarePoints(centerY: CGFloat, half: CGFloat = squareHalf, cornerR: CGFloat = squareCornerR) -> [CGPoint] {
    let inner = half - cornerR
    let centers: [(CGFloat, CGFloat, CGFloat)] = [
        (inner, inner, 0),
        (-inner, inner, .pi * 0.5),
        (-inner, -inner, .pi),
        (inner, -inner, .pi * 1.5),
    ]
    let cos45 = cos(CGFloat.pi / 4.0)
    let sin45 = sin(CGFloat.pi / 4.0)
    let segsPerCorner = 24
    var pts: [CGPoint] = []
    pts.reserveCapacity(4 * (segsPerCorner + 1))

    for (ox, oy, startA) in centers {
        for s in 0...segsPerCorner {
            let a = startA + CGFloat(s) * (.pi * 0.5 / CGFloat(segsPerCorner))
            let lx = ox + cos(a) * cornerR
            let ly = oy + sin(a) * cornerR
            let rx = lx * cos45 - ly * sin45
            let ry = (lx * sin45 + ly * cos45) * isoScaleY
            pts.append(CGPoint(x: cx + rx, y: centerY + ry))
        }
    }
    return pts
}

func makePath(from pts: [CGPoint]) -> CGPath {
    let p = CGMutablePath()
    guard let first = pts.first else { return p }
    p.move(to: first)
    for pt in pts.dropFirst() { p.addLine(to: pt) }
    p.closeSubpath()
    return p
}

func makeSlabDiamond(centerY: CGFloat) -> CGPath {
    makePath(from: sampleIsoSquarePoints(centerY: centerY))
}

func makeExtrudedHull(topCenterY: CGFloat, thickness: CGFloat) -> CGPath {
    let topPts = sampleIsoSquarePoints(centerY: topCenterY)
    let botPts = topPts.map { CGPoint(x: $0.x, y: $0.y - thickness) }
    let n = topPts.count

    var iRight = 0
    var iLeft = 0
    for i in 1..<n {
        if topPts[i].x > topPts[iRight].x { iRight = i }
        if topPts[i].x < topPts[iLeft].x { iLeft = i }
    }

    let hull = CGMutablePath()
    hull.move(to: topPts[iRight])
    var idx = iRight
    while idx != iLeft {
        idx = (idx + 1) % n
        hull.addLine(to: topPts[idx])
    }
    hull.addLine(to: botPts[iLeft])
    idx = iLeft
    while idx != iRight {
        idx = (idx + 1) % n
        hull.addLine(to: botPts[idx])
    }
    hull.closeSubpath()
    return hull
}

struct ComposerSlab {
    let topCenterY: CGFloat
    let thickness: CGFloat
    let isTranslucent: Bool
    // Side wall refractive gradient (frosty bright left -> luminous front-center -> deep saturated right)
    let wallLeft: CGColor
    let wallFront: CGColor
    let wallRight: CGColor
    // Top face smooth optical gradient (luminous top -> vibrant mid -> rich front-bottom)
    let faceTop: CGColor
    let faceMid: CGColor
    let faceBottom: CGColor
    // Soft feathered rim glow (no harsh chalk stroke!)
    let innerGlowColor: CGColor
    let frontRimGlow: CGColor
    let shadowAlpha: CGFloat
}

// Three evenly stacked slabs matching Apple Icon Composer's exact lighting & translucency:
// - Bottom: soft frosted warm apricot-peach (mirrors Icon Composer's soft periwinkle base!)
// - Middle: vibrant translucent golden-amber glass (mirrors Icon Composer's bright mint-emerald!)
// - Top: vibrant translucent Apple Home orange glass (mirrors Icon Composer's bright azure-blue!)
let slabs: [ComposerSlab] = [
    // 1. Bottom Slab — Frosted luminous warm peach-apricot base
    ComposerSlab(
        topCenterY: 404,
        thickness: slabThickness,
        isTranslucent: false,
        wallLeft: rgba(255, 206, 162, 1.0),
        wallFront: rgba(242, 146, 78, 1.0),
        wallRight: rgba(196, 86, 28, 1.0),
        faceTop: rgba(255, 208, 166, 1.0),
        faceMid: rgba(246, 162, 102, 1.0),
        faceBottom: rgba(226, 126, 62, 1.0),
        innerGlowColor: rgba(255, 236, 214, 0.55),
        frontRimGlow: rgba(255, 230, 198, 0.50),
        shadowAlpha: 0.72
    ),
    // 2. Middle Slab — Crystal-translucent sunlit golden-amber glass
    ComposerSlab(
        topCenterY: 526,
        thickness: slabThickness,
        isTranslucent: true,
        wallLeft: rgba(255, 240, 168, 0.88),
        wallFront: rgba(255, 206, 64, 0.86),
        wallRight: rgba(204, 118, 6, 0.94),
        faceTop: rgba(255, 224, 96, 0.80),
        faceMid: rgba(252, 192, 34, 0.76),
        faceBottom: rgba(242, 154, 14, 0.82),
        innerGlowColor: rgba(255, 248, 204, 0.60),
        frontRimGlow: rgba(255, 250, 216, 0.70),
        shadowAlpha: 0.44
    ),
    // 3. Top Slab — Vibrant translucent Apple Home tangerine-orange glass
    ComposerSlab(
        topCenterY: 648,
        thickness: slabThickness,
        isTranslucent: true,
        wallLeft: rgba(255, 216, 168, 0.88),
        wallFront: rgba(255, 138, 36, 0.88),
        wallRight: rgba(210, 64, 6, 0.96),
        faceTop: rgba(255, 178, 72, 0.82),
        faceMid: rgba(255, 126, 24, 0.78),
        faceBottom: rgba(236, 86, 10, 0.84),
        innerGlowColor: rgba(255, 236, 206, 0.64),
        frontRimGlow: rgba(255, 236, 202, 0.72),
        shadowAlpha: 0.42
    ),
]

for slab in slabs {
    let topFace = makeSlabDiamond(centerY: slab.topCenterY)
    let botFace = makeSlabDiamond(centerY: slab.topCenterY - slab.thickness)
    let hull = makeExtrudedHull(topCenterY: slab.topCenterY, thickness: slab.thickness)
    let box = topFace.boundingBoxOfPath

    // A. Soft ambient drop shadow cast below the slab
    if !slab.isTranslucent {
        ctx.saveGState()
        ctx.setShadow(offset: CGSize(width: 0, height: -20), blur: 34, color: rgba(0, 0, 0, slab.shadowAlpha))
        ctx.addPath(hull)
        ctx.setFillColor(rgba(0, 0, 0, 1.0))
        ctx.fillPath()
        ctx.restoreGState()
    } else {
        ctx.saveGState()
        let outsideTop = CGMutablePath()
        outsideTop.addRect(iconRect)
        outsideTop.addPath(topFace)
        ctx.addPath(outsideTop)
        ctx.clip(using: .evenOdd)

        ctx.setShadow(offset: CGSize(width: 0, height: -16), blur: 26, color: rgba(0, 0, 0, slab.shadowAlpha))
        ctx.addPath(botFace)
        ctx.setFillColor(rgba(0, 0, 0, 0.48))
        ctx.fillPath()
        ctx.restoreGState()
    }

    // B. Exposed Front 3D Glass Side-Wall Skirt (`hull` minus `topFace` via even-odd)
    ctx.saveGState()
    let skirtClip = CGMutablePath()
    skirtClip.addPath(hull)
    skirtClip.addPath(topFace)
    ctx.addPath(skirtClip)
    ctx.clip(using: .evenOdd)

    let wallGrad = CGGradient(
        colorsSpace: colorSpace,
        colors: [
            slab.wallLeft,
            slab.wallFront,
            slab.wallRight,
        ] as CFArray,
        locations: [0.0, 0.42, 1.0]
    )!
    ctx.drawLinearGradient(
        wallGrad,
        start: CGPoint(x: box.minX, y: slab.topCenterY - slab.thickness * 0.5),
        end: CGPoint(x: box.maxX, y: slab.topCenterY - slab.thickness * 0.5),
        options: []
    )

    // Soft feathered optical highlight glowing along the lower glass rim (no hard chalk line!)
    ctx.saveGState()
    ctx.setShadow(offset: .zero, blur: 10, color: slab.frontRimGlow)
    ctx.addPath(botFace)
    ctx.setStrokeColor(slab.frontRimGlow)
    ctx.setLineWidth(5.0)
    ctx.strokePath()
    ctx.restoreGState()

    ctx.restoreGState()

    // C. Single-Pass Translucent Glossy Top Face
    ctx.saveGState()
    ctx.addPath(topFace)
    ctx.clip()

    let faceGrad = CGGradient(
        colorsSpace: colorSpace,
        colors: [slab.faceTop, slab.faceMid, slab.faceBottom] as CFArray,
        locations: [0.0, 0.50, 1.0]
    )!
    ctx.drawLinearGradient(
        faceGrad,
        start: CGPoint(x: cx - 40, y: box.maxY),
        end: CGPoint(x: cx + 40, y: box.minY),
        options: [.drawsBeforeStartLocation, .drawsAfterEndLocation]
    )

    // Soft bright upper-center specular sheen (Icon Composer top-vertex light bloom)
    let sheen = CGGradient(
        colorsSpace: colorSpace,
        colors: [
            rgba(255, 255, 255, slab.isTranslucent ? 0.30 : 0.24),
            rgba(255, 255, 255, 0.0),
        ] as CFArray,
        locations: [0.0, 1.0]
    )!
    ctx.drawRadialGradient(
        sheen,
        startCenter: CGPoint(x: cx, y: box.maxY - 8),
        startRadius: 0,
        endCenter: CGPoint(x: cx, y: box.maxY - 8),
        endRadius: 235,
        options: []
    )

    // Feathered soft-bevel inner glass rim glow (matches Apple Icon Composer's soft rounded edges!)
    ctx.saveGState()
    ctx.setShadow(offset: .zero, blur: 12, color: slab.innerGlowColor)
    ctx.addPath(topFace)
    ctx.setStrokeColor(slab.innerGlowColor)
    ctx.setLineWidth(7.0)
    ctx.strokePath()
    ctx.restoreGState()

    ctx.restoreGState()
}

ctx.restoreGState()

guard let cgImage = ctx.makeImage() else {
    fputs("Failed to render CGImage\n", stderr)
    exit(1)
}
let rep = NSBitmapImageRep(cgImage: cgImage)
guard let pngData = rep.representation(using: .png, properties: [:]) else {
    fputs("Failed to encode PNG\n", stderr)
    exit(1)
}

let outURL = URL(fileURLWithPath: outPath)
try FileManager.default.createDirectory(at: outURL.deletingLastPathComponent(), withIntermediateDirectories: true)
try pngData.write(to: outURL, options: .atomic)
print("Generated \(outURL.path) (\(pngData.count) bytes)")
