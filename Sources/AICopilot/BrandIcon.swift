import AppKit

// MARK: - Palette
//
// One source of truth for the brand colours. The app icon, the menu-bar glyph
// and the SwiftUI views all derive from these values so the mark never drifts.
// The palette is cool cyan/azure with a single warm coral accent; it is
// original to QuotaHelm and does not reuse any third-party brand.

enum BrandPalette {
    static let cyan = NSColor(srgbRed: 0.22, green: 0.77, blue: 0.95, alpha: 1)
    static let azure = NSColor(srgbRed: 0.05, green: 0.38, blue: 0.86, alpha: 1)
    static let deepAzure = NSColor(srgbRed: 0.02, green: 0.19, blue: 0.55, alpha: 1)
    static let ice = NSColor(srgbRed: 0.96, green: 0.99, blue: 1.00, alpha: 1)
    static let coral = NSColor(srgbRed: 1.00, green: 0.46, blue: 0.36, alpha: 1)
}

// MARK: - Geometry
//
// The mark is a three-segment orbital dial. The three arcs stand for the three
// quota providers; the one wide open notch (centred at 4:30) and the hub are
// the parts that make the silhouette readable at 16 pt as well as at 1024 px.
//
// Everything is angular so the gap between round caps stays optically equal at
// every size: the gaps are derived from the stroke width, never from a fixed
// degree value. A fixed 9° gap would collapse into a solid ring on the 1024 px
// app icon, where the stroke is wider than the gap arc.

enum BrandGeometry {
    /// Clockwise from 12 o'clock. 135° is the 4:30 position.
    static let notchCenter: CGFloat = 135

    static func segments(
        radius: CGFloat,
        lineWidth: CGFloat,
        gapFactor: CGFloat = 1.70,
        biteFactor: CGFloat = 3.60
    ) -> [(start: CGFloat, span: CGFloat)] {
        guard radius > 0, lineWidth > 0 else { return [] }
        // Degrees covered by one stroke width at this radius.
        let strokeDegrees = min(28, (lineWidth / radius) * 180 / .pi)
        let gap = strokeDegrees * gapFactor
        // The bite is the whole opening between the first and the last
        // segment, measured cap to cap, so it stays centred on the notch and
        // symmetric at every size.
        let bite = strokeDegrees * biteFactor
        let span = max(20, (360 - bite - gap * 2) / 3)
        let first = notchCenter + bite / 2
        return (0..<3).map { index in
            let start = first + (span + gap) * CGFloat(index)
            return (start: start, span: span)
        }
    }

    /// Point on a circle; 0° is 12 o'clock and angles increase clockwise in a
    /// flipped (y-down) context, which both NSImage and SwiftUI use here.
    static func point(center: CGPoint, radius: CGFloat, clock: CGFloat) -> CGPoint {
        let radians = clock * .pi / 180
        return CGPoint(
            x: center.x + radius * sin(radians),
            y: center.y - radius * cos(radians)
        )
    }

    static func arcPoints(
        center: CGPoint,
        radius: CGFloat,
        start: CGFloat,
        span: CGFloat,
        step: CGFloat = 1.5
    ) -> [CGPoint] {
        guard span > 0 else { return [] }
        let steps = max(2, Int(ceil(span / max(0.25, step))) + 1)
        return (0..<steps).map { index in
            let t = start + span * CGFloat(index) / CGFloat(steps - 1)
            return point(center: center, radius: radius, clock: t)
        }
    }
}

// MARK: - Primitive drawing

enum BrandStroke {
    /// Strokes one arc. Returns the path so callers can reuse it for a shadow
    /// pass without rebuilding the polyline.
    @discardableResult
    static func arc(
        center: CGPoint,
        radius: CGFloat,
        start: CGFloat,
        span: CGFloat,
        width: CGFloat,
        color: NSColor,
        shadow: NSShadow? = nil
    ) -> NSBezierPath {
        let path = NSBezierPath()
        let points = BrandGeometry.arcPoints(center: center, radius: radius, start: start, span: span)
        guard let first = points.first else { return path }
        path.lineWidth = width
        path.lineCapStyle = .round
        path.move(to: first)
        for point in points.dropFirst() {
            path.line(to: point)
        }
        NSGraphicsContext.saveGraphicsState()
        shadow?.set()
        color.setStroke()
        path.stroke()
        NSGraphicsContext.restoreGraphicsState()
        return path
    }

