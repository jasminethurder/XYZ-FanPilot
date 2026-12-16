import SwiftUI

/// SwiftUI's view state. In the macOS 27 SDK `@State` is a macro whose implementation ships only
/// with Xcode, so it cannot be expanded by the Command Line Tools; the property-wrapper type itself
/// still works everywhere, so views use it through this alias.
typealias ViewState = SwiftUI.State

enum Theme {
    /// Cool → hot colour ramp used for every temperature in the app.
    static func temperature(_ celsius: Double) -> Color {
        let stops: [(Double, Double)] = [   // (°C, hue)
            (30, 0.53), (45, 0.42), (58, 0.30), (70, 0.14), (82, 0.07), (95, 0.0),
        ]
        let t = min(max(celsius, stops.first!.0), stops.last!.0)
        for (a, b) in zip(stops, stops.dropFirst()) where t <= b.0 {
            let f = (t - a.0) / (b.0 - a.0)
            return Color(hue: a.1 + (b.1 - a.1) * f, saturation: 0.78, brightness: 0.92)
        }
        return Color(hue: 0, saturation: 0.78, brightness: 0.92)
    }

    /// Colour for a 0…1 fan load.
    static func fanLoad(_ fraction: Double) -> Color {
        temperature(35 + fraction * 60)
    }

    static let fanGradient = AngularGradient(
        colors: [Color(hue: 0.53, saturation: 0.8, brightness: 0.95),
                 Color(hue: 0.33, saturation: 0.75, brightness: 0.9),
                 Color(hue: 0.13, saturation: 0.85, brightness: 0.95),
                 Color(hue: 0.0, saturation: 0.8, brightness: 0.95)],
        center: .center, startAngle: .degrees(0), endAngle: .degrees(270))

    static let seriesColors: [String: Color] = [
        "CPU 最高": Color(hue: 0.02, saturation: 0.75, brightness: 0.95),
        "CPU 平均": Color(hue: 0.08, saturation: 0.75, brightness: 0.95),
        "GPU 最高": Color(hue: 0.78, saturation: 0.55, brightness: 0.9),
        "SSD": Color(hue: 0.55, saturation: 0.7, brightness: 0.9),
        "电池": Color(hue: 0.33, saturation: 0.65, brightness: 0.8),
    ]

    static let fanSeriesColors: [Color] = [
        Color(hue: 0.55, saturation: 0.75, brightness: 0.95),
        Color(hue: 0.47, saturation: 0.7, brightness: 0.8),
        Color(hue: 0.62, saturation: 0.6, brightness: 0.9),
        Color(hue: 0.40, saturation: 0.6, brightness: 0.8),
    ]
}

func formatTemp(_ value: Double?, decimals: Int = 0) -> String {
    guard let value else { return "--" }
    return String(format: "%.\(decimals)f°", value)
}

func formatRPM(_ value: Double?) -> String {
    guard let value else { return "--" }
    return Int(value.rounded()).formatted(.number.grouping(.automatic))
}

// MARK: - Card

/// Flat card: a fill and a hairline border. (No drop shadow: its blur has to be recomputed on the
/// CPU every time the card's contents change, i.e. on every refresh.)
struct CardBackground: ViewModifier {
    var padding: CGFloat = 16

    func body(content: Content) -> some View {
        content
            .padding(padding)
            .background(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(Color(nsColor: .controlBackgroundColor))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.08))
            )
    }
}

extension View {
    func card(padding: CGFloat = 16) -> some View { modifier(CardBackground(padding: padding)) }
}

struct SectionTitle: View {
    let title: String
    var symbol: String?
    var body: some View {
        HStack(spacing: 6) {
            if let symbol { Image(systemName: symbol).foregroundStyle(.secondary) }
            Text(title).font(.headline)
        }
    }
}

// MARK: - Fan icon

/// Fan glyph tinted by load. Deliberately static: a spinning fan meant redrawing at 30 fps forever,
/// which on its own kept a CPU core busy.
struct FanIcon: View {
    var rpm: Double
    /// 0…1 position inside the fan's speed range (for the tint).
    var fraction: Double
    var size: CGFloat = 14

    var body: some View {
        Image(systemName: rpm < 1 ? "fanblades" : "fanblades.fill")
            .font(.system(size: size))
            .foregroundStyle(rpm < 1 ? Color.secondary : Theme.fanLoad(fraction))
            .frame(width: size * 1.25, height: size * 1.25)
    }
}

// MARK: - Sparkline

struct Sparkline: View {
    var values: [Double]
    var color: Color

    var body: some View {
        Canvas { ctx, size in
            guard values.count > 1, let lo0 = values.min(), let hi0 = values.max() else { return }
            let lo = lo0 - 0.5, span = max(hi0 + 0.5 - lo, 1)
            let step = size.width / CGFloat(values.count - 1)
            var line = Path()
            for (i, v) in values.enumerated() {
                let p = CGPoint(x: CGFloat(i) * step, y: size.height * (1 - CGFloat((v - lo) / span)))
                if i == 0 { line.move(to: p) } else { line.addLine(to: p) }
            }
            var area = line
            area.addLine(to: CGPoint(x: size.width, y: size.height))
            area.addLine(to: CGPoint(x: 0, y: size.height))
            area.closeSubpath()
            ctx.fill(area, with: .linearGradient(Gradient(colors: [color.opacity(0.22), color.opacity(0)]),
                                                 startPoint: .zero, endPoint: CGPoint(x: 0, y: size.height)))
            ctx.stroke(line, with: .color(color), style: StrokeStyle(lineWidth: 1.5, lineCap: .round, lineJoin: .round))
        }
    }
}

// MARK: - Status chip

struct StatusChip: View {
    let text: String
    let color: Color
    var symbol: String?

    var body: some View {
        HStack(spacing: 5) {
            if let symbol { Image(systemName: symbol) } else { Circle().fill(color).frame(width: 7, height: 7) }
            Text(text)
        }
        .font(.caption.weight(.medium))
        .padding(.horizontal, 9)
        .padding(.vertical, 4)
        .background(Capsule().fill(color.opacity(0.14)))
        .foregroundStyle(color)
    }
}
