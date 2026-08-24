// MOS © 2017-2026 Caldis (https://github.com/Caldis/Mos) — CC BY-NC 4.0.
//
// 鼠标平滑滚动引擎 —— 按 MOS 算法/数据流 clean-room 复刻（CC BY-NC 4.0 与本项目
// GPL-3.0 不兼容，故不逐字复用源码，仅按算法与数据流重写，并在需要时保留 MOS 的
// 常量与相位列）。在用户机器上 MOS 的快滚/慢滚/微信均表现稳定，因此回归其平滑
// 模型，替换此前基于 LinearMouse 的移植路线。
//
// 投递路径严格对齐 MOS ScrollPoster + ScrollDispatchContext：
//   · 原 CGEvent 在 tap 层 return nil 被丢弃，仅 copy 一份作为投递模板。
//   · 模板上覆盖 scrollWheelEventPointDeltaAxis1/2 + isContinuous=1.0
//     （及可选 scrollPhase/momentumPhase），不动原 fixed/integer delta。
//   · 投递到目标 PID 经 userInteractive 队列 postToPid（避免 tap 自递归）。
//   · generation 失效 + TTL 兜底处理「切换手势上下文时的在飞异步帧」残留。
// 严格沿用 MOS 常量（step=33.6、speed=2.70、duration=4.35、deadZone=1.0）
// 与输入节奏阈值（0.18 / 0.45 / 0.04 / 0.13）。
//
// 功能边界：仅滚轮反转 + 平滑滚动；默认全关、feature 关即透传；鼠标/触控板不串味。

import CoreGraphics
import Foundation

// 本工具链把 Comparable.clamped(to:) 标为 package 级，Double 上补等价实现。
extension Double {
    func clamped(to range: ClosedRange<Double>) -> Double {
        min(range.upperBound, max(range.lowerBound, self))
    }
}

// MARK: - 5 点曲线滤波（对标 MOS ScrollFilter.fill）

private struct ScrollFilter {
    private var curveWindowY: [Double] = [0, 0]
    private var curveWindowX: [Double] = [0, 0]

    mutating func fill(with nextValue: (y: Double, x: Double)) -> (y: Double, x: Double) {
        curveWindowY = polish(curveWindowY, with: nextValue.y)
        curveWindowX = polish(curveWindowX, with: nextValue.x)
        return (y: curveWindowY[0], x: curveWindowX[0])
    }

    mutating func reset() {
        curveWindowY = [0, 0]
        curveWindowX = [0, 0]
    }

    private func polish(_ array: [Double], with nextValue: Double) -> [Double] {
        let first = array[1]
        let diff = nextValue - first
        return [first, first + 0.23 * diff, first + 0.5 * diff, first + 0.77 * diff, nextValue]
    }
}

// MARK: - 相位状态机（对标 MOS ScrollPhase）

private enum Phase {
    case idle
    case hold
    case trackingBegin
    case trackingOngoing
    case trackingEnd
    case momentumBegin
    case momentumOngoing
    case momentumEnd
    case leave
}

private enum PhaseItem {
    case Scroll
    case Momentum
}

// 与 MOS PhaseValueMapping 字面量一致：1=TrackingBegin、2=TrackingOngoing、
// 4=TrackingEnd、128=Hold、8=Leave、0/1/2/3 = MomentumBegin/Ongoing/End。
private let PhaseValueMapping: [Phase: [PhaseItem: Double]] = [
    .idle:            [.Scroll: 0.0,   .Momentum: 0.0],
    .hold:            [.Scroll: 128.0, .Momentum: 0.0],
    .trackingBegin:   [.Scroll: 1.0,   .Momentum: 0.0],
    .trackingOngoing: [.Scroll: 2.0,   .Momentum: 0.0],
    .trackingEnd:     [.Scroll: 4.0,   .Momentum: 0.0],
    .momentumBegin:   [.Scroll: 0.0,   .Momentum: 1.0],
    .momentumOngoing: [.Scroll: 0.0,   .Momentum: 2.0],
    .momentumEnd:     [.Scroll: 0.0,   .Momentum: 3.0],
    .leave:           [.Scroll: 8.0,   .Momentum: 0.0],
]

