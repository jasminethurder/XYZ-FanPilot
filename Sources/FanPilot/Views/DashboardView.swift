import SwiftUI
import SMCKit

struct DashboardView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                StatusBanners()
                QuickPresetBar()
                fanCards
                temperatureTiles
                HistoryCard()
            }
            .padding(20)
        }
        .navigationTitle("概览")
    }

    private var fanCards: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 380), spacing: 16)], spacing: 16) {
            ForEach(model.fans) { fan in
                FanCard(fan: fan)
            }
        }
    }

    private var temperatureTiles: some View {
        let sources: [SensorSource] = [.cpuMax, .cpuAvg, .gpuMax, .storage, .battery, .hottest]
            + model.config.favorites.map { .sensor($0) }
        return LazyVGrid(columns: [GridItem(.adaptive(minimum: 150), spacing: 12)], spacing: 12) {
            ForEach(sources) { source in
                TemperatureTile(source: source)
            }
        }
    }
}

// MARK: - Fan card

struct FanCard: View {
    @Environment(AppModel.self) private var model
    let fan: FanInfo

    var body: some View {
        let cfg = model.config.config(for: fan.index)
        let commanded = model.commanded[fan.index]
        HStack(alignment: .center, spacing: 18) {
            FanGauge(fan: fan, commanded: commanded)
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text(model.fanName(fan.index)).font(.title3.weight(.semibold))
                    Spacer()
                    if model.targetErrors[fan.index] != nil {
                        StatusChip(text: "调速失败", color: .orange, symbol: "exclamationmark.circle")
                    } else if model.suspendNote != nil {
                        StatusChip(text: "系统控制", color: .secondary, symbol: "laptopcomputer")
                    } else if commanded != nil && fan.mode == .auto {
                        StatusChip(text: "正在接管…", color: .orange, symbol: "hourglass")
                    } else {
                        modeChip(cfg, controlled: commanded != nil)
                    }
                }
                detailRow("实际转速", fan.actualRPM < 1 ? "已停转" : formatRPM(fan.actualRPM) + " RPM")
                detailRow(commanded != nil ? "XYZ FanPilot 目标" : "系统目标",
                          formatRPM(commanded ?? fan.targetRPM) + " RPM")
                if cfg.mode == .curve, let input = model.curveInput[fan.index] {
                    detailRow("曲线输入 · \(model.title(for: cfg.source))", formatTemp(input, decimals: 1) + "C")
                }
                detailRow("转速范围", "\(formatRPM(fan.minRPM)) – \(formatRPM(fan.maxRPM))")
                Button {
                    model.section = .control
                } label: {
                    Label("调整曲线", systemImage: "slider.horizontal.3")
                }
                .buttonStyle(.link)
                .font(.callout)
            }
        }
        .card()
    }

    private func modeChip(_ cfg: FanConfig, controlled: Bool) -> some View {
        switch cfg.mode {
        case .auto: return StatusChip(text: "系统自动", color: .secondary, symbol: "apple.logo")
        case .fixed: return StatusChip(text: "固定转速", color: .orange, symbol: ControlMode.fixed.symbol)
        case .curve:
            // idleToAuto: below the curve the fan is left to macOS.
            return controlled
                ? StatusChip(text: "温度曲线", color: .accentColor, symbol: ControlMode.curve.symbol)
                : StatusChip(text: "曲线 · 低温交给系统", color: .secondary, symbol: ControlMode.curve.symbol)
        }
    }

    private func detailRow(_ title: String, _ value: String) -> some View {
        HStack {
            Text(title).foregroundStyle(.secondary)
            Spacer()
            Text(value).monospacedDigit()
        }
        .font(.callout)
    }
}

// MARK: - Temperature tile

struct TemperatureTile: View {
    @Environment(AppModel.self) private var model
    let source: SensorSource

    /// About the last two minutes, for the sparkline.
    private var recent: [Double] {
        if case .sensor(let key) = source { return model.stats[key]?.recent ?? [] }
        guard let series = source.historySeries else { return [] }
        _ = model.historyRevision
        return model.history.samples(since: Date().addingTimeInterval(-120)).compactMap {
            let v = $0.values[series.rawValue]
            return v.isFinite ? Double(v) : nil
        }
    }

    var body: some View {
        let value = model.value(for: source)
        let color = value.map(Theme.temperature) ?? .secondary
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 5) {
                Image(systemName: source.symbol).font(.caption)
                Text(model.title(for: source)).font(.caption.weight(.medium)).lineLimit(1)
                Spacer(minLength: 0)
                if case .sensor = source { Image(systemName: "star.fill").font(.caption2).foregroundStyle(.yellow) }
            }
            .foregroundStyle(.secondary)
            Text(formatTemp(value, decimals: 1))
                .font(.system(size: 26, weight: .semibold, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(color)
            Sparkline(values: recent, color: color)
                .frame(height: 26)
        }
        .card(padding: 12)
    }
}

