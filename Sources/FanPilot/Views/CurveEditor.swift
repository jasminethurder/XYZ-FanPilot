import Charts
import SwiftUI

/// Interactive temperature → fan-speed curve.
///  * drag a point to move it (it stays between its neighbours)
///  * double-click empty space to add a point
///  * right-click a point to delete it
struct CurveEditor: View {
    @Binding var curve: FanCurve
    let minRPM: Double
    let maxRPM: Double
    /// Raw sensor temperature right now.
    var liveTemp: Double?
    /// Temperature after hysteresis (what the controller actually uses).
    var inputTemp: Double?
    /// Current actual fan speed (RPM) for the "actual" marker.
    var actualRPM: Double?

    @ViewState private var dragID: UUID?
    @ViewState private var hoverID: UUID?
    /// Last pointer position, for the context menu. Kept in a box so mouse moves do not redraw the chart.
    @ViewState private var pointer = PointerBox()

    private final class PointerBox { var location: CGPoint? }

    static let maxPoints = 10
    private let domain = FanCurve.tempRange

    private func rpm(_ percent: Double) -> Double { minRPM + (maxRPM - minRPM) * percent / 100 }
    private func percent(forRPM r: Double) -> Double {
        guard maxRPM > minRPM else { return 0 }
        return min(max((r - minRPM) / (maxRPM - minRPM) * 100, 0), 100)
    }

    private struct LinePoint: Identifiable {
        let id: Int
        let temp: Double
        let percent: Double
    }

    private var linePoints: [LinePoint] {
        let pts = curve.sorted
        guard let first = pts.first, let last = pts.last else { return [] }
        var out = [LinePoint(id: -1, temp: domain.lowerBound, percent: first.percent)]
        out += pts.enumerated().map { LinePoint(id: $0.offset, temp: $0.element.temp, percent: $0.element.percent) }
        out.append(LinePoint(id: 999, temp: domain.upperBound, percent: last.percent))
        return out
    }

