import AppKit
import SwiftUI
import UpdateKit

/// 检查更新与一键更新：更新信息（update.json）和更新包（XYZ-FanPilot.zip）发布在 GitHub Releases 上，
/// 更新包带有作者的 Ed25519 签名，用 Info.plist 里的公钥验证通过才会安装。
///
/// 调试用环境变量（和其他 FANPILOT_* 一样只在命令行启动时生效）：
///   FANPILOT_UPDATE_FEED=<url>        用这个地址代替 GitHub 上的 update.json
///   FANPILOT_UPDATE_AUTOINSTALL=1     （只在设置了 FANPILOT_UPDATE_FEED 时有效）发现新版本就直接下载安装，供 scripts/update-check.sh 使用
@MainActor
@Observable
final class Updater {
    static let shared = Updater()

    enum Key {
        static let autoCheck = "updateAutoCheck"
        static let lastCheck = "updateLastCheck"
        static let skippedVersion = "updateSkippedVersion"
    }

    enum Phase: Equatable {
        case idle
        case checking
        case upToDate
        case available(UpdateManifest)
        case downloading(UpdateManifest, Double)
        /// 已下载并验证好，等退出时安装
        case ready(UpdateManifest)
        case installing(UpdateManifest)
        case failed(String)
    }

    private(set) var phase: Phase = .idle

    @ObservationIgnored private var staged: URL?
    @ObservationIgnored private var stagingRoot: URL?
    @ObservationIgnored private var relaunchAfterInstall = false
    @ObservationIgnored private var downloadTask: URLSessionDownloadTask?
    @ObservationIgnored private var progressObservation: NSKeyValueObservation?
    @ObservationIgnored private var timer: Timer?

    // MARK: - 配置