private struct TransitionPlan {
    let queue: [(Phase, Phase?)]
    let target: (Phase, Phase?)?
}

// MARK: - 配置（对标 MOS OPTIONS_SCROLL_DEFAULT）

struct MouseSmoothConfig {
    /// 速度倍率（MOS scroll.speed = 2.70）。
    var speed: Double = 2.70
    /// 步进：|value|<step 抬到 step（MOS scroll.step = 33.6）。
    var step: Double = 33.6
    /// 时长原始值，用于推 durationTransition（MOS scroll.duration = 4.35）。
    var duration: Double = 4.35
    /// 死区：输出幅度 ≤ 此值不投递（MOS scroll.deadZone = 1.0）。
    var deadZone: Double = 1.00
    /// 是否反转滚轮方向。
    var invert: Bool = false
    /// 是否启用平滑滚动。
    var smoothing: Bool = false

    /// MOS durationTransition = 1 - sqrt(duration / 5.2)，三位小数取整。
    var durationTransition: Double {
        let upperLimit = 5.0 + 0.2
        let raw = 1.0 - (duration / upperLimit).squareRoot()
        return Double(round(1000 * raw) / 1000)
    }
}

// MARK: - 滚动相位状态机

private final class ScrollPhaseState {
    private(set) var phase: Phase = .idle
    private var pendingPhaseAfterDelivery: Phase?

    func reset() {
        phase = .idle
        pendingPhaseAfterDelivery = nil
    }

    /// 对齐 MOS ScrollPhase.onManualInputDetected
    func onManualInputDetected(isSeparated: Bool) -> TransitionPlan {
        if phase == .momentumBegin || phase == .momentumOngoing {
            if isSeparated {
                return TransitionPlan(
                    queue: [(.momentumEnd, .idle), (.trackingBegin, .trackingOngoing)],
                    target: nil
                )
            } else {
                return TransitionPlan(
                    queue: [(.momentumEnd, .idle)],
                    target: (.trackingBegin, .trackingOngoing)
                )
            }
        }
        if isSeparated {
            return TransitionPlan(queue: [(.trackingBegin, .trackingOngoing)], target: nil)
        }
        if phase == .trackingBegin || phase == .trackingOngoing {
            return TransitionPlan(queue: [], target: (.trackingOngoing, nil))
        }
        return TransitionPlan(queue: [], target: (.trackingBegin, .trackingOngoing))
    }

    /// 对齐 MOS ScrollPhase.onManualInputEnded
    func onManualInputEnded() -> TransitionPlan {
        switch phase {
        case .trackingBegin, .trackingOngoing:
            return TransitionPlan(queue: [], target: (.trackingEnd, nil))
        default:
            return TransitionPlan(queue: [], target: nil)
        }
    }

    /// 对齐 MOS ScrollPhase.onMomentumStart
    func onMomentumStart() -> TransitionPlan {
        switch phase {
        case .trackingEnd, .momentumEnd:
            return TransitionPlan(queue: [], target: (.momentumBegin, .momentumOngoing))
        case .momentumBegin:
            return TransitionPlan(queue: [], target: (.momentumOngoing, nil))
        default:
            return TransitionPlan(queue: [], target: nil)
        }
    }

    /// 对齐 MOS ScrollPhase.onMomentumOngoing
    func onMomentumOngoing() -> TransitionPlan {
        switch phase {
        case .momentumBegin:
            return TransitionPlan(queue: [], target: (.momentumOngoing, nil))
        default:
            return TransitionPlan(queue: [], target: nil)
        }
    }

    /// 对齐 MOS ScrollPhase.onMomentumFinish
    func onMomentumFinish() -> TransitionPlan {
        switch phase {
        case .momentumBegin, .momentumOngoing:
            return TransitionPlan(queue: [], target: (.momentumEnd, .idle))
        case .trackingBegin, .trackingOngoing, .trackingEnd:
            return TransitionPlan(queue: [], target: (.trackingEnd, .idle))
        default:
            return TransitionPlan(queue: [], target: nil)
        }
    }

