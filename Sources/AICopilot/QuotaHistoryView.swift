import SwiftUI

// MARK: - Measured history
//
// Quiet precision history chart inside an inset well: measured area + stroke,
// optional dashed uniform-budget diagonal, "now" marker, dashed exhaustion
// projection, and lightweight continuous-hover sample scrubbing with zero
// idle timers.

struct QuotaHistorySection: View {
    let series: QuotaHistoryPresentation
    let severity: QuotaSeverity
    let phase: QuotaAccountPhase
    let now: Date
    var isVisible: Bool = true

    @State private var hoveredSample: QuotaHistorySample?

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            header

            if series.isEmpty {
                QuotaHistoryEmptyState(phase: phase)
            } else {
                QuotaHistoryChart(
                    series: series,
                    severity: severity,
                    now: now,
                    isVisible: isVisible,
                    hoveredSample: $hoveredSample
                )

                legend

                if let projection = series.projectedExhaustion {
                    projectionRow(projection)
                }

                footnote
            }
        }
    }

    private var header: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text("实测历史")
                .font(.system(size: 9.5, weight: .semibold))
                .foregroundStyle(.secondary)
                .tracking(0.2)

            Text(sampleCountText)
                .font(.system(size: 8.5, weight: .medium))
                .monospacedDigit()
                .foregroundStyle(.tertiary)

            Spacer(minLength: 4)

            if let hoveredSample {
                HStack(spacing: 4) {
                    Circle()
                        .fill(PanelPalette.accent)
                        .frame(width: 4.5, height: 4.5)
                    Text("\(Display.stamp(hoveredSample.observedAt, now: now)) · \(Int(hoveredSample.remainingPercent.rounded()))%")
                        .font(.system(size: 8.5, weight: .semibold))
                        .monospacedDigit()
                        .foregroundStyle(PanelPalette.accent)
                }
                .padding(.horizontal, 6)
                .padding(.vertical, 1.5)
                .background(
                    Capsule(style: .continuous)
                        .fill(PanelPalette.selectedFill)
                )
            } else if let latest = series.latestObservedAt {
                Text("最近 \(Display.stamp(latest, now: now))")
                    .font(.system(size: 8.5, weight: .medium))
                    .monospacedDigit()
                    .foregroundStyle(.tertiary)
                    .help("最近一个样本：\(Display.dateTime(latest))")
            }
        }
        .accessibilityAddTraits(.isHeader)
    }

    private var sampleCountText: String {
        if series.truncated {
            return "最近 \(series.samples.count) 点"
        }
        return "\(series.samples.count) 点"
    }

    private var legend: some View {
        HStack(spacing: 10) {
            legendItem(color: PanelPalette.accent, dashed: false, text: "实测")
            if series.usesUniformBudget {
                legendItem(color: PanelPalette.inkTertiary, dashed: true, text: "均匀预算")
            }
            if series.projectedExhaustion != nil {
                legendItem(color: PanelPalette.projection, dashed: true, text: "预测")
            }
            Spacer(minLength: 4)
            if series.measuredPointCount != series.samples.count, !series.isFallback {
                Text("共 \(series.measuredPointCount) 点")
                    .font(.system(size: 8))
                    .monospacedDigit()
                    .foregroundStyle(.tertiary)
            }
        }
        .font(.system(size: 8))
        .foregroundStyle(.secondary)
    }

    private func legendItem(color: Color, dashed: Bool, text: String) -> some View {
        HStack(spacing: 3.5) {
            PanelLineSwatch(tint: color, dashed: dashed)
            Text(text)
        }
    }

    private func projectionRow(_ projection: Date) -> some View {
        let tint = PanelPalette.projection
        return HStack(alignment: .top, spacing: 7) {
            Image(systemName: "chart.line.uptrend.xyaxis")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(tint)
                .padding(.top, 1)

            VStack(alignment: .leading, spacing: 1.5) {
                Text("按实测趋势，预计 \(Display.dateTime(projection)) 耗尽")
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundStyle(.primary)
                    .fixedSize(horizontal: false, vertical: true)

                Text(projectionDetail(projection))
                    .font(.system(size: 8.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 4)

            PanelTag(text: "预测", tint: tint, dot: false, symbol: "sparkles")
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 6.5)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(tint.opacity(0.08))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(tint.opacity(0.18), lineWidth: 0.6)
        )
        .accessibilityElement(children: .combine)
    }

    private func projectionDetail(_ projection: Date) -> String {
        let basis = "基于当前窗口实测趋势"
        if series.projectionFallsAfterReset, let reset = series.windowEnd {
            return "\(basis) · 窗口会在 \(Display.stamp(reset, now: now)) 先重置"
        }
        if series.projectionFallsBefore(now) {
            return "\(basis) · 预测点已经到达"
        }
        return "\(basis) · \(QuotaHistoryCopy.after(projection, now: now))"
    }

    private var footnote: some View {
        VStack(alignment: .leading, spacing: 1.5) {
            if series.isFallback {
                Text("当前重置周期还没有新样本，显示最近记录。")
            } else if !series.hasKnownCycle {
                Text("未提供窗口重置时间，按观察时间显示。")
            } else if !series.usesUniformBudget {
                Text("未提供窗口时长，均匀预算线不绘制。")
            } else {
                Text("预测只在样本足够且趋势稳定时显示。")
            }

            if series.truncated {
                Text("路径仅绘制最近 \(series.samples.count) 个点。")
            }
        }
        .font(.system(size: 8))
        .foregroundStyle(.tertiary)
        .fixedSize(horizontal: false, vertical: true)
    }
}

