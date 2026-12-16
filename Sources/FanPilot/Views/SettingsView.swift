import ServiceManagement
import SwiftUI
import SMCKit

struct SettingsView: View {
    @Environment(AppModel.self) private var model
    @ViewState private var launchAtLogin = SMAppService.mainApp.status == .enabled
    @ViewState private var loginError: String?
    @AppStorage(Updater.Key.autoCheck) private var autoCheckUpdates = true

    var body: some View {
        @Bindable var model = model
        Form {
            Section("风扇控制助手") {
                HStack(spacing: 12) {
                    Image(systemName: helperIcon).font(.title2).foregroundStyle(helperColor)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(model.helperStatus.title).font(.callout.weight(.semibold))
                        Text("助手以 root 身份运行，只负责写入风扇转速。XYZ FanPilot 退出、崩溃或 \(Int(HelperConstants.sessionTimeout)) 秒无响应时，助手会自动把风扇交还给 macOS。")
                            .font(.caption).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer()
                }
                HStack {
                    Button(installTitle) { model.installHelper() }
                        .disabled(model.helperBusy)
                    if model.helperStatus != .notInstalled {
                        Button("卸载助手", role: .destructive) { model.uninstallHelper() }
                            .disabled(model.helperBusy)
                    }
                    Button("重新检测") { model.refreshHelperStatus() }
                    if model.helperBusy { ProgressView().controlSize(.small) }
                }
                LabeledContent("安装位置", value: HelperConstants.installedBinary)
                    .font(.caption)
                LabeledContent("日志", value: HelperConstants.logPath)
                    .font(.caption)
            }

            Section {
                Picker("窗口打开时的刷新间隔", selection: $model.config.refreshInterval) {
                    Text("0.5 秒").tag(0.5)
                    Text("1 秒").tag(1.0)
                    Text("2 秒").tag(2.0)
                    Text("3 秒").tag(3.0)
                    Text("5 秒").tag(5.0)
                }
                LabeledContent("已发现传感器", value: "\(model.catalog.sensors.count) 个")
                LabeledContent("风扇", value: model.fans.map { "\(model.fanName($0.index)) \(formatRPM($0.minRPM))–\(formatRPM($0.maxRPM)) RPM" }.joined(separator: "，"))
            } header: {
                Text("监控")
            } footer: {
                Text("窗口关闭、最小化或被完全遮挡时，XYZ FanPilot 不再刷新界面，只每 2–3 秒读取一次控制风扇所需的传感器（例如曲线跟随的 CPU 温度）和风扇转速。")
                    .font(.caption).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }

            Section {
                Toggle("合上盖子时把风扇交还 macOS", isOn: $model.config.releaseOnLidClose)
                Label("Mac 睡眠前总是把风扇交还 macOS，唤醒 \(Int(AppModel.wakeResumeDelay)) 秒后恢复你的设置", systemImage: "moon.zzz")
                    .foregroundStyle(.secondary)
            } header: {
                Text("合盖与睡眠")
            } footer: {
                Text("合盖但外接显示器继续工作时，打开此项会让 macOS 管理风扇（低温时风扇可完全停转），打开盖子后自动恢复。")
                    .font(.caption).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }

            Section("菜单栏") {
                Toggle("显示温度", isOn: $model.config.menuBarShowTemp)
                if model.config.menuBarShowTemp {
                    SourcePicker(source: $model.config.menuBarSource)
                }
                Toggle("显示风扇转速", isOn: $model.config.menuBarShowRPM)
                Toggle("隐藏 Dock 图标（只在菜单栏运行）", isOn: $model.config.hideDockIcon)
            }

            Section("启动") {
                Toggle("登录时启动 XYZ FanPilot", isOn: $launchAtLogin)
                    .onChange(of: launchAtLogin) { _, enable in
                        do {
                            if enable { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
                            loginError = nil
                        } catch {
                            loginError = "\(error.localizedDescription)（建议先把 XYZ FanPilot.app 放到“应用程序”文件夹）"
                            launchAtLogin = SMAppService.mainApp.status == .enabled
                        }
                    }
                if let loginError { Text(loginError).font(.caption).foregroundStyle(.red) }
            }

            Section("软件更新") {
                LabeledContent("当前版本", value: "\(Updater.currentVersion)（\(Updater.currentBuild)）")
                Toggle("每天自动检查更新", isOn: $autoCheckUpdates)
                HStack {
                    Button("检查更新…") { Task { await Updater.shared.check(userInitiated: true) } }
                    if let v = Updater.shared.pendingVersion {
                        Button("XYZ FanPilot \(v) 可用") { UpdateWindowController.shared.show() }
                            .buttonStyle(.link)
                    }
                }
            }

            Section("安全机制") {
                Label("退出 XYZ FanPilot 时，所有风扇自动恢复为系统控制", systemImage: "arrow.uturn.backward.circle")
                Label("CPU/GPU 温度 ≥ \(Int(HelperConstants.failsafeTemperature))°C 时助手强制全速，≤ \(Int(HelperConstants.failsafeRelease))°C 后恢复", systemImage: "flame")
                Label("目标转速始终限制在硬件允许的最小/最大值之间", systemImage: "gauge.with.dots.needle.33percent")
                Label("配置文件: \(AppModel.configURL.path)", systemImage: "doc")
                    .font(.caption)
            }
        }
        .formStyle(.grouped)
        .navigationTitle("设置")
    }

    private var installTitle: String {
        switch model.helperStatus {
        case .notInstalled: return "安装助手"
        case .outdated: return "更新助手"
        default: return "重新安装"
        }
    }

    private var helperIcon: String {
        switch model.helperStatus {
        case .connected: return "checkmark.shield.fill"
        case .outdated: return "arrow.triangle.2.circlepath"
        case .notResponding: return "exclamationmark.shield"
        default: return "lock.shield"
        }
    }

    private var helperColor: Color {
        switch model.helperStatus {
        case .connected: return .green
        case .outdated, .notResponding: return .orange
        default: return .secondary
        }
    }
}
