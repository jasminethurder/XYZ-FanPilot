import AppKit
import Foundation
import Observation
import SMCKit

/// Central state: polls the SMC, keeps history, runs the curve controller and talks to the helper.
///
/// Built to cost next to nothing while no window is on screen:
///  * Only the sensors something needs are read. With nothing visible that is the fan curve's source
///    (e.g. the CPU sensors) plus the fan speeds every 2–3 s, and the dashboard groups every 10 s for
///    the history. All ~260 sensors are read only while the Sensors page is on screen.
///  * Properties the windows observe only change while a window or the menu bar panel is visible,
///    so a covered, minimised or closed window does no layout or drawing. Only the menu bar text is live.
///  * Before sleep, and while the lid is closed, the fans are handed back to macOS.
@MainActor
@Observable
final class AppModel {
    static let shared = AppModel()

    enum Surface: Hashable { case mainWindow, menuPanel }
    enum SuspendReason: Hashable { case sleep, lidClosed }

    // MARK: UI data (refreshed only while something is visible)

    private(set) var fans: [FanInfo] = []
    private(set) var readings: [String: Double] = [:]
    private(set) var aggregates: [SensorSource: Double] = [:]
    private(set) var stats: [String: SensorStats] = [:]
    /// RPM the app is currently commanding per fan (nil = system controls the fan).
    private(set) var commanded: [Int: Double] = [:]
    /// Temperature (after hysteresis) the curve is evaluated at, per fan.
    private(set) var curveInput: [Int: Double] = [:]
    /// Changes whenever `history` has samples the UI has not drawn yet.
    private(set) var historyRevision = 0
    @ObservationIgnored let history = HistoryStore(capacity: 3600)

    // MARK: Menu bar label (always live; only assigned when the text changes)

    private(set) var menuBarTempText: String?
    private(set) var menuBarRPMText: String?

    // MARK: Status

    private(set) var helperStatus: HelperStatus = .unknown
    private(set) var failsafeActive = false
    private(set) var conflictingApp: String?
    private(set) var targetErrors: [Int: String] = [:]
    /// Why FanPilot is leaving the fans to macOS right now (empty = normal operation).
    private(set) var suspendReasons: Set<SuspendReason> = []
    private(set) var catalog = SensorCatalog(sensors: [])
    var lastError: String?
    var helperBusy = false
    var section: AppSection = .dashboard {
        didSet { if oldValue != section && isVisible(.mainWindow) { requestTick() } }
    }

    var config: AppConfig {
        didSet { configDidChange(from: oldValue) }
    }

    let smcError: String?
    /// Apple Silicon: taking one fan out of automatic mode takes all of them out.
    let usesFanUnlock: Bool

    static let backgroundHistoryInterval: TimeInterval = 10
    /// How long the temperature must stay below the curve before `idleToAuto` hands a fan to macOS.
    static let idleReleaseDelay: TimeInterval = 20
    /// After waking up, macOS keeps the fans this long before FanPilot takes over again.
    static let wakeResumeDelay: TimeInterval = 5
    /// Other fan controllers, by process name (as the kernel reports it, at most 16 characters).
    static let conflictingProcesses: [String: String] = [
        "Macs Fan Control": "Macs Fan Control",
        "TG Pro": "TG Pro",
        "smcFanControl": "smcFanControl",
    ]
    private static let summaryGroups: Set<SensorGroup> = [.cpu, .gpu, .storage, .battery]

    // MARK: Internals (not observed)

    private struct ControlState {
        var effectiveTemp: Double?
        var commanded: Double?
        var lastSent: Double?
        var lastSentAt: Date?
        var controlled = false
        /// Recent curve demands (time, rpm) inside the down-delay window.
        var recentDemand: [(Date, Double)] = []
        /// Since when the temperature has been below the curve (for `idleToAuto`).
        var idleSince: Date?
    }

    private struct ReadPlan {
        var keys: [String]
        var groups: Set<SensorGroup>
    }

    private struct FanSample {
        var actual: Double
        var target: Double?
        var mode: FanMode?
    }