// MARK: - Empty state

private struct QuotaHistoryEmptyState: View {
    let phase: QuotaAccountPhase

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            ZStack {
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(PanelPalette.surfaceQuiet)
                Image(systemName: "chart.xyaxis.line")
                    .font(.system(size: 12, weight: .regular))
                    .foregroundStyle(.secondary)
            }
            .frame(width: 28, height: 28)
            .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 2) {
                Text("还没有实测历史")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.secondary)
                Text(detail)
                    .font(.system(size: 8.5))
                    .foregroundStyle(.tertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: 4)
        }
        .padding(9)
        .background(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .fill(PanelPalette.surfaceInset)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .strokeBorder(PanelPalette.hairline, lineWidth: 0.6)
        )
        .accessibilityElement(children: .combine)
    }

    private var detail: String {
        switch phase {
        case .loading:
            return "正在查询；返回后会记录这个窗口的第一个样本。"
        case .failed:
            return "本次刷新失败；恢复后才会增加新样本。"
        case .snapshot:
            return "本地快照是固定记录，没有连续历史。"
        case .empty:
            return "该来源没有返回可记录的额度窗口。"
        case .unconfigured:
            return "配置完成后，每次刷新会记录当前余量。"
        case .current, .cached:
            return "每次刷新会记录当前余量；至少两个样本后才可能生成趋势预测。"
        }
    }
}

// MARK: - Chart

struct QuotaHistoryChart: View {
    let series: QuotaHistoryPresentation
    let severity: QuotaSeverity
    let now: Date
    var isVisible: Bool = true
    @Binding var hoveredSample: QuotaHistorySample?

    @Environment(\.accessibilityReduceMotion) private var systemReduceMotion
    @Environment(\.brandReduceMotion) private var motionOverride

    @State private var hasAppeared = false
    @State private var lastToken = ""
    @State private var chartOpacity: Double = 1
    @State private var pulse = true

    init(
        series: QuotaHistoryPresentation,
        severity: QuotaSeverity,
        now: Date,
        isVisible: Bool = true,
        hoveredSample: Binding<QuotaHistorySample?> = .constant(nil)
    ) {
        self.series = series
        self.severity = severity
        self.now = now
        self.isVisible = isVisible
        _hoveredSample = hoveredSample
    }