    func apply(phase next: Phase, autoAdvance: Phase?) {
        phase = next
        pendingPhaseAfterDelivery = autoAdvance
    }

    func didDeliverFrame() {
        if let next = pendingPhaseAfterDelivery {
            phase = next
            pendingPhaseAfterDelivery = nil
        }
    }

    func phaseValues(for phase: Phase) -> (scroll: Double, momentum: Double)? {
        guard let scroll = PhaseValueMapping[phase]?[.Scroll],
              let momentum = PhaseValueMapping[phase]?[.Momentum] else {
            return nil
        }
        return (scroll, momentum)
    }
}

// MARK: - 投递上下文（对标 MOS ScrollDispatchContext）
// 负责 capture 原 CGEvent(copy 一份作为投递模板) + 解析目标 PID + generation 失效 +
// TTL 兜底 + userInteractive 队列 postToPid。

private final class ScrollDispatchContext {
    struct PostingSnapshot {
        let event: CGEvent
        let targetPID: pid_t
        let generation: UInt64
        let capturedAt: CFTimeInterval
    }

    private struct SnapshotState {
        var eventTemplate: CGEvent?
        var targetPID: pid_t = 0
        var generation: UInt64 = 0
        var updatedAt: CFTimeInterval = 0.0
    }

    private let lock = NSLock()
    private var state = SnapshotState()
    private let postQueue = DispatchQueue(
        label: "com.macall.mouse-smooth.post",
        qos: .userInteractive
    )
    /// TTL 兜底：只要捕获后超过 TTL 的合成帧一律丢弃（覆盖最长惯性减速）。
    private let eventTTL: CFTimeInterval = 5.0

    /// 主线程调用：从 tap 回调把真实事件 capture 到上下文。
    /// copy 一份作为投递模板；同步读 PID → state.targetPID。
    @discardableResult
    func capture(event: CGEvent) -> Bool {
        guard let template = event.copy() else { return false }
        let pid = pid_t(event.getIntegerValueField(.eventTargetUnixProcessID))
        if pid == 0 { return false }
        lock.lock()
        defer { lock.unlock() }
        state.eventTemplate = template
        state.targetPID = pid
        state.updatedAt = CFAbsoluteTimeGetCurrent()
        return true
    }

    /// 主线程/timer 路径：拿快照（异步投递时校验 generation）。
    func preparePostingSnapshot() -> PostingSnapshot? {
        lock.lock()
        defer { lock.unlock() }
        guard state.targetPID != 0,
              let eventClone = state.eventTemplate?.copy() else {
            return nil
        }
        return PostingSnapshot(
            event: eventClone,
            targetPID: state.targetPID,
            generation: state.generation,
            capturedAt: state.updatedAt
        )
    }

    /// 前进 generation（stop / 切换手势上下文时调用，使在飞异步帧失效）。
    func advanceGeneration() {
        lock.lock()
        defer { lock.unlock() }
        state.generation &+= 1
    }

    /// reset 路径：彻底清空模板 + 前进 generation。
    func invalidateAll() {
        lock.lock()
        defer { lock.unlock() }
        state.generation &+= 1
        state.eventTemplate = nil
        state.targetPID = 0
        state.updatedAt = 0.0
    }

    /// post 路径：异步把 snapshot 投到目标 PID，generation 与 TTL 校验失败的帧直接丢弃。
    func enqueue(_ snapshot: PostingSnapshot) {
        postQueue.async { [weak self] in
            guard let self = self else { return }
            self.lock.lock()
            let validGeneration = snapshot.generation == self.state.generation
            let validTTL = CFAbsoluteTimeGetCurrent() - snapshot.capturedAt <= self.eventTTL
            self.lock.unlock()
            guard validGeneration, validTTL else { return }
            snapshot.event.postToPid(snapshot.targetPID)
        }
    }
}

// MARK: - 滚动状态（对标 MOS ScrollPoster.processing / update / stop）

