import SwiftUI
import SMCKit

struct ControlView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                StatusBanners()
                HStack {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("为每个风扇选择控制方式：交给系统、固定转速，或按温度曲线自动调节。")
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Toggle("所有风扇使用同一设置", isOn: $model.config.linkFans)
                        .toggleStyle(.switch)
                }

                if !model.config.linkFans && model.usesFanUnlock {
                    Banner(symbol: "info.circle", color: .accentColor, title: "Apple 芯片的限制",
                           message: "只要有一个风扇被 XYZ FanPilot 接管，macOS 就不再管理其他风扇。此时设为“系统自动”的风扇会跟随被接管风扇中的最高转速，直到所有风扇都交还系统。从系统切换到手动控制约需 3–10 秒。")
                }

                if model.config.linkFans {
                    FanControlEditor(title: "所有风扇", fanIndices: model.fans.map(\.index), config: $model.config.shared)
                } else {
                    ForEach(model.fans) { fan in
                        FanControlEditor(title: model.fanName(fan.index), fanIndices: [fan.index], config: perFanBinding(fan.index))
                    }
                }
            }
            .padding(20)
        }
        .navigationTitle("风扇控制")
    }

    private func perFanBinding(_ index: Int) -> Binding<FanConfig> {
        Binding(
            get: { model.config.perFan[index] ?? model.config.shared },
            set: { model.config.perFan[index] = $0 }
        )
    }
}

struct FanControlEditor: View {
    @Environment(AppModel.self) private var model
    let title: String
    let fanIndices: [Int]
    @Binding var config: FanConfig
    @ViewState private var showAdvanced = false

    private var fans: [FanInfo] { model.fans.filter { fanIndices.contains($0.index) } }
    private var minRPM: Double { fans.map(\.minRPM).min() ?? 1000 }
    private var maxRPM: Double { fans.map(\.maxRPM).max() ?? 6000 }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            header
            Picker("控制方式", selection: $config.mode.animation(.snappy)) {
                ForEach(ControlMode.allCases) { mode in
                    Label(mode.title, systemImage: mode.symbol).tag(mode)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()

            switch config.mode {
            case .auto: autoSection
            case .fixed: fixedSection
            case .curve: curveSection
            }
        }
        .card(padding: 18)
    }

