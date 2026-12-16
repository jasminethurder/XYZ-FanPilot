import Foundation
import IOKit
import CSMC

// MARK: - FourCC helpers

public extension UInt32 {
    init(fourCC: String) {
        var v: UInt32 = 0
        let bytes = Array(fourCC.utf8)
        for i in 0..<4 { v = (v << 8) | UInt32(i < bytes.count ? bytes[i] : 0x20) }
        self = v
    }

    var fourCCString: String {
        let chars = [UInt8((self >> 24) & 0xFF), UInt8((self >> 16) & 0xFF), UInt8((self >> 8) & 0xFF), UInt8(self & 0xFF)]
        return String(decoding: chars, as: UTF8.self)
    }
}

// MARK: - Errors

public enum SMCError: Error, CustomStringConvertible {
    case openFailed(kern_return_t)
    case keyNotFound(String)
    case ioError(String, kern_return_t)
    case smcResult(String, UInt8)
    case unsupportedType(String, String)
    case notPrivileged

    public var description: String {
        switch self {
        case .openFailed(let kr): return "无法打开 AppleSMC (0x\(String(UInt32(bitPattern: kr), radix: 16)))"
        case .keyNotFound(let k): return "SMC 键不存在: \(k)"
        case .ioError(let k, let kr): return "SMC I/O 错误 \(k) (0x\(String(UInt32(bitPattern: kr), radix: 16)))"
        case .smcResult(let k, let r): return "SMC 返回错误 \(k) result=0x\(String(r, radix: 16))"
        case .unsupportedType(let k, let t): return "不支持的数据类型 \(k): '\(t)'"
        case .notPrivileged: return "写入 SMC 需要 root 权限"
        }
    }
}

// MARK: - Values

public struct SMCKeyInfo: Hashable {
    public let size: UInt32
    public let type: String
    public let attributes: UInt8
}

public struct SMCValue {
    public let key: String
    public let info: SMCKeyInfo
    public let bytes: [UInt8]

    /// Decodes the raw value to a number when the data type is numeric.
    public var doubleValue: Double? { SMCCodec.decode(bytes: bytes, type: info.type) }

    public var hex: String { bytes.map { String(format: "%02x", $0) }.joined(separator: " ") }
}

// MARK: - Codec

public enum SMCCodec {
    public static func decode(bytes b: [UInt8], type: String) -> Double? {
        func be(_ n: Int) -> UInt64 {
            guard b.count >= n else { return 0 }
            var v: UInt64 = 0
            for i in 0..<n { v = (v << 8) | UInt64(b[i]) }
            return v
        }
        switch type {
        case "flt ":
            guard b.count >= 4 else { return nil }
            let bits = UInt32(b[0]) | (UInt32(b[1]) << 8) | (UInt32(b[2]) << 16) | (UInt32(b[3]) << 24)
            let f = Float(bitPattern: bits)
            return f.isFinite ? Double(f) : nil
        case "ui8 ", "flag", "char": return b.isEmpty ? nil : Double(b[0])
        case "ui16": return Double(be(2))
        case "ui32": return Double(be(4))
        case "ui64": return Double(be(8))
        case "si8 ": return b.isEmpty ? nil : Double(Int8(bitPattern: b[0]))
        case "si16": return Double(Int16(bitPattern: UInt16(be(2))))
        case "si32": return Double(Int32(bitPattern: UInt32(be(4))))
        case "ioft":
            // 48.16 unsigned fixed point, little endian
            guard b.count >= 8 else { return nil }
            var v: UInt64 = 0
            for i in (0..<8).reversed() { v = (v << 8) | UInt64(b[i]) }
            return Double(v) / 65536.0
        default:
            // Generic fixed point: fpXY (unsigned) / spXY (signed); X,Y are hex digits, Y = fraction bits
            let chars = Array(type)
            guard chars.count == 4, chars[0] == "f" || chars[0] == "s", chars[1] == "p",
                  let frac = Int(String(chars[3]), radix: 16) else { return nil }
            let raw = UInt16(be(2))
            let divisor = Double(1 << frac)
            if chars[0] == "s" { return Double(Int16(bitPattern: raw)) / divisor }
            return Double(raw) / divisor
        }
    }

