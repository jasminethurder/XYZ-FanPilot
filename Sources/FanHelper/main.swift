// fanpilot-helper — privileged daemon (runs as root via launchd).
//
// Only job: write fan targets to the SMC on behalf of the FanPilot app, safely.
//  * Listens on a Unix socket; only the uid(s) given with --allowed-uid (plus root) may connect.
//  * Every fan it puts into manual mode is owned by one client connection. When that client
//    disconnects, crashes or goes silent for `sessionTimeout`, the fan is handed back to macOS.
//  * Failsafe: if any CPU/GPU sensor reaches `failsafeTemperature`, owned fans run at full speed
//    regardless of what the client asked for, until temperatures drop below `failsafeRelease`.
//  * Before the Mac sleeps, every owned fan is handed back to macOS (and checked) so the fans do not
//    keep running at a manual speed while it sleeps. Targets are ignored until the Mac is awake again.
//  * On SIGTERM (launchctl bootout / uninstall) all fans are returned to automatic mode.

import Foundation
import IOKit
import IOKit.pwr_mgt
import SMCKit

setvbuf(stdout, nil, _IOLBF, 0)

let isoFormatter = ISO8601DateFormatter()
func log(_ message: String) {
    print("[\(isoFormatter.string(from: Date()))] \(message)")
}

// MARK: - Arguments

var allowedUIDs: Set<uid_t> = [0]
do {
    var it = CommandLine.arguments.dropFirst().makeIterator()
    while let arg = it.next() {
        switch arg {
        case "--allowed-uid":
            if let v = it.next(), let uid = UInt32(v) { allowedUIDs.insert(uid) }
        case "--version":
            print(HelperConstants.version); exit(0)
        default:
            log("ignoring unknown argument \(arg)")
        }
    }
}

guard getuid() == 0 else {
    log("fanpilot-helper must run as root")
    exit(1)
}

let smc: SMC
do { smc = try SMC() } catch {
    log("cannot open SMC: \(error)")
    exit(1)
}
let reader = FanReader(smc: smc)
let writer = FanWriter(smc: smc)
let fanCount = reader.fanCount()
/// Hardware limits never change at runtime: read once instead of on every tick.
let fanLimits = (0..<fanCount).map { reader.limits($0) }
let criticalSensors = SensorCatalog(smc: smc).sensors.filter { $0.group == .cpu || $0.group == .gpu }.map(\.key)
let machineModel: String = {
    var size = 0
    guard sysctlbyname("hw.model", nil, &size, nil, 0) == 0, size > 0 else { return "unknown Mac" }
    var buffer = [CChar](repeating: 0, count: size)
    guard sysctlbyname("hw.model", &buffer, &size, nil, 0) == 0 else { return "unknown Mac" }
    return String(cString: buffer)
}()
log("started v\(HelperConstants.version) on \(machineModel): \(fanCount) fan(s), \(criticalSensors.count) CPU/GPU sensors, "
    + "\(fanCount > 0 ? reader.modeDiagnostics(0) : "no fans"), allowed uids \(allowedUIDs.sorted())")

// MARK: - Server

final class Session {
    let fd: Int32
    let uid: uid_t
    var buffer = Data()
    var lastSeen = Date()
    var source: DispatchSourceRead?
    var targetErrors: [Int: String] = [:]

    init(fd: Int32, uid: uid_t) {
        self.fd = fd
        self.uid = uid
    }
}

final class Server {
    private struct PendingTarget {
        let rpm: Double
        let deadline: TimeInterval
        var retryAt: TimeInterval
    }

    /// Ticks between failsafe temperature checks (every tick while the failsafe is active).
    private static let failsafeEvery = 3
    /// Ticks between re-checks of a fan that already reached its target.
    private static let verifyEvery = 3
    /// How long a manual-mode write may be accepted without taking effect before the takeover fails.
    /// Macs with the `Ftst` unlock need a few seconds until macOS hands the fans over (3–10 s on M4).
    private static let handoverTimeout: TimeInterval = 20
    private static let directModeTimeout: TimeInterval = 5