    static var currentVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
    }

    static var currentBuild: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? ""
    }

    private static func infoString(_ key: String) -> String? {
        guard let s = Bundle.main.object(forInfoDictionaryKey: key) as? String,
              !s.trimmingCharacters(in: .whitespaces).isEmpty else { return nil }
        return s
    }

    private static let environment = ProcessInfo.processInfo.environment
    private static let feedOverride = environment["FANPILOT_UPDATE_FEED"].flatMap { $0.isEmpty ? nil : URL(string: $0) }
    private static let autoInstallForTesting = feedOverride != nil && environment["FANPILOT_UPDATE_AUTOINSTALL"] != nil

    /// 例如 https://github.com/<作者>/XYZ-FanPilot/releases/latest/download/update.json
    static var feedURL: URL? {
        if let feedOverride { return feedOverride }
        guard let repo = infoString("FPUpdateRepository") else { return nil }
        return URL(string: "https://github.com/\(repo)/releases/latest/download/update.json")
    }

    static var releasesPage: URL? {
        guard let repo = infoString("FPUpdateRepository") else { return nil }
        return URL(string: "https://github.com/\(repo)/releases/latest")
    }

    var isBusy: Bool {
        switch phase {
        case .checking, .downloading, .installing: return true
        default: return false
        }
    }

    /// 发现了、正在下载或已经下载好的新版本号（菜单栏面板和设置页用来提示）
    var pendingVersion: String? {
        switch phase {
        case .available(let m), .downloading(let m, _), .ready(let m), .installing(let m): return m.version
        default: return nil
        }
    }

    // MARK: - 检查

    /// 启动后调用。XYZ FanPilot 会一直开在菜单栏里，所以除了启动时，之后每 6 小时也看一眼；
    /// 只有开着自动检查、并且距上次检查超过 20 小时才真的联网
    func start() {
        UserDefaults.standard.register(defaults: [Key.autoCheck: true])
        checkIfDue()
        let t = Timer(timeInterval: 6 * 3600, repeats: true) { _ in
            MainActor.assumeIsolated { Updater.shared.checkIfDue() }
        }
        t.tolerance = 30 * 60
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    private func checkIfDue() {
        let d = UserDefaults.standard
        guard d.bool(forKey: Key.autoCheck) else { return }
        guard Date().timeIntervalSince1970 - d.double(forKey: Key.lastCheck) > 20 * 3600 || Self.feedOverride != nil else { return }
        Task { await check(userInitiated: false) }
    }

    func check(userInitiated: Bool) async {
        if isBusy || phase.isReady {
            if userInitiated { UpdateWindowController.shared.show() }
            return
        }
        guard let feed = Self.feedURL else {
            if userInitiated {
                phase = .failed("这个版本的 XYZ FanPilot 没有设置更新地址。")
                UpdateWindowController.shared.show()
            }
            return
        }
        let known: UpdateManifest? = { if case .available(let m) = phase { return m } else { return nil } }()
        if userInitiated {
            phase = .checking
            UpdateWindowController.shared.show()
        }
        do {
            var req = URLRequest(url: feed, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData, timeoutInterval: 20)
            req.setValue("XYZ-FanPilot/\(Self.currentVersion)", forHTTPHeaderField: "User-Agent")
            let (data, response) = try await URLSession.shared.data(for: req)
            UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: Key.lastCheck)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 200
            if status == 404 {
                // 还没有发布过带更新信息的版本
                phase = userInitiated ? .upToDate : (known.map { .available($0) } ?? .idle)
                return
            }
            guard (200..<300).contains(status) else { throw UpdateError("服务器返回了错误（HTTP \(status)）。") }
            guard let manifest = try? UpdateManifest.decode(data) else { throw UpdateError("更新信息的格式不对。") }
            guard AppVersion.isNewer(manifest.version, than: Self.currentVersion) else {
                phase = userInitiated ? .upToDate : .idle
                return
            }
            if !userInitiated,
               UserDefaults.standard.string(forKey: Key.skippedVersion) == manifest.version {
                phase = .idle
                return
            }
            phase = .available(manifest)
            if Self.autoInstallForTesting {
                startUpdate()
            } else if userInitiated || known?.version != manifest.version {
                // 自动检查时，同一个版本只弹一次窗口；之后在菜单栏面板里提示
                UpdateWindowController.shared.show()
            }
        } catch {
            phase = userInitiated ? .failed("检查更新失败：\(Self.describe(error))") : (known.map { .available($0) } ?? .idle)
        }
    }

    func skip(_ m: UpdateManifest) {
        UserDefaults.standard.set(m.version, forKey: Key.skippedVersion)
        phase = .idle
        UpdateWindowController.shared.close()
    }

    /// “以后再说”：关掉窗口，菜单栏面板里继续提示有新版本
    func later() {
        UpdateWindowController.shared.close()
    }

    func dismiss() {
        switch phase {
        case .upToDate, .failed, .checking: phase = .idle
        default: break
        }
        UpdateWindowController.shared.close()
    }

    // MARK: - 下载与验证

    func startUpdate() {
        guard case .available(let m) = phase else { return }
        if let reason = UpdatePackage.installBlocker(for: Bundle.main.bundleURL) { phase = .failed(reason); return }
        if let min = m.minimumSystemVersion, !Self.systemIsAtLeast(min) {
            phase = .failed("XYZ FanPilot \(m.version) 需要 macOS \(min) 或更高版本。")
            return
        }
        guard let key = Self.infoString("FPUpdatePublicKey") else {
            phase = .failed("这个版本的 XYZ FanPilot 没有内置签名公钥，不能自动更新。请到下载页面手动下载新版本。")
            return
        }
        phase = .downloading(m, 0)
        var req = URLRequest(url: m.url, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData, timeoutInterval: 60)
        req.setValue("XYZ-FanPilot/\(Self.currentVersion)", forHTTPHeaderField: "User-Agent")
        let task = URLSession.shared.downloadTask(with: req) { [weak self] tmp, response, error in
            // 临时文件在这个回调返回后就会被删除，先挪走
            let result: Result<URL, Error>
            if let error {
                result = .failure(error)
            } else if let status = (response as? HTTPURLResponse)?.statusCode, !(200..<300).contains(status) {
                result = .failure(UpdateError("服务器返回了错误（HTTP \(status)）。"))
            } else if let tmp {
                let dest = FileManager.default.temporaryDirectory
                    .appendingPathComponent("FanPilot-update-\(UUID().uuidString).zip")
                do {
                    try FileManager.default.moveItem(at: tmp, to: dest)
                    result = .success(dest)
                } catch {
                    result = .failure(error)
                }
            } else {
                result = .failure(UpdateError("没有收到更新包。"))
            }
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self?.downloadFinished(result, manifest: m, publicKey: key) }
            }
        }
        progressObservation = task.progress.observe(\.fractionCompleted) { [weak self] progress, _ in
            let f = progress.fractionCompleted
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, case .downloading(let current, _) = self.phase else { return }
                    self.phase = .downloading(current, f)
                }
            }
        }
        downloadTask = task
        task.resume()
    }

    func cancelDownload() {
        downloadTask?.cancel()
    }

    private func downloadFinished(_ result: Result<URL, Error>, manifest m: UpdateManifest, publicKey: String) {
        progressObservation = nil
        downloadTask = nil
        let zip: URL
        switch result {
        case .failure(let e as URLError) where e.code == .cancelled:
            phase = .available(m)
            return
        case .failure(let e):
            phase = .failed("下载失败：\(Self.describe(e))")
            return
        case .success(let url):
            zip = url
        }
        let target = Bundle.main.bundleURL
        let bundleID = Bundle.main.bundleIdentifier ?? ""
        let current = Self.currentVersion
        Task {
            let prepared = await Task.detached(priority: .userInitiated) {
                UpdatePackage.prepare(zip: zip, manifest: m, publicKey: publicKey, target: target,
                                      bundleID: bundleID, currentVersion: current)
            }.value
            try? FileManager.default.removeItem(at: zip)
            switch prepared {
            case .success(let s):
                staged = s.app
                stagingRoot = s.root
                installNow(m)
            case .failure(let e):
                phase = .failed(e.message)
            }
        }
    }

    // MARK: - 安装

    /// 退出 XYZ FanPilot（风扇先交还 macOS），退出时换成新版本并重新打开
    func installNow(_ m: UpdateManifest? = nil) {
        guard staged != nil else { return }
        let manifest: UpdateManifest
        if let m { manifest = m } else if case .ready(let r) = phase { manifest = r } else { return }
        phase = .installing(manifest)
        relaunchAfterInstall = true
        DispatchQueue.main.async { NSApp.terminate(nil) }
    }

    /// 由 AppDelegate.applicationShouldTerminate 调用。没有待安装的更新、或安装成功时返回 true
    func performPendingInstall() -> Bool {
        guard let app = staged else { return true }
        let target = Bundle.main.bundleURL
        let manifest: UpdateManifest? = {
            switch phase {
            case .installing(let m), .ready(let m): return m
            default: return nil
            }
        }()
        let installed: URL
        do {
            installed = try UpdatePackage.install(app, replacing: target)
        } catch {
            staged = nil
            cleanUpStaging()
            relaunchAfterInstall = false
            phase = .failed("安装 XYZ FanPilot \(manifest?.version ?? "") 失败：\(error.localizedDescription)")
            UpdateWindowController.shared.show()
            return false
        }
        staged = nil
        cleanUpStaging()
        if relaunchAfterInstall { Self.relaunch(installed) }
        return true
    }

    private func cleanUpStaging() {
        if let root = stagingRoot { try? FileManager.default.removeItem(at: root) }
        stagingRoot = nil
    }

    /// 等当前进程退出后重新打开（最多等 30 秒，超时就不打开）
    private static func relaunch(_ app: URL) {
        let pid = ProcessInfo.processInfo.processIdentifier
        let script = "i=0; while kill -0 \(pid) 2>/dev/null && [ $i -lt 300 ]; do sleep 0.1; i=$((i+1)); done; "
            + "kill -0 \(pid) 2>/dev/null || /usr/bin/open \"$0\""
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = ["-c", script, app.path]
        // open 会把环境变量带给新打开的应用；调试用的更新地址不能留给新版本
        var env = ProcessInfo.processInfo.environment
        env["FANPILOT_UPDATE_FEED"] = nil
        env["FANPILOT_UPDATE_AUTOINSTALL"] = nil
        p.environment = env
        p.standardInput = FileHandle.nullDevice
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        try? p.run()
    }

    private static func systemIsAtLeast(_ version: String) -> Bool {
        let v = ProcessInfo.processInfo.operatingSystemVersion
        let current = "\(v.majorVersion).\(v.minorVersion).\(v.patchVersion)"
        return !AppVersion.isNewer(version, than: current)
    }

    private static func describe(_ error: Error) -> String {
        if let e = error as? UpdateError { return e.message }
        if let e = error as? URLError {
            switch e.code {
            case .notConnectedToInternet, .networkConnectionLost: return "没有连接到网络。"
            case .timedOut: return "连接超时，请稍后再试。"
            case .cannotFindHost, .cannotConnectToHost, .dnsLookupFailed: return "连不上 GitHub，请检查网络后再试。"
            default: break
            }
        }
        return error.localizedDescription
    }
}

