import Foundation
import SMCKit

// MARK: - Sensor sources

/// What temperature a fan curve follows: an aggregate or one specific SMC sensor.
enum SensorSource: Codable, Hashable, Identifiable {
    case cpuMax, cpuAvg, gpuMax, gpuAvg, storage, battery, hottest
    case sensor(String)

    static let builtins: [SensorSource] = [.cpuMax, .cpuAvg, .gpuMax, .gpuAvg, .storage, .battery, .hottest]

    var id: String {
        switch self {
        case .sensor(let k): return "sensor:\(k)"
        default: return builtinTitle
        }
    }

    var builtinTitle: String {
        switch self {
        case .cpuMax: return "CPU 最高"
        case .cpuAvg: return "CPU 平均"
        case .gpuMax: return "GPU 最高"
        case .gpuAvg: return "GPU 平均"
        case .storage: return "SSD"
        case .battery: return "电池"
        case .hottest: return "全机最高"
        case .sensor(let k): return k
        }
    }

    var symbol: String {
        switch self {
        case .cpuMax, .cpuAvg: return "cpu"
        case .gpuMax, .gpuAvg: return "rectangle.3.group"
        case .storage: return "internaldrive"
        case .battery: return "battery.75percent"
        case .hottest: return "flame"
        case .sensor: return "thermometer.medium"
        }
    }

    /// Where this source is kept in the history buffer, if it is recorded.
    var historySeries: HistorySeries? {
        switch self {
        case .cpuMax: return .cpuMax
        case .cpuAvg: return .cpuAvg
        case .gpuMax: return .gpuMax
        case .storage: return .storage
        case .battery: return .battery
        case .hottest: return .hottest
        default: return nil
        }
    }
}

// MARK: - Curves

struct CurvePoint: Codable, Hashable, Identifiable {
    var id = UUID()
    /// °C
    var temp: Double
    /// 0…100 % of the fan's [min, max] range
    var percent: Double
}

struct FanCurve: Codable, Hashable {
    var points: [CurvePoint]

    static let tempRange: ClosedRange<Double> = 20...105

    var sorted: [CurvePoint] { points.sorted { $0.temp < $1.temp } }

    /// Linear interpolation; flat before the first and after the last point.
    func percent(at temp: Double) -> Double {
        let pts = sorted
        guard let first = pts.first, let last = pts.last else { return 0 }
        if temp <= first.temp { return first.percent }
        if temp >= last.temp { return last.percent }
        for (a, b) in zip(pts, pts.dropFirst()) where temp >= a.temp && temp <= b.temp {
            let span = b.temp - a.temp
            if span <= 0 { return b.percent }
            return a.percent + (b.percent - a.percent) * (temp - a.temp) / span
        }
        return last.percent
    }

    /// True when the shape matches another curve (ignoring point identities).
    func sameShape(as other: FanCurve) -> Bool {
        let a = sorted, b = other.sorted
        guard a.count == b.count else { return false }
        return zip(a, b).allSatisfy { abs($0.temp - $1.temp) < 0.01 && abs($0.percent - $1.percent) < 0.01 }
    }

    init(points: [CurvePoint]) { self.points = points }

    init(_ pairs: [(Double, Double)]) {
        points = pairs.map { CurvePoint(temp: $0.0, percent: $0.1) }
    }
}

enum CurvePreset: String, CaseIterable, Identifiable {
    case silent, balanced, performance

    var id: String { rawValue }

    var title: String {
        switch self {
        case .silent: return "静音"
        case .balanced: return "均衡"
        case .performance: return "性能"
        }
    }

    var symbol: String {
        switch self {
        case .silent: return "moon.zzz"
        case .balanced: return "dial.medium"
        case .performance: return "hare"
        }
    }

    var curve: FanCurve {
        switch self {
        case .silent: return FanCurve([(50, 0), (65, 12), (78, 35), (88, 70), (96, 100)])
        case .balanced: return FanCurve([(42, 0), (55, 18), (68, 42), (80, 75), (90, 100)])
        case .performance: return FanCurve([(35, 10), (48, 35), (60, 62), (72, 88), (82, 100)])
        }
    }

    /// Quiet presets let macOS stop the fans when the Mac is cool (the curve's 0 % is the fan's
    /// minimum speed, not "off"); the performance preset keeps air moving all the time.
    var idleToAuto: Bool { self != .performance }
}