    private let smc: SMC?
    private let ioQueue = DispatchQueue(label: "fanpilot.smc", qos: .utility)
    private let helperQueue = DispatchQueue(label: "fanpilot.helper", qos: .userInitiated)
    private let helper = HelperClient()
    /// FANPILOT_DRY_RUN=1: compute everything but never send commands to the helper (for demos/screenshots).
    private let dryRun = ProcessInfo.processInfo.environment["FANPILOT_DRY_RUN"] != nil
    /// FANPILOT_DEBUG=1: print one line per poll (what was read, how often).
    private let debug = ProcessInfo.processInfo.environment["FANPILOT_DEBUG"] != nil

    @ObservationIgnored private var descriptors: [String: SensorDescriptor] = [:]
    @ObservationIgnored private var groupKeys: [SensorGroup: [String]] = [:]
    /// Set once at start (hardware limits do not change).
    private var fanLimits: [(min: Double, max: Double)] = []
    @ObservationIgnored private var started = false
    @ObservationIgnored private var ingesting = false
    @ObservationIgnored private var timer: Timer?
    @ObservationIgnored private var timerInterval: TimeInterval = 0
    @ObservationIgnored private var saveWork: DispatchWorkItem?
    @ObservationIgnored private var configTickWork: DispatchWorkItem?
    @ObservationIgnored private var wakeWork: DispatchWorkItem?
    @ObservationIgnored private var lastTick = Date()
    @ObservationIgnored private var lastHistoryAt = Date.distantPast
    @ObservationIgnored private var lastHelperProbe = Date.distantPast
    @ObservationIgnored private var lastConflictCheck = Date.distantPast
    @ObservationIgnored private var menuBarShownTemp: Double?
    @ObservationIgnored private var menuBarShownRPM: Double?
    @ObservationIgnored private var readInFlight = false
    @ObservationIgnored private var tickRequested = false
    @ObservationIgnored private var visibleSurfaces: Set<Surface> = []
    @ObservationIgnored private var lidClosed = false
    @ObservationIgnored private var workspaceObservers: [NSObjectProtocol] = []
    @ObservationIgnored private var control: [Int: ControlState] = [:]
    // Latest values, kept up to date even while nothing is published.
    @ObservationIgnored private var liveFans: [FanInfo] = []
    @ObservationIgnored private var liveReadings: [String: Double] = [:]
    @ObservationIgnored private var liveAggregates: [SensorSource: Double] = [:]
    @ObservationIgnored private var liveCommanded: [Int: Double] = [:]
    @ObservationIgnored private var liveCurveInput: [Int: Double] = [:]

    private init() {
        config = Self.loadConfig()
        var opened: SMC?
        var error: String?
        do { opened = try SMC() } catch let e { error = "\(e)" }
        smc = opened
        smcError = error
        usesFanUnlock = opened?.hasKey("Ftst") ?? false
    }

    func start() {
        if debug { setvbuf(stdout, nil, _IOLBF, 0) }
        applyDockPolicy()
        observeWorkspace()
        refreshHelperStatus()
        updateMenuBar()
        guard let smc else { return }
        // Enumerating ~4000 SMC keys takes ~0.1 s: keep it off the main thread.
        ioQueue.async { [weak self] in
            let catalog = SensorCatalog(smc: smc)
            let reader = FanReader(smc: smc)
            let limits = (0..<reader.fanCount()).map { reader.limits($0) }
            DispatchQueue.main.async { self?.finishStart(catalog: catalog, fanLimits: limits) }
        }
    }

    private func finishStart(catalog: SensorCatalog, fanLimits: [(min: Double, max: Double)]) {
        self.catalog = catalog
        descriptors = Dictionary(uniqueKeysWithValues: catalog.sensors.map { ($0.key, $0) })
        groupKeys = Dictionary(grouping: catalog.sensors, by: \.group).mapValues { $0.map(\.key) }
        self.fanLimits = fanLimits
        lidClosed = SystemPower.isLidClosed() ?? false
        started = true
        tick()
        scheduleTimer()
    }

    // MARK: - Visibility