    private var reduceMotion: Bool {
        motionOverride ?? systemReduceMotion
    }

    var body: some View {
        VStack(spacing: 4) {
            GeometryReader { proxy in
                ZStack {
                    Canvas { context, size in
                        draw(context: &context, size: size)
                    }

                    if !reduceMotion && isVisible && hoveredSample == nil {
                        latestHalo(in: proxy.size)
                    }
                }
                .contentShape(Rectangle())
                .onContinuousHover { phase in
                    switch phase {
                    case let .active(location):
                        hoveredSample = nearestSample(to: location, in: proxy.size)
                    case .ended:
                        hoveredSample = nil
                    }
                }
                .opacity(chartOpacity)
            }
            .frame(height: 96)
            .padding(.horizontal, 6)
            .padding(.vertical, 5)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(PanelPalette.surfaceInset)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(PanelPalette.hairline, lineWidth: 0.6)
            )

            axisRow
        }
        .onAppear {
            if !hasAppeared {
                lastToken = series.sampleToken
                hasAppeared = true
                pulse = true
            }
        }
        .onChange(of: series.sampleToken) { token in
            guard hasAppeared, token != lastToken else { return }
            lastToken = token
            hoveredSample = nil
            guard isVisible, !reduceMotion else { return }

            chartOpacity = 0.72
            withAnimation(PanelMotion.numeric) {
                chartOpacity = 1
            }
            pulse = false
            withAnimation(.easeOut(duration: 0.60)) {
                pulse = true
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityText)
    }

    // MARK: Geometry

    private func plotRect(in size: CGSize) -> CGRect {
        let left: CGFloat = 26
        let top: CGFloat = 5
        let right: CGFloat = 6
        let bottom: CGFloat = 6
        return CGRect(
            x: left,
            y: top,
            width: max(1, size.width - left - right),
            height: max(1, size.height - top - bottom)
        )
    }

    private func point(_ sample: QuotaHistorySample, in plot: CGRect) -> CGPoint {
        let x = plot.minX + CGFloat(min(1, max(0, sample.progress))) * plot.width
        let y = plot.maxY - CGFloat(min(100, max(0, sample.remainingPercent)) / 100) * plot.height
        return CGPoint(x: x, y: y)
    }

    private func xPosition(for date: Date, in plot: CGRect) -> CGFloat? {
        guard let start = series.windowStart, let end = series.windowEnd, end > start else {
            return nil
        }
        let progress = date.timeIntervalSince(start) / end.timeIntervalSince(start)
        guard progress.isFinite else { return nil }
        return plot.minX + CGFloat(min(1, max(0, progress))) * plot.width
    }

    private func nearestSample(to location: CGPoint, in size: CGSize) -> QuotaHistorySample? {
        let plot = plotRect(in: size)
        guard !series.samples.isEmpty, location.x >= plot.minX - 6 else { return nil }
        return series.samples.min(by: { lhs, rhs in
            abs(point(lhs, in: plot).x - location.x) < abs(point(rhs, in: plot).x - location.x)
        })
    }

    // MARK: Canvas

    private func draw(context: inout GraphicsContext, size: CGSize) {
        let plot = plotRect(in: size)

        drawGrid(context: &context, plot: plot)
        drawBudget(context: &context, plot: plot)
        drawNowMarker(context: &context, plot: plot)
        drawMeasured(context: &context, plot: plot)
        drawProjection(context: &context, plot: plot)
        drawHoverCursor(context: &context, plot: plot)
    }