/// One-click global modes shown on the dashboard and in the menu bar.
enum QuickPreset: String, CaseIterable, Identifiable {
    case auto, silent, balanced, performance, max

    var id: String { rawValue }

    var title: String {
        switch self {
        case .auto: return "系统自动"
        case .silent: return "静音"
        case .balanced: return "均衡"
        case .performance: return "性能"
        case .max: return "全速"
        }
    }

    var symbol: String {
        switch self {
        case .auto: return "apple.logo"
        case .silent: return "moon.zzz.fill"
        case .balanced: return "dial.medium.fill"
        case .performance: return "hare.fill"
        case .max: return "tornado"
        }
    }

    var curvePreset: CurvePreset? {
        switch self {
        case .silent: return .silent
        case .balanced: return .balanced
        case .performance: return .performance
        default: return nil
        }
    }
}

// MARK: - Fan configuration

enum ControlMode: String, Codable, CaseIterable, Identifiable {
    case auto, fixed, curve
    var id: String { rawValue }

    var title: String {
        switch self {
        case .auto: return "系统自动"
        case .fixed: return "固定转速"
        case .curve: return "温度曲线"
        }
    }

    var symbol: String {
        switch self {
        case .auto: return "apple.logo"
        case .fixed: return "gauge.with.dots.needle.50percent"
        case .curve: return "chart.xyaxis.line"
        }
    }
}

struct FanConfig: Codable, Hashable {
    var mode: ControlMode = .auto
    var fixedRPM: Double = 2500
    var curve: FanCurve = CurvePreset.balanced.curve
    var source: SensorSource = .cpuMax
    /// °C the temperature must fall below the last peak before the fan slows down.
    var hysteresis: Double = 3
    /// Maximum RPM change per second when speeding up / slowing down.
    var rampUp: Double = 700
    var rampDown: Double = 150
    /// Seconds the fan keeps the highest recent demand before slowing down (filters CPU temperature spikes).
    var downDelay: Double = 8
    /// Below the first curve point, hand the fan back to macOS (lets the fans stop when idle).
    var idleToAuto: Bool = false

    mutating func apply(_ preset: CurvePreset) {
        curve = preset.curve
        idleToAuto = preset.idleToAuto
    }

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = FanConfig()
        mode = try c.decodeIfPresent(ControlMode.self, forKey: .mode) ?? d.mode
        fixedRPM = try c.decodeIfPresent(Double.self, forKey: .fixedRPM) ?? d.fixedRPM
        curve = try c.decodeIfPresent(FanCurve.self, forKey: .curve) ?? d.curve
        source = try c.decodeIfPresent(SensorSource.self, forKey: .source) ?? d.source
        hysteresis = try c.decodeIfPresent(Double.self, forKey: .hysteresis) ?? d.hysteresis
        rampUp = try c.decodeIfPresent(Double.self, forKey: .rampUp) ?? d.rampUp
        rampDown = try c.decodeIfPresent(Double.self, forKey: .rampDown) ?? d.rampDown
        downDelay = try c.decodeIfPresent(Double.self, forKey: .downDelay) ?? d.downDelay
        idleToAuto = try c.decodeIfPresent(Bool.self, forKey: .idleToAuto) ?? d.idleToAuto
    }
}

struct AppConfig: Codable {
    var linkFans = true
    var shared = FanConfig()
    var perFan: [Int: FanConfig] = [:]
    var refreshInterval: Double = 1
    var menuBarShowTemp = true
    var menuBarShowRPM = true
    var menuBarSource: SensorSource = .cpuMax
    var hideDockIcon = false
    var favorites: [String] = []
    var historyMinutes: Int = 5
    /// Hand the fans back to macOS while the lid is closed (and the Mac stays awake, e.g. on an
    /// external display). Before sleep they are always handed back.
    var releaseOnLidClose = true

    init() {}

