import AppKit
import SwiftUI

extension Notification.Name {
    static let showSettings = Notification.Name("com.macall.app.showSettings")
    static let quitRequest = Notification.Name("com.macall.app.quitRequest")
    /// 全局快捷键命中后、覆盖层浮窗（`NSApp.activate`）可能触发 `applicationShouldHandleReopen`
    /// 误把设置页打开。命中时广播此通知，让 AppDelegate 在随后极短时间内忽略该 reopen。
    static let hotkeyActivation = Notification.Name("com.macall.app.hotkeyActivation")
    /// DockToggleFeature 接管了这次 Dock 点击（反转了某 App）后广播，
    /// AppDelegate 据此在极短时间内忽略系统的 reopen 回调，避免「最小化后又被 reopen 恢复」。
    static let dockToggleHandled = Notification.Name("com.macall.dockToggleHandled")
    /// 系统通过 reopen 恢复了 macall 窗口（点 Dock 图标）后广播，
    /// DockToggleFeature 据此清掉「已最小化」记账，避免下次反转空转一次。
    static let windowRestoredByReopen = Notification.Name("com.macall.windowRestoredByReopen")
    /// 运行时切换某功能总开关（FeatureRegistry.setEnabled）后广播。
    /// userInfo: ["id": String, "enabled": Bool]
    static let featureEnabledChanged = Notification.Name("com.macall.featureEnabledChanged")
    /// 系统音频设备列表发生变化（插入/拔出/蓝牙连接等）。
    static let audioDevicesChanged = Notification.Name("com.macall.audioDevicesChanged")
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var registry: FeatureRegistry!
    private var monitor: MonitorFeature!
    private var settingsModel: SettingsModel!
    private var statusBarManager: StatusBarManager!
    private var volumeStatusBarManager: VolumeStatusBarManager!
    private var toolboxFeature: ToolboxFeature!
    private var keyboardCleanFeature: KeyboardCleanFeature!
    private var settingsWindowController: SettingsWindowController!

