import SwiftUI
import SMCKit

/// Status item text. Reads only the two strings the model keeps for it, which change only when the
/// displayed text changes, so the menu bar is not redrawn for nothing.
struct MenuBarLabel: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let thermometer = Image(systemName: "thermometer.medium")
        let fan = Image(systemName: "fanblades.fill")
        switch (model.menuBarTempText, model.menuBarRPMText) {
        case let (temp?, rpm?):
            Text("\(thermometer) \(temp)  \(fan) \(rpm)").monospacedDigit()
        case let (temp?, nil):
            Text("\(thermometer) \(temp)").monospacedDigit()
        case let (nil, rpm?):
            Text("\(fan) \(rpm)").monospacedDigit()
        case (nil, nil):
            fan
        }
    }
}

struct MenuBarPanel: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Image(systemName: "fanblades.fill").foregroundStyle(Color.accentColor)
                Text("XYZ FanPilot").font(.headline)
                Spacer()
                if model.failsafeActive {
                    StatusChip(text: "过热保护", color: .red, symbol: "flame.fill")
                } else if model.suspendNote != nil {
                    StatusChip(text: "系统控制", color: .secondary, symbol: "laptopcomputer")
                } else if let preset = model.activeQuickPreset {
                    StatusChip(text: preset.title, color: .accentColor, symbol: preset.symbol)
                } else {
                    StatusChip(text: "自定义", color: .accentColor, symbol: "slider.horizontal.3")
                }
            }

            if let note = model.suspendNote {
                Label(note, systemImage: "info.circle")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            ForEach(model.fans) { fan in
                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 6) {
                        FanIcon(rpm: fan.actualRPM, fraction: fan.fraction, size: 12)
                        Text(model.fanName(fan.index)).font(.callout)
                        Spacer()
                        Text(fan.actualRPM < 1 ? "已停转" : "\(formatRPM(fan.actualRPM)) RPM")
                            .font(.callout.monospacedDigit().weight(.medium))
                    }
                    FanBar(fan: fan)
                }
            }

            Divider()

            Grid(horizontalSpacing: 10, verticalSpacing: 8) {
                GridRow {
                    miniTemp(.cpuMax)
                    miniTemp(.gpuMax)
                }
                GridRow {
                    miniTemp(.storage)
                    miniTemp(.battery)
                }
            }

            Divider()

            QuickPresetBar(compact: true)

            if model.needsHelper {
                Button {
                    model.installHelper()
                } label: {
                    Label("安装风扇控制助手", systemImage: "lock.shield")
                        .frame(maxWidth: .infinity)
                }
                .controlSize(.large)
            }

            if let v = Updater.shared.pendingVersion {
                Button {
                    UpdateWindowController.shared.show()
                } label: {
                    Label("XYZ FanPilot \(v) 可用", systemImage: "arrow.down.circle")
                        .frame(maxWidth: .infinity)
                }
            }

            HStack {
                Button {
                    openWindow(id: "main")
                    NSApp.activate()
                } label: {
                    Label("打开 XYZ FanPilot", systemImage: "macwindow")
                }
                Spacer()
                if Updater.shared.pendingVersion == nil {
                    UpdateButton()
                }
                Button("退出") { NSApp.terminate(nil) }
                    .padding(.leading, 6)
            }
            .buttonStyle(.borderless)
        }
        .padding(14)
        .frame(width: 310)
    }

    private func miniTemp(_ source: SensorSource) -> some View {
        let v = model.value(for: source)
        return HStack(spacing: 6) {
            Image(systemName: source.symbol).foregroundStyle(.secondary).frame(width: 16)
            Text(model.title(for: source)).font(.caption).foregroundStyle(.secondary)
            Spacer()
            Text(formatTemp(v, decimals: 1))
                .font(.callout.monospacedDigit().weight(.semibold))
                .foregroundStyle(v.map(Theme.temperature) ?? .secondary)
        }
        .padding(.horizontal, 8).padding(.vertical, 6)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(0.05)))
    }
}