    var body: some View {
        Chart {
            ForEach(linePoints) { p in
                AreaMark(x: .value("温度", p.temp), y: .value("转速", p.percent))
                    .foregroundStyle(LinearGradient(colors: [Color.accentColor.opacity(0.28), Color.accentColor.opacity(0.02)],
                                                    startPoint: .top, endPoint: .bottom))
                LineMark(x: .value("温度", p.temp), y: .value("转速", p.percent))
                    .foregroundStyle(Color.accentColor)
                    .lineStyle(StrokeStyle(lineWidth: 2.5, lineCap: .round, lineJoin: .round))
            }

            if let liveTemp {
                RuleMark(x: .value("当前温度", min(max(liveTemp, domain.lowerBound), domain.upperBound)))
                    .foregroundStyle(Theme.temperature(liveTemp).opacity(0.8))
                    .lineStyle(StrokeStyle(lineWidth: 1.5, dash: [4, 4]))
                    .annotation(position: .bottom, alignment: .center, spacing: 2) {
                        Text("当前 \(formatTemp(liveTemp, decimals: 1))")
                            .font(.caption2.weight(.semibold))
                            .padding(.horizontal, 5).padding(.vertical, 2)
                            .background(Capsule().fill(Theme.temperature(liveTemp).opacity(0.2)))
                    }
            }

            if let actualRPM, actualRPM > 0, let t = inputTemp ?? liveTemp {
                PointMark(x: .value("温度", min(max(t, domain.lowerBound), domain.upperBound)),
                          y: .value("实际", percent(forRPM: actualRPM)))
                    .symbol {
                        Circle().strokeBorder(Color.secondary, lineWidth: 2).frame(width: 11, height: 11)
                    }
            }

            if let t = inputTemp {
                let pct = curve.percent(at: t)
                PointMark(x: .value("温度", min(max(t, domain.lowerBound), domain.upperBound)), y: .value("目标", pct))
                    .symbol {
                        Circle().fill(Theme.temperature(t)).frame(width: 14, height: 14)
                            .overlay(Circle().strokeBorder(.white, lineWidth: 2))
                            .background(Circle().fill(Theme.temperature(t).opacity(0.25)).frame(width: 24, height: 24))
                    }
                    .annotation(position: .topLeading, spacing: 4) {
                        Text("\(formatRPM(rpm(pct))) RPM")
                            .font(.caption2.weight(.semibold))
                            .padding(.horizontal, 5).padding(.vertical, 2)
                            .background(Capsule().fill(.regularMaterial))
                    }
            }

            ForEach(curve.sorted) { p in
                let active = p.id == dragID || p.id == hoverID
                PointMark(x: .value("温度", p.temp), y: .value("转速", p.percent))
                    .symbol {
                        Circle().fill(Color.accentColor)
                            .frame(width: active ? 18 : 13, height: active ? 18 : 13)
                            .overlay(Circle().strokeBorder(.white, lineWidth: 2.5))
                            .overlay(Circle().strokeBorder(Color.black.opacity(0.15), lineWidth: 0.5))
                    }
                    .annotation(position: p.percent > 80 ? .bottom : .top, spacing: 6) {
                        if active {
                            Text("\(Int(p.temp))°C · \(Int(p.percent))% · \(formatRPM(rpm(p.percent))) RPM")
                                .font(.caption.weight(.semibold))
                                .padding(.horizontal, 7).padding(.vertical, 3)
                                .background(RoundedRectangle(cornerRadius: 6).fill(.regularMaterial))
                                .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Color.primary.opacity(0.1)))
                        }
                    }
            }
        }
        .chartXScale(domain: domain)
        .chartYScale(domain: 0...100)
        .chartXAxis {
            AxisMarks(values: .stride(by: 10)) { v in
                AxisGridLine().foregroundStyle(Color.primary.opacity(0.07))
                AxisTick()
                AxisValueLabel { if let t = v.as(Double.self) { Text("\(Int(t))°") } }
            }
        }
        .chartYAxis {
            AxisMarks(position: .leading, values: [0, 25, 50, 75, 100]) { v in
                AxisGridLine().foregroundStyle(Color.primary.opacity(0.07))
                AxisValueLabel { if let p = v.as(Double.self) { Text(formatRPM(rpm(p))) } }
            }
            AxisMarks(position: .trailing, values: [0, 25, 50, 75, 100]) { v in
                AxisValueLabel { if let p = v.as(Double.self) { Text("\(Int(p))%") } }
            }
        }
        .chartPlotStyle { plot in
            plot.background(
                LinearGradient(colors: stride(from: domain.lowerBound, through: domain.upperBound, by: 10).map { Theme.temperature($0) },
                               startPoint: .leading, endPoint: .trailing)
                    .opacity(0.07)
            )
        }
        .chartOverlay { proxy in
            GeometryReader { geo in
                let plot = proxy.plotFrame.map { geo[$0] } ?? .zero
                Rectangle()
                    .fill(Color.clear)
                    .contentShape(Rectangle())
                    .onTapGesture(count: 2, coordinateSpace: .local) { loc in
                        addPoint(at: loc, proxy: proxy, plot: plot)
                    }
                    .gesture(
                        DragGesture(minimumDistance: 2, coordinateSpace: .local)
                            .onChanged { g in
                                if dragID == nil {
                                    dragID = nearestPoint(to: g.startLocation, proxy: proxy, plot: plot)
                                }
                                guard let id = dragID else { return }
                                move(id, to: g.location, proxy: proxy, plot: plot)
                            }
                            .onEnded { _ in dragID = nil }
                    )
                    .onContinuousHover(coordinateSpace: .local) { phase in
                        switch phase {
                        case .active(let loc):
                            pointer.location = loc
                            if dragID == nil {
                                let id = nearestPoint(to: loc, proxy: proxy, plot: plot)
                                if id != hoverID { hoverID = id }
                            }
                        case .ended:
                            if hoverID != nil { hoverID = nil }
                        }
                    }
                    .contextMenu {
                        if let id = hoverID, curve.points.count > 2 {
                            Button("删除这个点", systemImage: "trash") { remove(id) }
                        }
                        if let loc = pointer.location, curve.points.count < Self.maxPoints {
                            Button("在此处添加点", systemImage: "plus.circle") { addPoint(at: loc, proxy: proxy, plot: plot) }
                        }
                    }
            }
        }
        .padding(.top, 8)
    }

    // MARK: - Editing

    private func nearestPoint(to location: CGPoint, proxy: ChartProxy, plot: CGRect) -> UUID? {
        var best: (UUID, CGFloat)?
        for p in curve.points {
            guard let x = proxy.position(forX: p.temp), let y = proxy.position(forY: p.percent) else { continue }
            let d = hypot(x + plot.minX - location.x, y + plot.minY - location.y)
            if d < 16, d < (best?.1 ?? .infinity) { best = (p.id, d) }
        }
        return best?.0
    }

    private func values(at location: CGPoint, proxy: ChartProxy, plot: CGRect) -> (Double, Double)? {
        guard let t: Double = proxy.value(atX: location.x - plot.minX),
              let p: Double = proxy.value(atY: location.y - plot.minY) else { return nil }
        return (t, p)
    }

    private func move(_ id: UUID, to location: CGPoint, proxy: ChartProxy, plot: CGRect) {
        guard let (t, p) = values(at: location, proxy: proxy, plot: plot) else { return }
        let sorted = curve.sorted
        guard let idx = sorted.firstIndex(where: { $0.id == id }) else { return }
        let lo = idx > 0 ? sorted[idx - 1].temp + 1 : domain.lowerBound
        let hi = idx < sorted.count - 1 ? sorted[idx + 1].temp - 1 : domain.upperBound
        let newTemp = min(max(t.rounded(), lo), hi)
        let newPct = min(max(p.rounded(), 0), 100)
        if let i = curve.points.firstIndex(where: { $0.id == id }) {
            curve.points[i].temp = newTemp
            curve.points[i].percent = newPct
        }
    }

    private func addPoint(at location: CGPoint, proxy: ChartProxy, plot: CGRect) {
        guard curve.points.count < Self.maxPoints,
              let (t, p) = values(at: location, proxy: proxy, plot: plot),
              domain.contains(t) else { return }
        let temp = t.rounded()
        guard !curve.points.contains(where: { abs($0.temp - temp) < 1 }) else { return }
        withAnimation(.snappy) {
            curve.points.append(CurvePoint(temp: temp, percent: min(max(p.rounded(), 0), 100)))
            curve.points.sort { $0.temp < $1.temp }
        }
    }

    private func remove(_ id: UUID) {
        guard curve.points.count > 2 else { return }
        withAnimation(.snappy) { curve.points.removeAll { $0.id == id } }
        hoverID = nil
    }
}