    static func disc(center: CGPoint, radius: CGFloat, color: NSColor) {
        color.setFill()
        NSBezierPath(
            ovalIn: CGRect(
                x: center.x - radius,
                y: center.y - radius,
                width: radius * 2,
                height: radius * 2
            )
        ).fill()
    }

    static func ring(center: CGPoint, radius: CGFloat, width: CGFloat, color: NSColor) {
        let path = NSBezierPath(
            ovalIn: CGRect(
                x: center.x - radius,
                y: center.y - radius,
                width: radius * 2,
                height: radius * 2
            )
        )
        path.lineWidth = width
        color.setStroke()
        path.stroke()
    }
}

// MARK: - Menu-bar glyph
//
// Rendered as a template image, so the system supplies the tint (menu-bar
// appearance, Reduce Transparency, accessibility contrast). Only shape and
// alpha carry meaning:
//
//   normal      three arcs + solid hub            fresh data, nothing low
//   low         solid hub + plug in the notch     at least one source <= 20 %
//   refreshing  tiny centre dot                   a real request is in flight
//   stale       hollow hub, softer arcs           only cached/expired numbers
//
// The glyph is completely static: no timer, no rotation, no redraw loop.

enum BrandMenuBarState {
    case normal
    case low
    case refreshing
    case stale
}

enum BrandMenuBarGlyph {
    /// 18 pt is the sweet spot on a standard menu bar: the three arcs, the
    /// notch and the hub all stay above two device pixels at 2×/3×.
    static let pointSize: CGFloat = 18

    /// Rasterised eagerly at 3× so the template image behaves like any other
    /// bitmap when AppKit copies it between contexts (a lazily-drawn
    /// `NSImage(drawingHandler:)` is not reliable there).
    static func image(_ state: BrandMenuBarState, scale: CGFloat = 3) -> NSImage {
        let pixelSize = max(1, Int((pointSize * scale).rounded()))
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: pixelSize,
            pixelsHigh: pixelSize,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ), let context = NSGraphicsContext(bitmapImageRep: rep) else {
            return NSImage(size: NSSize(width: pointSize, height: pointSize))
        }
        // The context works in device pixels; scale it so one drawing unit is
        // one point, then flip for the clock-angle geometry.
        rep.size = NSSize(width: pointSize, height: pointSize)
        let deviceScale = CGFloat(pixelSize) / pointSize

        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        context.imageInterpolation = .high
        context.cgContext.scaleBy(x: deviceScale, y: deviceScale)
        context.cgContext.translateBy(x: 0, y: pointSize)
        context.cgContext.scaleBy(x: 1, y: -1)
        draw(state, in: CGRect(x: 0, y: 0, width: pointSize, height: pointSize))
        context.flushGraphics()
        NSGraphicsContext.restoreGraphicsState()

