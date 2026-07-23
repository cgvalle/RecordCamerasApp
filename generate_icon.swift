#!/usr/bin/swift
// Generates AppIcon.png (1024x1024) for RecordCameras
// Design: dark background, 2x2 grid of camera viewfinders, red REC dot

import AppKit
import CoreGraphics

let SIZE: CGFloat = 1024

// ── helpers ──────────────────────────────────────────────────────────────────

func color(_ hex: UInt32, _ a: CGFloat = 1) -> NSColor {
    NSColor(
        red:   CGFloat((hex >> 16) & 0xFF) / 255,
        green: CGFloat((hex >>  8) & 0xFF) / 255,
        blue:  CGFloat( hex        & 0xFF) / 255,
        alpha: a
    )
}

// ── drawing ───────────────────────────────────────────────────────────────────

let img = NSImage(size: NSSize(width: SIZE, height: SIZE))
img.lockFocus()

guard let ctx = NSGraphicsContext.current?.cgContext else { fatalError() }
ctx.saveGState()

let s = SIZE
let full = CGRect(x: 0, y: 0, width: s, height: s)

// 1. Background gradient (dark navy → deep blue-black)
let bgPath = NSBezierPath(roundedRect: full, xRadius: s * 0.22, yRadius: s * 0.22)
let bgGrad = NSGradient(
    colors: [color(0x1A1A3E), color(0x0A0A1F)],
    atLocations: [0, 1],
    colorSpace: .deviceRGB
)!
bgGrad.draw(in: bgPath, angle: -60)

// 2. Subtle vignette
let vig = CGMutablePath()
vig.addRect(full)
let vigGrad = NSGradient(
    colors: [NSColor.black.withAlphaComponent(0), NSColor.black.withAlphaComponent(0.45)],
    atLocations: [0.45, 1],
    colorSpace: .deviceRGB
)!
vigGrad.draw(in: bgPath, relativeCenterPosition: NSPoint(x: 0.5, y: 0.5))

// helper: draw one camera tile at rect
func drawCamera(in rect: CGRect) {
    let r = rect
    let corner: CGFloat = r.width * 0.13

    // tile background
    let tilePath = NSBezierPath(roundedRect: r, xRadius: corner, yRadius: corner)
    NSColor.white.withAlphaComponent(0.06).setFill()
    tilePath.fill()

    // camera body outline
    let bodyH = r.height * 0.50
    let bodyY = r.minY + r.height * 0.28
    let bodyRect = CGRect(
        x: r.minX + r.width * 0.10,
        y: bodyY,
        width: r.width * 0.80,
        height: bodyH
    )
    let bodyPath = NSBezierPath(roundedRect: bodyRect, xRadius: corner * 0.7, yRadius: corner * 0.7)
    color(0x4A90D9, 0.85).setStroke()
    bodyPath.lineWidth = r.width * 0.045
    bodyPath.stroke()

    // lens circle
    let lensR = bodyH * 0.38
    let lensCenter = CGPoint(x: r.midX, y: bodyY + bodyH * 0.5)
    let lensPath = NSBezierPath(
        ovalIn: CGRect(
            x: lensCenter.x - lensR,
            y: lensCenter.y - lensR,
            width: lensR * 2,
            height: lensR * 2
        )
    )
    color(0x7EB8F7, 0.9).setStroke()
    lensPath.lineWidth = r.width * 0.04
    lensPath.stroke()

    // lens inner highlight
    let lensInnerR = lensR * 0.45
    let lensInnerPath = NSBezierPath(
        ovalIn: CGRect(
            x: lensCenter.x - lensInnerR,
            y: lensCenter.y - lensInnerR,
            width: lensInnerR * 2,
            height: lensInnerR * 2
        )
    )
    color(0xA8D4FF, 0.35).setFill()
    lensInnerPath.fill()

    // viewfinder bump (top of camera body)
    let bumpW = bodyRect.width * 0.22
    let bumpH = bodyH * 0.22
    let bumpRect = CGRect(
        x: bodyRect.midX - bumpW / 2,
        y: bodyRect.maxY - 1,
        width: bumpW,
        height: bumpH
    )
    let bumpPath = NSBezierPath(roundedRect: bumpRect, xRadius: corner * 0.3, yRadius: corner * 0.3)
    color(0x4A90D9, 0.85).setStroke()
    bumpPath.lineWidth = r.width * 0.04
    bumpPath.stroke()
}

// 3. 2x2 grid of camera tiles
let pad: CGFloat  = s * 0.06
let gap: CGFloat  = s * 0.04
let tileW = (s - pad * 2 - gap) / 2
let tileH = tileW

let cols: [CGFloat] = [pad, pad + tileW + gap]
let rows: [CGFloat] = [pad + tileH + gap, pad]   // top row first in Quartz (Y up)

for row in rows {
    for col in cols {
        drawCamera(in: CGRect(x: col, y: row, width: tileW, height: tileH))
    }
}

// 4. Connector lines between cameras (subtle grid lines)
let centerX = s / 2
let centerY = s / 2
color(0x4A90D9, 0.18).setStroke()
let connPath = NSBezierPath()
connPath.lineWidth = s * 0.012
// horizontal
connPath.move(to: CGPoint(x: pad + tileW, y: centerY))
connPath.line(to: CGPoint(x: pad + tileW + gap, y: centerY))
// vertical
connPath.move(to: CGPoint(x: centerX, y: pad + tileH))
connPath.line(to: CGPoint(x: centerX, y: pad + tileH + gap))
connPath.stroke()

// 5. Red REC dot in top-right corner
let dotR: CGFloat = s * 0.055
let dotX = s - pad * 0.9 - dotR
let dotY = s - pad * 0.9 - dotR
let dotRect = CGRect(x: dotX - dotR, y: dotY - dotR, width: dotR * 2, height: dotR * 2)

// glow
for i in stride(from: 3, through: 0, by: -1) {
    let glowR = dotR + CGFloat(i) * s * 0.018
    let glowRect = CGRect(
        x: dotX - glowR, y: dotY - glowR,
        width: glowR * 2, height: glowR * 2
    )
    NSColor(red: 1, green: 0.2, blue: 0.2, alpha: 0.12 * (1 / CGFloat(i + 1))).setFill()
    NSBezierPath(ovalIn: glowRect).fill()
}
NSColor(red: 0.95, green: 0.15, blue: 0.15, alpha: 1).setFill()
NSBezierPath(ovalIn: dotRect).fill()
NSColor.white.withAlphaComponent(0.3).setFill()
let shineRect = CGRect(
    x: dotX - dotR * 0.4, y: dotY + dotR * 0.1,
    width: dotR * 0.5, height: dotR * 0.35
)
NSBezierPath(ovalIn: shineRect).fill()

ctx.restoreGState()
img.unlockFocus()

// ── save ──────────────────────────────────────────────────────────────────────

let outDir = CommandLine.arguments.count > 1
    ? CommandLine.arguments[1]
    : FileManager.default.currentDirectoryPath

let outURL = URL(fileURLWithPath: outDir).appendingPathComponent("AppIcon_1024.png")
guard
    let tiff = img.tiffRepresentation,
    let bmp  = NSBitmapImageRep(data: tiff),
    let png  = bmp.representation(using: .png, properties: [:])
else { fatalError("Failed to render PNG") }

try! png.write(to: outURL)
print("Wrote \(outURL.path)")
