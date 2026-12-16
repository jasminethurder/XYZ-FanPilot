import SwiftUI
import SMCKit

/// 270° ring gauge: actual RPM arc, target tick, fan speed in the middle.
/// No implicit animations: values change once per refresh, and animating every change meant
/// redrawing the gradient ring at the display's refresh rate most of the time.
struct FanGauge: View {
    let fan: FanInfo
    var commanded: Double?
    var diameter: CGFloat = 150
    var lineWidth: CGFloat = 13

    private let sweep = 0.75

    private func fraction(_ rpm: Double) -> Double {
        guard fan.maxRPM > 0 else { return 0 }
        return min(max(rpm / fan.maxRPM, 0), 1)
    }

    var body: some View {
        let actual = fraction(fan.actualRPM)
        let target = fraction(commanded ?? fan.targetRPM)
        ZStack {
            Circle()
                .trim(from: 0, to: sweep)
                .stroke(Color.primary.opacity(0.08), style: StrokeStyle(lineWidth: lineWidth, lineCap: .round))
                .rotationEffect(.degrees(135))

            // Hardware minimum marker
            Circle()
                .trim(from: 0, to: sweep * fraction(fan.minRPM))
                .stroke(Color.primary.opacity(0.06), style: StrokeStyle(lineWidth: lineWidth, lineCap: .butt))
                .rotationEffect(.degrees(135))

            if actual > 0 {
                Circle()
                    .trim(from: 0, to: max(sweep * actual, 0.001))
                    .stroke(Theme.fanGradient, style: StrokeStyle(lineWidth: lineWidth, lineCap: .round))
                    .rotationEffect(.degrees(135))
            }

            // Target tick
            if target > 0 {
                Capsule()
                    .fill(Color.primary.opacity(0.75))
                    .frame(width: 3, height: lineWidth + 8)
                    .offset(y: -diameter / 2)
                    .rotationEffect(.degrees(-135 + 270 * target))
            }

            VStack(spacing: 2) {
                FanIcon(rpm: fan.actualRPM, fraction: fan.fraction, size: diameter * 0.15)
                Text(formatRPM(fan.actualRPM))
                    .font(.system(size: diameter * 0.17, weight: .semibold, design: .rounded))
                    .monospacedDigit()
                Text(fan.actualRPM < 1 ? "已停转" : "RPM")
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(.secondary)
            }
        }
        .frame(width: diameter, height: diameter)
        .padding(lineWidth / 2 + 4)
    }
}

/// Compact horizontal bar used in the menu bar panel.
struct FanBar: View {
    let fan: FanInfo
    var body: some View {
        GeometryReader { geo in
            let f = fan.maxRPM > 0 ? min(max(fan.actualRPM / fan.maxRPM, 0), 1) : 0
            ZStack(alignment: .leading) {
                Capsule().fill(Color.primary.opacity(0.08))
                if f > 0 {
                    Capsule()
                        .fill(LinearGradient(colors: [Theme.fanLoad(0), Theme.fanLoad(f)], startPoint: .leading, endPoint: .trailing))
                        .frame(width: max(geo.size.width * f, 6))
                }
            }
        }
        .frame(height: 6)
    }
}
