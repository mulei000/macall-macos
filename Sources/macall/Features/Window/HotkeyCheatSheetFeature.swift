import AppKit
import Foundation
import SwiftUI

// MARK: - 快捷键速查（Hotkey Cheat Sheet）

/// ⌃⌥H（可自定义）：弹出一个浮层，按模块分组列出所有已启用的快捷键，方便随时查看。
/// 复用 ScenePickerPanel 的浮层面板模式（borderless + nonactivating + 失焦关闭）。
final class HotkeyCheatSheetFeature: Feature {
    let id = "hotkeycheatsheet"
    let title = IadenteL10n.t("快捷键速查", "Hotkey Cheat Sheet")
    let category = FeatureCategory.system
    var enabledByDefault: Bool = true

    private var context: AppContext?

    func install(context: AppContext) {
        self.context = context
        bindHotkey(using: context.config)
        Log.info("[hotkeycheatsheet] 已安装：⌃⌥H 弹出快捷键速查")
    }

    private func bindHotkey(using config: Configuration) {
        let combo = config.hotkeys["hotkeycheatsheet.show"]?.toCombo()
            ?? Configuration.defaultHotkeys()["hotkeycheatsheet.show"]?.toCombo()
        guard let combo = combo else {
            Log.warning("[hotkeycheatsheet] 默认快捷键表缺少 hotkeycheatsheet.show，跳过绑定")
            return
        }
        context?.hotkeys.bind(
            featureId: id, action: "show", configKey: "hotkeycheatsheet.show", defaultCombo: combo)
    }

    func handle(action: String) {
        if action == "show" { showCheatSheet() }
    }

    private func showCheatSheet() {
        guard let registry = context?.hotkeys.registry,
              let config = context?.config else { return }
        let groups = buildGroups(registry: registry, config: config)
        HotkeyCheatSheetController.shared.show(groups: groups)
    }

    /// 隐藏项在 `cheatSheetHiddenKeys` 里的键。管理界面用同一组函数，
    /// 避免两处各写一份字符串拼接、日后对不上。
    /// - 大分类 `"tab:<tabId>"`（如 `tab:audio`，整类不显示）
    /// - 小功能 `"module:<featureId>"`（如 `module:miccontrol`）
    /// - 单条：action key 本身（如 `snap.leftHalf`）
    static func moduleKey(_ featureId: String) -> String { "module:\(featureId)" }
    static func tabKey(_ tab: MacallSettingsTab) -> String { "tab:\(Self.tabId(tab))" }
    /// 大分类的稳定标识（存进配置做排序用），直接取 case 名。
    static func tabId(_ tab: MacallSettingsTab) -> String { String(describing: tab) }

    /// 功能 id → 设置页标签页。速查的大分组**直接沿用设置页的分组**，
    /// 所以「速查里的归类」和「设置页里的归类」永远一致——麦克风静音跟音量、
    /// 输出设备一起落在「声音」下，而不是自成一个孤零零的组。
    /// 表外的新功能（将来新增的）落回「通用」，不至于丢条目。
    static let tabByFeatureId: [String: MacallSettingsTab] = [
        // 窗口与分屏
        "windowSnap": .windowSnap, "hideWindows": .windowSnap, "displayMove": .windowSnap,
        "alwaysontop": .windowSnap, "switcher": .windowSnap, "preview": .windowSnap,
        "edgeSnap": .windowSnap, "dockToggle": .windowSnap,
        // 场景布局
        "windowlayout": .windowLayout,
        // 剪贴板
        "clipboard": .clipboard, "clipboardocr": .clipboard,
        // 声音：主音量 / 设备优先级 / 输出设备 / 输入设备 / 麦克风
        "volume": .audio, "devicepriority": .audio, "outputswitcher": .audio,
        "inputswitcher": .audio, "miccontrol": .audio,
        // 屏幕
        "ddc": .display, "magnifier": .display, "colorpicker": .display,
        // 触控板与鼠标
        "touchpadControl": .trackpadMouse, "mouseOptimize": .trackpadMouse,
        // 工具箱
        "snippets": .tools, "qr": .tools, "power": .tools, "keyboardclean": .tools,
        "hotkeycheatsheet": .tools, "toolbox": .tools,
        // 状态监控
        "monitor": .statusMonitor,
    ]