/// 复刻 MOS ScrollPoster 的核心算法与数据流。timer（DispatchSourceTimer，120Hz）
/// 推进 / 投递——macall 之前因稳定性需求不引入 CVDisplayLink，但数据流与常量与
/// MOS 一致。
private final class MouseScrollPoster {
    // 单例
    static let shared = MouseScrollPoster()
    private init() {}

    // 插值器
    private var filter = ScrollFilter()
    // 状态
    private var current = (y: 0.0, x: 0.0)            // 已滚动距离
    private var delta = (y: 0.0, x: 0.0)              // 方向记录
    private var buffer = (y: 0.0, x: 0.0)             // 缓冲距离
    // 滚动配置
    private var duration: Double = 0.085
    // 输入节奏追踪
    private var lastManualEventTime: CFTimeInterval = 0.0
    private var manualInputEnded = true
    private var momentumActive = false
    private var momentumEndScheduledTime: CFTimeInterval?
    private var trackingEndScheduledTime: CFTimeInterval?
    // 阈值（与 MOS ScrollPoster 字面量一致）
    private let manualContinuationThreshold: CFTimeInterval = 0.18
    private let manualSeparationThreshold: CFTimeInterval = 0.45
    private let trackingEndAdvance: CFTimeInterval = 0.04
    private let momentumEndDelay: CFTimeInterval = 0.13
    // 状态锁
    private let lock = NSLock()
    // 投递上下文
    private let dispatchContext = ScrollDispatchContext()
    // 滚动配置快照
    private var simTrackpadEnabled: Bool = false
    private var deadZone: Double = 1.0
    // 相位状态机
    private let phaseState = ScrollPhaseState()
    // 滚动事件 flags（合成时复用原事件 flags）
    private var lastFlags: CGEventFlags = []

    /// 主线程读取当前 (全局) 配置存入快照。调用方须持有 lock。
    private func captureConfigSnapshotLocked() {
        simTrackpadEnabled = false   // 对标 MOS scroll.smoothSimTrackpad 默认 false
        deadZone = 1.0               // 对标 MOS scroll.deadZone = 1.0
    }

    // MARK: - 数据更新控制（对标 MOS ScrollPoster.update）

    /// 主线程调用：喂一次来自 tap 的滚动增量。
    /// 返回 true 表示 ScrollPoster 接管（原 event 已被吃，由合成帧代替）。
    @discardableResult
    func update(event: CGEvent, duration: Double, y: Double, x: Double, speed: Double) -> Bool {
        guard dispatchContext.capture(event: event) else { return false }
        lock.lock()
        defer { lock.unlock() }
        captureConfigSnapshotLocked()
        self.duration = duration
        // 反向重置
        if y * delta.y > 0 {
            buffer.y += y * speed
        } else {
            buffer.y = y * speed
            current.y = 0.0
        }
        if x * delta.x > 0 {
            buffer.x += x * speed
        } else {
            buffer.x = x * speed
            current.x = 0.0
        }
        delta = (y: y, x: x)
        let now = CFAbsoluteTimeGetCurrent()
        let interval: CFTimeInterval? = lastManualEventTime > 0.0 ? now - lastManualEventTime : nil
        let separatedByTime = interval == nil ? true : interval! >= manualSeparationThreshold
        let phase = phaseState.phase
        let separatedPhase = (phase == .idle || phase == .leave ||
                              phase == .momentumEnd || phase == .trackingEnd)
        let separated = manualInputEnded || separatedByTime || separatedPhase
        let plan = phaseState.onManualInputDetected(isSeparated: separated)
        perform(plan, emitTargetImmediately: false)
        lastManualEventTime = now
        manualInputEnded = false
        momentumActive = false
        momentumEndScheduledTime = nil
        trackingEndScheduledTime = nil
        lastFlags = event.flags
        return true
    }

    /// 左键按下等「立即刹车」场景：对标 MOS ScrollPoster.brake。
    func brake() {
        lock.lock()
        buffer = current
        perform(phaseState.onMomentumFinish(), emitTargetImmediately: true)
        manualInputEnded = true
        momentumActive = false
        momentumEndScheduledTime = nil
        lock.unlock()
    }

    /// 彻底清空（feature 关闭、reset 等场景）。
    func reset() {
        dispatchContext.invalidateAll()
        lock.lock()
        defer { lock.unlock() }
        resetUnlocked()
    }