    private func drawGrid(context: inout GraphicsContext, plot: CGRect) {
        let fractions: [Double] = [0, 0.25, 0.5, 0.75, 1]
        for fraction in fractions {
            let y = plot.maxY - CGFloat(fraction) * plot.height
            var path = Path()
            path.move(to: CGPoint(x: plot.minX, y: y))
            path.addLine(to: CGPoint(x: plot.maxX, y: y))
            let isMajor = fraction == 0 || fraction == 0.5 || fraction == 1
            context.stroke(
                path,
                with: .color(PanelPalette.chartGrid.opacity(isMajor ? 1 : 0.55)),
                style: StrokeStyle(lineWidth: 0.5)
            )
        }

        var baseline = Path()
        baseline.move(to: CGPoint(x: plot.minX, y: plot.maxY))
        baseline.addLine(to: CGPoint(x: plot.maxX, y: plot.maxY))
        context.stroke(
            baseline,
            with: .color(PanelPalette.chartBaseline),
            style: StrokeStyle(lineWidth: 0.65)
        )

        let labels: [(String, CGFloat)] = [
            ("100", plot.minY),
            ("50", plot.midY),
            ("0", plot.maxY)
        ]
        for (text, y) in labels {
            let label = Text(text)
                .font(.system(size: 7, weight: .medium, design: .rounded))
                .foregroundColor(PanelPalette.inkTertiary)
            context.draw(label, at: CGPoint(x: plot.minX - 5, y: y), anchor: .trailing)
        }
    }

    private func drawBudget(context: inout GraphicsContext, plot: CGRect) {
        guard series.usesUniformBudget else { return }
        var path = Path()
        path.move(to: CGPoint(x: plot.minX, y: plot.minY))
        path.addLine(to: CGPoint(x: plot.maxX, y: plot.maxY))
        context.stroke(
            path,
            with: .color(PanelPalette.inkTertiary.opacity(0.75)),
            style: StrokeStyle(lineWidth: 1, lineCap: .round, dash: [3, 3])
        )
    }

    private func drawNowMarker(context: inout GraphicsContext, plot: CGRect) {
        guard series.isCurrentCycleOnly,
              let progress = series.nowProgress,
              progress > 0.01,
              progress < 0.99 else { return }
        let x = plot.minX + CGFloat(progress) * plot.width
        var path = Path()
        path.move(to: CGPoint(x: x, y: plot.minY))
        path.addLine(to: CGPoint(x: x, y: plot.maxY))
        context.stroke(
            path,
            with: .color(PanelPalette.accent.opacity(0.24)),
            style: StrokeStyle(lineWidth: 0.85, dash: [1.5, 2.5])
        )
    }

    private func drawMeasured(context: inout GraphicsContext, plot: CGRect) {
        let samples = series.samples
        guard !samples.isEmpty else { return }
        let points = samples.map { point($0, in: plot) }

        if points.count >= 2, let first = points.first, let last = points.last {
            var area = Path()
            area.move(to: CGPoint(x: first.x, y: plot.maxY))
            area.addLine(to: first)
            for pt in points.dropFirst() {
                area.addLine(to: pt)
            }
            area.addLine(to: CGPoint(x: last.x, y: plot.maxY))
            area.closeSubpath()
            context.fill(
                area,
                with: .linearGradient(
                    Gradient(colors: [
                        PanelPalette.accent.opacity(0.22),
                        PanelPalette.accent.opacity(0.015)
                    ]),
                    startPoint: CGPoint(x: 0, y: plot.minY),
                    endPoint: CGPoint(x: 0, y: plot.maxY)
                )
            )

            var line = Path()
            line.move(to: first)
            for pt in points.dropFirst() {
                line.addLine(to: pt)
            }
            context.stroke(
                line,
                with: .color(PanelPalette.accent.opacity(0.95)),
                style: StrokeStyle(lineWidth: 1.75, lineCap: .round, lineJoin: .round)
            )
        }

        let stride = max(1, samples.count / 32)
        for index in samples.indices where samples.count <= 48 || index % stride == 0 {
            let center = points[index]
            let isLatest = index == samples.index(before: samples.endIndex)
            let radius: CGFloat = isLatest ? 2.6 : 1.4
            let tint = isLatest ? severity.tint : PanelPalette.accent.opacity(0.75)
            let rect = CGRect(
                x: center.x - radius,
                y: center.y - radius,
                width: radius * 2,
                height: radius * 2
            )
            context.fill(Path(ellipseIn: rect), with: .color(tint))
        }

        if let latest = points.last {
            let halo = CGRect(x: latest.x - 5.5, y: latest.y - 5.5, width: 11, height: 11)
            context.fill(Path(ellipseIn: halo), with: .color(severity.tint.opacity(0.14)))
        }
    }

