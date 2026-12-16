import Foundation

public enum FanMode: String, Codable, Sendable {
    case auto
    case manual
}

private func fanModeKey(_ index: Int, smc: SMC) -> String? {
    // The spelling is hardware-dependent and SMC keys are case-sensitive.
    ["F\(index)Md", "F\(index)md"].first { smc.hasKey($0) }
}

private enum FanControlError: Error, CustomStringConvertible {
    case modeUnavailable(Int)
    case manualModeNotApplied(Int)

    var description: String {
        switch self {
        case .modeUnavailable(let index): return "找不到风扇 \(index + 1) 的控制模式字段"
        case .manualModeNotApplied(let index): return "风扇 \(index + 1) 未切换到手动模式"
        }
    }
}

public struct FanInfo: Codable, Identifiable, Hashable, Sendable {
    public var id: Int { index }
    public let index: Int
    public var actualRPM: Double
    public var targetRPM: Double
    public var minRPM: Double
    public var maxRPM: Double
    public var mode: FanMode

    public init(index: Int, actualRPM: Double, targetRPM: Double, minRPM: Double, maxRPM: Double, mode: FanMode) {
        self.index = index
        self.actualRPM = actualRPM
        self.targetRPM = targetRPM
        self.minRPM = minRPM
        self.maxRPM = maxRPM
        self.mode = mode
    }

    /// 0...1 position of the actual speed inside the fan's [min, max] range.
    public var fraction: Double {
        guard maxRPM > minRPM else { return 0 }
        return min(max((actualRPM - minRPM) / (maxRPM - minRPM), 0), 1)
    }

    /// The target field may update asynchronously or follow the actual speed.
    public func confirmsTarget(_ rpm: Double) -> Bool {
        mode == .manual && (abs(targetRPM - rpm) <= 50 || abs(actualRPM - rpm) <= 100)
    }
}

/// Reads fan state. Works without root.
public struct FanReader {
    public let smc: SMC

    public init(smc: SMC) { self.smc = smc }

    public func fanCount() -> Int { Int(smc.readDouble("FNum") ?? 0) }

    /// The raw mode fields of fan `i` for the helper log, e.g. "F0Md=3 Ftst=1".
    public func modeDiagnostics(_ i: Int) -> String {
        var keys: [String] = []
        if let key = fanModeKey(i, smc: smc) { keys.append(key) }
        keys += ["Ftst", "FS! "].filter { smc.hasKey($0) }
        guard !keys.isEmpty else { return "no fan mode keys" }
        return keys.map { key in
            let value = smc.readDouble(key).map { String(Int($0)) } ?? "?"
            return "\(key.trimmingCharacters(in: .whitespaces))=\(value)"
        }.joined(separator: " ")
    }

    public func mode(of i: Int) -> FanMode {
        if let key = fanModeKey(i, smc: smc) {
            return smc.readDouble(key) == 1 ? .manual : .auto
        }
        if smc.hasKey("FS! ") {
            let mask = Int(smc.readDouble("FS! ") ?? 0)
            return (mask & (1 << i)) != 0 ? .manual : .auto
        }
        return .auto
    }

    public func readFans() -> [FanInfo] {
        (0..<fanCount()).map(readFan)
    }

    public func readFan(_ i: Int) -> FanInfo {
        let range = limits(i)
        return FanInfo(index: i, actualRPM: actualRPM(i), targetRPM: targetRPM(i),
                       minRPM: range.min, maxRPM: range.max, mode: mode(of: i))
    }

    // Single fields, so callers that poll often can skip what they do not need
    // (every SMC read is a round trip to the SMC, ~0.1–0.4 ms on Apple Silicon).

    public func actualRPM(_ i: Int) -> Double { max(smc.readDouble("F\(i)Ac") ?? 0, 0) }

    public func targetRPM(_ i: Int) -> Double { max(smc.readDouble("F\(i)Tg") ?? 0, 0) }

