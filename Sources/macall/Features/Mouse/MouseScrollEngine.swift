// MIT License
// Copyright (c) 2021-2026 LinearMouse
//
// 鼠标平滑滚动引擎 —— 直接复用 LinearMouse (MIT, https://github.com/linearmouse/linearmouse)
// 的平滑算法与投递逻辑，仅做 macall 适配：
//   · 移除 GestureKit 依赖（不发送 kCGEventGesture 伴随事件；平滑滚动只需在
//     scrollWheel 事件上写 scrollPhase / momentumPhase 字段即可被系统识别为惯性手势）。
//   · 移除 IOHID 字段（ioHidScrollX/Y）：鼠标滚轮平滑不依赖 IOHID 原始值，且避免
//     额外链接 IOKit；合成事件只写 整数 / 定点 / 像素 三套 delta 表示。
//   · 移除 LinearMouse 的 EventThread 全局单例，改用 NSLock 保护引擎状态：
//     喂数据在 tap 回调（主线程）进行，120Hz 定时器在独立 Dispatch 队列推进/投递，
//     二者通过同一把锁串行化（沿用本 App 事件 tap 的线程模型）。
//   · 合成事件统一经 `event.post(tap: .cgSessionEventTap)` 投出，规避旧版
//     `postToPid` 在 HID 层 PID=0 全盘失效的坑。
//
// 算法核心（与 LinearMouse SmoothedScrollingEngine 完全一致）：desiredVelocity
// 基于预设曲线（inputExponent / accelerationGain / velocityScale）做输入曲线 +
// speed/acceleration boost 算目标速度；逐 tick 用 blendFactor 逼近 desiredVelocity；
// 滚轮停后 momentumDecay 自然减速。四参数 response / speed / acceleration / inertia
// 经 clamp 后驱动手感，预设曲线提供 easeInOut 等 13 档。

import CoreGraphics
import Foundation

// 本工具链的 Swift 标准库将 `Comparable.clamped(to:)` 标记为 package 级（模块外不可
// 访问），这里在 Double 上补一个等价实现，供本文件的数值 clamp 使用。
extension Double {
    func clamped(to range: ClosedRange<Double>) -> Double {
        min(range.upperBound, max(range.lowerBound, self))
    }
}

// MARK: - 配置模型（对标 LinearMouse Scheme.Scrolling.Smoothed，去掉 bouncing）

struct MouseSmoothConfig {
    static let responseRange: ClosedRange<Double> = 0.0 ... 2.0
    static let speedRange: ClosedRange<Double> = 0.0 ... 8.0
    static let accelerationRange: ClosedRange<Double> = 0.0 ... 8.0
    static let inertiaRange: ClosedRange<Double> = 0.0 ... 8.0

    var preset: SmoothPreset = .easeInOut
    var response: Double = 0.68
    var speed: Double = 1.02
    var acceleration: Double = 1.10
    var inertia: Double = 0.74
}

enum SmoothPreset: String, CaseIterable, Identifiable, Codable {
    var id: SmoothPreset { self }

    case custom
    case linear
    case easeIn
    case easeOut
    case easeInOut
    case quadratic
    case cubic
    case quartic
    case easeOutCubic
    case easeInOutCubic
    case easeOutQuartic
    case easeInOutQuartic
    case smooth

    /// 预设曲线：输入曲线形状参数（inputExponent / accelerationGain / decay /
    /// velocityScale），与 LinearMouse 完全一致。
    struct PresetProfile: Equatable {
        var response: Double
        var inputExponent: Double
        var accelerationGain: Double
        var decay: Double
        var velocityScale: Double
    }

    var profile: PresetProfile {
        switch self {
        case .custom:
            return .init(response: 0.64, inputExponent: 1.00, accelerationGain: 0.10, decay: 0.89, velocityScale: 32)
        case .linear:
            return .init(response: 0.94, inputExponent: 0.96, accelerationGain: 0.04, decay: 0.83, velocityScale: 34)
        case .easeIn:
            return .init(response: 0.34, inputExponent: 1.18, accelerationGain: 0.08, decay: 0.93, velocityScale: 24)
        case .easeOut:
            return .init(response: 0.90, inputExponent: 0.92, accelerationGain: 0.08, decay: 0.84, velocityScale: 34)
        case .easeInOut:
            return .init(response: 0.68, inputExponent: 1.06, accelerationGain: 0.10, decay: 0.89, velocityScale: 31)
        case .quadratic:
            return .init(response: 0.58, inputExponent: 1.12, accelerationGain: 0.12, decay: 0.88, velocityScale: 33)
        case .cubic:
            return .init(response: 0.52, inputExponent: 1.18, accelerationGain: 0.14, decay: 0.89, velocityScale: 35)
        case .quartic:
            return .init(response: 0.46, inputExponent: 1.24, accelerationGain: 0.16, decay: 0.90, velocityScale: 37)
        case .easeOutCubic:
            return .init(response: 0.94, inputExponent: 0.86, accelerationGain: 0.08, decay: 0.82, velocityScale: 35)
        case .easeInOutCubic:
            return .init(response: 0.62, inputExponent: 1.12, accelerationGain: 0.12, decay: 0.89, velocityScale: 33)
        case .easeOutQuartic:
            return .init(response: 0.98, inputExponent: 0.80, accelerationGain: 0.08, decay: 0.80, velocityScale: 36)
        case .easeInOutQuartic:
            return .init(response: 0.56, inputExponent: 1.18, accelerationGain: 0.14, decay: 0.90, velocityScale: 34)
        case .smooth:
            return .init(response: 0.80, inputExponent: 0.98, accelerationGain: 0.06, decay: 0.93, velocityScale: 33)
        }
    }