    private func drawProjection(context: inout GraphicsContext, plot: CGRect) {
        guard series.isCurrentCycleOnly,
              let projection = series.projectedExhaustion,
              let end = series.windowEnd,
              projection < end,
              let lastSample = series.samples.last,
              let lastPoint = series.samples.last.map({ point($0, in: plot) }),
              let targetX = xPosition(for: projection, in: plot) else {
            return
        }
        let lastX = plot.minX + CGFloat(lastSample.progress) * plot.width
        guard targetX > lastX + 0.5 else { return }

        var path = Path()
        path.move(to: lastPoint)
        path.addLine(to: CGPoint(x: targetX, y: plot.maxY))
        context.stroke(
            path,
            with: .color(PanelPalette.projection.opacity(0.86)),
            style: StrokeStyle(lineWidth: 1.2, lineCap: .round, dash: [2.5, 3])
        )

        let marker = CGRect(x: targetX - 2.3, y: plot.maxY - 2.3, width: 4.6, height: 4.6)
        context.stroke(
            Path(ellipseIn: marker),
            with: .color(PanelPalette.projection.opacity(0.95)),
            style: StrokeStyle(lineWidth: 1.0)
        )
    }

    private func drawHoverCursor(context: inout GraphicsContext, plot: CGRect) {
        guard let hoveredSample else { return }
        let center = point(hoveredSample, in: plot)

        var line = Path()
        line.move(to: CGPoint(x: center.x, y: plot.minY))
        line.addLine(to: CGPoint(x: center.x, y: plot.maxY))
        context.stroke(
            line,
            with: .color(PanelPalette.accent.opacity(0.45)),
            style: StrokeStyle(lineWidth: 0.9)
        )

        let ring = CGRect(x: center.x - 4.5, y: center.y - 4.5, width: 9, height: 9)
        context.fill(Path(ellipseIn: ring), with: .color(PanelPalette.accent.opacity(0.20)))
        let dot = CGRect(x: center.x - 2.5, y: center.y - 2.5, width: 5, height: 5)
        context.fill(Path(ellipseIn: dot), with: .color(PanelPalette.accent))
    }

    // MARK: Halo

    private func latestHalo(in size: CGSize) -> some View {
        let plot = plotRect(in: size)
        if let latest = series.samples.last {
            let center = point(latest, in: plot)
            return AnyView(
                Circle()
                    .stroke(severity.tint.opacity(0.55), lineWidth: 1)
                    .frame(width: 8, height: 8)
                    .scaleEffect(pulse ? 2.3 : 0.9)
                    .opacity(pulse ? 0 : 0.8)
                    .position(x: center.x, y: center.y)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            )
        }
        return AnyView(EmptyView())
    }

    // MARK: Axis and accessibility

    private var axisRow: some View {
        HStack(spacing: 4) {
            Text(series.isCurrentCycleOnly ? "窗口开始" : "最早样本")
            Spacer(minLength: 2)
            if series.isCurrentCycleOnly, let progress = series.nowProgress {
                Text("现在 \(Int((progress * 100).rounded()))%")
            } else {
                Text("\(series.samples.count) 个样本")
            }
            Spacer(minLength: 2)
            if series.isCurrentCycleOnly, let end = series.windowEnd {
                Text("重置 \(Display.stamp(end, now: now))")
            } else {
                Text("现在")
            }
        }
        .font(.system(size: 8))
        .monospacedDigit()
        .foregroundStyle(.tertiary)
        .lineLimit(1)
        .accessibilityHidden(true)
    }

