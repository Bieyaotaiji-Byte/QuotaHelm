// make-appicon-main.swift
//
// Driver for scripts/make-appicon.sh. It is compiled together with
// Sources/AICopilot/BrandIcon.swift, so the .icns in Resources/ and the
// runtime fallback icon are always drawn by the same code.
//
// Usage: iconmaker <AppIcon.iconset> [preview-1024.png]

import AppKit
import Foundation

let arguments = CommandLine.arguments
guard arguments.count >= 2 else {
    FileHandle.standardError.write(Data("usage: iconmaker <iconset-dir> [preview.png]\n".utf8))
    exit(2)
}

let iconset = URL(fileURLWithPath: arguments[1], isDirectory: true)
do {
    try FileManager.default.createDirectory(at: iconset, withIntermediateDirectories: true)
} catch {
    FileHandle.standardError.write(Data("cannot create \(iconset.path): \(error)\n".utf8))
    exit(1)
}

// The exact names `iconutil` expects, including the 1x/2x pairs that share a
// pixel size.
let variants: [(name: String, pixels: Int)] = [
    ("icon_16x16.png", 16),
    ("icon_16x16@2x.png", 32),
    ("icon_32x32.png", 32),
    ("icon_32x32@2x.png", 64),
    ("icon_128x128.png", 128),
    ("icon_128x128@2x.png", 256),
    ("icon_256x256.png", 256),
    ("icon_256x256@2x.png", 512),
    ("icon_512x512.png", 512),
    ("icon_512x512@2x.png", 1024)
]

for variant in variants {
    guard let data = BrandAppIcon.pngData(pixelSize: variant.pixels) else {
        FileHandle.standardError.write(Data("failed to render \(variant.name)\n".utf8))
        exit(1)
    }
    do {
        try data.write(to: iconset.appendingPathComponent(variant.name), options: .atomic)
    } catch {
        FileHandle.standardError.write(Data("cannot write \(variant.name): \(error)\n".utf8))
        exit(1)
    }
}

if arguments.count >= 3 {
    let preview = URL(fileURLWithPath: arguments[2])
    if let data = BrandAppIcon.pngData(pixelSize: 1024) {
        try? data.write(to: preview, options: .atomic)
    }
}

print(iconset.path)