    /// 预设对应的四参数默认值（response / speed / acceleration / inertia）。
    var defaultConfiguration: MouseSmoothConfig {
        let values: (response: Double, speed: Double, acceleration: Double, inertia: Double)
        switch self {
        case .custom:
            values = (0.68, 1.00, 1.00, 0.80)
        case .linear:
            values = (0.92, 1.00, 0.78, 0.44)
        case .easeIn:
            values = (0.38, 0.92, 0.86, 1.00)
        case .easeOut:
            values = (0.88, 1.02, 0.94, 0.42)
        case .easeInOut:
            values = (0.68, 1.02, 1.10, 0.74)
        case .quadratic:
            values = (0.58, 1.04, 1.18, 0.72)
        case .cubic:
            values = (0.54, 1.08, 1.24, 0.76)
        case .quartic:
            values = (0.48, 1.12, 1.32, 0.82)
        case .easeOutCubic:
            values = (0.94, 1.06, 0.92, 0.42)
        case .easeInOutCubic:
            values = (0.62, 1.06, 1.20, 0.78)
        case .easeOutQuartic:
            values = (0.98, 1.10, 0.90, 0.38)
        case .easeInOutQuartic:
            values = (0.56, 1.10, 1.28, 0.82)
        case .smooth:
            values = (0.80, 1.00, 0.88, 0.92)
        }
        return MouseSmoothConfig(
            preset: self,
            response: values.response,
            speed: values.speed,
            acceleration: values.acceleration,
            inertia: values.inertia
        )
    }
}

// MARK: - 平滑引擎（移植自 LinearMouse SmoothedScrollingEngine.swift）

final class SmoothedScrollingEngine {
    enum Phase {
        case touchBegan
        case touchChanged
        case touchEnded
        case momentumBegan
        case momentumChanged
        case momentumEnded
    }

    enum Axis {
        case horizontal
        case vertical
    }

    enum InputKind {
        case wheel
        case continuousGesture
    }

    struct Emission {
        var deltaX: Double
        var deltaY: Double
        var phase: Phase
    }

    private enum SessionState {
        case idle
        case touching
        case momentum
    }

    private enum AxisBehavior {
        case passthrough
        case smoothed(AxisTuning)
    }

    struct AxisTuning {
        private static let legacyUpperBound = 3.0

        let configuration: MouseSmoothConfig

        init(configuration: MouseSmoothConfig) {
            self.configuration = configuration
        }

        private var presetProfile: SmoothPreset.PresetProfile {
            configuration.preset.profile
        }

        private var response: Double {
            configuration.response.clamped(to: MouseSmoothConfig.responseRange)
        }

        private var speed: Double {
            configuration.speed.clamped(to: MouseSmoothConfig.speedRange)
        }

        private var acceleration: Double {
            configuration.acceleration.clamped(to: MouseSmoothConfig.accelerationRange)
        }

        private var inertia: Double {
            configuration.inertia.clamped(to: MouseSmoothConfig.inertiaRange)
        }

        func desiredVelocity(for input: Double) -> Double {
            guard input != 0 else {
                return 0
            }

            let profile = presetProfile
            let baseMagnitude = abs(input)

            // acceleration == lowerBound (slider disabled): bypass the
            // rate-dependent input curve and the acceleration gain so each wheel
            // tick travels a constant distance (velocity is linear in input).
            let magnitude: Double
            let accelerationBoost: Double
            if acceleration == MouseSmoothConfig.accelerationRange.lowerBound {
                magnitude = baseMagnitude
                accelerationBoost = 1
            } else {
                let normalizedMagnitude = (baseMagnitude / (baseMagnitude + 24)).clamped(to: 0 ... 1)
                let curvedMagnitude = pow(normalizedMagnitude, profile.inputExponent)
                magnitude = baseMagnitude * curvedMagnitude
                accelerationBoost = 1 + acceleration * profile.accelerationGain
            }

            let speedBoost = 0.85 + speed * 0.4
            let velocity = magnitude * profile.velocityScale * speedBoost * accelerationBoost

            return input.sign == .minus ? -velocity : velocity
        }

        private func reengagementDominance(inputVelocity: Double, currentVelocity: Double) -> Double {
            let inputMagnitude = abs(inputVelocity)
            let currentMagnitude = abs(currentVelocity)

            guard inputMagnitude > 0, currentMagnitude > 0 else {
                return 0
            }

            return (currentMagnitude / inputMagnitude).clamped(to: 0 ... 1)
        }

        private func tailRecovery(inputVelocity: Double, currentVelocity: Double) -> Double {
            let dominance = reengagementDominance(inputVelocity: inputVelocity, currentVelocity: currentVelocity)
            return ((0.75 - dominance) / 0.75).clamped(to: 0 ... 1)
        }

        func reengagedDesiredVelocity(for input: Double, currentVelocity: Double) -> Double {
            let inputVelocity = desiredVelocity(for: input)

            guard currentVelocity != 0 else {
                return inputVelocity
            }

            let sameDirection = inputVelocity.sign == currentVelocity.sign
            if sameDirection {
                let carryFactor = (0.06 + response * 0.06 + acceleration * 0.01).clamped(to: 0.06 ... 0.16)
                let ceilingFactor = (1.01 + presetProfile.response * 0.08 + response * 0.06).clamped(to: 1.02 ... 1.12)
                let carriedMagnitude = min(
                    abs(currentVelocity) + abs(inputVelocity) * carryFactor,
                    max(abs(currentVelocity), abs(inputVelocity)) * ceilingFactor
                )
                let recovery = pow(tailRecovery(inputVelocity: inputVelocity, currentVelocity: currentVelocity), 0.8)
                let targetMagnitude = carriedMagnitude + (abs(inputVelocity) - carriedMagnitude) * recovery
                return currentVelocity.sign == .minus ? -targetMagnitude : targetMagnitude
            }

            let brakingBlend = (0.50 + response * 0.20).clamped(to: 0.50 ... 0.82)
            return currentVelocity + (inputVelocity - currentVelocity) * brakingBlend
        }

        func residualInputAfterCancellingMomentum(input: Double, currentVelocity: Double) -> Double {
            let inputVelocity = desiredVelocity(for: input)
            let inputMagnitude = abs(inputVelocity)
            let currentMagnitude = abs(currentVelocity)

            guard inputMagnitude > currentMagnitude else {
                return 0
            }

            let residualFraction = ((inputMagnitude - currentMagnitude) / inputMagnitude).clamped(to: 0 ... 1)
            return input * residualFraction
        }