    /// 按用户自定义顺序重排；`order` 里没出现的排在后面，按 `id` 字母序兜底。
    ///
    /// 兜底这一步不能省：`config.hotkeys` 是字典，遍历顺序不保证稳定，
    /// 照搬会让速查浮层每次弹出的条目顺序都不一样。管理界面与浮层共用本函数，
    /// 保证「管理里看到的顺序」就是「弹出来的顺序」。
    static func applyOrder<T>(_ items: [T], order: [String], id: (T) -> String) -> [T] {
        var rank: [String: Int] = [:]
        for (offset, key) in order.enumerated() where rank[key] == nil { rank[key] = offset }
        return items.sorted { a, b in
            let ia = id(a), ib = id(b)
            switch (rank[ia], rank[ib]) {
            case let (ra?, rb?): return ra < rb
            case (_?, nil): return true
            case (nil, _?): return false
            default: return ia < ib
            }
        }
    }

    /// 收集所有已启用功能的快捷键，按「大分类 → 小功能 → 条目」三层组织。
    ///
    /// 大分类沿用设置页标签页（`MacallSettingsTab`），小功能就是一个个 feature。
    /// 显隐三级，统一读 `config.cheatSheetHiddenKeys`：大分类 / 小功能 / 单条。
    /// 默认空集 → 全部显示，老配置与新建配置行为不变。
    private func buildGroups(registry: FeatureRegistry, config: Configuration) -> [HotkeyCheatSheetController.Group] {
        let hidden = config.cheatSheetHiddenKeys
        var buckets: [MacallSettingsTab: [HotkeyCheatSheetController.SubGroup]] = [:]
        var tabOrder: [MacallSettingsTab] = []

        let ordered = Self.applyOrder(Array(registry.all), order: config.cheatSheetModuleOrder) { $0.id }
        for feature in ordered {
            guard registry.isEnabled(feature.id) else { continue }
            guard !hidden.contains(Self.moduleKey(feature.id)) else { continue }
            let meta = FeatureCatalog.meta(feature.id)
            guard !meta.hotkeyPrefixes.isEmpty else { continue }
            var entries: [HotkeyCheatSheetController.Entry] = []
            for prefix in meta.hotkeyPrefixes {
                for (key, spec) in config.hotkeys where key.hasPrefix(prefix) {
                    guard config.isHotkeyEnabled(key) else { continue }
                    guard !hidden.contains(key) else { continue }
                    let raw = Configuration.label(for: key)
                    // 未登记的键 label(for:) 会回落到 key 本身；用功能的中文标题兜底，
                    // 免得速查里冒出 "clipboard.show" 这种原始 key。
                    let name = raw == key ? feature.title : raw
                    entries.append(HotkeyCheatSheetController.Entry(
                        id: key, label: name, combo: spec))
                }
            }
            guard !entries.isEmpty else { continue }
            let tab = Self.tabByFeatureId[feature.id] ?? .general
            if buckets[tab] == nil { tabOrder.append(tab) }
            buckets[tab, default: []].append(HotkeyCheatSheetController.SubGroup(
                id: feature.id, title: feature.title, icon: meta.icon,
                entries: Self.applyOrder(entries, order: config.cheatSheetEntryOrder) { $0.id }))
        }

        let tabs = Self.applyOrder(tabOrder, order: config.cheatSheetCategoryOrder) { Self.tabId($0) }
        var result: [HotkeyCheatSheetController.Group] = tabs.compactMap { tab in
            guard let subs = buckets[tab], !subs.isEmpty else { return nil }
            guard !hidden.contains(Self.tabKey(tab)) else { return nil }
            return HotkeyCheatSheetController.Group(
                id: Self.tabKey(tab), title: tab.title, icon: tab.icon, subGroups: subs)
        }
        result.append(contentsOf: customGroups(from: config))
        return result
    }

