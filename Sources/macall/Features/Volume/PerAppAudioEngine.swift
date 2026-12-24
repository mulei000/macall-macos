import CoreAudio
import Foundation
import Observation

// MARK: - 逐 App 音频引擎

/// 统一管理逐 App 音量：监视发声 App，并按「受控配置」为对应 App 创建进程拦截器
/// （ProcessTapController），在用户调整音量 / 静音 / 路由（写配置并保存）后即时改写对应 tap。
///
/// 与 SettingsModel 解耦：引擎只接收 `applyControlledMap(...)`（受控 App → 音量/静音/路由），
/// 由 VolumeFeature 在 install/reload 时依据 Configuration 计算并下发；UI 仅改配置 + 保存，
/// 保存触发的 reload 自然完成 reconcile，无需 UI 直接调用引擎。
///
/// 安全策略（默认 opt-in）：App 只有在配置中存在 `perAppVolume[key]` 时才会被拦截，
/// 未启用的 App 完全不受影响（系统音频原样输出）。
@Observable
final class PerAppAudioEngine {

    static let shared = PerAppAudioEngine()

    private let monitor = AudioProcessMonitor()
    private var taps: [String: ProcessTapController] = [:]
    private(set) var activeApps: [AudioApp] = []

    /// 最近一次下发的受控配置；进程列表变化时据此重新协调（异步就绪后补建 tap）。
    private var lastControlledMap: [String: PerAppState] = [:]

    /// 防止 `reconcile()` 在 `activate()` 等待聚合设备就绪期间被 CoreAudio 回调重入，
    /// 同时避免重入导致重复创建 tap；重入请求合并到本轮结束后再跑一次。
    private var isReconciling = false
    private var needsReconcile = false

    /// 设备变化（默认输出切换 / 设备插拔）的防抖任务。
    private var pendingDeviceReconcile: DispatchWorkItem?

    /// 监听系统默认输出设备与设备列表变化：受控 App「跟随系统」时必须随之重建 tap，
    /// 否则旧聚合设备离线后原输出会被 `mutedWhenTapped` 掐掉而无声。
    private var deviceListenerBlock: AudioObjectPropertyListenerBlock?
    private var devicesAddress = AudioObjectPropertyAddress(
        mSelector: kAudioHardwarePropertyDevices,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain
    )
    private var defaultOutputAddress = AudioObjectPropertyAddress(
        mSelector: kAudioHardwarePropertyDefaultOutputDevice,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain
    )
    private var deviceListenersInstalled = false

    private init() {
        monitor.onAppsChanged = { [weak self] apps in
            self?.handleAppsChanged(apps)
        }
    }

    // MARK: - 生命周期

    func start() {
        monitor.start()
        installDeviceListeners()
        reconcile()
    }

    func stop() {
        pendingDeviceReconcile?.cancel()
        pendingDeviceReconcile = nil
        removeDeviceListeners()
        monitor.stop()
        for tap in taps.values { tap.invalidate() }
        taps.removeAll()
        activeApps = []
        lastControlledMap.removeAll()
        isReconciling = false
        needsReconcile = false
    }

    /// 主动重新枚举一次当前发声进程（弹窗打开时调用，确保列表是最新的）。
    func refreshNow() {
        monitor.refresh()
    }

    // MARK: - 受控配置下发

    /// 依据 Configuration 计算受控映射并应用。install / reload 时调用。
    func applyControlledMap(_ map: [String: PerAppState]) {
        lastControlledMap = map
        // 把用户已在配置中受控的 App 的持久键（bundleID）告诉监视器：
        // 即便媒体分类漏判，这些 App 也始终出现在列表里。
        monitor.alwaysIncludeBundleIDs = Set(map.keys)
        reconcile()
    }

    // MARK: - 设备变化监听