        func blendFactor(for dt: TimeInterval) -> Double {
            let scaled = presetProfile.response * 0.75 + response * 0.8
            return (scaled * dt * 60).clamped(to: 0.0 ... 1.0)
        }

        func reengagementBlendFactor(for dt: TimeInterval, desiredVelocity: Double, currentVelocity: Double) -> Double {
            let baseBlend = blendFactor(for: dt)
            let softenedBlend = (baseBlend * (0.10 + response * 0.08)).clamped(to: 0.0 ... 0.12)
            let recovery = pow(tailRecovery(inputVelocity: desiredVelocity, currentVelocity: currentVelocity), 0.55)
            return (softenedBlend + (baseBlend - softenedBlend) * recovery).clamped(to: softenedBlend ... baseBlend)
        }

        func reengagementKickFactor(desiredVelocity: Double, currentVelocity: Double) -> Double {
            guard desiredVelocity != 0, currentVelocity != 0, desiredVelocity.sign == currentVelocity.sign else {
                return 0
            }

            let recovery = pow(tailRecovery(inputVelocity: desiredVelocity, currentVelocity: currentVelocity), 0.8)
            let baseKick = (0.04 + response * 0.04).clamped(to: 0.04 ... 0.08)
            let tailKick = (0.14 + response * 0.05 + acceleration * 0.02).clamped(to: 0.14 ... 0.28)
            return (baseKick + tailKick * recovery).clamped(to: 0.04 ... 0.24)
        }

        func momentumDecay(for dt: TimeInterval) -> Double {
            // inertia == lowerBound (slider disabled): carry no synthetic
            // momentum. Velocity drops to zero as soon as the wheel stops.
            if inertia == MouseSmoothConfig.inertiaRange.lowerBound {
                return 0
            }

            let profile = presetProfile
            let legacyInertiaBoost = ((min(inertia, Self.legacyUpperBound) - 0.65) * 0.05)
                .clamped(to: -0.08 ... 0.10)
            let extendedInertiaBoost = max(inertia - Self.legacyUpperBound, 0) * 0.01
            let decayCeiling = inertia > Self.legacyUpperBound ? 0.99 : 0.98
            let dtScale = max(dt * 60, 0.25)
            let decay = (profile.decay + legacyInertiaBoost + extendedInertiaBoost)
                .clamped(to: 0.72 ... decayCeiling)
            return pow(decay, dtScale)
        }
    }

    private let horizontalBehavior: AxisBehavior
    private let verticalBehavior: AxisBehavior

    private var sessionState: SessionState = .idle
    private var lastTickTimestamp: TimeInterval?
    private var lastInputTimestamp: TimeInterval?
    private var pendingInputX = 0.0
    private var pendingInputY = 0.0
    private var wheelInputVelocityEstimatorX = WheelInputVelocityEstimator()
    private var wheelInputVelocityEstimatorY = WheelInputVelocityEstimator()
    private var desiredVelocityX = 0.0
    private var desiredVelocityY = 0.0
    private var velocityX = 0.0
    private var velocityY = 0.0
    private var touchHasBegun = false
    private var pendingMomentumBegin = false
    private var reengagedFromMomentum = false

    private let inputGrace: TimeInterval = 1.0 / 25.0
    private let stopThreshold = 0.5
    private let axisActivityThreshold = 0.01

    init(config: MouseSmoothConfig) {
        horizontalBehavior = .smoothed(.init(configuration: config))
        verticalBehavior = .smoothed(.init(configuration: config))
    }

    var isRunning: Bool {
        switch sessionState {
        case .idle:
            return pendingInputX != 0 || pendingInputY != 0
        case .touching, .momentum:
            return true
        }
    }

    var exclusiveActiveAxis: Axis? {
        let horizontalActive = axisIsActive(
            pendingInput: pendingInputX,
            desiredVelocity: desiredVelocityX,
            velocity: velocityX
        )
        let verticalActive = axisIsActive(
            pendingInput: pendingInputY,
            desiredVelocity: desiredVelocityY,
            velocity: velocityY
        )

        switch (horizontalActive, verticalActive) {
        case (true, false):
            return .horizontal
        case (false, true):
            return .vertical
        default:
            return nil
        }
    }

    func resetOtherAxis(ifExclusiveIncomingAxis incomingAxis: Axis) {
        guard let activeAxis = exclusiveActiveAxis,
              activeAxis != incomingAxis else {
            return
        }

        switch activeAxis {
        case .horizontal:
            pendingInputX = 0
            wheelInputVelocityEstimatorX.reset()
            desiredVelocityX = 0
            velocityX = 0
        case .vertical:
            pendingInputY = 0
            wheelInputVelocityEstimatorY.reset()
            desiredVelocityY = 0
            velocityY = 0
        }

        if abs(velocityX) <= stopThreshold,
           abs(velocityY) <= stopThreshold,
           pendingInputX == 0,
           pendingInputY == 0 {
            pendingMomentumBegin = false
            reengagedFromMomentum = false
            if sessionState == .momentum {
                sessionState = .idle
                touchHasBegun = false
            }
        }
    }

    func feed(
        deltaX rawDeltaX: Double,
        deltaY rawDeltaY: Double,
        timestamp: TimeInterval,
        inputKind: InputKind = .wheel
    ) {
        var deltaX = rawDeltaX
        var deltaY = rawDeltaY

        if sessionState == .momentum {
            cancelOpposingMomentum(deltaX: &deltaX, deltaY: &deltaY)
        }

        pendingInputX += deltaX
        pendingInputY += deltaY
        updateWheelInputVelocityEstimator(deltaX: deltaX, deltaY: deltaY, timestamp: timestamp, inputKind: inputKind)
        lastInputTimestamp = timestamp

        if sessionState == .idle, deltaX != 0 || deltaY != 0 {
            sessionState = .touching
            touchHasBegun = false
            pendingMomentumBegin = false
            lastTickTimestamp = timestamp
        } else if sessionState == .momentum, deltaX != 0 || deltaY != 0 {
            sessionState = .touching
            touchHasBegun = false
            pendingMomentumBegin = false
            reengagedFromMomentum = true
        }

        if lastTickTimestamp == nil {
            lastTickTimestamp = timestamp
        }
    }

