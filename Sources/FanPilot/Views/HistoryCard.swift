import SwiftUI

/// Temperature and fan-speed history with hover inspection.
///
/// Drawn with a Canvas (one path per series) rather than Swift Charts, which would build, lay out
/// and render one mark per sample — thousands of marks — on every refresh.
struct HistoryCard: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        let _ = model.historyRevision   // redraw when a new sample arrives
        let end = Date()
        let start = end.addingTimeInterval(-Double(model.config.historyMinutes) * 60)
        let samples = Self.downsample(model.history.samples(since: start), maxPoints: 360)
        let times = samples.map(\.date)

        let temps = HistorySeries.charted.map { s in
            ChartSeries(id: s.rawValue, name: s.source.builtinTitle,
                        color: Theme.seriesColors[s.source.builtinTitle] ?? .gray,
                        values: samples.map { $0.values[s.rawValue] })
        }
        let fans = model.fans.filter { $0.index < HistorySeries.maxFans }.map { fan in
            ChartSeries(id: 100 + fan.index, name: model.fanName(fan.index),
                        color: Theme.fanSeriesColors[fan.index % Theme.fanSeriesColors.count],
                        values: samples.map { $0.values[HistorySeries.fanBase + fan.index] })
        }
        let maxRPM = model.fans.map(\.maxRPM).max() ?? 6000
        let rpmTop = max((maxRPM / 1000).rounded(.up) * 1000, 1000)

        VStack(alignment: .leading, spacing: 14) {
            HStack {
                SectionTitle(title: "历史曲线", symbol: "chart.xyaxis.line")
                Spacer()
                Picker("", selection: $model.config.historyMinutes) {
                    Text("1 分钟").tag(1)
                    Text("5 分钟").tag(5)
                    Text("15 分钟").tag(15)
                    Text("60 分钟").tag(60)
                }
                .pickerStyle(.segmented)
                .frame(width: 300)
            }

            let tempScale = Self.temperatureScale(temps)
            TimeSeriesChart(title: "温度 (°C)", times: times, series: temps,
                            xDomain: start...end, yDomain: tempScale.domain, yTicks: tempScale.ticks,
                            axisLabel: { "\(Int($0))°" },
                            valueLabel: { String(format: "%.1f°", $0) })
                .frame(height: 210)

            TimeSeriesChart(title: "风扇 (RPM)", times: times, series: fans,
                            xDomain: start...end, yDomain: 0...rpmTop,
                            yTicks: stride(from: 0, through: rpmTop, by: rpmTop / 4).map { $0 },
                            axisLabel: { formatRPM($0) },
                            valueLabel: { formatRPM($0) + " RPM" })
                .frame(height: 160)
        }
        .card()
    }

    /// A domain on multiples of 10 °C around the visible values, at least 30 °C tall.
    private static func temperatureScale(_ series: [ChartSeries]) -> (domain: ClosedRange<Double>, ticks: [Double]) {
        let values = series.flatMap(\.values).filter(\.isFinite).map { Double($0) }
        guard let lo = values.min(), let hi = values.max() else { return (20...80, [20, 40, 60, 80]) }
        var bottom = ((lo - 3) / 10).rounded(.down) * 10
        var top = ((hi + 3) / 10).rounded(.up) * 10
        if top - bottom < 30 {
            let pad = ((30 - (top - bottom)) / 20).rounded(.up) * 10
            bottom -= pad
            top += pad
        }
        let step: Double = top - bottom > 60 ? 20 : 10
        return (bottom...top, stride(from: bottom, through: top, by: step).map { $0 })
    }

    /// Averages neighbouring samples so long windows stay cheap to draw.
    private static func downsample(_ samples: [HistoryStore.Sample], maxPoints: Int) -> [HistoryStore.Sample] {
        guard samples.count > maxPoints else { return samples }
        let bucket = Int((Double(samples.count) / Double(maxPoints)).rounded(.up))
        var out: [HistoryStore.Sample] = []
        out.reserveCapacity(samples.count / bucket + 1)
        var i = 0
        while i < samples.count {
            let chunk = samples[i..<min(i + bucket, samples.count)]
            var sum = SIMD16<Float>(repeating: 0)
            var count = SIMD16<Float>(repeating: 0)
            for s in chunk {
                let valid = s.values .== s.values   // false for NaN
                sum += s.values.replacing(with: 0, where: .!valid)
                count += SIMD16<Float>(repeating: 1).replacing(with: 0, where: .!valid)
            }
            let mean = (sum / count).replacing(with: .nan, where: count .== 0)
            out.append(.init(date: chunk[chunk.startIndex + chunk.count / 2].date, values: mean))
            i += bucket
        }
        return out
    }
}