    private var accessibilityText: String {
        var parts: [String] = []
        parts.append("实测历史，\(series.samples.count) 个样本")
        if let first = series.samples.first, let last = series.samples.last {
            parts.append(
                "从 \(Display.dateTime(first.observedAt)) 的 \(Int(first.remainingPercent.rounded()))% 到 \(Display.dateTime(last.observedAt)) 的 \(Int(last.remainingPercent.rounded()))%"
            )
        }
        if series.usesUniformBudget {
            parts.append("虚线为从 100% 到 0% 的均匀预算")
        } else if !series.isEmpty {
            parts.append("未提供窗口时长，没有均匀预算线")
        }
        if let projection = series.projectedExhaustion {
            parts.append("按实测趋势预计 \(Display.dateTime(projection)) 耗尽")
        }
        if series.isFallback {
            parts.append("当前重置周期还没有新样本，显示最近记录")
        }
        return parts.joined(separator: "，")
    }
}

// MARK: - Sparkline

/// Compact axis-free sparkline for telemetry cards.
struct QuotaSparkline: View {
    let samples: [QuotaHistorySample]
    let tint: Color

    var body: some View {
        Canvas { context, size in
            guard let firstSample = samples.first, let lastSample = samples.last else { return }
            let span = lastSample.observedAt.timeIntervalSince(firstSample.observedAt)
            let left: CGFloat = 1
            let top: CGFloat = 2
            let right: CGFloat = 2
            let bottom: CGFloat = 2
            let plot = CGRect(
                x: left,
                y: top,
                width: max(1, size.width - left - right),
                height: max(1, size.height - top - bottom)
            )
            let points = samples.map { sample -> CGPoint in
                let progress = span > 0 ? sample.observedAt.timeIntervalSince(firstSample.observedAt) / span : 1
                let x = plot.minX + CGFloat(min(1, max(0, progress))) * plot.width
                let y = plot.maxY - CGFloat(min(100, max(0, sample.remainingPercent)) / 100) * plot.height
                return CGPoint(x: x, y: y)
            }

            if points.count >= 2, let first = points.first, let last = points.last {
                var area = Path()
                area.move(to: CGPoint(x: first.x, y: plot.maxY))
                area.addLine(to: first)
                for pt in points.dropFirst() {
                    area.addLine(to: pt)
                }
                area.addLine(to: CGPoint(x: last.x, y: plot.maxY))
                area.closeSubpath()
                context.fill(
                    area,
                    with: .linearGradient(
                        Gradient(colors: [tint.opacity(0.20), tint.opacity(0.01)]),
                        startPoint: CGPoint(x: 0, y: plot.minY),
                        endPoint: CGPoint(x: 0, y: plot.maxY)
                    )
                )

                var line = Path()
                line.move(to: first)
                for pt in points.dropFirst() {
                    line.addLine(to: pt)
                }
                context.stroke(
                    line,
                    with: .color(tint.opacity(0.95)),
                    style: StrokeStyle(lineWidth: 1.3, lineCap: .round, lineJoin: .round)
                )
            }

            if let last = points.last {
                let radius: CGFloat = 1.9
                context.fill(
                    Path(ellipseIn: CGRect(
                        x: last.x - radius,
                        y: last.y - radius,
                        width: radius * 2,
                        height: radius * 2
                    )),
                    with: .color(tint)
                )
            }
        }
        .accessibilityHidden(true)
    }
}

// MARK: - Relative copy

enum QuotaHistoryCopy {
    static func after(_ date: Date, now: Date) -> String {
        let interval = date.timeIntervalSince(now)
        if interval <= 0 { return "现在" }
        let minutes = max(1, Int(interval / 60))
        if minutes < 60 { return "约 \(minutes) 分钟后" }
        let hours = minutes / 60
        let remainder = minutes % 60
        if hours < 24 {
            return remainder == 0
                ? "约 \(hours) 小时后"
                : "约 \(hours) 小时 \(remainder) 分钟后"
        }
        let days = hours / 24
        return "约 \(days) 天后"
    }
}
