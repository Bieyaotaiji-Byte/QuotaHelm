import AppKit

// MARK: - Palette
//
// Single source of truth for the QuotaHelm brand colours.
// The app icon, menu-bar glyph, and popover header mark derive from the same
// palette and geometry so the mark never drifts across targets.

enum BrandPalette {
    static let cyan = NSColor(srgbRed: 0.24, green: 0.84, blue: 0.96, alpha: 1)
    static let azure = NSColor(srgbRed: 0.11, green: 0.26, blue: 0.56, alpha: 1)
    static let deepAzure = NSColor(srgbRed: 0.04, green: 0.09, blue: 0.21, alpha: 1)
    static let navyTop = NSColor(srgbRed: 0.12, green: 0.30, blue: 0.60, alpha: 1)
    static let ice = NSColor(srgbRed: 0.96, green: 0.985, blue: 1.00, alpha: 1)
    static let coral = NSColor(srgbRed: 1.00, green: 0.46, blue: 0.36, alpha: 1)
}

// MARK: - Dial Gauge Geometry (used by legacy BrandDial)

enum BrandGeometry {
    /// Clockwise from 12 o'clock. 136° is the lower-right 4:30 axis.
    static let notchCenter: CGFloat = 136

    static func segments(
        radius: CGFloat,
        lineWidth: CGFloat,
        gapFactor: CGFloat = 1.70,
        biteFactor: CGFloat = 3.60
    ) -> [(start: CGFloat, span: CGFloat)] {
        guard radius > 0, lineWidth > 0 else { return [] }
        let strokeDegrees = min(28, (lineWidth / radius) * 180 / .pi)
        let gap = strokeDegrees * gapFactor
        let bite = strokeDegrees * biteFactor
        let span = max(20, (360 - bite - gap * 2) / 3)
        let first = notchCenter + bite / 2
        return (0..<3).map { index in
            let start = first + (span + gap) * CGFloat(index)
            return (start: start, span: span)
        }
    }

    /// Point on a circle; 0° is 12 o'clock and angles increase clockwise in a
    /// flipped (y-down) coordinate space used by both NSImage and SwiftUI.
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

// MARK: - Q-Helm Mark Geometry (Single Geometric Source)
//
// Converged brand silhouette across AppIcon.icns, 18 pt monochrome menu-bar
// templates, and the 26 pt popover mark:
//   1. One unbroken open arc wrapping ~252° clockwise from ~5:50 to ~2:15.
//   2. One detached orbital terminal bead hovering ahead of the leading tip.
//   3. One diagonal Q-tail / helm rudder along 4:30 (136°) starting inside the
//      open bowl and breaking cleanly past the perimeter so negative space fuses
//      gauge + Q at every size from 16 px up to 1024 px.

struct BrandMarkGeometry {
    let center: CGPoint
    let radius: CGFloat
    let lineWidth: CGFloat
    let arcStartClock: CGFloat
    let arcSpan: CGFloat
    let dotCenter: CGPoint
    let dotRadius: CGFloat
    let tailStart: CGPoint
    let tailEnd: CGPoint
    let tailWidth: CGFloat

    static let tailClock: CGFloat = 136

