import AppKit
import Combine

/// 录制自定义快捷键时，用**全局 head-insert CGEventTap** 把键盘事件吞掉，
/// 这样其它 App（如 Figma / VS Code）的全局快捷键不会抢先触发，macall 自身的全局快捷键也不会误触。
///
/// 为什么不用 `NSEvent.addLocalMonitorForEvents`：本地 monitor 只能看到发给 macall 自己窗口的事件，
/// 而冲突来自别的 App 的**系统级全局**快捷键——它在 macall 之前就把按键吃掉，本地 monitor 拦不住。
///
/// 复用 `KeyboardCleanFeature` 的事件 tap 范本（`cghidEventTap` + `.headInsertEventTap` + 干净 teardown），
/// 严格按 `CFRunLoopRemoveSource` + `CFMachPortInvalidate` 注销，避免 Tahoe 幽灵 tap 冻结系统。
final class HotkeyCaptureEngine: ObservableObject {
    @Published var liveFlags: UInt32 = 0
    @Published var message: String = ""
    @Published var isError: Bool = false

    /// 录到「含修饰键 + 一个普通键」的合法组合时回调（spec 含 keyCode + flags）。
    var onCommit: ((HotkeySpec) -> Void)?
    /// 给定组合是否拒绝（如与已有条目重复），返回错误文案；nil = 接受。
    var shouldReject: ((HotkeySpec) -> String?)?
    /// 录制结束且无需提交时回调（Esc / 无修饰键 / 重复冲突后），用于把 UI 切回非录制态。
    var onStop: (() -> Void)?

    private var tap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private var active = false

    // MARK: - 生命周期

    func start() {
        guard !active else { return }
        liveFlags = 0
        message = ""
        isError = false

        // 全局 tap 要收到其它 App 的事件，需辅助功能 / 输入监控授权。
        // macall 已有全局快捷键，正常情况下已授权；未授权时给明确提示而不是默默失败。
        guard Permissions.isAccessibilityTrusted() || Permissions.isInputMonitoringTrusted() else {
            isError = true
            message = IadenteL10n.t(
                "需要「辅助功能」或「输入监控」权限才能录制其它软件的快捷键。请在系统设置中为 macall 授权。",
                "Grant macall Accessibility or Input Monitoring in System Settings to record other apps' shortcuts.")
            onStop?()
            return
        }
        installTap()
    }

    func stop() {
        teardownTap()
        active = false
        liveFlags = 0
    }

    // MARK: - tap

    private func installTap() {
        let mask: CGEventMask =
            (UInt64(1) << CGEventType.keyDown.rawValue)
            | (UInt64(1) << CGEventType.keyUp.rawValue)
            | (UInt64(1) << CGEventType.flagsChanged.rawValue)

        guard let tap = CGEvent.tapCreate(
            tap: .cghidEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: mask,
            callback: { _, type, event, userInfo in
                guard let userInfo else { return Unmanaged.passRetained(event) }
                let engine = Unmanaged<HotkeyCaptureEngine>.fromOpaque(userInfo).takeUnretainedValue()
                return engine.handle(event: event, type: type)
            },
            userInfo: UnsafeMutableRawPointer(Unmanaged.passUnretained(self).toOpaque())
        ) else {
            isError = true
            message = IadenteL10n.t("无法创建键盘录制 tap（权限不足或被占用）",
                                    "Cannot create capture tap (permission denied or in use)")
            onStop?()
            return
        }
        self.tap = tap
        runLoopSource = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetCurrent(), runLoopSource, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        active = true
        Log.info("[cheatsheet-capture] 录制 tap 已创建并启用")
    }

    private func handle(event: CGEvent, type: CGEventType) -> Unmanaged<CGEvent>? {
        // tap 因超时被系统禁用时立刻重新启用（回调必须快，这里只做恢复）。
        if type == .tapDisabledByTimeout {
            if let t = tap { CGEvent.tapEnable(tap: t, enable: true) }
            return nil
        }
        switch type {
        case .flagsChanged:
            let flags = UInt32(event.flags.rawValue) & RELEVANT_MODS
            DispatchQueue.main.async { [weak self] in
                self?.liveFlags = flags
                if flags != 0 { self?.isError = false; self?.message = "" }
            }
            return nil
        case .keyDown:
            let rawKey = event.getIntegerValueField(.keyboardEventKeycode)
            if rawKey == 53 {                 // Esc 取消
                DispatchQueue.main.async { [weak self] in self?.finish() }
                return nil
            }
            let flags = UInt32(event.flags.rawValue) & RELEVANT_MODS
            let keyCode = UInt16(rawKey)
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.liveFlags = flags
                guard flags != 0 else {
                    self.isError = true
                    self.message = IadenteL10n.t("至少要包含一个修饰键（⌃ ⌥ ⇧ ⌘）",
                                                 "Must include at least one modifier (⌃ ⌥ ⇧ ⌘)")
                    self.finish()
                    return
                }
                let spec = HotkeySpec(keyCode: keyCode, flags: flags)
                if let reject = self.shouldReject?(spec) {
                    self.isError = true
                    self.message = reject
                    self.finish()
                    return
                }
                self.onCommit?(spec)
                self.finish()
            }
            return nil
        default:
            return nil
        }
    }

    /// 结束录制：保留 message/isError 供 UI 展示，仅关掉 tap 与录制态。
    /// teardown 延到下一个 main runloop tick，避免在其自身回调里改动 run loop source。
    private func finish() {
        active = false
        DispatchQueue.main.async { [weak self] in
            self?.teardownTap()
            self?.onStop?()
        }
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
}