    private func cancelOpposingMomentum(deltaX: inout Double, deltaY: inout Double) {
        cancelOpposingMomentum(
            delta: &deltaX,
            behavior: horizontalBehavior,
            desiredVelocity: &desiredVelocityX,
            velocity: &velocityX
        )
        cancelOpposingMomentum(
            delta: &deltaY,
            behavior: verticalBehavior,
            desiredVelocity: &desiredVelocityY,
            velocity: &velocityY
        )
    }

    private func cancelOpposingMomentum(
        delta: inout Double,
        behavior: AxisBehavior,
        desiredVelocity: inout Double,
        velocity: inout Double
    ) {
        guard opposesMomentum(input: delta, velocity: velocity) else {
            return
        }

        let residualInput: Double
        switch behavior {
        case .passthrough:
            residualInput = delta
        case let .smoothed(tuning):
            residualInput = tuning.residualInputAfterCancellingMomentum(input: delta, currentVelocity: velocity)
        }

        desiredVelocity = 0
        velocity = 0
        delta = residualInput
    }

    private func opposesMomentum(input: Double, velocity: Double) -> Bool {
        input != 0 && velocity != 0 && input.sign != velocity.sign
    }

    private func updateWheelInputVelocityEstimator(
        deltaX: Double,
        deltaY: Double,
        timestamp: TimeInterval,
        inputKind: InputKind
    ) {
        switch inputKind {
        case .wheel:
            wheelInputVelocityEstimatorX.add(deltaX, timestamp: timestamp)
            wheelInputVelocityEstimatorY.add(deltaY, timestamp: timestamp)
        case .continuousGesture:
            if deltaX != 0 {
                wheelInputVelocityEstimatorX.reset()
            }
            if deltaY != 0 {
                wheelInputVelocityEstimatorY.reset()
            }
        }
    }

    func advance(to timestamp: TimeInterval) -> Emission? {
        let previousTick = lastTickTimestamp ?? timestamp
        let dt = (timestamp - previousTick).clamped(to: 1.0 / 240.0 ... 1.0 / 24.0)
        lastTickTimestamp = timestamp

        let hasPendingInput = pendingInputX != 0 || pendingInputY != 0
        let hasFreshInput = lastInputTimestamp.map { timestamp - $0 <= inputGrace } ?? false
        let shouldBlendMomentumReengagement = reengagedFromMomentum && hasPendingInput
        let effectiveInputX = wheelInputVelocityEstimatorX.projectedInput(for: pendingInputX, at: timestamp)
        let effectiveInputY = wheelInputVelocityEstimatorY.projectedInput(for: pendingInputY, at: timestamp)

        let emissionX = advanceAxis(
            behavior: horizontalBehavior,
            pendingInput: &pendingInputX,
            effectiveInput: effectiveInputX,
            desiredVelocity: &desiredVelocityX,
            velocity: &velocityX,
            hasPendingInput: hasPendingInput,
            hasFreshInput: hasFreshInput,
            reengagedFromMomentum: shouldBlendMomentumReengagement,
            dt: dt
        )
        let emissionY = advanceAxis(
            behavior: verticalBehavior,
            pendingInput: &pendingInputY,
            effectiveInput: effectiveInputY,
            desiredVelocity: &desiredVelocityY,
            velocity: &velocityY,
            hasPendingInput: hasPendingInput,
            hasFreshInput: hasFreshInput,
            reengagedFromMomentum: shouldBlendMomentumReengagement,
            dt: dt
        )
        reengagedFromMomentum = false

        let hasMovement = abs(emissionX) >= 0.01 || abs(emissionY) >= 0.01
        let shouldContinueMomentum = abs(velocityX) > stopThreshold || abs(velocityY) > stopThreshold

        switch sessionState {
        case .idle:
            return nil

        case .touching:
            if hasFreshInput {
                guard hasMovement else {
                    return nil
                }

                let phase: CGScrollPhase = touchHasBegun ? .changed : .began
                touchHasBegun = true
                return .init(
                    deltaX: emissionX,
                    deltaY: emissionY,
                    phase: phase == .began ? .touchBegan : .touchChanged
                )
            }

            if shouldContinueMomentum {
                sessionState = .momentum
                pendingMomentumBegin = true
                touchHasBegun = false
                wheelInputVelocityEstimatorX.reset()
                wheelInputVelocityEstimatorY.reset()
                return .init(deltaX: 0, deltaY: 0, phase: .touchEnded)
            }

            sessionState = .idle
            wheelInputVelocityEstimatorX.reset()
            wheelInputVelocityEstimatorY.reset()
            velocityX = 0
            velocityY = 0
            desiredVelocityX = 0
            desiredVelocityY = 0
            touchHasBegun = false
            return .init(deltaX: emissionX, deltaY: emissionY, phase: .touchEnded)

        case .momentum:
            guard hasMovement || shouldContinueMomentum else {
                sessionState = .idle
                wheelInputVelocityEstimatorX.reset()
                wheelInputVelocityEstimatorY.reset()
                velocityX = 0
                velocityY = 0
                desiredVelocityX = 0
                desiredVelocityY = 0
                touchHasBegun = false
                pendingMomentumBegin = false
                return .init(deltaX: 0, deltaY: 0, phase: .momentumEnded)
            }

            if pendingMomentumBegin {
                pendingMomentumBegin = false
                return .init(deltaX: emissionX, deltaY: emissionY, phase: .momentumBegan)
            }

            return .init(deltaX: emissionX, deltaY: emissionY, phase: .momentumChanged)
        }
    }