    /// Whether a window or the menu bar panel is on screen.
    var uiActive: Bool { !visibleSurfaces.isEmpty }

    private func isVisible(_ surface: Surface) -> Bool { visibleSurfaces.contains(surface) }

    /// Called by `VisibilityReporter` when a window appears, disappears or is covered.
    func setSurface(_ surface: Surface, visible: Bool) {
        let wasActive = uiActive
        if visible { visibleSurfaces.insert(surface) } else { visibleSurfaces.remove(surface) }
        guard started else { return }
        if visible {
            if !wasActive {
                historyRevision &+= 1   // draw what was recorded in the background
                checkConflicts()
            }
            requestTick()
        }
        scheduleTimer()
    }

    // MARK: - Polling

    /// Refresh interval: the user's choice while something is visible, otherwise just what fan
    /// control needs (2 s while a curve is active, 3 s when it only feeds the menu bar).
    private var desiredInterval: TimeInterval {
        let chosen = max(config.refreshInterval, 0.5)
        if uiActive { return chosen }
        let followsCurve = suspendReasons.isEmpty && fanLimits.indices.contains { config.config(for: $0).mode == .curve }
        return max(chosen, followsCurve ? 2 : 3)
    }

    private func scheduleTimer() {
        guard started else { return }
        let interval = desiredInterval
        if timer != nil, abs(interval - timerInterval) < 0.01 { return }
        timer?.invalidate()
        let t = Timer(timeInterval: interval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        t.tolerance = interval * 0.2   // lets macOS batch our wake-ups with others
        RunLoop.main.add(t, forMode: .common)
        timer = t
        timerInterval = interval
    }

    private func requestTick() {
        guard started else { return }
        if readInFlight || ingesting { tickRequested = true } else { tick() }
    }

    private func tick() {
        guard started, let smc, !readInFlight else { return }
        let now = Date()
        let historyDue = now.timeIntervalSince(lastHistoryAt) >= (uiActive ? 0.95 : Self.backgroundHistoryInterval)
        let plan = readPlan(summary: historyDue)
        let detailed = uiActive
        let fanCount = fanLimits.count
        if debug {
            print("[\(now.formatted(.dateTime.hour().minute().second()))] poll: \(plan.keys.count) sensors + \(fanCount) fans, ui=\(visibleSurfaces.isEmpty ? "hidden" : "\(visibleSurfaces)"), every \(timerInterval)s, suspended=\(suspendReasons.isEmpty ? "no" : "\(suspendReasons)")")
        }
        readInFlight = true
        ioQueue.async { [weak self] in
            var values: [String: Double] = [:]
            values.reserveCapacity(plan.keys.count)
            for key in plan.keys {
                if let v = smc.readDouble(key), SensorCatalog.plausibleRange.contains(v) { values[key] = v }
            }
            let reader = FanReader(smc: smc)
            let speeds = (0..<fanCount).map { i in
                FanSample(actual: reader.actualRPM(i),
                          target: detailed ? reader.targetRPM(i) : nil,
                          mode: detailed ? reader.mode(of: i) : nil)
            }
            DispatchQueue.main.async {
                self?.ingest(values: values, groups: plan.groups, speeds: speeds, recordHistory: historyDue)
            }
        }
    }

    /// Which sensors this tick has to read.
    private func readPlan(summary: Bool) -> ReadPlan {
        if isVisible(.mainWindow) && section == .sensors {
            return ReadPlan(keys: catalog.sensors.map(\.key), groups: Set(SensorGroup.allCases))
        }
        var groups = Set<SensorGroup>()
        var extra = Set<String>()
        func need(_ source: SensorSource) {
            switch source {
            case .cpuMax, .cpuAvg: groups.insert(.cpu)
            case .gpuMax, .gpuAvg: groups.insert(.gpu)
            case .storage: groups.insert(.storage)
            case .battery: groups.insert(.battery)
            case .hottest: groups.formUnion([.cpu, .gpu, .storage])
            case .sensor(let key): extra.insert(key)
            }
        }
        for fan in fanLimits.indices {
            let cfg = config.config(for: fan)
            if cfg.mode == .curve { need(cfg.source) }
        }
        if config.menuBarShowTemp { need(config.menuBarSource) }
        if summary || uiActive { groups.formUnion(Self.summaryGroups) }
        if isVisible(.mainWindow) { extra.formUnion(config.favorites) }
        var keys = groups.flatMap { groupKeys[$0] ?? [] }
        keys += extra.filter { key in descriptors[key].map { !groups.contains($0.group) } ?? false }
        return ReadPlan(keys: keys, groups: groups)
    }

    private func ingest(values: [String: Double], groups: Set<SensorGroup>, speeds: [FanSample], recordHistory: Bool) {
        readInFlight = false
        ingesting = true
        defer { ingesting = false }
        let now = Date()
        let dt = min(max(now.timeIntervalSince(lastTick), 0.2), 5)
        lastTick = now

        liveReadings = values
        liveAggregates = computeAggregates(values, groups: groups)
        let previous = liveFans
        liveFans = speeds.enumerated().map { i, s in
            let old = i < previous.count ? previous[i] : nil
            return FanInfo(index: i, actualRPM: s.actual,
                           targetRPM: s.target ?? old?.targetRPM ?? 0,
                           minRPM: fanLimits[i].min, maxRPM: fanLimits[i].max,
                           mode: s.mode ?? old?.mode ?? .auto)
        }

        updateLidState()
        runControl(dt: dt, now: now)
        updateMenuBar()
        if recordHistory { recordHistorySample(at: now) }
        if uiActive {
            publish()
            mergeStats(values)
            // Only the UI shows the warning, so only look while it is visible.
            if now.timeIntervalSince(lastConflictCheck) >= 10 { checkConflicts() }
        }
        if !helperStatus.isUsable, now.timeIntervalSince(lastHelperProbe) >= 10 { refreshHelperStatus() }
        scheduleTimer()
        if tickRequested {
            tickRequested = false
            ingesting = false
            tick()
        }
    }

    private func computeAggregates(_ values: [String: Double], groups: Set<SensorGroup>) -> [SensorSource: Double] {
        func summary(_ group: SensorGroup) -> (max: Double, avg: Double)? {
            guard groups.contains(group) else { return nil }
            var top = -Double.infinity, sum = 0.0, n = 0
            for key in groupKeys[group] ?? [] {
                if let v = values[key] { top = max(top, v); sum += v; n += 1 }
            }
            return n > 0 ? (top, sum / Double(n)) : nil
        }
        let cpu = summary(.cpu), gpu = summary(.gpu), ssd = summary(.storage), battery = summary(.battery)
        var out: [SensorSource: Double] = [:]
        if let cpu { out[.cpuMax] = cpu.max; out[.cpuAvg] = cpu.avg }
        if let gpu { out[.gpuMax] = gpu.max; out[.gpuAvg] = gpu.avg }
        if let ssd { out[.storage] = ssd.max }
        if let battery { out[.battery] = battery.max }
        if groups.isSuperset(of: [.cpu, .gpu, .storage]), let hot = [cpu?.max, gpu?.max, ssd?.max].compactMap({ $0 }).max() {
            out[.hottest] = hot
        }
        return out
    }

    private func liveValue(for source: SensorSource) -> Double? {
        if case .sensor(let key) = source { return liveReadings[key] }
        return liveAggregates[source]
    }

    private func publish() {
        if fans != liveFans { fans = liveFans }
        if readings != liveReadings { readings = liveReadings }
        if aggregates != liveAggregates { aggregates = liveAggregates }
        if commanded != liveCommanded { commanded = liveCommanded }
        if curveInput != liveCurveInput { curveInput = liveCurveInput }
    }

    private func mergeStats(_ values: [String: Double]) {
        guard !values.isEmpty else { return }
        var all = stats
        for (key, v) in values {
            if all[key] == nil {
                all[key] = SensorStats(minValue: v, maxValue: v, recent: [v])
                continue
            }
            all[key]!.minValue = min(all[key]!.minValue, v)
            all[key]!.maxValue = max(all[key]!.maxValue, v)
            all[key]!.recent.append(v)
            if all[key]!.recent.count > 60 { all[key]!.recent.removeFirst() }
        }
        stats = all
    }

    private func recordHistorySample(at now: Date) {
        lastHistoryAt = now
        var values = SIMD16<Float>(repeating: .nan)
        for series in HistorySeries.allCases {
            if let v = liveAggregates[series.source] { values[series.rawValue] = Float(v) }
        }
        for fan in liveFans where fan.index < HistorySeries.maxFans {
            values[HistorySeries.fanBase + fan.index] = Float(fan.actualRPM)
        }
        history.append(.init(date: now, values: values))
        if uiActive { historyRevision &+= 1 }
    }

    /// Redrawing the status item costs ~10 ms, so the shown values only move on a real change
    /// (fan speeds jitter by ±10–20 RPM and temperatures flicker around .5 between polls).
    private func updateMenuBar() {
        var temp: String?
        if config.menuBarShowTemp {
            let value = liveValue(for: config.menuBarSource)
            if let value, let shown = menuBarShownTemp, menuBarTempText != nil, abs(value - shown) < 0.75 {
                temp = menuBarTempText
            } else {
                menuBarShownTemp = value
                temp = formatTemp(value)
            }
        }
        var rpm: String?
        if config.menuBarShowRPM, let value = liveFans.map(\.actualRPM).max() {
            // Always show a fan stopping or starting; otherwise ignore jitter below 30 RPM.
            if let shown = menuBarShownRPM, menuBarRPMText != nil, abs(value - shown) < 30, (value < 1) == (shown < 1) {
                rpm = menuBarRPMText
            } else {
                menuBarShownRPM = value
                rpm = formatRPM(value)
            }
        }
        if menuBarTempText != temp { menuBarTempText = temp }
        if menuBarRPMText != rpm { menuBarRPMText = rpm }
    }

    // MARK: - UI helpers

    func value(for source: SensorSource) -> Double? {
        if case .sensor(let key) = source { return readings[key] }
        return aggregates[source]
    }

    func title(for source: SensorSource) -> String {
        if case .sensor(let key) = source { return descriptors[key]?.name ?? key }
        return source.builtinTitle
    }

    func fanName(_ index: Int) -> String {
        fanLimits.count == 2 ? (index == 0 ? "左侧风扇" : "右侧风扇") : "风扇 \(index + 1)"
    }

    var fanCount: Int { fanLimits.count }

    var isControllingAnyFan: Bool {
        fans.contains { commanded[$0.index] != nil && $0.mode == .manual && targetErrors[$0.index] == nil }
    }

    private var wantsControl: Bool {
        fanLimits.indices.contains { config.config(for: $0).mode != .auto }
    }

    var needsHelper: Bool { wantsControl && !helperStatus.isUsable }

    /// Explains why the fans are with macOS right now, if FanPilot would otherwise control them.
    var suspendNote: String? {
        guard wantsControl else { return nil }
        if suspendReasons.contains(.lidClosed) { return "合上盖子期间由 macOS 管理风扇，打开盖子后自动恢复你的设置。" }
        if suspendReasons.contains(.sleep) { return "刚从睡眠中唤醒，几秒后恢复你的设置。" }
        return nil
    }

    // MARK: - Control loop

    private func runControl(dt: Double, now: Date) {
        let suspended = !suspendReasons.isEmpty
        var newCommanded: [Int: Double] = [:]
        var newInputs: [Int: Double] = [:]

        for fan in liveFans {
            let cfg = config.config(for: fan.index)
            var st = control[fan.index] ?? ControlState()
            var desired: Double?
            let mode: ControlMode = suspended ? .auto : cfg.mode

            switch mode {
            case .auto:
                desired = nil
            case .fixed:
                desired = cfg.fixedRPM
            case .curve:
                if let t = liveValue(for: cfg.source) {
                    let eff: Double
                    if let prev = st.effectiveTemp {
                        if t >= prev { eff = t }
                        else if t <= prev - cfg.hysteresis { eff = t + cfg.hysteresis }
                        else { eff = prev }
                    } else {
                        eff = t
                    }
                    st.effectiveTemp = eff
                    newInputs[fan.index] = eff
                    let curveRPM = fan.minRPM + (fan.maxRPM - fan.minRPM) * cfg.curve.percent(at: eff) / 100
                    if cfg.idleToAuto, let first = cfg.curve.sorted.first, eff < first.temp {
                        // Below the curve macOS gets the fan (it can stop it). Only hand it over once the
                        // temperature has stayed low for a while, so short dips do not cause hand-overs.
                        if st.controlled {
                            let since = st.idleSince ?? now
                            st.idleSince = since
                            desired = now.timeIntervalSince(since) >= Self.idleReleaseDelay ? nil : curveRPM
                        } else {
                            desired = nil
                        }
                    } else {
                        st.idleSince = nil
                        desired = curveRPM
                    }
                } else {
                    // Sensor missing: keep whatever we were doing.
                    desired = st.commanded
                }
            }

            guard let target = desired else {
                if st.controlled { sendAuto(fan: fan.index) }
                st.controlled = false
                st.commanded = nil
                st.lastSent = nil
                st.lastSentAt = nil
                st.recentDemand.removeAll()
                st.idleSince = nil
                if mode != .curve { st.effectiveTemp = nil }
                control[fan.index] = st
                continue
            }

            var clamped = min(max(target, fan.minRPM), fan.maxRPM)
            if mode == .curve && cfg.downDelay > 0 {
                // Hold the highest demand of the last `downDelay` seconds: speeding up is immediate,
                // slowing down waits until short temperature spikes have passed.
                st.recentDemand.append((now, clamped))
                st.recentDemand.removeAll { now.timeIntervalSince($0.0) > cfg.downDelay }
                clamped = st.recentDemand.map(\.1).max() ?? clamped
            } else {
                st.recentDemand.removeAll()
            }
            let base = st.commanded ?? max(fan.actualRPM, fan.minRPM)
            let next = clamped > base ? min(clamped, base + cfg.rampUp * dt) : max(clamped, base - cfg.rampDown * dt)
            st.commanded = next
            newCommanded[fan.index] = next

            if helperStatus.isUsable {
                let stale = st.lastSentAt.map { now.timeIntervalSince($0) >= 4 } ?? true
                if st.lastSent == nil || abs(next - (st.lastSent ?? 0)) >= 15 || stale {
                    sendTarget(fan: fan.index, rpm: next)
                    st.lastSent = next
                    st.lastSentAt = now
                    st.controlled = true
                }
            }
            control[fan.index] = st
        }
        liveCommanded = newCommanded
        liveCurveInput = newInputs
    }

    // MARK: - Sleep and lid

    private func observeWorkspace() {
        let center = NSWorkspace.shared.notificationCenter
        let handlers: [(Notification.Name, @MainActor (AppModel) -> Void)] = [
            (NSWorkspace.willSleepNotification, { $0.systemWillSleep() }),
            (NSWorkspace.didWakeNotification, { $0.systemDidWake() }),
        ]
        for (name, handler) in handlers {
            workspaceObservers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    if let self { handler(self) }
                }
            })
        }
    }

    private func systemWillSleep() {
        wakeWork?.cancel()
        suspend(.sleep)
    }

    private func systemDidWake() {
        wakeWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated { self?.resume(.sleep) }
        }
        wakeWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.wakeResumeDelay, execute: work)
        lastTick = Date()
        requestTick()
    }

    private func updateLidState() {
        if let closed = SystemPower.isLidClosed() { lidClosed = closed }
        let release = lidClosed && config.releaseOnLidClose
        guard release != suspendReasons.contains(.lidClosed) else { return }
        if release { suspend(.lidClosed) } else { resume(.lidClosed) }
    }

    private func suspend(_ reason: SuspendReason) {
        let wasRunning = suspendReasons.isEmpty
        suspendReasons.insert(reason)
        if wasRunning { handBackAllFans(synchronously: reason == .sleep) }
    }

    private func resume(_ reason: SuspendReason) {
        guard suspendReasons.remove(reason) != nil else { return }
        if suspendReasons.isEmpty { requestTick() }
    }

    /// Gives every fan back to macOS right away. Before sleep this waits for the helper's answer,
    /// so the release reaches the SMC before the Mac goes to sleep.
    private func handBackAllFans(synchronously: Bool) {
        let wasControlling = control.values.contains { $0.controlled }
        control.removeAll()
        liveCommanded = [:]
        liveCurveInput = [:]
        if uiActive { publish() }
        guard wasControlling, !dryRun else { return }
        targetErrors.removeAll()
        if synchronously {
            helperQueue.sync { [helper] in
                _ = try? helper.send(HelperRequest(command: .setAuto, fan: nil))
            }
        } else {
            sendAuto(fan: nil)
        }
    }

    // MARK: - Presets

    var activeQuickPreset: QuickPreset? {
        guard config.linkFans else { return nil }
        let c = config.shared
        switch c.mode {
        case .auto: return .auto
        case .fixed:
            let maxRPM = fanLimits.map(\.max).max() ?? .infinity
            return c.fixedRPM >= maxRPM - 1 ? .max : nil
        case .curve:
            guard c.source == .cpuMax else { return nil }
            return CurvePreset.allCases.first { $0.curve.sameShape(as: c.curve) }
                .flatMap { p in QuickPreset.allCases.first { $0.curvePreset == p } }
        }
    }

    func applyQuickPreset(_ preset: QuickPreset) {
        var shared = config.shared
        switch preset {
        case .auto:
            shared.mode = .auto
        case .max:
            shared.mode = .fixed
            shared.fixedRPM = fanLimits.map(\.max).max() ?? 6000
        case .silent, .balanced, .performance:
            shared.mode = .curve
            shared.source = .cpuMax
            shared.apply(preset.curvePreset!)
        }
        var updated = config
        updated.linkFans = true
        updated.shared = shared
        config = updated
    }

    // MARK: - Helper

    private func sendTarget(fan: Int, rpm: Double) {
        guard !dryRun else { return }
        helperQueue.async { [helper] in
            let result = Result { try helper.send(HelperRequest(command: .setTarget, fan: fan, rpm: rpm)) }
            DispatchQueue.main.async { self.handleHelperResult(result, targetFan: fan) }
        }
    }

    private func sendAuto(fan: Int?) {
        if let fan {
            targetErrors.removeValue(forKey: fan)
        } else {
            targetErrors.removeAll()
        }
        guard !dryRun else { return }
        helperQueue.async { [helper] in
            let result = Result { try helper.send(HelperRequest(command: .setAuto, fan: fan)) }
            DispatchQueue.main.async { self.handleHelperResult(result) }
        }
    }

    private func handleHelperResult(_ result: Result<HelperResponse, Error>, targetFan: Int? = nil) {
        switch result {
        case .success(let r):
            let failsafe = r.failsafeActive ?? false
            if failsafeActive != failsafe { failsafeActive = failsafe }
            if let targetFan {
                if liveCommanded[targetFan] != nil {
                    let error = r.ok ? nil : r.error ?? "助手未能应用目标转速"
                    if targetErrors[targetFan] != error { targetErrors[targetFan] = error }
                }
            } else if !r.ok { lastError = "助手: \(r.error ?? "未知错误")" }
            else if lastError?.hasPrefix("助手") == true { lastError = nil }
            if !helperStatus.isUsable { helperStatus = statusFor(version: r.version) }
        case .failure(let e):
            lastError = "\(e)"
            refreshHelperStatus()
        }
    }

    private func statusFor(version: String) -> HelperStatus {
        version == HelperConstants.version ? .connected(version) : .outdated(version)
    }

    func refreshHelperStatus() {
        lastHelperProbe = Date()
        helperQueue.async { [helper] in
            let status: HelperStatus
            do {
                let r = try helper.send(HelperRequest(command: .ping))
                status = r.version == HelperConstants.version ? .connected(r.version) : .outdated(r.version)
            } catch {
                status = FileManager.default.fileExists(atPath: HelperConstants.launchdPlist) ? .notResponding : .notInstalled
            }
            DispatchQueue.main.async {
                if self.helperStatus != status {
                    self.helperStatus = status
                    // A fresh helper owns nothing yet: resend targets.
                    self.targetErrors.removeAll()
                    for k in self.control.keys { self.control[k]?.lastSent = nil }
                }
            }
        }
    }

    func installHelper() {
        helperBusy = true
        helper.disconnect()
        Task {
            do {
                try await HelperInstaller.install()
                try? await Task.sleep(nanoseconds: 800_000_000)
                lastError = nil
            } catch {
                lastError = "\(error)"
            }
            helperBusy = false
            refreshHelperStatus()
        }
    }

    func uninstallHelper() {
        helperBusy = true
        applyQuickPreset(.auto)
        helper.disconnect()
        Task {
            do { try await HelperInstaller.uninstall() } catch { lastError = "\(error)" }
            helperBusy = false
            control.removeAll()
            refreshHelperStatus()
        }
    }

    /// Called on quit: give every fan back to macOS before the connection drops.
    func shutdown() {
        guard !dryRun, control.values.contains(where: { $0.controlled }) else { return }
        helperQueue.sync { [helper] in
            _ = try? helper.send(HelperRequest(command: .setAuto, fan: nil))
            helper.disconnect()
        }
    }

    // MARK: - Misc

    /// Looks for other fan-control apps with one `sysctl` call. (Not via NSWorkspace: subscribing to its
    /// app list makes LaunchServices call back on every app and plug-in change on the system.)
    private func checkConflicts() {
        lastConflictCheck = Date()
        let found = Self.runningProcessNames().lazy.compactMap { Self.conflictingProcesses[$0] }.first
        if conflictingApp != found { conflictingApp = found }
    }

    private nonisolated static func runningProcessNames() -> Set<String> {
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_ALL, 0]
        var size = 0
        guard sysctl(&mib, 4, nil, &size, nil, 0) == 0, size > 0 else { return [] }
        let stride = MemoryLayout<kinfo_proc>.stride
        var procs = [kinfo_proc](repeating: kinfo_proc(), count: size / stride + 32)
        size = procs.count * stride
        guard sysctl(&mib, 4, &procs, &size, nil, 0) == 0 else { return [] }
        var names = Set<String>()
        for i in 0..<min(size / stride, procs.count) {
            let name = withUnsafeBytes(of: procs[i].kp_proc.p_comm) { raw in
                String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self)
            }
            names.insert(name)
        }
        return names
    }

    func applyDockPolicy() {
        NSApp?.setActivationPolicy(config.hideDockIcon ? .accessory : .regular)
    }

    func toggleFavorite(_ key: String) {
        if let i = config.favorites.firstIndex(of: key) { config.favorites.remove(at: i) }
        else { config.favorites.append(key) }
    }

    private func configDidChange(from old: AppConfig) {
        scheduleSave()
        if old.hideDockIcon != config.hideDockIcon { applyDockPolicy() }
        updateMenuBar()
        scheduleTimer()
        // Apply control changes promptly, but not on every step of a slider or curve drag.
        configTickWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated { self?.requestTick() }
        }
        configTickWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25, execute: work)
    }

    // MARK: - Persistence

    static var configURL: URL {
        if let custom = ProcessInfo.processInfo.environment["FANPILOT_CONFIG"] { return URL(fileURLWithPath: custom) }
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("FanPilot", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("config.json")
    }

    private static func loadConfig() -> AppConfig {
        guard let data = try? Data(contentsOf: configURL),
              let cfg = try? JSONDecoder().decode(AppConfig.self, from: data) else { return AppConfig() }
        return cfg
    }

    private func scheduleSave() {
        saveWork?.cancel()
        let snapshot = config
        let work = DispatchWorkItem {
            let enc = JSONEncoder()
            enc.outputFormatting = [.prettyPrinted, .sortedKeys]
            if let data = try? enc.encode(snapshot) { try? data.write(to: Self.configURL, options: .atomic) }
        }
        saveWork = work
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.5, execute: work)
    }
}