    func config(for fan: Int) -> FanConfig {
        linkFans ? shared : (perFan[fan] ?? shared)
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = AppConfig()
        linkFans = try c.decodeIfPresent(Bool.self, forKey: .linkFans) ?? d.linkFans
        shared = try c.decodeIfPresent(FanConfig.self, forKey: .shared) ?? d.shared
        perFan = try c.decodeIfPresent([Int: FanConfig].self, forKey: .perFan) ?? d.perFan
        refreshInterval = try c.decodeIfPresent(Double.self, forKey: .refreshInterval) ?? d.refreshInterval
        menuBarShowTemp = try c.decodeIfPresent(Bool.self, forKey: .menuBarShowTemp) ?? d.menuBarShowTemp
        menuBarShowRPM = try c.decodeIfPresent(Bool.self, forKey: .menuBarShowRPM) ?? d.menuBarShowRPM
        menuBarSource = try c.decodeIfPresent(SensorSource.self, forKey: .menuBarSource) ?? d.menuBarSource
        hideDockIcon = try c.decodeIfPresent(Bool.self, forKey: .hideDockIcon) ?? d.hideDockIcon
        favorites = try c.decodeIfPresent([String].self, forKey: .favorites) ?? d.favorites
        historyMinutes = try c.decodeIfPresent(Int.self, forKey: .historyMinutes) ?? d.historyMinutes
        releaseOnLidClose = try c.decodeIfPresent(Bool.self, forKey: .releaseOnLidClose) ?? d.releaseOnLidClose
    }
}

// MARK: - History

/// Slots of a history sample. Temperatures first, fans from `fanBase` on.
enum HistorySeries: Int, CaseIterable {
    case cpuMax, cpuAvg, gpuMax, storage, battery, hottest

    static let fanBase = 8
    static let maxFans = 8
    /// The temperature lines drawn in the history chart.
    static let charted: [HistorySeries] = [.cpuMax, .cpuAvg, .gpuMax, .storage, .battery]

    var source: SensorSource {
        switch self {
        case .cpuMax: return .cpuMax
        case .cpuAvg: return .cpuAvg
        case .gpuMax: return .gpuMax
        case .storage: return .storage
        case .battery: return .battery
        case .hottest: return .hottest
        }
    }
}

/// Fixed-capacity ring buffer of samples (each sample is 64 bytes inline, NaN = no value).
/// A reference type on purpose: appending never copies the buffer, and views observe
/// `AppModel.historyRevision` instead of the storage itself.
final class HistoryStore {
    struct Sample {
        let date: Date
        let values: SIMD16<Float>
    }

    let capacity: Int
    private var ring: [Sample] = []
    private var start = 0

    init(capacity: Int) {
        self.capacity = capacity
        ring.reserveCapacity(capacity)
    }

    var last: Sample? { ring.isEmpty ? nil : ring[(start + ring.count - 1) % ring.count] }

    func append(_ sample: Sample) {
        if ring.count < capacity {
            ring.append(sample)
        } else {
            ring[start] = sample
            start = (start + 1) % capacity
        }
    }

    /// Samples at or after `cutoff`, oldest first.
    func samples(since cutoff: Date) -> [Sample] {
        let n = ring.count
        guard n > 0 else { return [] }
        var lo = 0, hi = n
        while lo < hi {
            let mid = (lo + hi) / 2
            if ring[(start + mid) % n].date < cutoff { lo = mid + 1 } else { hi = mid }
        }
        return (lo..<n).map { ring[(start + $0) % n] }
    }
}

// MARK: - Runtime data

struct SensorStats {
    var minValue: Double
    var maxValue: Double
    var recent: [Double]
}

enum HelperStatus: Equatable {
    case unknown
    case notInstalled
    case notResponding
    case outdated(String)
    case connected(String)

    var isUsable: Bool {
        if case .connected = self { return true }
        if case .outdated = self { return true }
        return false
    }

    var title: String {
        switch self {
        case .unknown: return "检测中…"
        case .notInstalled: return "未安装助手"
        case .notResponding: return "助手无响应"
        case .outdated(let v): return "助手需要更新 (v\(v))"
        case .connected(let v): return "助手已连接 v\(v)"
        }
    }
}

enum AppSection: String, CaseIterable, Identifiable, Hashable {
    case dashboard, control, sensors, settings
    var id: String { rawValue }

    var title: String {
        switch self {
        case .dashboard: return "概览"
        case .control: return "风扇控制"
        case .sensors: return "传感器"
        case .settings: return "设置"
        }
    }

    var symbol: String {
        switch self {
        case .dashboard: return "gauge.with.dots.needle.67percent"
        case .control: return "fanblades"
        case .sensors: return "thermometer.variable.and.figure"
        case .settings: return "gearshape"
        }
    }
}