    private var header: some View {
        HStack(spacing: 14) {
            Text(title).font(.title3.weight(.semibold))
            Spacer()
            ForEach(fans) { fan in
                HStack(spacing: 6) {
                    FanIcon(rpm: fan.actualRPM, fraction: fan.fraction, size: 14)
                    VStack(alignment: .leading, spacing: 0) {
                        Text(model.fanName(fan.index)).font(.caption2).foregroundStyle(.secondary)
                        Text("\(formatRPM(fan.actualRPM)) RPM").font(.callout.monospacedDigit().weight(.medium))
                    }
                }
                .padding(.horizontal, 10).padding(.vertical, 5)
                .background(RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(0.05)))
            }
        }
    }

    // MARK: Auto

    private var autoSection: some View {
        HStack(spacing: 10) {
            Image(systemName: "checkmark.shield").foregroundStyle(.green).font(.title2)
            Text("由 macOS 根据自身的散热策略控制风扇（低负载时风扇可能完全停转）。XYZ FanPilot 只做监控，不写入任何设置。")
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.vertical, 6)
    }

    // MARK: Fixed

    private var fixedSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline) {
                Text(formatRPM(config.fixedRPM))
                    .font(.system(size: 34, weight: .semibold, design: .rounded))
                    .monospacedDigit()
                    .contentTransition(.numericText())
                Text("RPM").foregroundStyle(.secondary)
                Spacer()
                let pct = maxRPM > minRPM ? (config.fixedRPM - minRPM) / (maxRPM - minRPM) * 100 : 0
                Text("\(Int(min(max(pct, 0), 100)))% 区间").foregroundStyle(.secondary).monospacedDigit()
            }
            Slider(value: $config.fixedRPM, in: minRPM...max(maxRPM, minRPM + 1), step: 50) {
                EmptyView()
            } minimumValueLabel: {
                Text(formatRPM(minRPM)).font(.caption).foregroundStyle(.secondary)
            } maximumValueLabel: {
                Text(formatRPM(maxRPM)).font(.caption).foregroundStyle(.secondary)
            }
            HStack {
                ForEach([("最低", 0.0), ("25%", 0.25), ("50%", 0.5), ("75%", 0.75), ("最高", 1.0)], id: \.0) { label, f in
                    Button(label) {
                        withAnimation { config.fixedRPM = (minRPM + (maxRPM - minRPM) * f).rounded() }
                    }
                }
            }
            .controlSize(.small)
        }
    }

    // MARK: Curve

    private var curveSection: some View {
        let live = model.value(for: config.source)
        let input = fanIndices.compactMap { model.curveInput[$0] }.max()
        let actual = fans.map(\.actualRPM).max()
        return VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                SourcePicker(source: $config.source)
                if let live {
                    Text(formatTemp(live, decimals: 1) + "C")
                        .font(.title3.monospacedDigit().weight(.semibold))
                        .foregroundStyle(Theme.temperature(live))
                }
                Spacer()
                Text("预设").foregroundStyle(.secondary).font(.callout)
                ForEach(CurvePreset.allCases) { preset in
                    Button {
                        withAnimation(.snappy) { config.apply(preset) }
                    } label: {
                        Label(preset.title, systemImage: preset.symbol)
                    }
                    .modifier(ProminentIf(active: preset.curve.sameShape(as: config.curve)))
                    .help(preset.idleToAuto ? "低温时交给 macOS，风扇可停转" : "风扇始终运转")
                }
            }

            CurveEditor(curve: $config.curve, minRPM: minRPM, maxRPM: maxRPM,
                        liveTemp: live, inputTemp: input, actualRPM: actual)
                .frame(height: 340)

            HStack(spacing: 16) {
                Label("拖动控制点调整 · 双击空白处添加 · 右键删除", systemImage: "hand.draw")
                Spacer()
                legendDot(color: .accentColor, text: "当前目标")
                legendRing(text: "实际转速")
            }
            .font(.caption)
            .foregroundStyle(.secondary)

            Divider()

            CurvePointsTable(curve: $config.curve, minRPM: minRPM, maxRPM: maxRPM)

            DisclosureGroup(isExpanded: $showAdvanced) {
                advanced.padding(.top, 8)
            } label: {
                Text("高级：迟滞与响应速度").font(.callout.weight(.medium))
            }
        }
    }

    private var advanced: some View {
        Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 12) {
            GridRow {
                Text("降速迟滞")
                Slider(value: $config.hysteresis, in: 0...10, step: 0.5).frame(width: 260)
                Text(String(format: "%.1f °C", config.hysteresis)).monospacedDigit()
                Text("温度回落超过该值才降低转速，避免风扇忽快忽慢").foregroundStyle(.secondary).font(.caption)
            }
            GridRow {
                Text("降速延迟")
                Slider(value: $config.downDelay, in: 0...30, step: 1).frame(width: 260)
                Text("\(Int(config.downDelay)) 秒").monospacedDigit()
                Text("温度回落后先保持转速一段时间，过滤 CPU 温度的瞬时尖峰").foregroundStyle(.secondary).font(.caption)
            }
            GridRow {
                Text("升速速度")
                Slider(value: $config.rampUp, in: 100...3000, step: 50).frame(width: 260)
                Text("\(Int(config.rampUp)) RPM/s").monospacedDigit()
                Text("每秒最多提高的转速").foregroundStyle(.secondary).font(.caption)
            }
            GridRow {
                Text("降速速度")
                Slider(value: $config.rampDown, in: 50...2000, step: 50).frame(width: 260)
                Text("\(Int(config.rampDown)) RPM/s").monospacedDigit()
                Text("每秒最多降低的转速，越小越平顺").foregroundStyle(.secondary).font(.caption)
            }
            GridRow {
                Text("低温交还系统")
                Toggle("", isOn: $config.idleToAuto).toggleStyle(.switch).labelsHidden()
                Text("")
                Text("低于曲线第一个点 \(Int(AppModel.idleReleaseDelay)) 秒后交给 macOS，风扇可停转；回升后立即接管").foregroundStyle(.secondary).font(.caption)
            }
        }
        .font(.callout)
    }

    private func legendDot(color: Color, text: String) -> some View {
        HStack(spacing: 4) {
            Circle().fill(color).frame(width: 8, height: 8)
            Text(text)
        }
    }

    private func legendRing(text: String) -> some View {
        HStack(spacing: 4) {
            Circle().strokeBorder(Color.secondary, lineWidth: 1.5).frame(width: 9, height: 9)
            Text(text)
        }
    }
}

/// Chooses the temperature a curve (or the menu bar) follows: a summary value, or any single
/// sensor from a submenu per group.
///
/// Built on `Menu`, not `Picker`: a menu-style Picker outside a Form makes AppKit start a live
/// discovery of the system's share extensions, after which every plug-in change anywhere on the
/// system wakes the app (measured: ~0.6% CPU, forever, once the page had been opened).
struct SourcePicker: View {
    @Environment(AppModel.self) private var model
    @Binding var source: SensorSource

    var body: some View {
        LabeledContent("温度来源") {
            Menu {
                Section("汇总") {
                    ForEach(SensorSource.builtins) { s in
                        Toggle(isOn: selected(s)) { Label(s.builtinTitle, systemImage: s.symbol) }
                    }
                }
                Section("单个传感器") {
                    ForEach(SensorGroup.allCases, id: \.self) { group in
                        let sensors = model.catalog.sensors.filter { $0.group == group }
                        if !sensors.isEmpty {
                            Menu {
                                ForEach(sensors) { s in
                                    Toggle(s.name, isOn: selected(.sensor(s.key)))
                                }
                            } label: {
                                Label(group.rawValue, systemImage: group.symbol)
                            }
                        }
                    }
                }
            } label: {
                Label(model.title(for: source), systemImage: source.symbol)
            }
            .fixedSize()
        }
    }

    private func selected(_ s: SensorSource) -> Binding<Bool> {
        Binding(get: { source == s }, set: { if $0 { source = s } })
    }
}

private struct ProminentIf: ViewModifier {
    let active: Bool

    func body(content: Content) -> some View {
        if active { content.buttonStyle(.borderedProminent) } else { content.buttonStyle(.bordered) }
    }
}