    let queue = DispatchQueue(label: "com.fanpilot.helper")
    private var listenFD: Int32 = -1
    private var acceptSource: DispatchSourceRead?
    private var timer: DispatchSourceTimer?
    private var timerInterval: Int = 0
    private var tickCount = 0
    private var signalSources: [DispatchSourceSignal] = []

    private var sessions: [Int32: Session] = [:]
    /// fan index -> owning session fd
    private var owner: [Int: Int32] = [:]
    /// fan index -> rpm requested by the owner
    private var requested: [Int: Double] = [:]
    private var pendingTargets: [Int: PendingTarget] = [:]
    /// fan index -> target the SMC was last seen running at (skips re-reading it every second)
    private var confirmed: [Int: Double] = [:]
    /// fan index -> uptime until which a not-yet-applied manual-mode write keeps being retried
    private var handoverDeadline: [Int: TimeInterval] = [:]
    private var failsafe = false
    /// After a release on Apple Silicon: until this time, make sure `Ftst` really went back to 0.
    private var releaseVerifyUntil: Date?

    // Sleep handling
    private var sleeping = false
    private var sleepUptime: TimeInterval = 0
    private var powerConnection: io_connect_t = 0
    private var powerNotifier: io_object_t = 0
    private var powerPort: IONotificationPortRef?

    func start() {
        let path = HelperConstants.socketPath
        unlink(path)
        listenFD = socket(AF_UNIX, SOCK_STREAM, 0)
        guard listenFD >= 0 else { log("socket() failed: \(errno)"); exit(1) }

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let cpath = Array(path.utf8CString)
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in
            for (i, c) in cpath.prefix(raw.count - 1).enumerated() { raw[i] = UInt8(bitPattern: c) }
        }
        let rc = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(listenFD, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard rc == 0 else { log("bind() failed: \(errno)"); exit(1) }
        // Access control is done per connection with getpeereid(), so the socket itself can be world-connectable.
        chmod(path, 0o666)
        guard listen(listenFD, 16) == 0 else { log("listen() failed: \(errno)"); exit(1) }
        _ = fcntl(listenFD, F_SETFL, fcntl(listenFD, F_GETFL) | O_NONBLOCK)

        let src = DispatchSource.makeReadSource(fileDescriptor: listenFD, queue: queue)
        src.setEventHandler { [weak self] in self?.acceptClients() }
        src.resume()
        acceptSource = src

        let t = DispatchSource.makeTimerSource(queue: queue)
        t.setEventHandler { [weak self] in self?.tick() }
        timer = t
        updateTimer()
        t.resume()

        for sig in [SIGTERM, SIGINT, SIGHUP] {
            signal(sig, SIG_IGN)
            let s = DispatchSource.makeSignalSource(signal: sig, queue: queue)
            s.setEventHandler { [weak self] in
                log("signal \(sig): returning all fans to automatic mode")
                self?.releaseAll()
                unlink(HelperConstants.socketPath)
                exit(0)
            }
            s.resume()
            signalSources.append(s)
        }

        startPowerNotifications()
    }

    /// One tick per second while fans are controlled; every 5 s when idle (nothing to do but notice
    /// silent clients), so an idle helper hardly ever wakes the CPU.
    private func updateTimer() {
        let interval = owner.isEmpty && releaseVerifyUntil == nil ? 5 : 1
        guard interval != timerInterval, let timer else { return }
        timerInterval = interval
        timer.schedule(deadline: .now() + .seconds(interval), repeating: .seconds(interval),
                       leeway: .milliseconds(interval == 1 ? 250 : 1000))
    }

    // MARK: Connections

