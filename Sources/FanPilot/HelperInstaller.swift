import Foundation
import SMCKit

/// Installs / removes the root helper as a launchd daemon.
/// Uses `osascript … with administrator privileges`, so macOS shows its own password dialog.
enum HelperInstaller {
    enum InstallError: Error, CustomStringConvertible {
        case helperMissing(String)
        case cancelled
        case failed(String)

        var description: String {
            switch self {
            case .helperMissing(let p): return "找不到助手程序: \(p)"
            case .cancelled: return "已取消授权"
            case .failed(let m): return "安装失败: \(m)"
            }
        }
    }

    static var bundledHelper: URL {
        Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/fanpilot-helper")
    }

    static func launchdPlist(uid: uid_t) -> String {
        """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0">
        <dict>
            <key>Label</key>
            <string>\(HelperConstants.label)</string>
            <key>ProgramArguments</key>
            <array>
                <string>\(HelperConstants.installedBinary)</string>
                <string>--allowed-uid</string>
                <string>\(uid)</string>
            </array>
            <key>RunAtLoad</key>
            <true/>
            <key>KeepAlive</key>
            <true/>
            <key>ProcessType</key>
            <string>Interactive</string>
            <key>StandardOutPath</key>
            <string>\(HelperConstants.logPath)</string>
            <key>StandardErrorPath</key>
            <string>\(HelperConstants.logPath)</string>
        </dict>
        </plist>
        """
    }

    static func shellQuote(_ s: String) -> String {
        "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    static func install() async throws {
        let helper = bundledHelper
        guard FileManager.default.isExecutableFile(atPath: helper.path) else {
            throw InstallError.helperMissing(helper.path)
        }
        let work = FileManager.default.temporaryDirectory.appendingPathComponent("fanpilot-install-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: work) }

        let plistURL = work.appendingPathComponent("helper.plist")
        try launchdPlist(uid: getuid()).write(to: plistURL, atomically: true, encoding: .utf8)

        let label = HelperConstants.label
        let bin = HelperConstants.installedBinary
        let plist = HelperConstants.launchdPlist
        let script = """
        set -e
        /bin/launchctl bootout system/\(label) 2>/dev/null || true
        /bin/mkdir -p /Library/PrivilegedHelperTools
        /bin/cp -f \(shellQuote(helper.path)) \(shellQuote(bin))
        /usr/sbin/chown root:wheel \(shellQuote(bin))
        /bin/chmod 755 \(shellQuote(bin))
        /bin/cp -f \(shellQuote(plistURL.path)) \(shellQuote(plist))
        /usr/sbin/chown root:wheel \(shellQuote(plist))
        /bin/chmod 644 \(shellQuote(plist))
        /bin/launchctl bootstrap system \(shellQuote(plist))
        """
        try await runPrivileged(script: script, in: work)
    }

    static func uninstall() async throws {
        let work = FileManager.default.temporaryDirectory.appendingPathComponent("fanpilot-uninstall-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: work) }
        let script = """
        /bin/launchctl bootout system/\(HelperConstants.label) 2>/dev/null || true
        /bin/rm -f \(shellQuote(HelperConstants.launchdPlist)) \(shellQuote(HelperConstants.installedBinary)) \(shellQuote(HelperConstants.socketPath))
        """
        try await runPrivileged(script: script, in: work)
    }

    private static func runPrivileged(script: String, in dir: URL) async throws {
        let scriptURL = dir.appendingPathComponent("run.sh")
        try script.write(to: scriptURL, atomically: true, encoding: .utf8)
        let shellCommand = "/bin/sh " + shellQuote(scriptURL.path)
        let escaped = shellCommand.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
        let apple = "do shell script \"\(escaped)\" with prompt \"XYZ FanPilot 需要管理员权限来安装风扇控制助手。\" with administrator privileges"

        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
            p.arguments = ["-e", apple]
            let err = Pipe()
            p.standardError = err
            p.standardOutput = Pipe()
            p.terminationHandler = { proc in
                let msg = String(data: err.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?
                    .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                if proc.terminationStatus == 0 { cont.resume() }
                else if msg.contains("-128") { cont.resume(throwing: InstallError.cancelled) }
                else { cont.resume(throwing: InstallError.failed(msg)) }
            }
            do { try p.run() } catch { cont.resume(throwing: InstallError.failed("\(error)")) }
        }
    }
}