    public static func encode(_ value: Double, type: String, size: Int) -> [UInt8]? {
        var out = [UInt8](repeating: 0, count: size)
        switch type {
        case "flt ":
            let bits = Float(value).bitPattern
            guard size >= 4 else { return nil }
            out[0] = UInt8(bits & 0xFF); out[1] = UInt8((bits >> 8) & 0xFF)
            out[2] = UInt8((bits >> 16) & 0xFF); out[3] = UInt8((bits >> 24) & 0xFF)
        case "ui8 ", "flag", "char", "si8 ":
            guard size >= 1 else { return nil }
            out[0] = UInt8(truncatingIfNeeded: Int(value.rounded()))
        case "ui16", "si16":
            guard size >= 2 else { return nil }
            let v = UInt16(truncatingIfNeeded: Int(value.rounded()))
            out[0] = UInt8(v >> 8); out[1] = UInt8(v & 0xFF)
        case "ui32", "si32":
            guard size >= 4 else { return nil }
            let v = UInt32(truncatingIfNeeded: Int(value.rounded()))
            out[0] = UInt8(v >> 24); out[1] = UInt8((v >> 16) & 0xFF); out[2] = UInt8((v >> 8) & 0xFF); out[3] = UInt8(v & 0xFF)
        default:
            let chars = Array(type)
            guard chars.count == 4, chars[0] == "f" || chars[0] == "s", chars[1] == "p",
                  let frac = Int(String(chars[3]), radix: 16), size >= 2 else { return nil }
            let v = UInt16(truncatingIfNeeded: Int((value * Double(1 << frac)).rounded()))
            out[0] = UInt8(v >> 8); out[1] = UInt8(v & 0xFF)
        }
        return out
    }
}

// MARK: - SMC connection

/// A connection to the AppleSMC user client. Reading works for any user, writing requires root.
public final class SMC: @unchecked Sendable {
    private var conn: io_connect_t = 0
    private var infoCache: [UInt32: SMCKeyInfo] = [:]
    private var missingKeys: Set<UInt32> = []
    private let lock = NSLock()

    public init() throws {
        let kr = CSMCOpen(&conn)
        guard kr == kIOReturnSuccess else { throw SMCError.openFailed(kr) }
    }

    deinit { CSMCClose(conn) }

    public func keyInfo(_ key: String) -> SMCKeyInfo? {
        lock.lock(); defer { lock.unlock() }
        return keyInfoLocked(UInt32(fourCC: key))
    }

    private func keyInfoLocked(_ code: UInt32) -> SMCKeyInfo? {
        if let cached = infoCache[code] { return cached }
        if missingKeys.contains(code) { return nil }
        var raw = CSMCKeyInfo()
        var result: UInt8 = 0
        guard CSMCGetKeyInfo(conn, code, &raw, &result) == kIOReturnSuccess, raw.dataSize > 0 else {
            missingKeys.insert(code)
            return nil
        }
        let info = SMCKeyInfo(size: raw.dataSize, type: raw.dataType.fourCCString, attributes: raw.attributes)
        infoCache[code] = info
        return info
    }

    public func hasKey(_ key: String) -> Bool { keyInfo(key) != nil }

    public func read(_ key: String) throws -> SMCValue {
        lock.lock(); defer { lock.unlock() }
        let code = UInt32(fourCC: key)
        guard let info = keyInfoLocked(code) else { throw SMCError.keyNotFound(key) }
        var bytes = [UInt8](repeating: 0, count: 32)
        var result: UInt8 = 0
        let kr = CSMCReadKey(conn, code, info.size, &bytes, &result)
        if kr == CSMC_ERR_SMC_RESULT { throw SMCError.smcResult(key, result) }
        guard kr == kIOReturnSuccess else { throw SMCError.ioError(key, kr) }
        return SMCValue(key: key, info: info, bytes: Array(bytes.prefix(Int(info.size))))
    }

    public func readDouble(_ key: String) -> Double? {
        (try? read(key))?.doubleValue
    }

    public func write(_ key: String, bytes: [UInt8]) throws {
        lock.lock(); defer { lock.unlock() }
        let code = UInt32(fourCC: key)
        guard let info = keyInfoLocked(code) else { throw SMCError.keyNotFound(key) }
        var padded = bytes
        if padded.count < Int(info.size) { padded += [UInt8](repeating: 0, count: Int(info.size) - padded.count) }
        var result: UInt8 = 0
        let kr = CSMCWriteKey(conn, code, info.size, padded, &result)
        if kr == CSMC_ERR_SMC_RESULT { throw SMCError.smcResult(key, result) }
        if kr == kIOReturnNotPrivileged { throw SMCError.notPrivileged }
        guard kr == kIOReturnSuccess else { throw SMCError.ioError(key, kr) }
    }

    /// Encodes `value` according to the key's own data type and writes it.
    public func write(_ key: String, value: Double) throws {
        guard let info = keyInfo(key) else { throw SMCError.keyNotFound(key) }
        guard let bytes = SMCCodec.encode(value, type: info.type, size: Int(info.size)) else {
            throw SMCError.unsupportedType(key, info.type)
        }
        try write(key, bytes: bytes)
    }

    /// Enumerates every key the SMC exposes.
    public func allKeys() -> [String] {
        lock.lock(); defer { lock.unlock() }
        var count: UInt32 = 0
        guard CSMCKeyCount(conn, &count) == kIOReturnSuccess else { return [] }
        var keys: [String] = []
        keys.reserveCapacity(Int(count))
        for i in 0..<count {
            var code: UInt32 = 0
            if CSMCKeyAtIndex(conn, i, &code) == kIOReturnSuccess { keys.append(code.fourCCString) }
        }
        return keys
    }
}