/// Precise numeric editing of the curve points.
struct CurvePointsTable: View {
    @Binding var curve: FanCurve
    let minRPM: Double
    let maxRPM: Double

    private func rpm(_ percent: Double) -> Double { minRPM + (maxRPM - minRPM) * percent / 100 }

    var body: some View {
        let sorted = curve.sorted
        VStack(alignment: .leading, spacing: 8) {
            Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 6) {
                GridRow {
                    Text("#").foregroundStyle(.tertiary)
                    Text("温度").foregroundStyle(.secondary)
                    Text("风扇速度").foregroundStyle(.secondary)
                    Text("转速").foregroundStyle(.secondary)
                    Text("")
                }
                .font(.caption)
                ForEach(Array(sorted.enumerated()), id: \.element.id) { i, point in
                    GridRow {
                        Text("\(i + 1)").foregroundStyle(.tertiary).monospacedDigit()
                        HStack(spacing: 4) {
                            TextField("", value: tempBinding(point.id), format: .number.precision(.fractionLength(0)))
                                .frame(width: 44)
                                .multilineTextAlignment(.trailing)
                            Text("°C").foregroundStyle(.secondary)
                            Stepper("", value: tempBinding(point.id), in: FanCurve.tempRange, step: 1).labelsHidden()
                        }
                        HStack(spacing: 6) {
                            Slider(value: percentBinding(point.id), in: 0...100, step: 1)
                                .frame(width: 160)
                            Text("\(Int(point.percent))%").monospacedDigit().frame(width: 38, alignment: .trailing)
                        }
                        Text("\(formatRPM(rpm(point.percent))) RPM").monospacedDigit().foregroundStyle(.secondary)
                        Button {
                            withAnimation(.snappy) { curve.points.removeAll { $0.id == point.id } }
                        } label: {
                            Image(systemName: "minus.circle.fill")
                        }
                        .buttonStyle(.borderless)
                        .foregroundStyle(.red.opacity(0.8))
                        .disabled(curve.points.count <= 2)
                    }
                    .font(.callout)
                }
            }
            Button {
                addPoint()
            } label: {
                Label("添加控制点", systemImage: "plus.circle")
            }
            .buttonStyle(.borderless)
            .disabled(curve.points.count >= CurveEditor.maxPoints)
        }
    }

    private func tempBinding(_ id: UUID) -> Binding<Double> {
        Binding(
            get: { curve.points.first { $0.id == id }?.temp ?? 0 },
            set: { new in
                guard let i = curve.points.firstIndex(where: { $0.id == id }) else { return }
                let others = curve.points.filter { $0.id != id }.map(\.temp)
                var t = min(max(new.rounded(), FanCurve.tempRange.lowerBound), FanCurve.tempRange.upperBound)
                while others.contains(t) && t < FanCurve.tempRange.upperBound { t += 1 }
                curve.points[i].temp = t
            }
        )
    }

    private func percentBinding(_ id: UUID) -> Binding<Double> {
        Binding(
            get: { curve.points.first { $0.id == id }?.percent ?? 0 },
            set: { new in
                guard let i = curve.points.firstIndex(where: { $0.id == id }) else { return }
                curve.points[i].percent = min(max(new, 0), 100)
            }
        )
    }

    private func addPoint() {
        let s = curve.sorted
        // Insert in the widest temperature gap.
        var best: (Double, Double, Double)? // (temp, percent, gap)
        for (a, b) in zip(s, s.dropFirst()) {
            let gap = b.temp - a.temp
            if gap >= 2, gap > (best?.2 ?? 0) {
                best = (((a.temp + b.temp) / 2).rounded(), ((a.percent + b.percent) / 2).rounded(), gap)
            }
        }
        if best == nil, let last = s.last, last.temp + 5 <= FanCurve.tempRange.upperBound {
            best = (last.temp + 5, min(last.percent + 10, 100), 5)
        }
        guard let (t, p, _) = best else { return }
        withAnimation(.snappy) {
            curve.points.append(CurvePoint(temp: t, percent: p))
            curve.points.sort { $0.temp < $1.temp }
        }
    }
}