    private func installDeviceListeners() {
        guard !deviceListenersInstalled else { return }
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            // 回调在主队列；设备切换/插拔瞬间 HAL 状态可能尚未稳定，稍作防抖再协调。
            self?.scheduleDeviceReconcile()
        }
        let system = AudioObjectID(kAudioObjectSystemObject)
        AudioObjectAddPropertyListenerBlock(system, &devicesAddress, .main, block)
        AudioObjectAddPropertyListenerBlock(system, &defaultOutputAddress, .main, block)
        deviceListenerBlock = block
        deviceListenersInstalled = true
    }

    private func removeDeviceListeners() {
        guard deviceListenersInstalled, let block = deviceListenerBlock else { return }
        let system = AudioObjectID(kAudioObjectSystemObject)
        AudioObjectRemovePropertyListenerBlock(system, &devicesAddress, .main, block)
        AudioObjectRemovePropertyListenerBlock(system, &defaultOutputAddress, .main, block)
        deviceListenerBlock = nil
        deviceListenersInstalled = false
    }

    private func scheduleDeviceReconcile() {
        pendingDeviceReconcile?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.pendingDeviceReconcile = nil
            self.reconcile()
        }
        pendingDeviceReconcile = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15, execute: work)
    }

    // MARK: - 协调

    /// 协调：为「受控且当前发声」的 App 建/更新 tap；进程集合/设备变化时重建或清理。
    private func reconcile() {
        guard !isReconciling else {
            needsReconcile = true
            return
        }
        isReconciling = true
        defer {
            isReconciling = false
            if needsReconcile {
                needsReconcile = false
                DispatchQueue.main.async { [weak self] in self?.reconcile() }
            }
        }

        let map = lastControlledMap
        let activeByKey = Dictionary(
            activeApps.map { ($0.persistenceKey, $0) },
            uniquingKeysWith: { first, _ in first }
        )

        // 1) 清理：配置已取消受控，或 App 进程已退出（进程对象已失效）的 tap。
        //    仍在运行只是暂时没发声的 App 保留 tap，避免暂停/继续时反复重建漏音。
        for key in Array(taps.keys) {
            let stillControlled = map[key] != nil
            let processAlive = taps[key]?.app.processObjectIDs.contains(where: {
                CoreAudioHelpers.processPID($0) != nil
            }) ?? false
            if !stillControlled || !processAlive {
                taps.removeValue(forKey: key)?.invalidate()
            }
        }

        // 2) 建立/更新受控且正在发声的 App 的 tap。
        for (key, state) in map {
            guard let app = activeByKey[key] else { continue }
            let resolved = resolveDeviceUIDs(state.devices)
            guard !resolved.isEmpty else {
                // 没有任何可用输出设备：拆掉旧 tap，避免继续把原输出静音。
                taps.removeValue(forKey: key)?.invalidate()
                continue
            }

            if let tap = taps[key] {
                // App 重启 / helper 进程增减后，旧 tap 绑定的进程对象已过期，需整体重建。
                if !tap.matchesProcesses(app) {
                    taps.removeValue(forKey: key)?.invalidate()
                    Log.info("[perapp] \(app.name) 进程集合变化，重建 tap")
                    createTap(for: app, key: key, state: state, devices: resolved)
                    continue
                }
                tap.volume = Float(state.volume)
                tap.isMuted = state.muted
                if resolved != tap.currentDeviceUIDs {
                    do {
                        try tap.updateDevices(to: resolved)
                        Log.info("[perapp] \(app.name) 输出设备变更，已重建 tap")
                    } catch {
                        Log.error("[perapp] \(app.name) 切换输出设备失败: \(error.localizedDescription)，重建 tap")
                        taps.removeValue(forKey: key)?.invalidate()
                        createTap(for: app, key: key, state: state, devices: resolved)
                    }
                }
            } else {
                createTap(for: app, key: key, state: state, devices: resolved)
            }
        }
    }

    private func createTap(for app: AudioApp, key: String, state: PerAppState, devices: [String]) {
        let tap = ProcessTapController(app: app, targetDeviceUIDs: devices)
        tap.volume = Float(state.volume)
        tap.isMuted = state.muted
        do {
            try tap.activate()
            taps[key] = tap
        } catch {
            Log.error("[perapp] 为 \(app.name) 创建 tap 失败: \(error.localizedDescription)")
        }
    }

    private func handleAppsChanged(_ apps: [AudioApp]) {
        activeApps = apps
        NotificationCenter.default.post(name: NSNotification.Name("perAppAppsChanged"), object: nil)
        reconcile()
    }

    // MARK: - 内部

    /// 解析某个受控 App 的目标设备 UID：配置为空 → 跟随当前系统默认输出；
    /// 配置了设备则过滤掉离线设备，全部离线时回退到系统默认输出，避免把声音送进离线聚合设备。
    private func resolveDeviceUIDs(_ devices: [String]) -> [String] {
        if devices.isEmpty {
            if let def = CoreAudioHelpers.defaultOutputDeviceUID() { return [def] }
            return []
        }
        let alive = devices.filter { VolumeCore.deviceWithUID($0) != nil }
        if !alive.isEmpty { return alive }
        if let def = CoreAudioHelpers.defaultOutputDeviceUID() { return [def] }
        return []
    }
}

// MARK: - 受控状态

struct PerAppState {
    let volume: Double
    let muted: Bool
    /// 路由设备 UID 列表；空数组表示「跟随系统默认输出」。
    let devices: [String]
}