    private func resetUnlocked() {
        dispatchContext.invalidateAll()
        current = (y: 0.0, x: 0.0)
        delta = (y: 0.0, x: 0.0)
        buffer = (y: 0.0, x: 0.0)
        filter.reset()
        phaseState.reset()
        manualInputEnded = true
        momentumActive = false
        lastManualEventTime = 0.0
        momentumEndScheduledTime = nil
        trackingEndScheduledTime = nil
    }

    // MARK: - 数据处理及发送（对标 MOS ScrollPoster.processing）

    /// timer 路径（每 120Hz 调用一次）：推进 buffer→current 指数逼近 + 死区投递。
    func processing() {
        var pendingStopPhase: Phase?
        lock.lock()
        // 插值
        let frame = (
            y: lerp(current.y, buffer.y, duration),
            x: lerp(current.x, buffer.x, duration)
        )
        current = (y: current.y + frame.y, x: current.x + frame.x)
        let filled = filter.fill(with: frame)
        let now = CFAbsoluteTimeGetCurrent()

        // 检测「手动输入是否已结束」
        if !manualInputEnded && lastManualEventTime > 0.0 &&
            now - lastManualEventTime > manualContinuationThreshold {
            let endPlan = phaseState.onManualInputEnded()
            if !(endPlan.queue.isEmpty && endPlan.target == nil) {
                perform(endPlan, emitTargetImmediately: true)
            }
            manualInputEnded = true
            if trackingEndScheduledTime == nil {
                trackingEndScheduledTime = now + trackingEndAdvance
            }
        }

        // 惯性检测
        let residualY = buffer.y - current.y
        let residualX = buffer.x - current.x
        let residualMagnitude = max(residualY.magnitude, residualX.magnitude)
        if manualInputEnded && residualMagnitude > deadZone {
            if !momentumActive {
                perform(phaseState.onMomentumStart(), emitTargetImmediately: false)
                momentumActive = true
            } else {
                perform(phaseState.onMomentumOngoing(), emitTargetImmediately: false)
            }
            momentumEndScheduledTime = nil
            trackingEndScheduledTime = nil
        } else if momentumActive && residualMagnitude <= deadZone {
            if momentumEndScheduledTime == nil {
                momentumEndScheduledTime = now + momentumEndDelay
            }
        } else {
            momentumEndScheduledTime = nil
            if momentumActive {
                momentumActive = false
            }
        }

        // 仅当输出超过死区才投递
        let outputMagnitude = max(abs(filled.y), abs(filled.x))
        if outputMagnitude > deadZone {
            post(filled)
        }

        // 惯性结束 / 手势结束计时
        if let scheduled = momentumEndScheduledTime, momentumActive {
            if now >= scheduled {
                momentumEndScheduledTime = nil
                momentumActive = false
                pendingStopPhase = .momentumEnd
            }
        }
        if pendingStopPhase == nil &&
            manualInputEnded && !momentumActive && residualMagnitude <= deadZone {
            let pendingStop = trackingEndScheduledTime != nil &&
                now >= trackingEndScheduledTime!
            let outputSettled = outputMagnitude <= deadZone
            if pendingStop && outputSettled {
                trackingEndScheduledTime = nil
                pendingStopPhase = .trackingEnd
            }
        } else {
            trackingEndScheduledTime = nil
        }
        lock.unlock()

        if let phase = pendingStopPhase {
            stop(phase)
        }
    }

    /// 收尾：停止发新帧，按相位发最后一次「零 delta 收尾事件」（Chrome 兜底分支
    /// 之外的常规路径不主动发，避免与原 fixed delta 重复投递）。
    private func stop(_ requestedPhase: Phase) {
        dispatchContext.advanceGeneration()
        lock.lock()
        defer { lock.unlock() }
        let plan: TransitionPlan
        if requestedPhase == .momentumEnd {
            plan = phaseState.onMomentumFinish()
        } else {
            // TrackingEnd 与手刹：用 onMomentumFinish 切到 TrackingEnd→Idle
            plan = phaseState.onMomentumFinish()
        }
        perform(plan, emitTargetImmediately: true)
        manualInputEnded = true
        momentumActive = false
        resetUnlocked()
    }