    private func advanceAxis(
        behavior: AxisBehavior,
        pendingInput: inout Double,
        effectiveInput: Double,
        desiredVelocity: inout Double,
        velocity: inout Double,
        hasPendingInput: Bool,
        hasFreshInput: Bool,
        reengagedFromMomentum: Bool,
        dt: TimeInterval
    ) -> Double {
        switch behavior {
        case .passthrough:
            defer {
                pendingInput = 0
            }
            return pendingInput

        case let .smoothed(tuning):
            if pendingInput != 0 {
                desiredVelocity = reengagedFromMomentum
                    ? tuning.reengagedDesiredVelocity(for: effectiveInput, currentVelocity: velocity)
                    : tuning.desiredVelocity(for: effectiveInput)
                if reengagedFromMomentum {
                    let kick = tuning.reengagementKickFactor(
                        desiredVelocity: desiredVelocity,
                        currentVelocity: velocity
                    )
                    velocity += (desiredVelocity - velocity) * kick
                }
                pendingInput = 0
            }

            if hasFreshInput || hasPendingInput {
                let blend = reengagedFromMomentum
                    ? tuning.reengagementBlendFactor(
                        for: dt,
                        desiredVelocity: desiredVelocity,
                        currentVelocity: velocity
                    )
                    : tuning.blendFactor(for: dt)
                velocity += (desiredVelocity - velocity) * blend
            } else {
                velocity *= tuning.momentumDecay(for: dt)
            }

            return velocity * dt
        }
    }

    private func axisIsActive(pendingInput: Double, desiredVelocity: Double, velocity: Double) -> Bool {
        abs(pendingInput) >= axisActivityThreshold
            || abs(desiredVelocity) >= axisActivityThreshold
            || abs(velocity) >= axisActivityThreshold
    }
}

private struct WheelInputVelocityEstimator {
    private static let inputGapResetInterval: TimeInterval = 1.0 / 25.0
    private static let rateSmoothingTimeConstant: TimeInterval = 1.0 / 20.0
    private static let projectedGestureInterval: TimeInterval = 1.0 / 15.0
    private static let recentInputLimitInterval = inputGapResetInterval * 4

    private struct InputSample {
        var delta: Double
        var timestamp: TimeInterval
    }

    private var rateAdjustedInput = 0.0
    private var direction = 0
    private var lastTimestamp: TimeInterval?
    private var recentInputs: [InputSample] = []

    mutating func add(_ delta: Double, timestamp: TimeInterval) {
        guard delta != 0 else {
            return
        }

        advance(to: timestamp)
        let currentDirection = delta > 0 ? 1 : -1
        if direction != 0, currentDirection != direction {
            rateAdjustedInput = 0
            recentInputs.removeAll(keepingCapacity: true)
        }

        direction = currentDirection
        rateAdjustedInput += delta * Self.projectedGestureInterval / Self.rateSmoothingTimeConstant
        recentInputs.append(.init(delta: delta, timestamp: timestamp))
    }

    mutating func projectedInput(for pendingInput: Double, at timestamp: TimeInterval) -> Double {
        guard pendingInput != 0 else {
            advance(to: timestamp)
            return 0
        }

        advance(to: timestamp)

        var projectedInput = pendingInput
        if rateAdjustedInput != 0,
           rateAdjustedInput.sign == pendingInput.sign,
           abs(rateAdjustedInput) > abs(projectedInput) {
            projectedInput = rateAdjustedInput
        }

        let recentInput = recentInputs.reduce(0) { $0 + $1.delta }
        guard recentInput != 0,
              recentInput.sign == projectedInput.sign else {
            return projectedInput
        }

        let projectedMagnitude = abs(projectedInput)
        let inputMagnitude = abs(pendingInput)
        let recentMagnitude = abs(recentInput)
        if projectedMagnitude > recentMagnitude {
            let cappedMagnitude = max(inputMagnitude, recentMagnitude)
            projectedInput = projectedInput.sign == .minus ? -cappedMagnitude : cappedMagnitude
        }

        return projectedInput
    }

    mutating func reset() {
        rateAdjustedInput = 0
        direction = 0
        lastTimestamp = nil
        recentInputs.removeAll(keepingCapacity: true)
    }

    private mutating func advance(to timestamp: TimeInterval) {
        guard let lastTimestamp else {
            lastTimestamp = timestamp
            return
        }

        let dt = max(timestamp - lastTimestamp, 0)
        defer {
            self.lastTimestamp = timestamp
        }

        guard dt <= Self.inputGapResetInterval else {
            rateAdjustedInput = 0
            direction = 0
            recentInputs.removeAll(keepingCapacity: true)
            return
        }

        rateAdjustedInput *= exp(-dt / Self.rateSmoothingTimeConstant)
        if abs(rateAdjustedInput) < 0.001 {
            rateAdjustedInput = 0
        }
        recentInputs.removeAll { timestamp - $0.timestamp > Self.recentInputLimitInterval }
    }
}

// MARK: - 事件视图（移植自 LinearMouse ScrollWheelEventView，精简版）
//
// 仅保留投递逻辑真正用到的字段；去掉 IOHID（ioHidScrollX/Y）、matrix / transform
// 等与鼠标滚轮平滑无关的字段，避免额外框架依赖。

final class ScrollWheelEventView {
    let event: CGEvent

    init(_ event: CGEvent) {
        assert(event.type == .scrollWheel)
        self.event = event
    }

    var continuous: Bool {
        get { event.getIntegerValueField(.scrollWheelEventIsContinuous) != 0 }
        set { event.setIntegerValueField(.scrollWheelEventIsContinuous, value: newValue ? 1 : 0) }
    }

    var scrollPhase: CGScrollPhase? {
        get {
            let rawValue = UInt32(event.getIntegerValueField(.scrollWheelEventScrollPhase))
            guard rawValue != 0 else {
                return nil
            }
            return .init(rawValue: rawValue)
        }
        set {
            event.setIntegerValueField(.scrollWheelEventScrollPhase, value: Int64(newValue?.rawValue ?? 0))
        }
    }

    var momentumPhase: CGMomentumScrollPhase {
        get {
            .init(rawValue: UInt32(event.getIntegerValueField(.scrollWheelEventMomentumPhase))) ?? .none
        }
        set {
            event.setIntegerValueField(.scrollWheelEventMomentumPhase, value: Int64(newValue.rawValue))
        }
    }

    var deltaX: Int64 {
        get { event.getIntegerValueField(.scrollWheelEventDeltaAxis2) }
        set { event.setIntegerValueField(.scrollWheelEventDeltaAxis2, value: newValue) }
    }

