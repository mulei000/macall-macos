import ApplicationServices
import Cocoa
import CoreGraphics
import Foundation

/// Dock 图标反转（复刻 Windows 任务栏行为）：
/// 点击「已经是当前激活 App」的 Dock 图标 → 把它的所有窗口最小化（缩小）；
/// 再点一次 → 全部恢复。点击未激活的 App 则照常交给系统（激活 / 恢复）。
///
/// 这是 macall 早期被移除的 `dockToggle` 模块，按用户要求恢复。
/// 逻辑原样复用 Macindow 的 DockToggleFeature.swift（用户要求：Dock 相关功能
/// 完全复用 Macindow 代码，仅做 app 框架适配，不做视觉 / 逻辑改动）。
final class DockToggleFeature: Feature {
    let id = "dockToggle"
    let title = IadenteL10n.t("Dock 图标反转", "Dock Icon Reverse")
    let category: FeatureCategory = .window
    let enabledByDefault = true

    private var tap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private var enabled = true
    private var behavior: DockToggleBehavior = .minimize
    private var context: AppContext?

    /// 我们刚切换过某个 App 后，系统焦点状态（`app.isActive`）会滞后几百毫秒。
    /// 这段时间内的第二次点击会被误判为「App 仍在前台」而被再次消费（重新最小化，
    /// 或做一次被节流的激活），表现为「点了没反应，过会儿才行」。
    /// 因此冷却期内对同一个 App 的点击直接吞掉（不能放行给系统，否则系统会把它又恢复）。
    private var lastTogglePID: pid_t = 0
    private var lastToggleTime = Date.distantPast
    private let toggleCooldown: TimeInterval = 0.35

    /// 记录「由本功能反转到最小化」的 App。macOS 会把最小化的窗口从 AXWindows 列表里
    /// 移除，且部分透明 / 无边框窗口的 kAXMinimizedAttribute 读不到，单靠 AX 判断
    /// 「是否全部最小化」会得到恒 false，导致恢复分支永远走不到（点了只能最小化、点不回来）。
    /// 这里自己做翻转记账，并在每次 toggle 时用 AX 校正一次，兼顾用户手动最小化的情况。
    private var minimizedByUs: Set<pid_t> = []

    func install(context: AppContext) {
        self.context = context
        self.enabled = context.config.isFeatureEnabled(self.id, default: enabledByDefault)
        // 系统通过点 Dock 图标恢复了 macall 窗口 → 清掉记账，让下次点击正确走「最小化」。
        NotificationCenter.default.addObserver(
            forName: .windowRestoredByReopen, object: nil, queue: .main
        ) { [weak self] _ in
            self?.minimizedByUs.remove(ProcessInfo.processInfo.processIdentifier)
        }
        installTap()
    }