struct ChartSeries: Identifiable {
    let id: Int
    let name: String
    let color: Color
    /// Aligned with the chart's `times`; NaN = no value.
    let values: [Float]
}

/// Minimal multi-line time chart: grid, axis labels, legend, and a hover read-out.
struct TimeSeriesChart: View {
    let title: String
    let times: [Date]
    let series: [ChartSeries]
    let xDomain: ClosedRange<Date>
    let yDomain: ClosedRange<Double>
    let yTicks: [Double]
    let axisLabel: (Double) -> String
    let valueLabel: (Double) -> String

    @ViewState private var hoverX: CGFloat?

    private static let insets = EdgeInsets(top: 6, leading: 46, bottom: 20, trailing: 8)
    /// Lines are broken where samples are further apart than this (sleep, app not running).
    private static let maxGap: TimeInterval = 45

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 12) {
                Text(title).foregroundStyle(.secondary)
                Spacer()
                ForEach(series) { s in
                    HStack(spacing: 4) {
                        Circle().fill(s.color).frame(width: 7, height: 7)
                        Text(s.name)
                    }
                }
            }
            .font(.caption)

            GeometryReader { geo in
                let plot = CGRect(x: Self.insets.leading, y: Self.insets.top,
                                  width: max(geo.size.width - Self.insets.leading - Self.insets.trailing, 1),
                                  height: max(geo.size.height - Self.insets.top - Self.insets.bottom, 1))
                let hover = hoverX.flatMap { nearestIndex(toX: $0, plot: plot) }
                Canvas { ctx, _ in draw(in: ctx, plot: plot, hover: hover) }
                    .overlay(alignment: .topLeading) {
                        if let hover { tooltip(at: hover, plot: plot) }
                    }
                    .contentShape(Rectangle())
                    .onContinuousHover { phase in
                        switch phase {
                        case .active(let p): hoverX = p.x
                        case .ended: hoverX = nil
                        }
                    }
            }
        }
    }

    // MARK: Geometry

    private func x(_ date: Date, _ plot: CGRect) -> CGFloat {
        let span = max(xDomain.upperBound.timeIntervalSince(xDomain.lowerBound), 1)
        return plot.minX + plot.width * CGFloat(date.timeIntervalSince(xDomain.lowerBound) / span)
    }

    private func y(_ value: Double, _ plot: CGRect) -> CGFloat {
        let span = max(yDomain.upperBound - yDomain.lowerBound, 1e-9)
        return plot.maxY - plot.height * CGFloat((value - yDomain.lowerBound) / span)
    }

    private func nearestIndex(toX px: CGFloat, plot: CGRect) -> Int? {
        guard !times.isEmpty, px >= plot.minX - 4, px <= plot.maxX + 4 else { return nil }
        let span = xDomain.upperBound.timeIntervalSince(xDomain.lowerBound)
        let date = xDomain.lowerBound.addingTimeInterval(Double((px - plot.minX) / plot.width) * span)
        var lo = 0, hi = times.count - 1
        while lo < hi {
            let mid = (lo + hi) / 2
            if times[mid] < date { lo = mid + 1 } else { hi = mid }
        }
        if lo > 0, abs(times[lo - 1].timeIntervalSince(date)) < abs(times[lo].timeIntervalSince(date)) { lo -= 1 }
        // Nothing recorded near the cursor (e.g. before the app started).
        return abs(times[lo].timeIntervalSince(date)) <= max(span / 30, Self.maxGap) ? lo : nil
    }

    private var timeTicks: [Date] {
        let span = xDomain.upperBound.timeIntervalSince(xDomain.lowerBound)
        let step: TimeInterval = span <= 90 ? 15 : span <= 400 ? 60 : span <= 1000 ? 180 : 900
        let first = (xDomain.lowerBound.timeIntervalSinceReferenceDate / step).rounded(.up) * step
        return stride(from: first, through: xDomain.upperBound.timeIntervalSinceReferenceDate, by: step)
            .map { Date(timeIntervalSinceReferenceDate: $0) }
    }

    private var timeFormat: Date.FormatStyle {
        let span = xDomain.upperBound.timeIntervalSince(xDomain.lowerBound)
        let base = Date.FormatStyle().hour(.twoDigits(amPM: .omitted)).minute(.twoDigits)
        return span <= 90 ? base.second(.twoDigits) : base
    }

    // MARK: Drawing

    private func draw(in ctx: GraphicsContext, plot: CGRect, hover: Int?) {
        let grid = Color.primary.opacity(0.07)
        for tick in yTicks {
            let py = y(tick, plot)
            var line = Path()
            line.move(to: CGPoint(x: plot.minX, y: py))
            line.addLine(to: CGPoint(x: plot.maxX, y: py))
            ctx.stroke(line, with: .color(grid), lineWidth: 1)
            ctx.draw(Text(axisLabel(tick)).font(.caption2).foregroundStyle(.secondary),
                     at: CGPoint(x: plot.minX - 6, y: py), anchor: .trailing)
        }
        let format = timeFormat
        for tick in timeTicks {
            let px = x(tick, plot)
            var line = Path()
            line.move(to: CGPoint(x: px, y: plot.minY))
            line.addLine(to: CGPoint(x: px, y: plot.maxY))
            ctx.stroke(line, with: .color(grid), lineWidth: 1)
            ctx.draw(Text(tick, format: format).font(.caption2).foregroundStyle(.secondary),
                     at: CGPoint(x: px, y: plot.maxY + 5), anchor: .top)
        }

        var lines = ctx
        lines.clip(to: Path(plot.insetBy(dx: 0, dy: -3)))
        for s in series {
            lines.stroke(path(for: s, plot: plot), with: .color(s.color),
                         style: StrokeStyle(lineWidth: 1.8, lineCap: .round, lineJoin: .round))
        }

        guard let hover else { return }
        let px = x(times[hover], plot)
        var rule = Path()
        rule.move(to: CGPoint(x: px, y: plot.minY))
        rule.addLine(to: CGPoint(x: px, y: plot.maxY))
        ctx.stroke(rule, with: .color(.primary.opacity(0.3)), lineWidth: 1)
        for s in series where s.values[hover].isFinite {
            let center = CGPoint(x: px, y: y(Double(s.values[hover]), plot))
            let dot = Path(ellipseIn: CGRect(x: center.x - 4, y: center.y - 4, width: 8, height: 8))
            ctx.fill(dot, with: .color(s.color))
            ctx.stroke(dot, with: .color(Color(nsColor: .controlBackgroundColor)), lineWidth: 1.5)
        }
    }

    /// Smooth line through the series (curves through the midpoints), broken at gaps.
    private func path(for s: ChartSeries, plot: CGRect) -> Path {
        var path = Path()
        var previous: (point: CGPoint, date: Date)?
        for (i, v) in s.values.enumerated() where v.isFinite {
            let point = CGPoint(x: x(times[i], plot), y: y(Double(v), plot))
            if let prev = previous, times[i].timeIntervalSince(prev.date) <= Self.maxGap {
                let mid = CGPoint(x: (prev.point.x + point.x) / 2, y: (prev.point.y + point.y) / 2)
                path.addQuadCurve(to: mid, control: prev.point)
            } else {
                if let prev = previous { path.addLine(to: prev.point) }
                path.move(to: point)
            }
            previous = (point, times[i])
        }
        if let prev = previous { path.addLine(to: prev.point) }
        return path
    }

    private func tooltip(at index: Int, plot: CGRect) -> some View {
        let px = x(times[index], plot)
        return VStack(alignment: .leading, spacing: 3) {
            Text(times[index], format: .dateTime.hour().minute().second())
                .font(.caption2).foregroundStyle(.secondary)
            ForEach(series) { s in
                let v = s.values[index]
                if v.isFinite {
                    HStack(spacing: 5) {
                        Circle().fill(s.color).frame(width: 6, height: 6)
                        Text(s.name).font(.caption2)
                        Spacer(minLength: 8)
                        Text(valueLabel(Double(v))).font(.caption2.monospacedDigit().weight(.semibold))
                    }
                }
            }
        }
        .padding(8)
        .frame(minWidth: 140)
        .background(RoundedRectangle(cornerRadius: 8).fill(.regularMaterial))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.primary.opacity(0.1)))
        .fixedSize()
        // Beside the cursor line, flipping to the left half when near the right edge.
        .alignmentGuide(.leading) { d in px > plot.midX ? d.width - px + 12 : -(px + 12) }
        .alignmentGuide(.top) { _ in -plot.minY }
    }
}
