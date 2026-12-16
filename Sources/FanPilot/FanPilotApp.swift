import SwiftUI
import SMCKit

@main
struct FanPilotApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    private let model = AppModel.shared

    var body: some Scene {
        Window("XYZ FanPilot", id: "main") {
            ContentView()
                .environment(model)
                .frame(minWidth: 980, minHeight: 660)
                .background(VisibilityReporter(surface: .mainWindow))
        }
        .defaultSize(width: 1200, height: 820)
        .commands {
            CommandGroup(after: .appInfo) {
                Button("检查更新…") { Task { await Updater.shared.check(userInitiated: true) } }
            }
        }

        MenuBarExtra {
            MenuBarPanel()
                .environment(model)
                .background(VisibilityReporter(surface: .menuPanel))
        } label: {
            MenuBarLabel().environment(model)
        }
        .menuBarExtraStyle(.window)
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        MainActor.assumeIsolated {
            AppModel.shared.start()
            Snapshotter.runIfRequested(model: AppModel.shared)
            Updater.shared.start()
        }
    }

    /// 有下载好的更新时，在这里换成新版本（之后 applicationWillTerminate 照常把风扇交还 macOS）
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        MainActor.assumeIsolated { Updater.shared.performPendingInstall() ? .terminateNow : .terminateCancel }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationWillTerminate(_ notification: Notification) {
        MainActor.assumeIsolated { AppModel.shared.shutdown() }
    }
}

struct ContentView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        NavigationSplitView {
            List(selection: Binding(get: { model.section }, set: { if let s = $0 { model.section = s } })) {
                ForEach(AppSection.allCases) { section in
                    Label(section.title, systemImage: section.symbol).tag(section)
                }
            }
            .navigationSplitViewColumnWidth(min: 180, ideal: 200)
            .safeAreaInset(edge: .bottom) { SidebarFooter() }
        } detail: {
            switch model.section {
            case .dashboard: DashboardView()
            case .control: ControlView()
            case .sensors: SensorsView()
            case .settings: SettingsView()
            }
        }
        .toolbar {
            ToolbarItem(placement: .status) {
                HelperToolbarChip()
            }
            ToolbarItem(placement: .primaryAction) {
                UpdateButton()
                    .labelStyle(.titleAndIcon)
            }
        }
    }
}

struct SidebarFooter: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach([SensorSource.cpuMax, .gpuMax]) { s in
                let v = model.value(for: s)
                HStack {
                    Text(s.builtinTitle).foregroundStyle(.secondary)
                    Spacer()
                    Text(formatTemp(v, decimals: 1)).foregroundStyle(v.map(Theme.temperature) ?? .secondary)
                }
            }
            ForEach(model.fans) { fan in
                HStack {
                    Text(model.fanName(fan.index)).foregroundStyle(.secondary)
                    Spacer()
                    Text(formatRPM(fan.actualRPM))
                }
            }
        }
        .font(.caption.monospacedDigit())
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color.primary.opacity(0.05)))
        .padding(10)
    }
}

/// 一直显示的“检查更新”按钮（主窗口工具栏和菜单栏面板）：
/// 有新版本时变成“x.y 可用”，点了打开更新窗口；否则立即检查一次
struct UpdateButton: View {
    var body: some View {
        let updater = Updater.shared
        Button {
            if updater.pendingVersion != nil {
                UpdateWindowController.shared.show()
            } else {
                Task { await updater.check(userInitiated: true) }
            }
        } label: {
            if let v = updater.pendingVersion {
                Label("\(v) 可用", systemImage: "arrow.down.circle.fill")
            } else {
                Label("检查更新", systemImage: "arrow.triangle.2.circlepath")
            }
        }
        .help(updater.pendingVersion.map { "XYZ FanPilot \($0) 可用，点这里更新" } ?? "检查有没有新版本（当前 \(Updater.currentVersion)）")
    }
}

struct HelperToolbarChip: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        Button {
            model.section = .settings
        } label: {
            if model.suspendNote != nil {
                StatusChip(text: model.suspendReasons.contains(.lidClosed) ? "合盖中 · 系统控制" : "唤醒中 · 系统控制",
                           color: .secondary, symbol: "laptopcomputer")
            } else {
                switch model.helperStatus {
                case .connected:
                    StatusChip(text: model.isControllingAnyFan ? "XYZ FanPilot 控制中" : "系统控制中",
                               color: model.isControllingAnyFan ? .accentColor : .green)
                case .unknown:
                    StatusChip(text: "检测中", color: .secondary)
                default:
                    StatusChip(text: model.helperStatus.title, color: .orange)
                }
            }
        }
        .buttonStyle(.plain)
        .help("风扇控制状态")
    }
}