    func applicationDidFinishLaunching(_ notification: Notification) {
        // 崩溃记录器已在 main.swift 进入 NSApplication 之前安装，此处不再重复。

        // 单实例保护：若已有实例在跑，让旧实例退出，当前新编译的二进制接管。
        let others = NSRunningApplication.runningApplications(withBundleIdentifier: AppVersion.bundleID)
            .filter { $0 != NSRunningApplication.current }
        if !others.isEmpty {
            DistributedNotificationCenter.default().postNotificationName(.quitRequest, object: nil)
            Thread.sleep(forTimeInterval: 0.4)
        }

        DistributedNotificationCenter.default().addObserver(
            forName: .showSettings, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.showSettings() }
        }
        DistributedNotificationCenter.default().addObserver(
            forName: .quitRequest, object: nil, queue: .main
        ) { _ in
            MainActor.assumeIsolated { NSApp.terminate(nil) }
        }
        // 快捷键命中后短窗口内忽略由 `NSApp.activate` 引发的「重新打开」——否则浮层（放大镜等）
        // 激活 App 时会被误判为「用户点击 Dock」，把设置页也弹出来。真实 Dock 点击不在此窗口内。
        NotificationCenter.default.addObserver(
            forName: .hotkeyActivation, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.suppressReopenUntil = Date().addingTimeInterval(0.6) }
        }
        // DockToggleFeature 接管了点击（已最小化 / 已隐藏某 App），此时系统的 reopen
        // 回调不能再去恢复窗口，否则反转会立刻被抵消，表现为「点了没反应」。
        NotificationCenter.default.addObserver(
            forName: .dockToggleHandled, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.suppressReopenUntil = Date().addingTimeInterval(0.6) }
        }

        // 构建功能容器。保留 MonitorFeature 实例以驱动菜单栏与仪表盘。
        let config = Configuration.load()
        monitor = MonitorFeature()
        registry = FeatureRegistry(config: config)
        let toolboxFeature = ToolboxFeature()
        let keyboardCleanFeature = KeyboardCleanFeature()
        let features: [Feature] = [
            monitor,
            PreviewFeature(),
            WindowSnapFeature(),
            HideWindowsFeature(),
            DisplayMoveFeature(),
            EdgeSnapFeature(),
            DockToggleFeature(),
            AppSwitcherFeature(),
            ClipboardHistoryFeature(),
            WindowLayoutFeature(),
            PowerActionsFeature(),
            SnippetsFeature(),
            QRFeature(),
            ColorPickerFeature(),
            VolumeFeature(),
            OutputSwitcherFeature(),
            InputSwitcherFeature(),
            MicControlFeature(),
            HotkeyCheatSheetFeature(),
            AlwaysOnTopFeature(),
            ClipboardOCRFeature(),
            MagnifierFeature(),
            DevicePriorityFeature(),
            DDCFeature(),
            TouchpadControlFeature(),
            MouseOptimizeFeature(),
            toolboxFeature,
            keyboardCleanFeature,
        ]
        for f in features { registry.register(f) }
        registry.installAll()

        // 工具箱面板「工具箱设置」按钮跳到设置页的「工具箱」标签。
        self.toolboxFeature = toolboxFeature
        self.keyboardCleanFeature = keyboardCleanFeature
        toolboxFeature.onOpenSettings = { [weak self] in
            MainActor.assumeIsolated {
                self?.showToolsSettings()
            }
        }

        settingsModel = SettingsModel(config: config, registry: registry)

        // 状态栏 + 弹窗：照搬 macometer 的 StatusBarManager（内部已含 NSHostingView
        // 自适应宽度、弹窗自适应高度、激活后定位等做法），仅做框架接入。
        let menuVM = MenuViewModel(monitor: monitor.monitor)
        settingsWindowController = SettingsWindowController(model: settingsModel)
        // 关闭窗口会把 Dock 图标临时收起；任何路径再次打开设置时都要把它恢复出来。
        settingsWindowController.onWillShow = { [weak self] in
            self?.dockIconSuppressed = false
            self?.applyActivationPolicy()
        }
        // 关闭（红灯 / ⌘W）：关界面、不退出 App，Dock 图标临时收起。
        settingsWindowController.onWillClose = { [weak self] in
            guard let self else { return }
            self.dockIconSuppressed = true
            self.applyActivationPolicy()
            Log.info("[dock] 设置窗口关闭：Dock 图标收起，App 继续在菜单栏运行")
        }
        // 最小化（黄灯 / ⌘M）：Dock 图标保留，点 Dock 图标可恢复窗口。
        settingsWindowController.onDidMiniaturize = { [weak self] in
            guard let self else { return }
            self.dockIconSuppressed = false
            self.applyActivationPolicy()
            Log.info("[dock] 设置窗口最小化：Dock 图标保留")
        }
        statusBarManager = StatusBarManager(
            viewModel: menuVM,
            settingsWindowController: settingsWindowController,
            isMonitorEnabled: { [weak registry] in registry?.isEnabled("monitor") ?? true })
        volumeStatusBarManager = VolumeStatusBarManager(settingsWindowController: settingsWindowController, settingsModel: settingsModel)

        // Dock 图标：默认显示，点图标即可打开设置（见 applicationShouldHandleReopen）。
        installMainMenu()
        applyActivationPolicy()
        observeDockIconPreference()

        Log.startup("macall 启动 — 版本 \(AppVersion.display) (build \(AppVersion.build))")
        Log.info("[permission] 辅助功能=\(Permissions.isAccessibilityWorking()) 输入监控=\(Permissions.inputMonitoringGranted) 屏幕录制=\(Permissions.isScreenRecordingTrusted())")

        // 启动后延迟检查上次运行是否留下崩溃日志，若有则提示用户反馈。
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
            let crashes = CrashReporter.shared.checkPreviousCrashes()
            guard !crashes.isEmpty else { return }
            let alert = NSAlert()
            alert.messageText = IadenteL10n.t("检测到 \(crashes.count) 条崩溃记录", "\(crashes.count) crash log(s) detected")
            alert.informativeText = IadenteL10n.t(
                """
                macall 上次运行发生了崩溃。两份日志都已就绪：

                ① 应用日志（含出错指令 imageOffset）
                \(CrashReporter.shared.crashDir.path)

                ② 系统崩溃报告（已符号化，定位最准）
                \(CrashReporter.shared.systemReportsDir.path)/macall-*.ips

                反馈时优先提供 ②。
                """,
                """
                macall crashed last run. Both logs are ready:

                ① App log (includes the crashing instruction imageOffset)
                \(CrashReporter.shared.crashDir.path)

                ② System crash report (symbolicated, most accurate)
                \(CrashReporter.shared.systemReportsDir.path)/macall-*.ips

                Prefer providing ② when reporting.
                """
            )
            alert.alertStyle = .warning
            alert.addButton(withTitle: IadenteL10n.t("打开系统报告", "Open System Reports"))
            alert.addButton(withTitle: IadenteL10n.t("打开应用日志", "Open App Logs"))
            alert.addButton(withTitle: IadenteL10n.t("忽略", "Ignore"))
            switch alert.runModal() {
            case .alertFirstButtonReturn:
                CrashReporter.shared.revealLatestSystemReport()
            case .alertSecondButtonReturn:
                CrashReporter.shared.openCrashesFolder()
            default:
                break
            }
        }

        checkCriticalPermissions()

        NSWorkspace.shared.notificationCenter.addObserver(
            self,
            selector: #selector(didWake),
            name: NSWorkspace.didWakeNotification,
            object: nil
        )
    }

    // MARK: - Dock 图标
    //
    // Info.plist 的 `LSUIElement=true` 只决定**启动瞬间**的形态（避免冷启动时 Dock 图标
    // 一闪而过），真正生效的是运行时的 activationPolicy。这里把它做成可切换：
    //   开 → `.regular`：Dock 里有图标，点一下就打开设置（applicationShouldHandleReopen）。
    //   关 → `.accessory`：回到纯菜单栏常驻。
    //
    // 两个坑：
    //   1. 切到 `.regular` 后要 activate 一次，否则新出现的 Dock 图标偶尔不响应点击
    //      —— AppKit 需要一次激活来完成 UI 元素注册。
    //   2. 切回 `.accessory` 时若本 App 正在最前台，菜单栏会残留我们的菜单，
    //      所以要主动把前台让出去。
    //
    // 「关闭设置窗口」会临时把图标收起（dockIconSuppressed），但偏好本身不变；
    // 再次打开设置 / 切换偏好开关即可恢复。最小化不收起图标。

    private func applyActivationPolicy() {
        let wantDock = Defaults[.showDockIcon] && !dockIconSuppressed
        let target: NSApplication.ActivationPolicy = wantDock ? .regular : .accessory
        guard NSApp.activationPolicy() != target else { return }
        NSApp.setActivationPolicy(target)
        if wantDock {
            NSApp.activate(ignoringOtherApps: false)
        } else {
            NSApp.deactivate()
        }
        Log.info("[dock] 图标\(wantDock ? "已显示" : "已隐藏")（activationPolicy=\(wantDock ? "regular" : "accessory")）")
    }

    private func observeDockIconPreference() {
        Task { [weak self] in
            for await _ in Defaults.updates(.showDockIcon, initial: false) {
                // 用户主动动开关 = 明确意图，撤销「关闭窗口时的临时收起」。
                self?.dockIconSuppressed = false
                self?.applyActivationPolicy()
            }
        }
    }

    /// `.regular` 模式下 App 会占据菜单栏，`NSApp.mainMenu` 为 nil 时那里是一片空白，看着像坏了。
    /// 顺带补上标准「编辑」菜单——没有它，设置窗口里的输入框连 ⌘C / ⌘V 都用不了。
    private func installMainMenu() {
        guard NSApp.mainMenu == nil else { return }
        let mainMenu = NSMenu()

        let appItem = NSMenuItem()
        let appMenu = NSMenu()
        appMenu.addItem(
            withTitle: IadenteL10n.t("关于 macall", "About macall"),
            action: Selector(("orderFrontStandardAboutPanel:")), keyEquivalent: "")
        appMenu.addItem(.separator())
        let settingsItem = NSMenuItem(
            title: IadenteL10n.t("设置…", "Settings…"),
            action: #selector(showSettings), keyEquivalent: ",")
        settingsItem.target = self
        appMenu.addItem(settingsItem)
        appMenu.addItem(.separator())
        let hideItem = NSMenuItem(
            title: IadenteL10n.t("隐藏 macall", "Hide macall"),
            action: #selector(hideApp), keyEquivalent: "h")
        hideItem.target = self
        appMenu.addItem(hideItem)
        appMenu.addItem(
            withTitle: IadenteL10n.t("退出 macall", "Quit macall"),
            action: Selector(("terminate:")), keyEquivalent: "q")
        appItem.submenu = appMenu
        mainMenu.addItem(appItem)

        let editItem = NSMenuItem()
        let editMenu = NSMenu(title: IadenteL10n.t("编辑", "Edit"))
        let editEntries: [(String, String, String, String)] = [
            ("撤销", "Undo", "undo:", "z"),
            ("重做", "Redo", "redo:", "Z"),
            ("", "", "-", ""),
            ("剪切", "Cut", "cut:", "x"),
            ("拷贝", "Copy", "copy:", "c"),
            ("粘贴", "Paste", "paste:", "v"),
            ("全选", "Select All", "selectAll:", "a"),
        ]
        for (zh, en, sel, key) in editEntries {
            if sel == "-" {
                editMenu.addItem(.separator())
            } else {
                editMenu.addItem(
                    withTitle: IadenteL10n.t(zh, en), action: Selector((sel)), keyEquivalent: key)
            }
        }
        editItem.submenu = editMenu
        mainMenu.addItem(editItem)

        // 窗口菜单：让「关闭 / 最小化」与红绿灯按钮走完全相同的代码路径，
        // 并且 ⌘W / ⌘M 在设置窗口里可直接操作。
        let windowItem = NSMenuItem()
        let windowMenu = NSMenu(title: IadenteL10n.t("窗口", "Window"))
        let closeItem = NSMenuItem(
            title: IadenteL10n.t("关闭窗口", "Close Window"),
            action: #selector(closeSettingsWindow), keyEquivalent: "w")
        closeItem.target = self
        windowMenu.addItem(closeItem)
        let minimizeItem = NSMenuItem(
            title: IadenteL10n.t("最小化", "Minimize"),
            action: #selector(minimizeSettingsWindow), keyEquivalent: "m")
        minimizeItem.target = self
        windowMenu.addItem(minimizeItem)
        windowItem.submenu = windowMenu
        mainMenu.addItem(windowItem)

        NSApp.mainMenu = mainMenu
    }

    /// ⌘W / 「窗口 › 关闭窗口」：等价于点红灯，触发 windowWillClose → 收起 Dock 图标。
    @objc private func closeSettingsWindow() {
        guard let win = settingsWindowController?.window, win.isVisible else { return }
        win.performClose(nil)
    }

    /// ⌘M / 「窗口 › 最小化」：等价于点黄灯，Dock 图标保留，点 Dock 可恢复。
    @objc private func minimizeSettingsWindow() {
        guard let win = settingsWindowController?.window, win.isVisible, !win.isMiniaturized else { return }
        win.performMiniaturize(nil)
    }

    /// ⌘H / 「macall › 隐藏 macall」：像普通 App 一样隐藏整个 App（窗口从屏幕移除，
    /// Dock 图标保留）。点 Dock 图标时由 applicationShouldHandleReopen 取消隐藏并恢复。
    @objc private func hideApp() {
        NSApp.hide(nil)
        Log.info("[dock] ⌘H：隐藏 macall（Dock 图标保留，点图标恢复）")
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        if menuItem.action == #selector(closeSettingsWindow) ||
            menuItem.action == #selector(minimizeSettingsWindow) {
            return settingsWindowController?.window?.isVisible == true
        }
        return true
    }

    // MARK: - 设置窗口（由 macometer 风格的 StatusBarManager 与欢迎流程共用）

    @objc func showSettings() {
        settingsWindowController?.showSettings(tab: .general)
    }

    /// 工具箱面板的「工具箱设置」按钮：跳到设置页的「工具箱」标签。
    @objc func showToolsSettings() {
        settingsWindowController?.showSettings(tab: .tools)
    }

    // MARK: - 关键权限自检

    /// 启动后主动检查「辅助功能」。这一项一旦缺失，全局快捷键（CGEventTap 需要辅助功能
    /// 才能以 `.defaultTap` 方式消费按键）与全部窗口操作（AX API）会**同时静默失效**——
    /// 外在表现就是「所有功能都用不了」，而界面上没有任何提示，用户只会以为程序坏了。
    /// 因此这里必须弹窗告知并直达系统设置，而不是只写一行日志。
    private func checkCriticalPermissions() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.8) {
            // 已经在跑欢迎流程（首次启动会弹设置窗）时往后让一让，避免两个窗打架。
            if Permissions.isAccessibilityWorking() { return }
            // 用自定义浮层（含「拖入 macall 自动授权」拖拽区）取代 NSAlert；
            // 重启逻辑已迁至 PermissionGuideController.relaunch()。
            PermissionGuideController.shared.show()
        }
    }

    /// 应用获得焦点时（权限通常已授予）重建全局监听。
    func applicationDidBecomeActive(_ notification: Notification) {
        registry?.ensureAllTaps()
    }

    @objc private func didWake() {
        registry?.reenableAll()
    }

    /// 「关闭设置窗口」后临时收起 Dock 图标；App 本身不退出，菜单栏图标仍在。
    /// 再次打开设置 / 用户切换「显示 Dock 图标」偏好时清除。
    private var dockIconSuppressed = false
    /// 快捷键命中后、覆盖层 `NSApp.activate` 会触发「重新打开」；此时间窗内忽略，
    /// 避免把设置页误弹出来。真实 Dock 点击不在此窗口内。
    private var suppressReopenUntil: Date = .distantPast

    /// 像普通 App 一样处理 Dock 图标点击：
    ///   · 隐藏态（⌘H 收起）→ 取消隐藏，窗口自然回来
    ///   · 最小化态（黄灯 / ⌘M）→ 恢复窗口
    ///   · 正常态 → 打开设置窗口
    /// 「已激活时的反转（最小化 / 隐藏）」仍由 DockToggleFeature 统一接管，
    /// 这里只负责「App 处于关闭/最小化/隐藏时用图标把它叫回来」这半边。
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows _: Bool) -> Bool {
        // 覆盖层（放大镜/二维码/取色/片段…）激活 App 时触发的 reopen：直接忽略。
        if Date() < suppressReopenUntil {
            Log.info("[dock] 覆盖层激活引发的 reopen，忽略（不弹设置页）")
            return true
        }
        // 同一次物理点击 macOS 可能回调两次；0.4s 内只处理一次，避免「开了又关」。
        let now = Date()
        if let last = lastReopenAt, now.timeIntervalSince(last) < 0.4 { return true }
        lastReopenAt = now

        if sender.isHidden {
            sender.unhide(nil)
            NotificationCenter.default.post(name: .windowRestoredByReopen, object: nil)
            Log.info("[dock] 点击 Dock 图标：取消隐藏，恢复设置窗口")
            return true
        }
        if let win = settingsWindowController?.window, win.isMiniaturized {
            win.deminiaturize(nil)
            NotificationCenter.default.post(name: .windowRestoredByReopen, object: nil)
            Log.info("[dock] 点击 Dock 图标：恢复最小化的设置窗口")
            return true
        }
        showSettings()
        Log.info("[dock] 点击 Dock 图标：打开设置窗口")
        return true
    }
    private var lastReopenAt: Date?

    // MARK: - URL Scheme（macall:// 控制音量 / 设备）

    func application(_ application: NSApplication, open urls: [URL]) {
        guard let url = urls.first else { return }
        handleURL(url)
    }

    private func handleURL(_ url: URL) {
        guard url.scheme?.lowercased() == "macall" else { return }
        let abs = url.absoluteString
        // 去掉 "macall:" 前缀（兼容 macall:// 与 macall: 两种写法）
        let withoutScheme: String
        if let r = abs.range(of: "macall:") { withoutScheme = String(abs[r.upperBound...]) }
        else { withoutScheme = abs }
        let parts = withoutScheme.split(separator: "?", maxSplits: 1)
        let pathPart = parts.first.map(String.init) ?? ""
        let queryString = parts.count > 1 ? String(parts[1]) : ""
        let pathComps = pathPart.split(separator: "/").map(String.init).filter { !$0.isEmpty }
        guard !pathComps.isEmpty else { return }
        let action = pathComps[0].lowercased()
        let sub = pathComps.count > 1 ? pathComps[1].lowercased() : ""

        // 解析查询参数
        var params: [String: String] = [:]
        for item in queryString.split(separator: "&") {
            let kv = item.split(separator: "=", maxSplits: 1).map(String.init)
            if kv.count == 2 { params[kv[0]] = kv[1].removingPercentEncoding ?? kv[1] }
        }
        let param = { (k: String) -> String? in params[k] }

        guard let model = settingsModel else { return }

        switch (action, sub) {
        case ("volume", "set"):
            if let app = param("app"), !app.isEmpty {
                if let v = param("value").flatMap(Double.init) {
                    model.config.perAppVolume[app] = min(max(v, 0), 2)
                }
            } else if let v = param("value").flatMap(Double.init) {
                VolumeCore.setVolume(Float(min(max(v, 0), 1)))
            }
            model.save()
        case ("volume", "mute"):
            if let app = param("app"), !app.isEmpty,
               let v = param("value").flatMap(Double.init) {
                model.config.perAppMuted[app] = (v != 0)
                model.save()
            }
        case ("device", "set"):
            if let uid = param("uid") {
                model.config.outputDeviceUIDs = (uid.lowercased() == "default") ? [] : [uid]
                model.save()
            }
        default:
            break
        }
    }

}
