import Foundation

/// Shared between the app and the privileged helper.
public enum HelperConstants {
    public static let label = "com.fanpilot.helper"
    public static let version = "1.2.1"
    public static let socketPath = "/var/run/com.fanpilot.helper.sock"
    public static let installedBinary = "/Library/PrivilegedHelperTools/com.fanpilot.helper"
    public static let launchdPlist = "/Library/LaunchDaemons/com.fanpilot.helper.plist"
    public static let logPath = "/var/log/com.fanpilot.helper.log"
    /// A client that has not said anything for this long is considered dead and its fans go back to auto.
    public static let sessionTimeout: TimeInterval = 12
    /// Above this CPU/GPU temperature the helper overrides the client and runs the fans at full speed.
    public static let failsafeTemperature: Double = 98
    public static let failsafeRelease: Double = 88
}

public struct HelperRequest: Codable, Sendable {
    public enum Command: String, Codable, Sendable {
        case ping
        case status
        case setTarget
        case setAuto
    }

    public var command: Command
    /// Fan index. `nil` with `setAuto` means every fan.
    public var fan: Int?
    public var rpm: Double?

    public init(command: Command, fan: Int? = nil, rpm: Double? = nil) {
        self.command = command
        self.fan = fan
        self.rpm = rpm
    }
}

public struct HelperResponse: Codable, Sendable, CustomStringConvertible {
    public var ok: Bool
    public var error: String?
    public var version: String
    public var fans: [FanInfo]?
    public var controlledFans: [Int]?
    public var failsafeActive: Bool?

    public init(ok: Bool, error: String? = nil, version: String = HelperConstants.version,
                fans: [FanInfo]? = nil, controlledFans: [Int]? = nil, failsafeActive: Bool? = nil) {
        self.ok = ok
        self.error = error
        self.version = version
        self.fans = fans
        self.controlledFans = controlledFans
        self.failsafeActive = failsafeActive
    }

    public var description: String {
        var s = "ok=\(ok) version=\(version)"
        if let error { s += " error=\(error)" }
        if let controlledFans { s += " controlled=\(controlledFans)" }
        if let failsafeActive { s += " failsafe=\(failsafeActive)" }
        for f in fans ?? [] { s += "\n  fan\(f.index) \(Int(f.actualRPM))/\(Int(f.targetRPM)) rpm mode=\(f.mode)" }
        return s
    }
}

public enum HelperClientError: Error, CustomStringConvertible {
    case notRunning
    case io(String)
    case badResponse

    public var description: String {
        switch self {
        case .notRunning: return "助手未运行"
        case .io(let m): return "通信错误: \(m)"
        case .badResponse: return "助手返回了无法解析的数据"
        }
    }
}

/// Blocking client for the helper's Unix-domain socket (newline-delimited JSON).
/// Keeps one persistent connection: the helper ties fan ownership to it, so when this
/// process exits (or crashes) the helper puts the fans back into automatic mode.
public final class HelperClient: @unchecked Sendable {
    private var fd: Int32 = -1
    private var buffer = Data()
    private let lock = NSLock()

    public init() {}
    deinit { closeSocket() }

    public var isConnected: Bool { lock.lock(); defer { lock.unlock() }; return fd >= 0 }

    public func disconnect() {
        lock.lock(); defer { lock.unlock() }
        closeSocket()
    }

    private func closeSocket() {
        if fd >= 0 { close(fd) }
        fd = -1
        buffer.removeAll()
    }

    private func connectSocket() throws {
        let s = socket(AF_UNIX, SOCK_STREAM, 0)
        guard s >= 0 else { throw HelperClientError.io("socket() failed") }
        var on: Int32 = 1
        setsockopt(s, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        var tv = timeval(tv_sec: 3, tv_usec: 0)
        setsockopt(s, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(s, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let path = Array(HelperConstants.socketPath.utf8CString)
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in
            for (i, c) in path.prefix(raw.count - 1).enumerated() { raw[i] = UInt8(bitPattern: c) }
        }
        let rc = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(s, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard rc == 0 else {
            close(s)
            throw HelperClientError.notRunning
        }
        fd = s
    }

    public func send(_ request: HelperRequest) throws -> HelperResponse {
        lock.lock(); defer { lock.unlock() }
        do {
            return try exchange(request)
        } catch HelperClientError.io(_) {
            // Stale connection (helper restarted): reconnect once.
            closeSocket()
            return try exchange(request)
        }
    }

    private func exchange(_ request: HelperRequest) throws -> HelperResponse {
        if fd < 0 { try connectSocket() }
        var payload = try JSONEncoder().encode(request)
        payload.append(0x0A)
        let written = payload.withUnsafeBytes { Darwin.write(fd, $0.baseAddress, $0.count) }
        guard written == payload.count else {
            closeSocket()
            throw HelperClientError.io("write failed (\(errno))")
        }
        while true {
            if let nl = buffer.firstIndex(of: 0x0A) {
                let line = buffer[buffer.startIndex..<nl]
                buffer.removeSubrange(buffer.startIndex...nl)
                guard let resp = try? JSONDecoder().decode(HelperResponse.self, from: Data(line)) else {
                    throw HelperClientError.badResponse
                }
                return resp
            }
            var chunk = [UInt8](repeating: 0, count: 4096)
            let n = Darwin.read(fd, &chunk, chunk.count)
            guard n > 0 else {
                closeSocket()
                throw HelperClientError.io(n == 0 ? "connection closed" : "read failed (\(errno))")
            }
            buffer.append(contentsOf: chunk[0..<n])
        }
    }
}
