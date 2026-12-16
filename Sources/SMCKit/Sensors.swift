import Foundation

public enum SensorGroup: String, Codable, CaseIterable, Sendable {
    case cpu = "CPU"
    case gpu = "GPU"
    case storage = "存储"
    case battery = "电池"
    case power = "电源与供电"
    case enclosure = "机身与气流"
    case wireless = "无线"
    case other = "其他"

    public var symbol: String {
        switch self {
        case .cpu: return "cpu"
        case .gpu: return "rectangle.3.group"
        case .storage: return "internaldrive"
        case .battery: return "battery.75percent"
        case .power: return "bolt"
        case .enclosure: return "wind"
        case .wireless: return "wifi"
        case .other: return "thermometer.medium"
        }
    }
}

public struct SensorDescriptor: Codable, Hashable, Identifiable, Sendable {
    public var id: String { key }
    public let key: String
    public let name: String
    public let group: SensorGroup

    public init(key: String, name: String, group: SensorGroup) {
        self.key = key
        self.name = name
        self.group = group
    }
}

/// Discovers the temperature sensors exposed by the SMC and gives them readable names.
public struct SensorCatalog {
    public let sensors: [SensorDescriptor]

    /// Plausible range for a real, calibrated temperature sensor.
    public static let plausibleRange: ClosedRange<Double> = 10...130

    public init(smc: SMC) {
        var found: [SensorDescriptor] = []
        for key in smc.allKeys() where key.hasPrefix("T") {
            guard let value = try? smc.read(key),
                  value.info.type == "flt " || value.info.type == "sp78",
                  let v = value.doubleValue, Self.plausibleRange.contains(v) else { continue }
            let (name, group) = Self.describe(key)
            found.append(SensorDescriptor(key: key, name: name, group: group))
        }
        let order = Dictionary(uniqueKeysWithValues: SensorGroup.allCases.enumerated().map { ($1, $0) })
        sensors = found.sorted {
            let a = order[$0.group]!, b = order[$1.group]!
            return a == b ? $0.key < $1.key : a < b
        }
    }

    public init(sensors: [SensorDescriptor]) { self.sensors = sensors }

    private static let known: [String: (String, SensorGroup)] = [
        "TW0P": ("Wi-Fi / 蓝牙模块", .wireless),
        "Ts0P": ("掌托", .enclosure), "TS0P": ("掌托 (右)", .enclosure), "Ts1P": ("掌托 2", .enclosure),
        "TaLP": ("左侧气流 (近端)", .enclosure), "TaRF": ("右侧气流 (远端)", .enclosure),
        "TaLT": ("左侧气流", .enclosure), "TaRT": ("右侧气流", .enclosure),
        "TaLW": ("左侧出风口", .enclosure), "TaRW": ("右侧出风口", .enclosure),
        "TaTP": ("顶部气流", .enclosure),
        "TCHP": ("充电器", .power),
        "TH0a": ("SSD A", .storage), "TH0b": ("SSD B", .storage), "TH0x": ("SSD", .storage),
        "TB0T": ("电池 1", .battery), "TB1T": ("电池 2", .battery), "TB2T": ("电池 3", .battery),
    ]

    public static func describe(_ key: String) -> (String, SensorGroup) {
        if let k = known[key] { return k }
        let chars = Array(key)
        let p2 = String(chars.prefix(2))
        switch p2 {
        case "Tp":
            return key.hasPrefix("Tpx") ? ("CPU 热点 \(key)", .cpu) : ("性能核 \(key)", .cpu)
        case "Te": return key.hasPrefix("Tex") ? ("CPU 热点 \(key)", .cpu) : ("能效核 \(key)", .cpu)
        case "Tg": return ("GPU \(key)", .gpu)
        case "TB": return ("电池 \(key)", .battery)
        case "TH", "TN": return ("SSD \(key)", .storage)
        case "TP": return ("电源管理 \(key)", .power)
        case "TV": return ("供电模块 \(key)", .power)
        case "TC": return ("充电/控制器 \(key)", .power)
        case "Ta": return ("气流 \(key)", .enclosure)
        case "TW": return ("无线 \(key)", .wireless)
        default: return ("传感器 \(key)", .other)
        }
    }
}