    var deltaXFixedPt: Double {
        get { event.getDoubleValueField(.scrollWheelEventFixedPtDeltaAxis2) }
        set { event.setDoubleValueField(.scrollWheelEventFixedPtDeltaAxis2, value: newValue) }
    }

    var deltaXPt: Double {
        get { event.getDoubleValueField(.scrollWheelEventPointDeltaAxis2) }
        set { event.setDoubleValueField(.scrollWheelEventPointDeltaAxis2, value: newValue) }
    }

    var deltaY: Int64 {
        get { event.getIntegerValueField(.scrollWheelEventDeltaAxis1) }
        set { event.setIntegerValueField(.scrollWheelEventDeltaAxis1, value: newValue) }
    }

    var deltaYFixedPt: Double {
        get { event.getDoubleValueField(.scrollWheelEventFixedPtDeltaAxis1) }
        set { event.setDoubleValueField(.scrollWheelEventFixedPtDeltaAxis1, value: newValue) }
    }

    var deltaYPt: Double {
        get { event.getDoubleValueField(.scrollWheelEventPointDeltaAxis1) }
        set { event.setDoubleValueField(.scrollWheelEventPointDeltaAxis1, value: newValue) }
    }
}

// MARK: - 像素 / 亚像素投递（移植自 LinearMouse SmoothedScrollEventDelivery + SmoothedScrollPointDeltaAccumulator）

private final class SmoothedScrollEventDelivery {
    static let inputLineStepInPoints = 36.0
    private static let outputLineStepInPoints = 12.0
    private var pointDeltaAccumulator = SmoothedScrollPointDeltaAccumulator()

    func resetPointDeltaRemainders() {
        pointDeltaAccumulator.reset()
    }

    func apply(
        phases: (scrollPhase: CGScrollPhase?, momentumPhase: CGMomentumScrollPhase),
        to view: ScrollWheelEventView
    ) {
        view.scrollPhase = phases.scrollPhase
        view.momentumPhase = phases.momentumPhase
    }

    func phasesFor(
        _ phase: SmoothedScrollingEngine.Phase,
        appliesPhases: Bool = true
    ) -> (scrollPhase: CGScrollPhase?, momentumPhase: CGMomentumScrollPhase) {
        guard appliesPhases else {
            return (nil, .none)
        }

        switch phase {
        case .touchBegan:
            return (.began, .none)
        case .touchChanged:
            return (.changed, .none)
        case .touchEnded:
            return (.ended, .none)
        case .momentumBegan:
            return (nil, .begin)
        case .momentumChanged:
            return (nil, .continuous)
        case .momentumEnded:
            return (nil, .end)
        }
    }

    func deltaXInPixels(from view: ScrollWheelEventView) -> Double {
        if !view.continuous {
            if view.deltaX != 0 {
                return Double(view.deltaX) * Self.inputLineStepInPoints
            }
            if view.deltaXPt != 0 {
                return view.deltaXPt * Self.inputLineStepInPoints
            }
            if view.deltaXFixedPt != 0 {
                return view.deltaXFixedPt * Self.inputLineStepInPoints * 10
            }
        }
        if view.deltaXFixedPt != 0 {
            return view.deltaXFixedPt
        }
        if view.deltaXPt != 0 {
            return view.deltaXPt
        }
        return Double(view.deltaX) * Self.inputLineStepInPoints
    }

    func deltaYInPixels(from view: ScrollWheelEventView) -> Double {
        if !view.continuous {
            if view.deltaY != 0 {
                return Double(view.deltaY) * Self.inputLineStepInPoints
            }
            if view.deltaYPt != 0 {
                return view.deltaYPt * Self.inputLineStepInPoints
            }
            if view.deltaYFixedPt != 0 {
                return view.deltaYFixedPt * Self.inputLineStepInPoints * 10
            }
        }
        if view.deltaYFixedPt != 0 {
            return view.deltaYFixedPt
        }
        if view.deltaYPt != 0 {
            return view.deltaYPt
        }
        return Double(view.deltaY) * Self.inputLineStepInPoints
    }

    func setHorizontal(_ value: Double, on view: ScrollWheelEventView) {
        view.deltaX = integerDelta(for: value)
        view.deltaXPt = pointDeltaAccumulator.horizontalPointDelta(for: value)
        view.deltaXFixedPt = value
    }

    func setVertical(_ value: Double, on view: ScrollWheelEventView) {
        view.deltaY = integerDelta(for: value)
        view.deltaYPt = pointDeltaAccumulator.verticalPointDelta(for: value)
        view.deltaYFixedPt = value
    }

    func setSyntheticHorizontal(
        _ value: Double,
        on view: ScrollWheelEventView,
        accumulatesSubpixelDelta: Bool
    ) {
        setSyntheticHorizontalOutput(
            pointDeltaAccumulator.horizontalPointDelta(
                for: value,
                accumulates: accumulatesSubpixelDelta
            ),
            on: view
        )
    }

    func setSyntheticVertical(
        _ value: Double,
        on view: ScrollWheelEventView,
        accumulatesSubpixelDelta: Bool
    ) {
        setSyntheticVerticalOutput(
            pointDeltaAccumulator.verticalPointDelta(
                for: value,
                accumulates: accumulatesSubpixelDelta
            ),
            on: view
        )
    }

    func zeroHorizontal(on view: ScrollWheelEventView) {
        view.deltaX = 0
        view.deltaXPt = 0
        view.deltaXFixedPt = 0
    }

    func zeroVertical(on view: ScrollWheelEventView) {
        view.deltaY = 0
        view.deltaYPt = 0
        view.deltaYFixedPt = 0
    }

    func hasDelta(on view: ScrollWheelEventView) -> Bool {
        view.deltaX != 0 || view.deltaY != 0 ||
            view.deltaXPt != 0 || view.deltaYPt != 0 ||
            view.deltaXFixedPt != 0 || view.deltaYFixedPt != 0
    }

    private func setSyntheticHorizontalOutput(_ value: Double, on view: ScrollWheelEventView) {
        view.deltaX = integerDelta(for: value)
        view.deltaXPt = value
        view.deltaXFixedPt = value
    }