    /// Hardware speed range. It does not change at runtime, so read it once and cache it.
    public func limits(_ i: Int) -> (min: Double, max: Double) {
        (smc.readDouble("F\(i)Mn") ?? 0, smc.readDouble("F\(i)Mx") ?? 0)
    }
}

/// Writes fan state. Every method requires root.
///
/// Some Apple Silicon Macs require the global `Ftst` unlock. Macs with
/// independent per-fan mode keys may allow direct writes. Intel Macs can use `FS! `.
public struct FanWriter {
    public let smc: SMC

    public init(smc: SMC) { self.smc = smc }

    public var needsTestUnlock: Bool { smc.hasKey("Ftst") }

    public func setManual(_ i: Int) throws {
        if let key = fanModeKey(i, smc: smc) {
            if needsTestUnlock, (smc.readDouble("Ftst") ?? 0) != 1 {
                try smc.write("Ftst", value: 1)
            }
            if smc.readDouble(key) != 1 {
                try smc.write(key, value: 1)
            }
        } else if smc.hasKey("FS! ") {
            let mask = Int(smc.readDouble("FS! ") ?? 0)
            if mask & (1 << i) == 0 { try smc.write("FS! ", value: Double(mask | (1 << i))) }
        } else {
            throw FanControlError.modeUnavailable(i)
        }
        guard FanReader(smc: smc).mode(of: i) == .manual else {
            throw FanControlError.manualModeNotApplied(i)
        }
    }

    /// Writes the clamped target. The caller should verify the result on later samples.
    @discardableResult
    public func setTarget(_ i: Int, rpm: Double) throws -> Double {
        let lo = smc.readDouble("F\(i)Mn") ?? 0
        let hi = smc.readDouble("F\(i)Mx") ?? 10_000
        let value = min(max(rpm, lo), hi)
        let targetKey = "F\(i)Tg"
        let wasAutomatic = !needsTestUnlock && FanReader(smc: smc).mode(of: i) == .auto
        do {
            try setManual(i)
            try smc.write(targetKey, value: value)
            return value
        } catch {
            if wasAutomatic { try? setAuto(i, releaseUnlock: false) }
            throw error
        }
    }

    /// Hands fan `i` back to the system. `releaseUnlock` also clears `Ftst` (do this when no fan stays manual).
    ///
    /// On Apple Silicon clearing `Ftst` is what really returns control to macOS (the system then sets
    /// `FxMd` to 3 by itself), so it is attempted even when the per-fan mode write is refused.
    public func setAuto(_ i: Int, releaseUnlock: Bool) throws {
        var modeError: Error?
        if let key = fanModeKey(i, smc: smc) {
            do { try smc.write(key, value: 0) } catch { modeError = error }
        } else if smc.hasKey("FS! ") {
            let mask = Int(smc.readDouble("FS! ") ?? 0)
            try smc.write("FS! ", value: Double(mask & ~(1 << i)))
        }
        if releaseUnlock, needsTestUnlock {
            try smc.write("Ftst", value: 0)
            return
        }
        if let modeError { throw modeError }
    }

    /// Hands every fan back to macOS, releasing the global unlock if present.
    public func releaseAll(fanCount: Int) throws {
        for i in 0..<fanCount { try? setAuto(i, releaseUnlock: false) }
        if needsTestUnlock { try smc.write("Ftst", value: 0) }
    }
}

public extension Error {
    /// The SMC accepted a manual-mode write, but the fan is not in manual mode (yet). On Apple Silicon Macs
    /// with the `Ftst` unlock (tested: M4) this is normal for a few seconds after unlocking, while macOS
    /// hands the fans over; the write has to be repeated until it takes effect.
    var isManualModeNotApplied: Bool {
        if let e = self as? FanControlError, case .manualModeNotApplied = e { return true }
        return false
    }

    /// SMC result 0x82: the SMC refused the command for now. Seen on Apple Silicon for a few seconds
    /// after `Ftst` is set, while thermalmonitord hands the fans over.
    var isTransientSMCRefusal: Bool {
        if let e = self as? SMCError, case .smcResult(_, 0x82) = e { return true }
        return false
    }
}