    // MARK: - 投递（对标 MOS ScrollPoster.post）

    /// 在快照事件上覆盖 PointDelta + IsContinuous（+ 可选 Scroll/MomentumPhase），
    /// 写合成标记，异步 postToPid。不动 fixed/integer delta，由 macOS 按
    /// isContinuous==1 自动优先读 pointDelta。
    @discardableResult
    private func post(_ v: (y: Double, x: Double),
                      phaseOverride: (scroll: Double, momentum: Double)? = nil,
                      fallbackToCurrentPhase: Bool = true) -> Bool {
        guard let snapshot = dispatchContext.preparePostingSnapshot() else {
            phaseState.didDeliverFrame()
            return false
        }
        if let override = phaseOverride {
            snapshot.event.setDoubleValueField(.scrollWheelEventScrollPhase, value: override.scroll)
            snapshot.event.setDoubleValueField(.scrollWheelEventMomentumPhase, value: override.momentum)
        } else if fallbackToCurrentPhase, simTrackpadEnabled,
                  let pv = phaseValues(for: phaseState.phase) {
            snapshot.event.setDoubleValueField(.scrollWheelEventScrollPhase, value: pv.scroll)
            snapshot.event.setDoubleValueField(.scrollWheelEventMomentumPhase, value: pv.momentum)
        }
        snapshot.event.setDoubleValueField(.scrollWheelEventPointDeltaAxis1, value: v.y)
        snapshot.event.setDoubleValueField(.scrollWheelEventPointDeltaAxis2, value: v.x)
        snapshot.event.setDoubleValueField(.scrollWheelEventIsContinuous, value: 1.0)
        // 合成事件标记
        snapshot.event.setIntegerValueField(.eventSourceUserData, value: MouseScrollEngine.syntheticMarker)
        snapshot.event.flags = lastFlags
        dispatchContext.enqueue(snapshot)
        phaseState.didDeliverFrame()
        return true
    }

    private func phaseValues(for phase: Phase) -> (scroll: Double, momentum: Double)? {
        guard let scroll = PhaseValueMapping[phase]?[.Scroll],
              let momentum = PhaseValueMapping[phase]?[.Momentum] else {
            return nil
        }
        return (scroll, momentum)
    }

    private func perform(_ plan: TransitionPlan,
                         emitTargetImmediately: Bool,
                         delta: (y: Double, x: Double) = (0.0, 0.0)) {
        if plan.queue.isEmpty && plan.target == nil { return }
        for item in plan.queue {
            emitPhase(item, delta: delta)
        }
        if let target = plan.target {
            if emitTargetImmediately {
                emitPhase(target, delta: delta)
            } else {
                phaseState.apply(phase: target.0, autoAdvance: target.1)
            }
        }
    }

    private func emitPhase(_ item: (Phase, Phase?), delta: (y: Double, x: Double)) {
        phaseState.apply(phase: item.0, autoAdvance: item.1)
        guard let snapshot = dispatchContext.preparePostingSnapshot() else {
            phaseState.didDeliverFrame()
            return
        }
        let phaseOverride: (scroll: Double, momentum: Double)? = simTrackpadEnabled ?
            phaseValues(for: item.0) : nil
        _ = post(snapshot, delta, phaseOverride: phaseOverride, fallbackToCurrentPhase: false)
    }

