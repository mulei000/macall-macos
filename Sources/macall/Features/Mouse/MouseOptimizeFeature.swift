import AppKit
import CoreGraphics
import Foundation

// MARK: - 鼠标优化（滚轮反转 / 平滑滚动）
//
// 单个 CGEventTap 拦截鼠标滚轮（scrollWheel），按子开关做轻量改写。
// 平滑引擎直接复用 LinearMouse (MIT) 算法，见 MouseScrollEngine.swift。
//
// 关键隔离设计（满足「默认全关、不影响其它功能」）：
//   · 单个功能 ↔ 单个 tap：install 时只建一次，uninstall 时彻底拆除并放行所有事件；
//   · 只有「功能总开关开 + 至少一个子功能开」时才真正创建 tap；子开关全关时
//     tap 不创建，事件原样透传，零侵入；
//   · 鼠标 / 触控板分流：按 LinearMouse 的触控板判定（scrollPhase / momentumPhase /
//     scrollCount 任一非零即触控板）——比旧的 `isContinuous` 判定可靠：
//     罗技等鼠标也发 isContinuous=1，旧判定会漏判；触控板事件一律原样放行，绝不串味；
//   · 默认全部子开关关闭（mouseScrollInvert / mouseSmoothScroll 均 false），
//     即使用户开着总开关也完全不改滚动行为；
//   · 失败即 fail-closed：权限不足 / tap 创建失败 / 引擎不可用时只记日志、
//     不抛异常、不拦事件，其它功能（快捷键、分屏等）照常工作；
//   · 光标加速度：本功能**不**改系统参数，只提供「打开系统鼠标设置」按钮
//     （x-apple.systempreferences 跳转），与 SmoothMouse 的「关闭加速度」解耦。
//
// 事件流：tap 收到真实滚轮 tick → 跳过合成事件 / 触控板放行 → 交给
// MouseScrollEngine.handleScrollWheel 处理（提取像素 delta、按开关做反转 /
// 平滑、清零原事件被平滑的轴、启 120Hz 定时器按帧合成投递）。不平滑时仅（可能）
// 反转原样透传。

final class MouseOptimizeFeature: Feature {
    let id = "mouseOptimize"
    var title: String { IadenteL10n.t("鼠标优化", "Mouse Optimization") }
    var category: FeatureCategory { .system }
    var enabledByDefault: Bool { false }

    static var shared: MouseOptimizeFeature?

    private var config: Configuration = Configuration()

    /// 平滑滚动引擎（直接复用 LinearMouse MIT 算法）。
    private let scrollEngine = MouseScrollEngine()

    // MARK: - 事件 tap

    private var tap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?

    // MARK: - Feature

    func install(context: AppContext) {
        self.config = context.config
        Self.shared = self
        syncEngineConfig()
        Log.info("[mouse] 已安装：鼠标优化就绪（按需创建拦截 tap）")
        syncTap()
    }

    func uninstall() {
        Self.shared = nil
        teardownTap()
        scrollEngine.reset()
        Log.info("[mouse] 已卸载，鼠标拦截停止")
    }

    func reload(config: Configuration) {
        self.config = config
        syncEngineConfig()
        syncTap()
    }

    func ensureTap() { syncTap() }
    func reenable() { syncTap() }

    func handle(action: String) {}

    /// 把当前配置的四参数 + 预设 + 反转 / 平滑开关同步给引擎。
    private func syncEngineConfig() {
        scrollEngine.configure(
            preset: config.mouseScrollPreset,
            response: config.mouseScrollResponse,
            speed: config.mouseScrollSpeed,
            acceleration: config.mouseScrollAcceleration,
            inertia: config.mouseScrollInertia,
            invert: config.mouseScrollInvert,
            smoothing: config.mouseSmoothScroll
        )
    }

    // MARK: - tap 门控

    /// 是否真正需要拦截：总开关开 且 至少一个子功能开。
    private func wantsActive() -> Bool {
        config.isFeatureEnabled(id, default: enabledByDefault) &&
        (config.mouseScrollInvert || config.mouseSmoothScroll)
    }

    /// 按门控同步 tap：需要且未建 → 建；不需要且已建 → 拆。
    private func syncTap() {
        if wantsActive() {
            if tap == nil {
                installTap()
            }
        } else if tap != nil {
            teardownTap()
            scrollEngine.reset()
        }
    }

    // MARK: - 权限

    private func ensurePermission() -> Bool {
        guard Permissions.isAccessibilityWorking() else {
            Log.warning("[mouse] 缺少辅助功能权限，暂不创建鼠标拦截 tap，事件将透传")
            return false
        }
        return true
    }

    // MARK: - 事件拦截 tap

    private func installTap() {
        guard tap == nil else { return }
        guard ensurePermission() else { return }

        // 只监听滚轮（不拦侧键；inputMonitoring 不需要，仅辅助功能即可）。
        let mask: CGEventMask = CGEventMask(1 << CGEventType.scrollWheel.rawValue)

        let callback: CGEventTapCallBack = { _, type, event, userInfo in
            guard let userInfo else {
                return Unmanaged.passRetained(event)
            }
            let f = Unmanaged<MouseOptimizeFeature>.fromOpaque(userInfo).takeUnretainedValue()
            if type == .tapDisabledByTimeout {
                if let t = f.tap { CGEvent.tapEnable(tap: t, enable: true) }
                return nil
            }
            // 引擎自己合成的平滑事件：直接放行，避免递归。
            if MouseScrollEngine.isSynthetic(event) {
                return Unmanaged.passRetained(event)
            }
            if type == .scrollWheel {
                return f.handleScroll(event)
            }
            return Unmanaged.passRetained(event)
        }

        guard let tap = CGEvent.tapCreate(
            // 对齐 LinearMouse：用 session 注释层 + 链尾。HID 层（cghidEventTap）事件刚进系统，
            // eventTargetUnixProcessID 尚未解析（=0），合成事件将无法 postToPid 直投；
            // session 注释层事件已带目标进程信息，链尾修改最接近 App 接收点。
            tap: .cgAnnotatedSessionEventTap,
            place: .tailAppendEventTap,
            options: .defaultTap,
            eventsOfInterest: mask,
            callback: callback,
            userInfo: UnsafeMutableRawPointer(Unmanaged.passUnretained(self).toOpaque())
        ) else {
            Log.error("[mouse] 无法创建鼠标拦截 tap（权限不足或被占用）")
            return
        }
        self.tap = tap
        runLoopSource = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetCurrent(), runLoopSource, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        Log.info("[mouse] 鼠标拦截 tap 已创建并启用（滚轮）")
    }

    private func teardownTap() {
        if let src = runLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetCurrent(), src, .commonModes)
            runLoopSource = nil
        }
        if let tap {
            CFMachPortInvalidate(tap)
            self.tap = nil
        }
    }

    // MARK: - 滚轮处理

    /// 返回被（可能）改写后的事件；返回 nil 表示「吃掉」该事件（由引擎用合成事件替代）。
    /// 触控板放行 / 反转 / 平滑 / 清零原事件等逻辑均交给 MouseScrollEngine 处理。
    private func handleScroll(_ event: CGEvent) -> Unmanaged<CGEvent>? {
        if let result = scrollEngine.handleScrollWheel(event) {
            return Unmanaged.passRetained(result)
        }
        return nil
    }
}