    /// 自定义条目按「分组名」聚合成若干大分类，追加在内置大分类之后。
    /// 分组名为空的落到「自定义」，保证速查里不会出现无名分组。
    private func customGroups(from config: Configuration) -> [HotkeyCheatSheetController.Group] {
        guard !config.cheatSheetCustomEntries.isEmpty else { return [] }
        let fallback = IadenteL10n.t("自定义", "Custom")
        var order: [String] = []
        var buckets: [String: [HotkeyCheatSheetController.Entry]] = [:]
        for item in config.cheatSheetCustomEntries {
            let trimmed = item.group.trimmingCharacters(in: .whitespacesAndNewlines)
            let name = trimmed.isEmpty ? fallback : trimmed
            if buckets[name] == nil { order.append(name) }
            buckets[name, default: []].append(HotkeyCheatSheetController.Entry(
                id: item.id.uuidString, label: item.label, combo: item.spec))
        }
        return order.map { name in
            let sub = HotkeyCheatSheetController.SubGroup(
                id: "custom:\(name)", title: name, icon: "command",
                entries: buckets[name] ?? [])
            return HotkeyCheatSheetController.Group(
                id: "custom:\(name)", title: name, icon: "command", subGroups: [sub])
        }
    }

    func reload(config: Configuration) {
        bindHotkey(using: config)
    }

    func uninstall() {}
}

// MARK: - 浮层控制器

/// 浮层面板。borderless + nonactivating 默认 `canBecomeKey` 为 false，
/// 不重写就无法成为 key 窗口——这会导致 ESC 局部键盘监听与「失焦收起」全部失效
/// （正是此前两个问题的根因）。故像 ScenePickerPanel 那样显式重写。
final class HotkeyCheatSheetPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

final class HotkeyCheatSheetController {
    static let shared = HotkeyCheatSheetController()

    /// 一行快捷键。`id` 用于 SwiftUI 列表的稳定身份：内置条目用 action key，
    /// 自定义条目用 UUID 字符串——自定义条目的 label 允许重名，不能拿它当 id。
    struct Entry {
        let id: String
        let label: String
        let combo: HotkeySpec
    }
    /// 一个小功能（feature）及其快捷键。多数小功能只有 1 条，
    /// 界面上会平铺成一行、不单独显示小标题；多条时才作为小节展开。
    struct SubGroup {
        let id: String
        let title: String
        let icon: String
        let entries: [Entry]
    }
    /// 一个大分类（沿用设置页标签页）。`id` 为 `"tab:<tabId>"`，自定义分组为 `"custom:<分组名>"`。
    struct Group {
        let id: String
        let title: String
        let icon: String
        let subGroups: [SubGroup]
    }

    private(set) var panel: NSPanel?
    private var hosting: NSHostingController<HotkeyCheatSheetView>?
    private var monitors: [Any] = []
    private var resignObserver: NSObjectProtocol?
    /// 打开浮层前处于前台的 App，关闭时把焦点还给它（避免抢焦点）。
    private var previousApp: NSRunningApplication?
    var groups: [Group] = []

    private init() {}

    func toggle() {
        if let panel, panel.isVisible { close(); return }
        show()
    }

    func show(groups: [Group]) {
        self.groups = groups
        toggle()
    }

    private func show() {
        let view = HotkeyCheatSheetView(controller: self)
        let hosting = NSHostingController(rootView: view)
        let size = NSSize(width: 580, height: 620)
        hosting.view.frame = NSRect(origin: .zero, size: size)

        // 与 ScenePickerPanel 一致的浮层配方：borderless + nonactivating，
        // 点一下不会把 macall 整个激活到最前、抢走当前窗口焦点；失焦自动收起。
        let panel = HotkeyCheatSheetPanel(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered, defer: false)
        panel.contentView = hosting.view
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.level = .floating
        panel.animationBehavior = .none
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]