    @discardableResult
    private func post(_ snapshot: ScrollDispatchContext.PostingSnapshot,
                      _ v: (y: Double, x: Double),
                      phaseOverride: (scroll: Double, momentum: Double)? = nil,
                      fallbackToCurrentPhase: Bool = true) -> Bool {
        if let override = phaseOverride {
            snapshot.event.setDoubleValueField(.scrollWheelEventScrollPhase, value: override.scroll)
            snapshot.event.setDoubleValueField(.scrollWheelEventMomentumPhase, value: override.momentum)
        } else if fallbackToCurrentPhase, simTrackpadEnabled,
                  let pv = phaseValues(for: phaseState.phase) {
            snapshot.event.setDoubleValueField(.scrollWheelEventScrollPhase, value: pv.scroll)
            snapshot.event.setDoubleValueField(.scrollWheelEventMomentumPhase, value: pv.momentum)
        }
        snapshot.event.setDoubleValueField(.scrollWheelEventPointDeltaAxis1, value: v.y)
        snapshot.event.setDoubleValueField(.scrollWheelEventPointDeltaAxis2, value: v.x)
        snapshot.event.setDoubleValueField(.scrollWheelEventIsContinuous, value: 1.0)
        snapshot.event.setIntegerValueField(.eventSourceUserData, value: MouseScrollEngine.syntheticMarker)
        snapshot.event.flags = lastFlags
        dispatchContext.enqueue(snapshot)
        phaseState.didDeliverFrame()
        return true
    }
}

// MARK: - macall 门面（保留 120Hz 定时器 + 触控板分流 + 合成事件自识别）

final class MouseScrollEngine {

    // 合成事件标记（事件源标记）。tap 层据此跳过自身合成的事件，避免自递归。
    static let syntheticMarker: Int64 = 0x4D4F53534D4F4F54

    static func isSynthetic(_ event: CGEvent) -> Bool {
        event.getIntegerValueField(.eventSourceUserData) == syntheticMarker
    }

    /// 仅供 ScrollDispatchContext 读取 PID 兜底时使用（实际 capture 直接从
    /// event.eventTargetUnixProcessID 字段读取）。保留为 internal 以便测试。
    static func processIdentifier(for event: CGEvent) -> pid_t? {
        let pid = pid_t(event.getIntegerValueField(.eventTargetUnixProcessID))
        return pid == 0 ? nil : pid
    }

    private static let timerInterval: TimeInterval = 1.0 / 120.0

    private var config = MouseSmoothConfig()
    private let poster = MouseScrollPoster.shared
    private let timerQueue = DispatchQueue(label: "com.macall.mouse-smooth.tick", qos: .userInteractive)
    private var timerSource: DispatchSourceTimer?
    private let lock = NSLock()

    init() {}

    /// 同步配置（速度 / 步进 / 时长 + 反转 / 平滑开关）。
    func configure(speed: Double, step: Double, duration: Double, invert: Bool, smoothing: Bool) {
        lock.lock()
        config = MouseSmoothConfig(
            speed: speed,
            step: step,
            duration: duration,
            deadZone: 1.0,
            invert: invert,
            smoothing: smoothing
        )
        if !smoothing {
            stopTimerLocked()
            poster.reset()
        }
        lock.unlock()
    }

    /// 处理一次来自 tap 的真实滚轮事件。返回：
    ///   · event  → 透传（feature 关闭 / 触控板 / 同源合成事件）
    ///   · nil    → 被引擎接管，原事件被丢弃，由合成事件替代
    func handleScrollWheel(_ event: CGEvent) -> CGEvent? {
        // 跳过自身合成事件（防递归）
        if MouseScrollEngine.isSynthetic(event) {
            return event
        }
        // 触控板分流
        if Self.isTrackpad(event) {
            return event
        }
        // 既不平滑也不反转：直接透传
        if !config.smoothing && !config.invert {
            return event
        }
        // 抽取可用增量
        let usableY = usableValue(event, axis: .y)
        let usableX = usableValue(event, axis: .x)
        guard usableY != 0 || usableX != 0 else {
            return event
        }
        // 仅反转（不平滑）：原 event 上覆盖三套 delta 后透传
        if !config.smoothing {
            let sy = config.invert ? -usableY : usableY
            let sx = config.invert ? -usableX : usableX
            setEventDeltas(event, y: sy, x: sx)
            return event
        }
        // 平滑路径：反转 + 步进归一后喂引擎、吃掉原事件、启动 timer
        let fy = config.invert ? -usableY : usableY
        let fx = config.invert ? -usableX : usableX
        let step = config.step
        var smoothY = 0.0
        var smoothX = 0.0
        if usableY != 0 {
            smoothY = abs(fy) < step ? (fy >= 0 ? step : -step) : fy
        }
        if usableX != 0 {
            smoothX = abs(fx) < step ? (fx >= 0 ? step : -step) : fx
        }
        lock.lock()
        let takenOver = poster.update(
            event: event,
            duration: config.durationTransition,
            y: smoothY,
            x: smoothX,
            speed: config.speed
        )
        startTimerIfNeededLocked()
        lock.unlock()
        return takenOver ? nil : event
    }