    static func layout(in rect: CGRect, radiusScale: CGFloat = 0.365, compact: Bool) -> BrandMarkGeometry {
        let side = min(rect.width, rect.height)
        let center = CGPoint(x: rect.midX, y: rect.midY)
        let radius = max(1, side * radiusScale)
        let lineWidth = max(1.3, side * (compact ? 0.118 : 0.095))
        let tailWidth = lineWidth * (compact ? 0.92 : 0.88)

        let strokeDeg = min(28, (lineWidth / radius) * 180 / .pi)
        let capDeg = strokeDeg * 0.5
        let dotRadius = lineWidth * (compact ? 0.58 : 0.60)
        let dotDeg = min(24, (dotRadius / radius) * 180 / .pi)

        // Position the orbital bead cleanly before the 4:30 diagonal rudder,
        // and leave optical gap derived from stroke width so small sizes never
        // collapse into a closed ring or spinner.
        let dotClock: CGFloat = compact ? 99 : 101
        let tailHalfDeg = min(18, ((tailWidth * 0.5) / radius) * 180 / .pi)
        let tailClearance = tailHalfDeg + capDeg + strokeDeg * (compact ? 0.78 : 0.62)

        let arcStartClock = tailClock + tailClearance
        let arcTipGap = dotDeg + capDeg + strokeDeg * (compact ? 0.72 : 0.58)
        let arcEndWrapped = 360 + (dotClock - arcTipGap)
        let arcSpan = max(120, arcEndWrapped - arcStartClock)

        let dotCenter = BrandGeometry.point(center: center, radius: radius, clock: dotClock)
        let tailStart = BrandGeometry.point(
            center: center,
            radius: radius * (compact ? 0.14 : 0.10),
            clock: tailClock
        )
        let tailEnd = BrandGeometry.point(
            center: center,
            radius: radius * (compact ? 1.24 : 1.26),
            clock: tailClock
        )

        return BrandMarkGeometry(
            center: center,
            radius: radius,
            lineWidth: lineWidth,
            arcStartClock: arcStartClock,
            arcSpan: arcSpan,
            dotCenter: dotCenter,
            dotRadius: dotRadius,
            tailStart: tailStart,
            tailEnd: tailEnd,
            tailWidth: tailWidth
        )
    }
}

// MARK: - Primitive drawing

enum BrandStroke {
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

    static func line(
        from start: CGPoint,
        to end: CGPoint,
        width: CGFloat,
        color: NSColor,
        shadow: NSShadow? = nil
    ) {
        let path = NSBezierPath()
        path.lineWidth = width
        path.lineCapStyle = .round
        path.move(to: start)
        path.line(to: end)
        NSGraphicsContext.saveGraphicsState()
        shadow?.set()
        color.setStroke()
        path.stroke()
        NSGraphicsContext.restoreGraphicsState()
    }

    static func disc(
        center: CGPoint,
        radius: CGFloat,
        color: NSColor,
        shadow: NSShadow? = nil
    ) {
        let path = NSBezierPath(
            ovalIn: CGRect(
                x: center.x - radius,
                y: center.y - radius,
                width: radius * 2,
                height: radius * 2
            )
        )
        NSGraphicsContext.saveGraphicsState()
        shadow?.set()
        color.setFill()
        path.fill()
        NSGraphicsContext.restoreGraphicsState()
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
// Monochrome template image aligned strictly to BrandMarkGeometry (zero animation):
//   normal      open Q-helm arc + rudder + solid orbital point
//   low         emphasized orbital point + bold alert center dot inside the bowl
//   refreshing  arc + rudder + hollow orbital ring
//   stale       muted arc + rudder + hollow orbital ring

enum BrandMenuBarState {
    case normal
    case low
    case refreshing
    case stale
}

enum BrandMenuBarGlyph {
    static let pointSize: CGFloat = 18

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

        // Slight upper-left optical nudge (-0.025 * side) compensates for the
        // protruding 4:30 Q-tail so the silhouette looks centered in the menu bar.
        let centeredRect = rect.offsetBy(dx: -side * 0.025, dy: -side * 0.025)
        let mark = BrandMarkGeometry.layout(in: centeredRect, radiusScale: 0.365, compact: true)
        let ink = NSColor.black

        let mainAlpha: CGFloat
        switch state {
        case .normal, .low:
            mainAlpha = 1.0
        case .refreshing:
            mainAlpha = 0.85
        case .stale:
            mainAlpha = 0.48
        }

        BrandStroke.arc(
            center: mark.center,
            radius: mark.radius,
            start: mark.arcStartClock,
            span: mark.arcSpan,
            width: mark.lineWidth,
            color: ink.withAlphaComponent(mainAlpha)
        )

        BrandStroke.line(
            from: mark.tailStart,
            to: mark.tailEnd,
            width: mark.tailWidth,
            color: ink.withAlphaComponent(mainAlpha)
        )

        switch state {
        case .normal:
            BrandStroke.disc(center: mark.dotCenter, radius: mark.dotRadius, color: ink)
        case .low:
            BrandStroke.disc(center: mark.dotCenter, radius: mark.dotRadius * 1.12, color: ink)
            // Distinct alert core inside the bowl (starts clear of the rudder origin).
            BrandStroke.disc(
                center: CGPoint(
                    x: mark.center.x - side * 0.055,
                    y: mark.center.y - side * 0.055
                ),
                radius: max(1.25, side * 0.095),
                color: ink
            )
        case .refreshing:
            BrandStroke.ring(
                center: mark.dotCenter,
                radius: mark.dotRadius * 0.92,
                width: max(0.95, mark.lineWidth * 0.50),
                color: ink.withAlphaComponent(0.92)
            )
        case .stale:
            BrandStroke.ring(
                center: mark.dotCenter,
                radius: mark.dotRadius * 0.92,
                width: max(0.95, mark.lineWidth * 0.48),
                color: ink.withAlphaComponent(0.68)
            )
        }
    }
}

// MARK: - App icon
//
// Same Q-Helm geometry inside a clean Big Sur squircle plate: deep architectural
// midnight-cobalt gradient + crisp ice-white open arc & 4:30 rudder + single
// luminous cyan orbital terminal point. Minimal ornament, unmistakable silhouette
// at 16 px, 32 px, and 1024 px.

enum BrandAppIcon {
    static let designSize: CGFloat = 1024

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