    private func setSyntheticVerticalOutput(_ value: Double, on view: ScrollWheelEventView) {
        view.deltaY = integerDelta(for: value)
        view.deltaYPt = value
        view.deltaYFixedPt = value
    }

    private func integerDelta(for value: Double) -> Int64 {
        Int64((value / Self.outputLineStepInPoints).rounded(.towardZero))
    }
}

struct SmoothedScrollPointDeltaAccumulator {
    private var horizontalRemainder = 0.0
    private var verticalRemainder = 0.0

    mutating func reset() {
        horizontalRemainder = 0
        verticalRemainder = 0
    }

    mutating func horizontalPointDelta(for value: Double, accumulates: Bool = true) -> Double {
        pointDelta(for: value, remainder: &horizontalRemainder, accumulates: accumulates)
    }

    mutating func verticalPointDelta(for value: Double, accumulates: Bool = true) -> Double {
        pointDelta(for: value, remainder: &verticalRemainder, accumulates: accumulates)
    }

    private func pointDelta(for value: Double, remainder: inout Double, accumulates: Bool) -> Double {
        guard accumulates else {
            remainder = 0
            return truncatedPointDelta(for: value)
        }

        let combinedValue = value + remainder
        let pointDelta = truncatedPointDelta(for: combinedValue)
        remainder = combinedValue - pointDelta

        return pointDelta
    }

    private func truncatedPointDelta(for value: Double) -> Double {
        Double(Int64(value.rounded(.towardZero)))
    }
}

// MARK: - macall 门面：封装引擎 + 120Hz 投递 + 合成事件标记 + 触控板分流

final class MouseScrollEngine {

    // MARK: 合成事件标记（eventSourceUserData）
    //
    // 借用 LinearMouse 的标记值 0x534D_4F4F_5448（"SMOOT"），tap 回调据此跳过
    // 自身合成的事件，避免递归平滑死循环。

    static let syntheticMarker: Int64 = 0x534D_4F4F_5448

    static func isSynthetic(_ event: CGEvent) -> Bool {
        return event.getIntegerValueField(.eventSourceUserData) == syntheticMarker
    }

    static func markSynthetic(_ event: CGEvent) {
        event.setIntegerValueField(.eventSourceUserData, value: syntheticMarker)
    }

    private static let timerInterval: TimeInterval = 1.0 / 120.0

    private var config = MouseSmoothConfig()
    private var invert = false
    private var smoothingEnabled = false

    private var engine: SmoothedScrollingEngine
    private let delivery = SmoothedScrollEventDelivery()

    private let timerQueue = DispatchQueue(label: "com.macall.mouse-smooth", qos: .userInteractive)
    private var timerSource: DispatchSourceTimer?

    private var lastFlags: CGEventFlags = []
    private var syntheticGestureScrollSeriesActive = false
    private var syntheticMomentumScrollActive = false

    private let lock = NSLock()

    init() {
        engine = SmoothedScrollingEngine(config: MouseSmoothConfig())
    }

    /// 同步配置（四参数 + 预设 + 反转 + 平滑开关）。
    func configure(
        preset: SmoothPreset,
        response: Double,
        speed: Double,
        acceleration: Double,
        inertia: Double,
        invert: Bool,
        smoothing: Bool
    ) {
        lock.lock()
        config = MouseSmoothConfig(
            preset: preset,
            response: response,
            speed: speed,
            acceleration: acceleration,
            inertia: inertia
        )
        self.invert = invert
        self.smoothingEnabled = smoothing
        engine = SmoothedScrollingEngine(config: config)
        delivery.resetPointDeltaRemainders()
        if !smoothingEnabled {
            stopTimerLocked()
        }
        lock.unlock()
    }

    // MARK: - tap 回调入口（主线程调用）

    /// 处理一次真实滚轮事件。返回：
    ///   · 原事件（触控板放行 / 不平滑不反转直接透传 / 仅反转返回改写后的原事件）
    ///   · nil（被平滑引擎接管，原事件已被清零，由合成事件替代）
    func handleScrollWheel(_ event: CGEvent) -> CGEvent? {
        // 跳过自身合成的事件，避免递归。
        if MouseScrollEngine.isSynthetic(event) {
            return event
        }

        // 触控板事件一律放行，避免与触控板手势调节串味。
        if Self.isTrackpad(event) {
            return event
        }

        let view = ScrollWheelEventView(event)
        let deltaX = delivery.deltaXInPixels(from: view)
        let deltaY = delivery.deltaYInPixels(from: view)
        guard deltaX != 0 || deltaY != 0 else {
            return event
        }

        // 既不反转也不平滑：直接透传。
        if !smoothingEnabled && !invert {
            return event
        }

        // 仅反转（不平滑）：改写原事件后返回。
        if !smoothingEnabled && invert {
            let sy = -deltaY
            let sx = -deltaX
            setEventDeltas(event, y: sy, x: sx)
            return event
        }

        // 平滑路径：反转后喂引擎、清零原事件被平滑的轴、启动 120Hz 定时器。
        let fx = invert ? -deltaX : deltaX
        let fy = invert ? -deltaY : deltaY
        lock.lock()
        let handlesX = deltaX != 0
        let handlesY = deltaY != 0
        if handlesX != handlesY {
            engine.resetOtherAxis(ifExclusiveIncomingAxis: handlesX ? .horizontal : .vertical)
        }
        engine.feed(
            deltaX: handlesX ? fx : 0,
            deltaY: handlesY ? fy : 0,
            timestamp: ProcessInfo.processInfo.systemUptime,
            inputKind: .wheel
        )
        lastFlags = event.flags
        startTimerIfNeededLocked()

        let passthrough = event.copy() ?? event
        let pv = ScrollWheelEventView(passthrough)
        if handlesX { delivery.zeroHorizontal(on: pv) }
        if handlesY { delivery.zeroVertical(on: pv) }
        let zeroed = delivery.deltaXInPixels(from: pv) == 0
            && delivery.deltaYInPixels(from: pv) == 0
        lock.unlock()
        return zeroed ? nil : passthrough
    }