        let image = NSImage(size: NSSize(width: pointSize, height: pointSize))
        image.addRepresentation(rep)
        image.isTemplate = true
        image.accessibilityDescription = label(state)
        return image
    }

    static func label(_ state: BrandMenuBarState) -> String {
        switch state {
        case .normal:
            return "QuotaHelm 额度正常"
        case .low:
            return "QuotaHelm 额度偏低"
        case .refreshing:
            return "QuotaHelm 正在刷新额度"
        case .stale:
            return "QuotaHelm 显示的是缓存额度"
        }
    }

    static func draw(_ state: BrandMenuBarState, in rect: CGRect) {
        let side = min(rect.width, rect.height)
        guard side > 0 else { return }
        let center = CGPoint(x: rect.midX, y: rect.midY)

        let radius = side * 0.389
        let lineWidth = max(1.1, side * 0.106)
        let ink = NSColor.black
        let arcAlpha: CGFloat = state == .stale ? 0.5 : 1
        let arcColor = ink.withAlphaComponent(arcAlpha)

        for segment in BrandGeometry.segments(
            radius: radius,
            lineWidth: lineWidth,
            gapFactor: 1.85,
            biteFactor: 3.90
        ) {
            BrandStroke.arc(
                center: center,
                radius: radius,
                start: segment.start,
                span: segment.span,
                width: lineWidth,
                color: arcColor
            )
        }

        switch state {
        case .normal:
            BrandStroke.disc(center: center, radius: side * 0.108, color: ink)
        case .low:
            BrandStroke.disc(center: center, radius: side * 0.086, color: ink)
            let plug = BrandGeometry.point(
                center: center,
                radius: radius,
                clock: BrandGeometry.notchCenter
            )
            BrandStroke.disc(center: plug, radius: side * 0.078, color: ink)
        case .refreshing:
            BrandStroke.disc(center: center, radius: side * 0.058, color: ink)
        case .stale:
            BrandStroke.ring(
                center: center,
                radius: side * 0.119,
                width: max(1, side * 0.062),
                color: ink.withAlphaComponent(0.8)
            )
        }
    }
}

// MARK: - App icon
//
// Same construction as the menu-bar glyph, rendered in saturated cyan→azure
// with the single warm coral accent on the needle and hub jewel. Everything is
// drawn locally with AppKit: no assets to download, no network dependency.
//
// All geometry is expressed for a y-down (flipped) context, matching SwiftUI
// and `NSImage(flipped: true)`. `pngData` flips the bitmap context so the
// exported .icns is not mirrored.

enum BrandAppIcon {
    static let designSize: CGFloat = 1024

    /// Same eager rasterisation as the menu-bar glyph, at 1× for the point
    /// size requested (the caller passes the final pixel size).
    static func image(size: CGFloat) -> NSImage {
        let pixelSize = max(1, Int(size.rounded()))
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: pixelSize,
            pixelsHigh: pixelSize,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ), let context = NSGraphicsContext(bitmapImageRep: rep) else {
            return NSImage(size: NSSize(width: size, height: size))
        }
        rep.size = NSSize(width: size, height: size)

        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        context.imageInterpolation = .high
        context.cgContext.translateBy(x: 0, y: size)
        context.cgContext.scaleBy(x: 1, y: -1)
        draw(in: CGRect(x: 0, y: 0, width: size, height: size))
        context.flushGraphics()
        NSGraphicsContext.restoreGraphicsState()