        // Big Sur squircle grid: 824 × 824 art inside a 1024 canvas.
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
            shadow.shadowOffset = NSSize(width: 0, height: -side * 0.014)
            shadow.shadowBlurRadius = side * 0.030
            shadow.shadowColor = NSColor.black.withAlphaComponent(0.24)
            shadow.set()
            NSColor.black.setFill()
            plate.fill()
            NSGraphicsContext.restoreGraphicsState()
        }

        NSGraphicsContext.saveGraphicsState()
        plate.addClip()

        let body = NSGradient(
            colors: [BrandPalette.navyTop, BrandPalette.azure, BrandPalette.deepAzure]
        )
        body?.draw(in: content, angle: -58)

        // Quiet upper-left atmospheric luminance wash (avoiding noisy glossy spots).
        let glow = NSGradient(
            starting: NSColor.white.withAlphaComponent(0.15),
            ending: NSColor.white.withAlphaComponent(0)
        )
        glow?.draw(in: content, relativeCenterPosition: NSPoint(x: -0.45, y: 0.45))

        NSGraphicsContext.restoreGraphicsState()

        // Crisp hairline inner rim.
        NSGraphicsContext.saveGraphicsState()
        let rim = NSBezierPath(
            roundedRect: content.insetBy(dx: side * 0.0035, dy: side * 0.0035),
            xRadius: cornerRadius * 0.985,
            yRadius: cornerRadius * 0.985
        )
        rim.lineWidth = max(0.8, side * 0.0038)
        NSColor.white.withAlphaComponent(0.18).setStroke()
        rim.stroke()
        NSGraphicsContext.restoreGraphicsState()

        // Slight optical upward-left offset inside the squircle so the protruding
        // 4:30 Q-tail balances symmetrically inside the plate.
        let markBounds = content.offsetBy(dx: -content.width * 0.020, dy: -content.height * 0.020)
        let mark = BrandMarkGeometry.layout(
            in: markBounds,
            radiusScale: detailed ? 0.305 : 0.320,
            compact: !detailed
        )

        let strokeShadow: NSShadow? = detailed ? {
            let shadow = NSShadow()
            shadow.shadowOffset = NSSize(width: 0, height: -side * 0.010)
            shadow.shadowBlurRadius = side * 0.020
            shadow.shadowColor = NSColor.black.withAlphaComponent(0.32)
            return shadow
        }() : nil

        BrandStroke.arc(
            center: mark.center,
            radius: mark.radius,
            start: mark.arcStartClock,
            span: mark.arcSpan,
            width: mark.lineWidth,
            color: BrandPalette.ice,
            shadow: strokeShadow
        )

        BrandStroke.line(
            from: mark.tailStart,
            to: mark.tailEnd,
            width: mark.tailWidth,
            color: BrandPalette.ice,
            shadow: strokeShadow
        )

        let beadGlow: NSShadow? = detailed ? {
            let shadow = NSShadow()
            shadow.shadowOffset = .zero
            shadow.shadowBlurRadius = side * 0.026
            shadow.shadowColor = BrandPalette.cyan.withAlphaComponent(0.55)
            return shadow
        }() : nil

        BrandStroke.disc(
            center: mark.dotCenter,
            radius: mark.dotRadius * (detailed ? 1.06 : 1.12),
            color: BrandPalette.cyan,
            shadow: beadGlow
        )
    }
}