    private func acceptClients() {
        while true {
            let cfd = accept(listenFD, nil, nil)
            if cfd < 0 { return }
            var uid: uid_t = 0, gid: gid_t = 0
            guard getpeereid(cfd, &uid, &gid) == 0, allowedUIDs.contains(uid) else {
                log("rejected connection from uid \(uid)")
                close(cfd)
                continue
            }
            var on: Int32 = 1
            setsockopt(cfd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
            _ = fcntl(cfd, F_SETFL, fcntl(cfd, F_GETFL) | O_NONBLOCK)

            let session = Session(fd: cfd, uid: uid)
            let src = DispatchSource.makeReadSource(fileDescriptor: cfd, queue: queue)
            src.setEventHandler { [weak self, weak session] in
                guard let self, let session else { return }
                self.readFrom(session)
            }
            src.setCancelHandler { close(cfd) }
            session.source = src
            sessions[cfd] = session
            src.resume()
            log("client connected (fd \(cfd), uid \(uid))")
        }
    }

    private func readFrom(_ session: Session) {
        var chunk = [UInt8](repeating: 0, count: 4096)
        while true {
            let n = read(session.fd, &chunk, chunk.count)
            if n > 0 {
                session.buffer.append(contentsOf: chunk[0..<n])
                if session.buffer.count > 64 * 1024 { closeSession(session, reason: "oversized message"); return }
                continue
            }
            if n == 0 { closeSession(session, reason: "disconnected"); return }
            if errno == EAGAIN || errno == EWOULDBLOCK { break }
            closeSession(session, reason: "read error \(errno)")
            return
        }
        while let nl = session.buffer.firstIndex(of: 0x0A) {
            let line = Data(session.buffer[session.buffer.startIndex..<nl])
            session.buffer.removeSubrange(session.buffer.startIndex...nl)
            session.lastSeen = Date()
            let response: HelperResponse
            if let request = try? JSONDecoder().decode(HelperRequest.self, from: line) {
                response = handle(request, from: session)
            } else {
                response = HelperResponse(ok: false, error: "bad request")
            }
            send(response, to: session)
        }
        updateTimer()
    }

    private func send(_ response: HelperResponse, to session: Session) {
        guard var data = try? JSONEncoder().encode(response) else { return }
        data.append(0x0A)
        var offset = 0
        var attempts = 0
        while offset < data.count && attempts < 100 {
            let n = data.withUnsafeBytes { write(session.fd, $0.baseAddress! + offset, $0.count - offset) }
            if n > 0 { offset += n } else if errno == EAGAIN { attempts += 1; usleep(1000) } else { break }
        }
    }

    private func closeSession(_ session: Session, reason: String) {
        guard sessions.removeValue(forKey: session.fd) != nil else { return }
        log("client fd \(session.fd) \(reason)")
        let owned = owner.filter { $0.value == session.fd }.map(\.key)
        for fan in owned.sorted() { release(fan) }
        session.source?.cancel()
    }

    // MARK: Commands

    private var controlledFans: [Int] {
        owner.keys.filter { pendingTargets[$0] == nil && reader.mode(of: $0) == .manual }.sorted()
    }

    private func handle(_ request: HelperRequest, from session: Session) -> HelperResponse {
        switch request.command {
        case .ping:
            return HelperResponse(ok: true, controlledFans: controlledFans, failsafeActive: failsafe)

        case .status:
            return HelperResponse(ok: true, fans: reader.readFans(), controlledFans: controlledFans, failsafeActive: failsafe)

        case .setTarget:
            guard let fan = request.fan, (0..<fanCount).contains(fan), let rpm = request.rpm, rpm.isFinite else {
                return HelperResponse(ok: false, error: "invalid fan or rpm")
            }
            if sleeping {
                // The fans stay with macOS until the Mac is awake; the client resends after waking.
                return HelperResponse(ok: true, controlledFans: controlledFans, failsafeActive: failsafe)
            }
            if let error = session.targetErrors[fan] {
                return HelperResponse(ok: false, error: error, controlledFans: controlledFans, failsafeActive: failsafe)
            }
            if let prev = owner[fan], prev != session.fd {
                log("fan \(fan) taken over by fd \(session.fd)")
                pendingTargets.removeValue(forKey: fan)
            }
            if owner.isEmpty { log("taking control (fan \(fan) -> \(Int(rpm)) rpm; \(reader.modeDiagnostics(fan)))") }
            owner[fan] = session.fd
            requested[fan] = rpm
            releaseVerifyUntil = nil
            return HelperResponse(ok: true, controlledFans: controlledFans, failsafeActive: failsafe)

        case .setAuto:
            let fans = request.fan.map { [$0] } ?? Array(0..<fanCount)
            var errors: [String] = []
            for fan in fans where (0..<fanCount).contains(fan) {
                session.targetErrors.removeValue(forKey: fan)
                if let e = release(fan, force: true) { errors.append(e) }
            }
            return HelperResponse(ok: errors.isEmpty, error: errors.isEmpty ? nil : errors.joined(separator: "; "),
                                  controlledFans: controlledFans, failsafeActive: failsafe)
        }
    }

    private func clamp(_ fan: Int, _ rpm: Double) -> Double {
        let lo = fanLimits[fan].min
        let hi = fanLimits[fan].max > 0 ? fanLimits[fan].max : rpm
        return failsafe ? hi : min(max(rpm, lo), hi)
    }

    private func failTarget(_ fan: Int, message: String) {
        pendingTargets.removeValue(forKey: fan)
        handoverDeadline.removeValue(forKey: fan)
        log(message)
        guard let fd = owner[fan] else { return }
        let releaseError = release(fan)
        let detail = releaseError.map { "。恢复系统控制失败：\($0)" } ?? ""
        sessions[fd]?.targetErrors[fan] = message + detail
    }

    /// A manual-mode write the SMC accepted without applying it. Keeps retrying on later ticks until the
    /// fan's handover deadline; on `Ftst` Macs macOS needs a few seconds to let go of the fans, and until
    /// then a write can be accepted without effect instead of being refused with 0x82.
    private func awaitingHandover(_ fan: Int, _ error: Error, now: TimeInterval) -> Bool {
        guard error.isManualModeNotApplied else { return false }
        if let deadline = handoverDeadline[fan] { return now < deadline }
        let timeout = writer.needsTestUnlock ? Self.handoverTimeout : Self.directModeTimeout
        handoverDeadline[fan] = now + timeout
        log("fan \(fan): manual mode not applied yet, retrying for up to \(Int(timeout)) s (\(reader.modeDiagnostics(fan)))")
        return true
    }

    private func failureMessage(_ fan: Int, _ error: Error) -> String {
        guard error.isManualModeNotApplied else { return "风扇 \(fan + 1)：\(error)" }
        log("fan \(fan): gave up waiting for manual mode (\(reader.modeDiagnostics(fan)))")
        return "风扇 \(fan + 1) 未切换到手动模式：macOS 一直没有交出风扇控制。切到系统自动后可重试"
    }

    /// Fan state without the hardware limits (cached in `fanLimits`): three SMC reads instead of five.
    private func fanState(_ fan: Int) -> FanInfo {
        FanInfo(index: fan, actualRPM: reader.actualRPM(fan), targetRPM: reader.targetRPM(fan),
                minRPM: fanLimits[fan].min, maxRPM: fanLimits[fan].max, mode: reader.mode(of: fan))
    }

    private func reconcile(fan: Int, target: Double, now: TimeInterval) {
        let state = fanState(fan)
        if var pending = pendingTargets[fan], !failsafe || pending.rpm == target {
            if state.confirmsTarget(pending.rpm) {
                pendingTargets.removeValue(forKey: fan)
            } else {
                if now >= pending.deadline {
                    failTarget(fan, message: "风扇 \(fan + 1) 未达到 \(Int(pending.rpm)) RPM（实测 \(Int(state.actualRPM)) RPM）。切到系统自动后可重试")
                } else if now >= pending.retryAt {
                    pending.retryAt = now + 2
                    pendingTargets[fan] = pending
                    do { try writer.setTarget(fan, rpm: pending.rpm); handoverDeadline.removeValue(forKey: fan) }
                    catch where error.isTransientSMCRefusal || awaitingHandover(fan, error, now: now) { }
                    catch { failTarget(fan, message: failureMessage(fan, error)) }
                }
                return
            }
        } else {
            // A thermal override supersedes a lower target still being checked.
            pendingTargets.removeValue(forKey: fan)
        }
        guard !state.confirmsTarget(target) else {
            confirmed[fan] = target
            return
        }
        confirmed.removeValue(forKey: fan)
        do {
            let sentRPM = try writer.setTarget(fan, rpm: target)
            handoverDeadline.removeValue(forKey: fan)
            // On `Ftst` Macs macOS may still reset the mode once during the handover; allow for the retries.
            let settle: TimeInterval = writer.needsTestUnlock ? Self.handoverTimeout : 8
            pendingTargets[fan] = PendingTarget(rpm: sentRPM, deadline: now + settle, retryAt: now + 2)
        } catch where error.isTransientSMCRefusal || awaitingHandover(fan, error, now: now) {
            // Refused (0x82) or accepted without effect while macOS hands the fans over: retry next tick.
        } catch {
            failTarget(fan, message: failureMessage(fan, error))
        }
    }

    /// Returns `fan` to the system. `force` also resets fans this helper does not own.
    ///
    /// Apple Silicon: setting `Ftst` takes *every* fan away from macOS, so a single fan cannot go back
    /// to automatic while another stays manual. A released fan therefore keeps following the other
    /// fans (see `tick`) until the last owned fan is released, and then all fans go back together.
    @discardableResult
    private func release(_ fan: Int, force: Bool = false) -> String? {
        let wasOwned = owner.removeValue(forKey: fan) != nil
        requested.removeValue(forKey: fan)
        pendingTargets.removeValue(forKey: fan)
        confirmed.removeValue(forKey: fan)
        handoverDeadline.removeValue(forKey: fan)
        guard wasOwned || force else { return nil }

        if writer.needsTestUnlock {
            guard owner.isEmpty else {
                log("fan \(fan) released; follows the remaining controlled fans until they are released too")
                return nil
            }
            do {
                try writer.releaseAll(fanCount: fanCount)
                log("all fans -> auto")
                releaseVerifyUntil = Date().addingTimeInterval(20)
                return nil
            } catch {
                log("release failed (will retry): \(error)")
                releaseVerifyUntil = Date().addingTimeInterval(20)
                return error.isTransientSMCRefusal ? nil : "\(error)"
            }
        }

        do {
            try writer.setAuto(fan, releaseUnlock: owner.isEmpty)
            log("fan \(fan) -> auto")
            return nil
        } catch {
            log("fan \(fan) -> auto failed: \(error)")
            return "\(error)"
        }
    }

    private func releaseAll() {
        for fan in owner.keys.sorted() { release(fan) }
        if writer.needsTestUnlock, (smc.readDouble("Ftst") ?? 0) == 1, owner.isEmpty, releaseVerifyUntil != nil {
            try? writer.releaseAll(fanCount: fanCount)
        }
    }

    // MARK: Sleep / wake

    private func startPowerNotifications() {
        var port: IONotificationPortRef?
        var notifier: io_object_t = 0
        let refcon = Unmanaged.passUnretained(self).toOpaque()
        let connection = IORegisterForSystemPower(refcon, &port, { refcon, _, messageType, argument in
            guard let refcon else { return }
            Unmanaged<Server>.fromOpaque(refcon).takeUnretainedValue().handlePower(messageType, argument)
        }, &notifier)
        guard connection != 0, let port else {
            log("IORegisterForSystemPower failed: fans are not released before sleep")
            return
        }
        IONotificationPortSetDispatchQueue(port, queue)
        powerConnection = connection
        powerPort = port
        powerNotifier = notifier
    }

    fileprivate func handlePower(_ messageType: UInt32, _ argument: UnsafeMutableRawPointer?) {
        let notificationID = Int(bitPattern: argument)
        switch messageType {
        case SystemPower.messageCanSystemSleep:
            IOAllowPowerChange(powerConnection, notificationID)
        case SystemPower.messageSystemWillSleep:
            sleeping = true
            sleepUptime = ProcessInfo.processInfo.systemUptime
            returnFansBeforeSleep()
            // Sleep waits for this acknowledgement, so the release above is done before the Mac sleeps.
            IOAllowPowerChange(powerConnection, notificationID)
        case SystemPower.messageSystemHasPoweredOn:
            if sleeping { log("system woke up") }
            sleeping = false
            // The clock jumped while asleep; do not mistake that for silent clients.
            let now = Date()
            for session in sessions.values { session.lastSeen = now }
        default:
            break
        }
    }

    /// Hands every owned fan back to macOS and waits up to ~3 s until the SMC really has them.
    private func returnFansBeforeSleep() {
        guard !owner.isEmpty || releaseVerifyUntil != nil else { return }
        log("system will sleep: returning fans to macOS")
        let owned = Array(owner.keys)
        for fan in owned.sorted() { release(fan) }
        let deadline = Date().addingTimeInterval(3)
        if writer.needsTestUnlock {
            while (smc.readDouble("Ftst") ?? 0) == 1, Date() < deadline {
                try? writer.releaseAll(fanCount: fanCount)
                usleep(200_000)
            }
        } else {
            var manual = owned.filter { reader.mode(of: $0) == .manual }
            while !manual.isEmpty, Date() < deadline {
                for fan in manual { try? writer.setAuto(fan, releaseUnlock: false) }
                usleep(200_000)
                manual = manual.filter { reader.mode(of: $0) == .manual }
            }
            if !manual.isEmpty { log("fans \(manual) still manual before sleep") }
        }
        releaseVerifyUntil = nil
        updateTimer()
    }

    // MARK: Watchdog

    private func tick() {
        tickCount &+= 1
        let now = Date()
        if sleeping, ProcessInfo.processInfo.systemUptime - sleepUptime > 30 {
            // Awake for a while without a wake notification (an aborted sleep): accept targets again.
            sleeping = false
        }
        for session in sessions.values where now.timeIntervalSince(session.lastSeen) > HelperConstants.sessionTimeout {
            closeSession(session, reason: "timed out")
        }
        defer { updateTimer() }

        guard !owner.isEmpty else {
            failsafe = false
            // Make sure a release really reached the SMC (it can be refused during a hand-over).
            if let until = releaseVerifyUntil {
                if now > until {
                    releaseVerifyUntil = nil
                } else if writer.needsTestUnlock, (smc.readDouble("Ftst") ?? 0) == 1 {
                    do { try writer.releaseAll(fanCount: fanCount); log("release retried") } catch {}
                } else {
                    releaseVerifyUntil = nil
                }
            }
            return
        }

        if failsafe || tickCount % Self.failsafeEvery == 0 { checkFailsafe() }

        // Desired target for every fan. Fans nobody owns follow the fastest owned fan when the
        // machine uses the Ftst unlock (macOS no longer manages them in that state).
        var targets = requested
        if writer.needsTestUnlock, let follow = requested.values.max() {
            for fan in 0..<fanCount where targets[fan] == nil { targets[fan] = follow }
        }

        // Give each target time to be reflected by the SMC without blocking the socket. A fan already
        // running at its unchanged target is only re-checked every few seconds.
        let uptime = ProcessInfo.processInfo.systemUptime
        let verify = tickCount % Self.verifyEvery == 0
        for (fan, rpm) in targets {
            let target = clamp(fan, rpm)
            if !verify, pendingTargets[fan] == nil, confirmed[fan] == target { continue }
            reconcile(fan: fan, target: target, now: uptime)
        }
    }

    private func checkFailsafe() {
        let hottest = criticalSensors.compactMap { smc.readDouble($0) }
            .filter { SensorCatalog.plausibleRange.contains($0) }
            .max() ?? 0
        if !failsafe && hottest >= HelperConstants.failsafeTemperature {
            failsafe = true
            log(String(format: "FAILSAFE: %.1f °C — forcing fans to maximum", hottest))
        } else if failsafe && hottest < HelperConstants.failsafeRelease {
            failsafe = false
            log(String(format: "failsafe cleared at %.1f °C", hottest))
        }
    }
}

let server = Server()
server.queue.sync { server.start() }
dispatchMain()