private extension Updater.Phase {
    var isReady: Bool { if case .ready = self { return true } else { return false } }
}

// MARK: - 窗口

@MainActor
final class UpdateWindowController: NSWindowController {
    static let shared = UpdateWindowController()

    private init() {
        let host = NSHostingController(rootView: UpdateView())
        host.sizingOptions = [.preferredContentSize]
        let window = NSWindow(contentViewController: host)
        window.styleMask = [.titled, .closable]
        window.title = "软件更新"
        window.isReleasedWhenClosed = false
        super.init(window: window)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func show() {
        if window?.isVisible != true { window?.center() }
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate()
    }
}

struct UpdateView: View {
    private let updater = Updater.shared
    @AppStorage(Updater.Key.autoCheck) private var autoCheck = true

    var body: some View {
        HStack(alignment: .top, spacing: 16) {
            Image(nsImage: NSApp.applicationIconImage)
                .resizable()
                .frame(width: 64, height: 64)
            VStack(alignment: .leading, spacing: 10) {
                content
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(20)
        .frame(width: 500)
        .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder
    private var content: some View {
        switch updater.phase {
        case .idle, .checking:
            Text("正在检查更新…").font(.headline)
            ProgressView().progressViewStyle(.linear)
            HStack {
                Spacer()
                Button("取消") { updater.dismiss() }
            }
        case .upToDate:
            Text("XYZ FanPilot 已是最新版本").font(.headline)
            secondary("当前版本 \(Updater.currentVersion)。")
            Toggle("每天自动检查更新", isOn: $autoCheck)
            HStack {
                Spacer()
                Button("好") { updater.dismiss() }.keyboardShortcut(.defaultAction)
            }
        case .available(let m):
            Text("XYZ FanPilot \(m.version) 可用").font(.headline)
            secondary("你现在用的是 \(Updater.currentVersion)。点“立即更新”后，XYZ FanPilot 会下载新版本、自动替换并重新打开。替换的几秒钟里风扇交给 macOS 控制，重新打开后恢复你的设置。")
            notes(m)
            Toggle("每天自动检查更新", isOn: $autoCheck)
            HStack {
                Button("跳过这个版本") { updater.skip(m) }
                Spacer()
                Button("以后再说") { updater.later() }
                Button("立即更新") { updater.startUpdate() }.keyboardShortcut(.defaultAction)
            }
            .padding(.top, 4)
        case .downloading(let m, let fraction):
            Text("正在下载 XYZ FanPilot \(m.version)…").font(.headline)
            ProgressView(value: fraction)
            if let size = m.size {
                secondary("\(Self.megabytes(Double(size) * fraction)) / \(Self.megabytes(Double(size)))")
            }
            HStack {
                Spacer()
                Button("取消") { updater.cancelDownload() }
            }
        case .ready(let m):
            Text("XYZ FanPilot \(m.version) 已经下载好了").font(.headline)
            secondary("退出 XYZ FanPilot 时会自动换成新版本。也可以现在就安装并重新打开。")
            HStack {
                Spacer()
                Button("稍后") { UpdateWindowController.shared.close() }
                Button("安装并重新打开") { updater.installNow() }.keyboardShortcut(.defaultAction)
            }
        case .installing(let m):
            Text("正在安装 XYZ FanPilot \(m.version)…").font(.headline)
            ProgressView().progressViewStyle(.linear)
            secondary("XYZ FanPilot 会自动退出并重新打开。")
        case .failed(let message):
            Text("无法完成更新").font(.headline)
            secondary(message).textSelection(.enabled)
            HStack {
                if let page = Updater.releasesPage {
                    Button("打开下载页面") { NSWorkspace.shared.open(page) }
                }
                Spacer()
                Button("好") { updater.dismiss() }.keyboardShortcut(.defaultAction)
            }
        }
    }

    @ViewBuilder
    private func notes(_ m: UpdateManifest) -> some View {
        let text = ReleaseNotes.plainText(m.notes ?? "")
        if !text.isEmpty {
            ScrollView {
                Text((try? AttributedString(markdown: text, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)))
                        ?? AttributedString(text))
                    .font(.system(size: 12))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
                    .padding(10)
            }
            .frame(maxHeight: 200)
            .fixedSize(horizontal: false, vertical: true)
            .background(RoundedRectangle(cornerRadius: 6).fill(Color.secondary.opacity(0.08)))
        }
    }

    private func secondary(_ s: String) -> some View {
        Text(s)
            .font(.system(size: 12))
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private static func megabytes(_ bytes: Double) -> String {
        String(format: "%.1f MB", bytes / 1_048_576)
    }
}