        let image = NSImage(size: NSSize(width: size, height: size))
        image.addRepresentation(rep)
        return image
    }

    static func pngData(pixelSize: Int) -> Data? {
        guard pixelSize > 0 else { return nil }
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: pixelSize,
            pixelsHigh: pixelSize,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ) else { return nil }
        rep.size = NSSize(width: pixelSize, height: pixelSize)
        guard let context = NSGraphicsContext(bitmapImageRep: rep) else { return nil }

        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        context.imageInterpolation = .high
        // A bitmap rep is y-up; every length below assumes y-down like
        // SwiftUI. Flip once here rather than mirroring the icon on export.
        context.cgContext.translateBy(x: 0, y: CGFloat(pixelSize))
        context.cgContext.scaleBy(x: 1, y: -1)
        draw(in: CGRect(x: 0, y: 0, width: pixelSize, height: pixelSize))
        context.flushGraphics()
        NSGraphicsContext.restoreGraphicsState()

        return rep.representation(using: .png, properties: [:])
    }

    static func draw(in rect: CGRect) {
        let side = min(rect.width, rect.height)
        guard side > 0 else { return }
        let origin = CGPoint(x: rect.midX - side / 2, y: rect.midY - side / 2)
        let canvas = CGRect(origin: origin, size: CGSize(width: side, height: side))

        // Big Sur icon grid: 824 × 824 art in a 1024 canvas, radius 185.
        let content = canvas.insetBy(dx: side * 0.0977, dy: side * 0.0977)
        let cornerRadius = content.width * 0.2258
        let plate = NSBezierPath(
            roundedRect: content,
            xRadius: cornerRadius,
            yRadius: cornerRadius
        )

        let detailed = side >= 128

        if detailed {
            NSGraphicsContext.saveGraphicsState()
            let shadow = NSShadow()
            shadow.shadowOffset = NSSize(width: 0, height: side * 0.014)
            shadow.shadowBlurRadius = side * 0.032
            shadow.shadowColor = NSColor.black.withAlphaComponent(0.22)
            shadow.set()
            NSColor.black.setFill()
            plate.fill()
            NSGraphicsContext.restoreGraphicsState()
        }

        NSGraphicsContext.saveGraphicsState()
        plate.addClip()

        let body = NSGradient(starting: BrandPalette.cyan, ending: BrandPalette.deepAzure)
        body?.draw(in: content, angle: -72)

        // Soft highlight in the upper-left keeps the plate from looking flat.
        let glow = NSGradient(
            starting: NSColor.white.withAlphaComponent(0.30),
            ending: NSColor.white.withAlphaComponent(0)
        )
        glow?.draw(in: content, relativeCenterPosition: NSPoint(x: -0.42, y: 0.46))

        // A deeper azure wash in the lower-right ties the plate to the notch.
        let depth = NSGradient(
            starting: BrandPalette.azure.withAlphaComponent(0),
            ending: BrandPalette.azure.withAlphaComponent(0.55)
        )
        depth?.draw(in: content, relativeCenterPosition: NSPoint(x: 0.55, y: -0.55))

        NSGraphicsContext.restoreGraphicsState()

        // Inner rim light.
        NSGraphicsContext.saveGraphicsState()
        let rim = NSBezierPath(
            roundedRect: content.insetBy(dx: side * 0.0035, dy: side * 0.0035),
            xRadius: cornerRadius * 0.985,
            yRadius: cornerRadius * 0.985
        )
        rim.lineWidth = max(1, side * 0.004)
        NSColor.white.withAlphaComponent(0.20).setStroke()
        rim.stroke()
        NSGraphicsContext.restoreGraphicsState()

        // Dial.
        let center = CGPoint(x: content.midX, y: content.midY)
        let radius = side * 0.258
        // Small sizes get a relatively heavier stroke and wider openings so
        // the three arcs and the bite survive 16 px rasterisation.
        let lineWidth = side * (detailed ? 0.062 : 0.078)
        let ringShadow: NSShadow? = detailed ? {
            let shadow = NSShadow()
            shadow.shadowOffset = NSSize(width: 0, height: -side * 0.010)
            shadow.shadowBlurRadius = side * 0.022
            shadow.shadowColor = NSColor.black.withAlphaComponent(0.30)
            return shadow
        }() : nil

        let segments = detailed
            ? BrandGeometry.segments(radius: radius, lineWidth: lineWidth)
            : BrandGeometry.segments(radius: radius, lineWidth: lineWidth, gapFactor: 2.0, biteFactor: 4.3)
        for segment in segments {
            BrandStroke.arc(
                center: center,
                radius: radius,
                start: segment.start,
                span: segment.span,
                width: lineWidth,
                color: BrandPalette.ice.withAlphaComponent(0.97),
                shadow: ringShadow
            )
        }

        // Hub + needle: the axis points straight into the open notch.
        BrandStroke.disc(center: center, radius: side * (detailed ? 0.054 : 0.070), color: BrandPalette.ice)
        BrandStroke.disc(
            center: center,
            radius: side * (detailed ? 0.019 : 0.026),
            color: BrandPalette.coral
        )

        if detailed {
            let needle = NSBezierPath()
            let from = BrandGeometry.point(center: center, radius: side * 0.064, clock: BrandGeometry.notchCenter)
            let to = BrandGeometry.point(center: center, radius: side * 0.196, clock: BrandGeometry.notchCenter)
            needle.move(to: from)
            needle.line(to: to)
            needle.lineWidth = side * 0.023
            needle.lineCapStyle = .round
            BrandPalette.coral.withAlphaComponent(0.95).setStroke()
            needle.stroke()
        }
    }
}