        // 记下当前前台 App，关闭时还回焦点；随后激活 macall 让浮层拿到 key 窗口
        // （borderless 面板只有成为 key 后，ESC 监听与失焦收起才会生效）。
        previousApp = NSWorkspace.shared.frontmostApplication
        NSApp.activate(ignoringOtherApps: true)
        self.panel = panel
        self.hosting = hosting
        // 浮层尺寸是写死的 580×620，而且 SwiftUI 视图直接挂在 contentView 上
        // （不走 contentViewController，不存在 SwiftUI 回写窗口尺寸那条路），
        // 所以上屏前位置就能算准，一次摆正、不需要显示后再校正。
        // 尺寸写死 580×620 且 SwiftUI 直接挂 contentView（不走 contentViewController，
        // 没有 SwiftUI 回写窗口尺寸那条路），上屏前位置就能算准，一次摆正即可。
        WindowPlacement.center(panel)
        panel.makeKeyAndOrderFront(nil)
        installDismissHooks(panel)
        Log.info("[hotkeycheatsheet] 快捷键速查已弹出（\(groups.count) 个模块）")
    }

    func close() {
        if let observer = resignObserver {
            NotificationCenter.default.removeObserver(observer)
            resignObserver = nil
        }
        monitors.forEach { NSEvent.removeMonitor($0) }
        monitors.removeAll()
        panel?.orderOut(nil)
        panel = nil
        hosting = nil
        if let prev = previousApp {
            prev.activate()
            previousApp = nil
        }
    }

    private func installDismissHooks(_ panel: NSPanel) {
        resignObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didResignKeyNotification, object: panel, queue: .main)
        { [weak self] _ in MainActor.assumeIsolated { self?.close() } }

        let local = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, let panel = self.panel, panel.isKeyWindow else { return event }
            if event.keyCode == 53 { // esc
                MainActor.assumeIsolated { self.close() }
                return nil
            }
            return event
        }
        if let local { monitors.append(local) }
    }
}

// MARK: - 浮层视图

struct HotkeyCheatSheetView: View {
    var controller: HotkeyCheatSheetController

    private var groups: [HotkeyCheatSheetController.Group] { controller.groups }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 14) {
                    if groups.isEmpty {
                        Text(IadenteL10n.t("没有可显示的快捷键。", "No hotkeys to show."))
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .center)
                            .padding(.top, 20)
                    } else {
                        ForEach(groups, id: \.id) { group in
                            groupSection(group)
                        }
                    }
                }
                .padding(14)
            }
            Divider()
            footer
        }
        .frame(width: 580, height: 620)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(.ultraThickMaterial))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .stroke(Color.primary.opacity(0.08), lineWidth: 1))
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    private var header: some View {
        HStack(spacing: 8) {
            Image(systemName: "keyboard")
            Text(IadenteL10n.t("快捷键速查", "Hotkey Cheat Sheet"))
                .font(.system(size: 14, weight: .bold))
            Spacer(minLength: 0)
            Text(IadenteL10n.t("esc 关闭", "esc to close"))
                .font(.system(size: 10.5))
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    private func groupSection(_ group: HotkeyCheatSheetController.Group) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: group.icon)
                    .frame(width: 16)
                    .foregroundStyle(.secondary)
                Text(group.title)
                    .font(.system(size: 12.5, weight: .semibold))
            }
            .padding(.bottom, 2)

            ForEach(group.subGroups, id: \.id) { sub in
                // 小功能只有一条快捷键时平铺成一行，不单独占一行小标题——
                // 多数小功能都只有一条，铺开比再套一层更清爽。
                if sub.entries.count == 1, let only = sub.entries.first {
                    entryRow(only)
                } else {
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 5) {
                            Image(systemName: sub.icon)
                                .font(.system(size: 9))
                                .foregroundStyle(.secondary)
                            Text(sub.title)
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(.secondary)
                        }
                        .padding(.leading, 16)
                        .padding(.top, 2)
                        ForEach(sub.entries, id: \.id) { entry in
                            entryRow(entry, indent: 16)
                        }
                    }
                }
            }
        }
    }

    private func entryRow(_ entry: HotkeyCheatSheetController.Entry, indent: CGFloat = 0) -> some View {
        HStack(spacing: 10) {
            Text(entry.label)
                .font(.system(size: 12))
                .lineLimit(1)
            Spacer(minLength: 8)
            comboChip(entry.combo)
        }
        .padding(.leading, indent)
    }

    private func comboChip(_ combo: HotkeySpec) -> some View {
        HStack(spacing: 3) {
            Text(modifierSymbols(combo.flags))
                .font(.system(size: 11, weight: .bold, design: .monospaced))
            Text(KeyNames.display(for: combo.keyCode))
                .font(.system(size: 11, weight: .bold, design: .monospaced))
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 2)
        .background(RoundedRectangle(cornerRadius: 5).fill(Color.primary.opacity(0.08)))
    }

    private var footer: some View {
        HStack(spacing: 8) {
            Text(IadenteL10n.t(
                "点「管理显示项」可隐藏不想看的、或添加其他软件的快捷键；启动键在上方改。",
                "Use \"Manage Items\" to hide entries or add other apps' shortcuts; change the trigger above."))
                .font(.system(size: 10))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
    }
}