// MARK: - Quick presets

struct QuickPresetBar: View {
    @Environment(AppModel.self) private var model
    var compact = false

    var body: some View {
        let active = model.activeQuickPreset
        HStack(spacing: compact ? 6 : 10) {
            ForEach(QuickPreset.allCases) { preset in
                Button {
                    withAnimation(.snappy) { model.applyQuickPreset(preset) }
                } label: {
                    VStack(spacing: compact ? 3 : 5) {
                        Image(systemName: preset.symbol).font(compact ? .body : .title3)
                        Text(preset.title).font(compact ? .caption2 : .caption.weight(.medium))
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, compact ? 7 : 10)
                    .background(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .fill(active == preset ? Color.accentColor : Color.primary.opacity(0.05))
                    )
                    .foregroundStyle(active == preset ? Color.white : Color.primary)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(help(for: preset))
            }
            if !compact && active == nil {
                VStack(spacing: 5) {
                    Image(systemName: "slider.horizontal.3").font(.title3)
                    Text("自定义").font(.caption.weight(.medium))
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 10)
                .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.accentColor))
                .foregroundStyle(.white)
            }
        }
    }

    private func help(for p: QuickPreset) -> String {
        switch p {
        case .auto: return "把风扇交还给 macOS 自动管理"
        case .silent: return "按 CPU 最高温度，尽量安静；低温时风扇可停转"
        case .balanced: return "按 CPU 最高温度，兼顾噪音与散热；低温时风扇可停转"
        case .performance: return "按 CPU 最高温度，积极散热，风扇始终运转"
        case .max: return "所有风扇以最高转速运行"
        }
    }
}

// MARK: - Banners

struct StatusBanners: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(spacing: 10) {
            if let error = model.smcError {
                Banner(symbol: "xmark.octagon.fill", color: .red, title: "无法读取 SMC", message: error)
            }
            if model.failsafeActive {
                Banner(symbol: "flame.fill", color: .red, title: "过热保护已触发",
                       message: "CPU/GPU 温度超过 \(Int(HelperConstants.failsafeTemperature))°C，助手已将风扇拉满，降到 \(Int(HelperConstants.failsafeRelease))°C 以下后恢复你的设置。")
            }
            if let note = model.suspendNote {
                Banner(symbol: "laptopcomputer", color: .secondary, title: "风扇暂由 macOS 管理", message: note)
            }
            if let app = model.conflictingApp {
                Banner(symbol: "exclamationmark.triangle.fill", color: .orange, title: "\(app) 正在运行",
                       message: "两个程序同时控制风扇会互相覆盖。使用 XYZ FanPilot 控制时，请先退出 \(app)（或把它设为自动）。")
            }
            if model.needsHelper {
                Banner(symbol: "lock.shield", color: .accentColor, title: "需要安装风扇控制助手",
                       message: "读取温度不需要权限，但写入风扇转速需要一个以 root 运行的小助手。安装时 macOS 会要求输入管理员密码。") {
                    Button(model.helperBusy ? "正在安装…" : "安装助手") { model.installHelper() }
                        .disabled(model.helperBusy)
                }
            }
            if case .outdated(let installed) = model.helperStatus {
                Banner(symbol: "arrow.triangle.2.circlepath", color: .accentColor, title: "风扇控制助手可以更新",
                       message: "已安装 v\(installed)，新版 v\(HelperConstants.version) 修复了 M4 等 Apple 芯片 Mac 上风扇切换不到手动模式的问题。更新需要输入一次管理员密码。") {
                    Button(model.helperBusy ? "正在更新…" : "更新助手") { model.installHelper() }
                        .disabled(model.helperBusy)
                }
            }
            if let error = model.lastError {
                Banner(symbol: "exclamationmark.circle", color: .orange, title: "提示", message: error) {
                    Button("关闭") { model.lastError = nil }
                }
            }
            ForEach(model.targetErrors.keys.sorted(), id: \.self) { index in
                if let error = model.targetErrors[index] {
                    Banner(symbol: "exclamationmark.circle", color: .orange,
                           title: model.fanName(index), message: error)
                }
            }
        }
    }
}

struct Banner<Accessory: View>: View {
    let symbol: String
    let color: Color
    let title: String
    let message: String
    @ViewBuilder var accessory: () -> Accessory

    init(symbol: String, color: Color, title: String, message: String,
         @ViewBuilder accessory: @escaping () -> Accessory = { EmptyView() }) {
        self.symbol = symbol
        self.color = color
        self.title = title
        self.message = message
        self.accessory = accessory
    }

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: symbol).font(.title3).foregroundStyle(color)
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.callout.weight(.semibold))
                Text(message).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Spacer()
            accessory()
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(color.opacity(0.1)))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(color.opacity(0.25)))
    }
}