    // MARK: - 120Hz 推进 / 投递（timer 队列调用）

    private func tick() {
        lock.lock()
        guard let emission = engine.advance(to: ProcessInfo.processInfo.systemUptime) else {
            if !engine.isRunning {
                stopTimerLocked()
                delivery.resetPointDeltaRemainders()
            }
            lock.unlock()
            return
        }
        post(emission: emission)
        if !engine.isRunning {
            stopTimerLocked()
            delivery.resetPointDeltaRemainders()
        }
        lock.unlock()
    }

    private func post(emission: SmoothedScrollingEngine.Emission) {
        guard let event = CGEvent(
            scrollWheelEvent2Source: nil,
            units: .pixel,
            wheelCount: 2,
            wheel1: 0,
            wheel2: 0,
            wheel3: 0
        ) else {
            return
        }

        let view = ScrollWheelEventView(event)
        view.continuous = true
        let accumulates = emission.phase.accumulatesSyntheticSubpixelDelta
        delivery.setSyntheticHorizontal(emission.deltaX, on: view, accumulatesSubpixelDelta: accumulates)
        delivery.setSyntheticVertical(emission.deltaY, on: view, accumulatesSubpixelDelta: accumulates)

        let hasDelta = delivery.hasDelta(on: view)
        guard let phase = syntheticPhase(for: emission.phase, hasDelta: hasDelta) else {
            return
        }

        let phases = delivery.phasesFor(phase, appliesPhases: true)
        delivery.apply(phases: phases, to: view)
        guard view.scrollPhase != nil || view.momentumPhase != .none || hasDelta else {
            return
        }

        MouseScrollEngine.markSynthetic(event)
        event.flags = lastFlags
        event.post(tap: .cgSessionEventTap)
        updateSyntheticState(afterPosting: phase)
    }

    // 无 GestureKit 伴随事件，用本地状态维护「手势序列」门控，保证
    // touchBegan → touchChanged → touchEnded 相位链连续，系统才识别为惯性手势。
    private func syntheticPhase(
        for phase: SmoothedScrollingEngine.Phase,
        hasDelta: Bool
    ) -> SmoothedScrollingEngine.Phase? {
        switch phase {
        case .touchBegan:
            return hasDelta ? .touchBegan : nil
        case .touchChanged:
            guard hasDelta else { return nil }
            return syntheticGestureScrollSeriesActive ? .touchChanged : .touchBegan
        case .touchEnded:
            return syntheticGestureScrollSeriesActive ? .touchEnded : nil
        case .momentumBegan:
            return hasDelta ? .momentumBegan : nil
        case .momentumChanged:
            guard hasDelta else { return nil }
            return syntheticMomentumScrollActive ? .momentumChanged : .momentumBegan
        case .momentumEnded:
            return syntheticMomentumScrollActive ? .momentumEnded : nil
        }
    }

    private func updateSyntheticState(afterPosting phase: SmoothedScrollingEngine.Phase) {
        switch phase {
        case .touchBegan, .touchChanged:
            syntheticGestureScrollSeriesActive = true
        case .touchEnded:
            syntheticGestureScrollSeriesActive = false
        case .momentumBegan:
            syntheticMomentumScrollActive = true
        case .momentumEnded:
            syntheticMomentumScrollActive = false
        case .momentumChanged:
            break
        }
    }

    // MARK: - 定时器（DispatchSourceTimer，120Hz）

    private func startTimerIfNeededLocked() {
        guard timerSource == nil else { return }
        let src = DispatchSource.makeTimerSource(queue: timerQueue)
        src.schedule(deadline: .now(), repeating: Self.timerInterval, leeway: .milliseconds(2))
        src.setEventHandler { [weak self] in
            self?.tick()
        }
        src.resume()
        timerSource = src
    }

    private func stopTimerLocked() {
        timerSource?.cancel()
        timerSource = nil
    }

    // MARK: - 外部控制

    func reset() {
        lock.lock()
        stopTimerLocked()
        engine = SmoothedScrollingEngine(config: config)
        delivery.resetPointDeltaRemainders()
        lastFlags = []
        syntheticMomentumScrollActive = false
        syntheticGestureScrollSeriesActive = false
        lock.unlock()
    }

    // MARK: - 事件工具

    /// 触控板判定：scrollPhase / momentumPhase / scrollCount 任一非零即为触控板
    /// （比 isContinuous 可靠——罗技等鼠标也发 isContinuous=1）。
    private static func isTrackpad(_ event: CGEvent) -> Bool {
        let momentum = event.getDoubleValueField(.scrollWheelEventMomentumPhase)
        let scrollPhase = event.getDoubleValueField(.scrollWheelEventScrollPhase)
        let scrollCount = event.getDoubleValueField(.scrollWheelEventScrollCount)
        if momentum != 0 || scrollPhase != 0 {
            return true
        }
        return scrollCount != 0
    }

    /// 统一改写滚轮事件的 整数 / 定点 / 像素 三套 delta 表示。
    private func setEventDeltas(_ event: CGEvent, y: Double, x: Double) {
        let iy = Int64(y.rounded())
        let ix = Int64(x.rounded())
        event.setIntegerValueField(.scrollWheelEventDeltaAxis1, value: iy)
        event.setIntegerValueField(.scrollWheelEventDeltaAxis2, value: ix)
        event.setDoubleValueField(.scrollWheelEventFixedPtDeltaAxis1, value: y)
        event.setDoubleValueField(.scrollWheelEventFixedPtDeltaAxis2, value: x)
        event.setDoubleValueField(.scrollWheelEventPointDeltaAxis1, value: y)
        event.setDoubleValueField(.scrollWheelEventPointDeltaAxis2, value: x)
    }
}

// MARK: - Phase 扩展（移植自 LinearMouse）

extension SmoothedScrollingEngine.Phase {
    var accumulatesSyntheticSubpixelDelta: Bool {
        switch self {
        case .touchBegan, .touchChanged, .touchEnded:
            return true
        case .momentumBegan, .momentumChanged, .momentumEnded:
            return false
        }
    }
}
