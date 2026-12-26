#!/usr/bin/env swift
//
// Рендерит иконку приложения MediaStack Server размером 1024×1024.
//
// Использование:
//   swift Scripts/lib/make-icon.swift path/to/AppIcon-1024.png
//
// Иконка следует сетке macOS Big Sur: скруглённый квадрат с отступом от
// краёв холста, градиент графит→чёрный и стопка медиа-плиток с треугольником
// воспроизведения на передней.

import AppKit

let size = 1024
let args = CommandLine.arguments
guard args.count == 2 else {
    FileHandle.standardError.write(Data("usage: make-icon.swift <output.png>\n".utf8))
    exit(2)
}
let output = URL(fileURLWithPath: args[1])

guard let rep = NSBitmapImageRep(
    bitmapDataPlanes: nil,
    pixelsWide: size,
    pixelsHigh: size,
    bitsPerSample: 8,
    samplesPerPixel: 4,
    hasAlpha: true,
    isPlanar: false,
    colorSpaceName: .deviceRGB,
    bytesPerRow: 0,
    bitsPerPixel: 0
) else {
    fatalError("cannot allocate bitmap")
}

NSGraphicsContext.saveGraphicsState()
guard let context = NSGraphicsContext(bitmapImageRep: rep) else {
    fatalError("cannot create graphics context")
}
NSGraphicsContext.current = context

let canvas = CGFloat(size)
NSColor.clear.setFill()
NSRect(x: 0, y: 0, width: canvas, height: canvas).fill()

let inset: CGFloat = 100
let rect = NSRect(x: inset, y: inset, width: canvas - inset * 2, height: canvas - inset * 2)
let radius = rect.width * 0.2237
let body = NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius)

// Мягкая тень под корпусом.
NSGraphicsContext.saveGraphicsState()
let shadow = NSShadow()
shadow.shadowColor = NSColor.black.withAlphaComponent(0.55)
shadow.shadowBlurRadius = 34
shadow.shadowOffset = NSSize(width: 0, height: -14)
shadow.set()
NSColor(srgbRed: 0.02, green: 0.02, blue: 0.02, alpha: 1).setFill()
body.fill()
NSGraphicsContext.restoreGraphicsState()

// Градиент графитового корпуса.
NSGraphicsContext.saveGraphicsState()
body.addClip()
let top = NSColor(srgbRed: 0.16, green: 0.16, blue: 0.18, alpha: 1)
let bottom = NSColor(srgbRed: 0.01, green: 0.01, blue: 0.015, alpha: 1)
NSGradient(starting: top, ending: bottom)?.draw(in: rect, angle: -90)

// Световое пятно сверху.
let highlight = NSGradient(
    colors: [
        NSColor.white.withAlphaComponent(0.10),
        NSColor.white.withAlphaComponent(0.0),
    ]
)
highlight?.draw(in: NSRect(x: rect.minX, y: rect.midY, width: rect.width, height: rect.height / 2), angle: -90)
NSGraphicsContext.restoreGraphicsState()

// Тонкая отбивка по контуру — иконка остаётся читаемой на тёмном фоне.
NSColor.white.withAlphaComponent(0.12).setStroke()
body.lineWidth = 2
body.stroke()

// Стопка медиа-плиток со сдвигом вправо вверх.
let tileSize: CGFloat = 420
let tileRadius: CGFloat = 92
let center = NSPoint(x: rect.midX, y: rect.midY)

func tileRect(offset: CGFloat) -> NSRect {
    NSRect(
        x: center.x - tileSize / 2 + offset,
        y: center.y - tileSize / 2 + offset,
        width: tileSize,
        height: tileSize
    )
}

let backOffsets: [CGFloat] = [56, 28]
let backColors: [NSColor] = [
    NSColor(srgbRed: 0.10, green: 0.10, blue: 0.12, alpha: 1),
    NSColor(srgbRed: 0.16, green: 0.16, blue: 0.18, alpha: 1),
]

for (index, offset) in backOffsets.enumerated() {
    let path = NSBezierPath(roundedRect: tileRect(offset: offset), xRadius: tileRadius, yRadius: tileRadius)
    backColors[index].setFill()
    path.fill()
    NSColor.white.withAlphaComponent(0.10).setStroke()
    path.lineWidth = 2
    path.stroke()
}

// Передняя плитка с мягкой внутренней тенью.
let frontRect = tileRect(offset: 0)
let front = NSBezierPath(roundedRect: frontRect, xRadius: tileRadius, yRadius: tileRadius)
NSGraphicsContext.saveGraphicsState()
let tileShadow = NSShadow()
tileShadow.shadowColor = NSColor.black.withAlphaComponent(0.45)
tileShadow.shadowBlurRadius = 24
tileShadow.shadowOffset = NSSize(width: 0, height: -10)
tileShadow.set()
NSColor(srgbRed: 0.90, green: 0.90, blue: 0.92, alpha: 1).setFill()
front.fill()
NSGraphicsContext.restoreGraphicsState()

NSGraphicsContext.saveGraphicsState()
front.addClip()
let tileTop = NSColor(srgbRed: 0.99, green: 0.99, blue: 1.0, alpha: 1)
let tileBottom = NSColor(srgbRed: 0.72, green: 0.72, blue: 0.75, alpha: 1)
NSGradient(starting: tileTop, ending: tileBottom)?.draw(in: frontRect, angle: -90)
NSGraphicsContext.restoreGraphicsState()

NSColor.white.withAlphaComponent(0.55).setStroke()
front.lineWidth = 2
front.stroke()

// Треугольник воспроизведения по центру передней плитки.
let triangleHeight: CGFloat = 168
let triangleWidth = triangleHeight * 0.87
let triangle = NSBezierPath()
triangle.move(to: NSPoint(
    x: center.x - triangleWidth / 2,
    y: center.y + triangleHeight / 2
))
triangle.line(to: NSPoint(
    x: center.x - triangleWidth / 2,
    y: center.y - triangleHeight / 2
))
triangle.line(to: NSPoint(
    x: center.x + triangleWidth / 2,
    y: center.y
))
triangle.close()
NSColor(srgbRed: 0.04, green: 0.04, blue: 0.05, alpha: 1).setFill()
triangle.fill()

NSGraphicsContext.restoreGraphicsState()

guard let data = rep.representation(using: .png, properties: [:]) else {
    fatalError("cannot encode PNG")
}
try data.write(to: output)
print("wrote \(output.path)")