    /// 左键按下立即刹车（对齐 MOS ScrollPoster.brake）。
    func brake() {
        poster.brake()
    }

    /// 外部重置（如 feature 关闭、应用切换）。
    func reset() {
        lock.lock()
        stopTimerLocked()
        poster.reset()
        lock.unlock()
    }

    // MARK: - 定时器（120Hz DispatchSourceTimer）

    private func startTimerIfNeededLocked() {
        guard timerSource == nil else { return }
        let src = DispatchSource.makeTimerSource(queue: timerQueue)
        src.schedule(deadline: .now(), repeating: Self.timerInterval, leeway: .milliseconds(2))
        src.setEventHandler { [weak self] in
            self?.poster.processing()
        }
        src.resume()
        timerSource = src
    }

    private func stopTimerLocked() {
        timerSource?.cancel()
        timerSource = nil
    }

    // MARK: - 触控板判定

    /// 触控板识别：scrollPhase / momentumPhase / scrollCount 任一非零即触控板
    /// （比 isContinuous 可靠：罗技等鼠标同样会发 isContinuous=1）。
    private static func isTrackpad(_ event: CGEvent) -> Bool {
        let momentum = event.getDoubleValueField(.scrollWheelEventMomentumPhase)
        let scrollPhase = event.getDoubleValueField(.scrollWheelEventScrollPhase)
        let scrollCount = event.getDoubleValueField(.scrollWheelEventScrollCount)
        if momentum != 0 || scrollPhase != 0 { return true }
        return scrollCount != 0
    }

    /// 抽取某轴的可用滚动值：优先 point，其次 fixedPt，再整数（对标 MOS ScrollEvent.usableValue）。
    private func usableValue(_ event: CGEvent, axis: Axis) -> Double {
        let pt: Double
        let fixedPt: Double
        let fixed: Int64
        if axis == .y {
            pt = event.getDoubleValueField(.scrollWheelEventPointDeltaAxis1)
            fixedPt = event.getDoubleValueField(.scrollWheelEventFixedPtDeltaAxis1)
            fixed = event.getIntegerValueField(.scrollWheelEventDeltaAxis1)
        } else {
            pt = event.getDoubleValueField(.scrollWheelEventPointDeltaAxis2)
            fixedPt = event.getDoubleValueField(.scrollWheelEventFixedPtDeltaAxis2)
            fixed = event.getIntegerValueField(.scrollWheelEventDeltaAxis2)
        }
        if pt != 0 { return pt }
        if fixedPt != 0 { return fixedPt }
        if fixed != 0 { return Double(fixed) }
        return 0
    }

    /// 仅反转路径：统一改写滚轮事件的三套 delta（整数 / 定点 / 像素）。
    private func setEventDeltas(_ event: CGEvent, y: Double, x: Double) {
        event.setIntegerValueField(.scrollWheelEventDeltaAxis1, value: Int64(y.rounded()))
        event.setIntegerValueField(.scrollWheelEventDeltaAxis2, value: Int64(x.rounded()))
        event.setDoubleValueField(.scrollWheelEventFixedPtDeltaAxis1, value: y)
        event.setDoubleValueField(.scrollWheelEventFixedPtDeltaAxis2, value: x)
        event.setDoubleValueField(.scrollWheelEventPointDeltaAxis1, value: y)
        event.setDoubleValueField(.scrollWheelEventPointDeltaAxis2, value: x)
    }
}

private enum Axis {
    case x, y
}

// MARK: - 插值工具（对标 MOS Interpolator.lerp）

private func lerp(_ src: Double, _ dest: Double, _ trans: Double) -> Double {
    (dest - src) * trans
}