    private func installTap() {
        guard tap == nil else { return }
        let mask = CGEventMask(UInt64(1) << UInt64(CGEventType.leftMouseDown.rawValue))
        let cb: CGEventTapCallBack = { _, type, event, userInfo in
            guard let userInfo else { return Unmanaged.passRetained(event) }
            let f = Unmanaged<DockToggleFeature>.fromOpaque(userInfo).takeUnretainedValue()
            // 自愈：macOS 会静默禁用回调过慢的 tap，我们重新启用自己。
            if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
                if let t = f.tap { CGEvent.tapEnable(tap: t, enable: f.enabled) }
                return Unmanaged.passRetained(event)
            }
            guard type == .leftMouseDown else { return Unmanaged.passRetained(event) }
            return f.handleMouseEvent(event)
        }
        guard let newTap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: mask,
            callback: cb,
            userInfo: UnsafeMutableRawPointer(Unmanaged.passUnretained(self).toOpaque())
        ) else {
            Log.error("[docktoggle] 无法创建鼠标监听（请确认辅助功能已授权，并在设置中点击「重新加载监听」）")
            return
        }
        self.tap = newTap
        runLoopSource = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, newTap, 0)
        CFRunLoopAddSource(CFRunLoopGetCurrent(), runLoopSource, .commonModes)
        CGEvent.tapEnable(tap: newTap, enable: enabled)
        Log.info("[docktoggle] 已启动（enabled=\(enabled)）")
    }

    func reenable() {
        if tap == nil { installTap(); return }
        if let tap { CGEvent.tapEnable(tap: tap, enable: enabled) }
    }

    func ensureTap() {
        if tap == nil {
            installTap()
        } else if let t = tap, !CGEvent.tapIsEnabled(tap: t) {
            CGEvent.tapEnable(tap: t, enable: enabled)
            Log.info("[docktoggle] 鼠标监听被系统禁用，已重新启用")
        }
    }

    /// 在事件 tap 内同步执行、只读决策。返回 nil 表示吞掉这次点击（我们接管），
    /// 返回 event 表示放行给系统。
    private func handleMouseEvent(_ event: CGEvent) -> Unmanaged<CGEvent>? {
        guard context?.config.enabled ?? true, enabled else { return Unmanaged.passRetained(event) }

        let cg = event.location // CG 全局坐标（左上原点）
        guard let dockRect = DockDetector.dockRect(), dockRect.contains(cg) else {
            return Unmanaged.passRetained(event)
        }
        guard let app = DockDetector.appIconAt(cgPoint: cg) else {
            return Unmanaged.passRetained(event)
        }
        // 跟其他 App 完全同一套逻辑：macall 自己的 Dock 图标也参与反转。
        // 没有可切换窗口的 App（包括刚关闭设置窗的 macall）交给系统处理，
        // 由系统负责激活 / 打开窗口，不能吞掉点击。
        if AX.windows(of: app)?.isEmpty ?? true {
            return Unmanaged.passRetained(event)
        }
        // 冷却期内必须「吞掉」事件，绝不能放行给系统：
        // 我们刚反转过（比如最小化），若这次点击放行，macOS Dock 会执行它自己的原生
        // 行为——把刚最小化的窗口又恢复回来，表现为「点了没反应 / 闪一下又回去」。
        // 吞掉则既不触发系统 reopen，也不会误恢复，双击去抖由下面的 toggleCooldown 完成。
        if app.processIdentifier == lastTogglePID,
           Date().timeIntervalSince(lastToggleTime) < toggleCooldown {
            return nil
        }
        // 仅在点击的 App 确实处于激活态时才接管：最小化的 / 后台的 App 必须照常
        // 由系统恢复或带到前台，不能被我们误吞。
        guard app.isActive else {
            return Unmanaged.passRetained(event)
        }
        // App 已激活 → 我们接管这次点击：吞掉 + 切换（最小化全部）。
        lastTogglePID = app.processIdentifier
        lastToggleTime = Date()
        // 告知 AppDelegate：这次 Dock 点击由我们接管了，随后的 reopen 回调不要再把
        // 刚最小化的窗口又恢复回来。
        NotificationCenter.default.post(name: .dockToggleHandled, object: nil)
        let target = app
        DispatchQueue.main.async { [weak self] in self?.toggle(app: target) }
        return nil
    }

    private func toggle(app: NSRunningApplication) {
        let pid = app.processIdentifier
        switch behavior {
        case .minimize:
            // 用记账翻转，而不是问 AX「还有没有可见窗口」——最小化的窗口会从 AXWindows
            // 列表消失，读不到，导致状态永远停在「有可见窗口 → 再最小化」。
            let shouldMinimize = !minimizedByUs.contains(pid)
            guard let windows = AX.windows(of: app), !windows.isEmpty else { return }
            for w in windows {
                AX.setMinimized(w, shouldMinimize)
            }
            if shouldMinimize {
                minimizedByUs.insert(pid)
            } else {
                minimizedByUs.remove(pid)
                app.activate() // 恢复后带回焦点
            }
            Log.info("[docktoggle] \(app.localizedName ?? "?") -> \(shouldMinimize ? "最小化" : "恢复")")
        case .hideApp:
            if app.isHidden {
                app.activate()
                Log.info("[docktoggle] \(app.localizedName ?? "?") -> 恢复显示")
            } else {
                app.hide()
                Log.info("[docktoggle] \(app.localizedName ?? "?") -> 隐藏 App")
            }
        }
    }

    func reload(config: Configuration) {
        enabled = config.isFeatureEnabled(self.id, default: enabledByDefault)
        // 切换反转行为时旧记账失效，清空后重新按新行为计。
        if behavior != config.dockToggleBehavior { minimizedByUs.removeAll() }
        behavior = config.dockToggleBehavior
        if let tap { CGEvent.tapEnable(tap: tap, enable: enabled) }
    }

    func uninstall() {
        // 彻底移除鼠标监听（不止禁用）：从 run loop 摘除源并使 mach port 失效，
        // 避免「关闭开关后 tap 仍挂在 run loop 上」的残留。重新开启时由 install/reenable 重建。
        if let runLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetCurrent(), runLoopSource, .commonModes)
        }
        if let tap { CFMachPortInvalidate(tap) }
        runLoopSource = nil
        tap = nil
        Log.info("[docktoggle] 已卸载：移除鼠标监听")
    }
}
