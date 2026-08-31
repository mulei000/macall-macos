import AppKit
import SwiftUI

/// 把窗口放到**鼠标所在的那块屏幕**正中。
///
/// `NSWindow.center()` 和 `NSScreen.main` 在多显示器下常落到内建主屏——
/// 用户在副屏操作时窗口会弹到另一块屏幕上，表现就是「没居中」。
/// 以鼠标位置选屏最符合直觉；结果再 clamp 进 visibleFrame，小屏不会溢出屏幕外。
enum WindowPlacement {
    /// 算出「尺寸为 size 的窗口」摆在鼠标所在屏幕正中时该占的 frame（含标题栏）。
    ///
    /// 这一步只依赖调用方给的尺寸，不读窗口当前状态——所以可以在窗口**上屏之前**就算准，
    /// 一次 setFrame 到位，不需要显示之后再挪（挪动是看得见的，会闪）。
    /// 尺寸超过屏幕可用区域时先缩进可用区域，再居中，避免溢出屏幕外。
    static func centeredFrame(size: NSSize) -> NSRect {
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first(where: { $0.frame.contains(mouse) })
            ?? NSScreen.main
            ?? NSScreen.screens.first
        guard let screen else { return NSRect(origin: .zero, size: size) }
        let visible = screen.visibleFrame
        let w = min(size.width, visible.width)
        let h = min(size.height, visible.height)
        return NSRect(x: visible.midX - w / 2, y: visible.midY - h / 2, width: w, height: h)
    }

    /// 按窗口**当前**尺寸居中。仅适用于尺寸已经确定的窗口（如尺寸写死的浮层）。
    static func center(_ window: NSWindow) {
        window.setFrame(centeredFrame(size: window.frame.size), display: false)
    }
}

// MARK: - 快捷键速查「管理显示项」

/// 速查浮层默认把**所有**已启用模块的快捷键全列出来，条目多了会显得杂。
/// 这个窗口负责两件事：
///   1. 显隐：模块级一键关掉整块（如窗口吸附 16 条），或单条级只藏某一条；
///   2. 自定义：记录**其他软件**的快捷键（Figma / VS Code / 系统…），只展示、不绑定。
///
/// 用独立 NSWindow 而不是设置页里的 `.sheet`：录制组合键时还要再弹一层，
/// 嵌套 sheet 在 macOS 上行为不稳，独立窗口的 sheet 只有一层。
final class CheatSheetManagerController {
    static let shared = CheatSheetManagerController()

    private var window: NSWindow?
    private init() {}

    func show(model: SettingsModel) {
        if let window {
            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        let root = CheatSheetManagerView(model: model) { [weak self] in self?.close() }
        let hosting = NSHostingController(rootView: root)
        // 关键的一行：切断「SwiftUI → 窗口」的尺寸反推。
        //
        // NSHostingController 默认会把 SwiftUI 布局算出的尺寸写回 preferredContentSize，
        // 窗口跟着被 resize。而这个尺寸要等首帧布局完成才有——窗口于是先按暂定尺寸上屏、
        // 随后被改大改小，中心点跟着变，才逼得出「显示完再校正一次」这种补丁。
        // 置空之后窗口尺寸完全由我们说了算，上屏前就是最终值，一次摆正即可。
        hosting.sizingOptions = []

        let contentRect = NSRect(x: 0, y: 0, width: 620, height: 720)
        let window = NSWindow(
            contentRect: contentRect,
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered, defer: false)
        window.title = IadenteL10n.t("管理显示项", "Manage Items")
        window.contentViewController = hosting
        window.isReleasedWhenClosed = false
        // sizingOptions 置空后，SwiftUI 的 minWidth/minHeight 也不再传给窗口，
        // 这里手动补上最小尺寸，否则用户能把窗口拖到内容被裁切。
        window.contentMinSize = NSSize(width: 580, height: 460)
        // 尺寸此刻已是最终值，直接摆到鼠标所在屏幕正中：第一帧就在中间，没有位移可看。
        window.setFrame(
            WindowPlacement.centeredFrame(size: window.frameRect(forContentRect: contentRect).size),
            display: false)
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        self.window = window
    }

    func close() {
        window?.orderOut(nil)
        window = nil
    }
}

// MARK: - 视图

struct CheatSheetManagerView: View {
    @ObservedObject var model: SettingsModel
    var onClose: () -> Void

    @State private var editorTarget: EditorTarget? = nil

    private var colors: [Color] { IadenteTheme.generalColors }

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    builtinSection
                    customSection
                }
                .padding(16)
            }
            Divider()
            footer
        }
        .frame(minWidth: 580, minHeight: 460)
        .sheet(item: $editorTarget) { target in
            CheatSheetEntryEditor(
                existing: model.config.cheatSheetCustomEntries,
                editing: target.entry,
                presetGroup: target.presetGroup,
                onSave: { group, label, spec in
                    if let original = target.entry {
                        updateEntry(original, group: group, label: label, spec: spec)
                    } else {
                        model.config.cheatSheetCustomEntries.append(
                            CheatSheetEntry(group: group, label: label, spec: spec))
                        model.save()
                    }
                    editorTarget = nil
                },
                onCancel: { editorTarget = nil })
        }
    }

    // MARK: - 内置快捷键（显隐）

    private var builtinSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            sectionHeader(
                IadenteL10n.t("macall 快捷键", "macall Shortcuts"),
                subtitle: IadenteL10n.t(
                    "关掉的条目不会出现在速查浮层里，但快捷键本身照常生效。",
                    "Hidden entries stay out of the cheat sheet, but the hotkeys still work."),
                icon: "keyboard")

            if categories.isEmpty {
                emptyHint(IadenteL10n.t("当前没有已启用的快捷键。", "No enabled hotkeys right now."))
            } else {
                // 先取值再枚举：categories 是计算属性，放进闭包里会被反复重算。
                let list = categories
                ForEach(Array(list.enumerated()), id: \.element.id) { idx, category in
                    categoryBlock(category, isFirst: idx == 0, isLast: idx == list.count - 1)
                }
            }
        }
    }

    /// 大分类（沿用设置页标签页）：▲▼ 排序 + 整类显隐，下面挂若干小功能。
    private func categoryBlock(_ category: SheetCategory, isFirst: Bool, isLast: Bool) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                CompactReorderControl(
                    isFirst: isFirst,
                    isLast: isLast,
                    onUp: { moveCategory(category.id, by: -1) },
                    onDown: { moveCategory(category.id, by: 1) })
                Image(systemName: category.tab.icon)
                    .frame(width: 16)
                    .foregroundStyle(.secondary)
                Text(category.tab.title)
                    .font(.system(size: 13, weight: .semibold))
                Spacer(minLength: 8)
                Text(IadenteL10n.t("\(category.modules.count) 个功能",
                                   "\(category.modules.count) features"))
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                Toggle("", isOn: visibilityBinding(HotkeyCheatSheetFeature.tabKey(category.tab)))
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .tint(colors.first ?? IadenteTheme.ocean)
            }

            if !isHidden(HotkeyCheatSheetFeature.tabKey(category.tab)) {
                VStack(alignment: .leading, spacing: 5) {
                    ForEach(Array(category.modules.enumerated()), id: \.element.id) { idx, module in
                        moduleRow(module, in: category,
                                  isFirst: idx == 0, isLast: idx == category.modules.count - 1)
                    }
                }
                .padding(.leading, 22)
            }
            IadenteRowDivider()
        }
    }

    /// 小功能行。只有 1 条快捷键时直接把这条显示出来（多数小功能都如此），
    /// 多条时才作为小节展开——与速查浮层的显示形态保持一致。
    private func moduleRow(_ module: SheetModule, in category: SheetCategory,
                           isFirst: Bool, isLast: Bool) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                CompactReorderControl(
                    isFirst: isFirst,
                    isLast: isLast,
                    onUp: { moveModule(module.id, in: category, by: -1) },
                    onDown: { moveModule(module.id, in: category, by: 1) })
                if module.items.count == 1, let only = module.items.first {
                    Text(module.title)
                        .font(.system(size: 12.5, weight: .medium))
                        .lineLimit(1)
                    Spacer(minLength: 8)
                    comboChip(only.spec)
                } else {
                    Image(systemName: module.icon)
                        .frame(width: 14)
                        .foregroundStyle(.secondary)
                    Text(module.title)
                        .font(.system(size: 12.5, weight: .medium))
                    Spacer(minLength: 8)
                    Text(IadenteL10n.t("\(module.items.count) 条",
                                       "\(module.items.count) items"))
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                }
                Toggle("", isOn: visibilityBinding(HotkeyCheatSheetFeature.moduleKey(module.id)))
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .tint(colors.first ?? IadenteTheme.ocean)
            }

            if module.items.count > 1, !isHidden(HotkeyCheatSheetFeature.moduleKey(module.id)) {
                ForEach(Array(module.items.enumerated()), id: \.element.id) { idx, item in
                    HStack(spacing: 8) {
                        CompactReorderControl(
                            isFirst: idx == 0,
                            isLast: idx == module.items.count - 1,
                            onUp: { moveEntry(item.id, in: module, by: -1) },
                            onDown: { moveEntry(item.id, in: module, by: 1) })
                        Text(item.label)
                            .font(.system(size: 12))
                            .lineLimit(1)
                        Spacer(minLength: 8)
                        comboChip(item.spec)
                        Toggle("", isOn: visibilityBinding(item.id))
                            .labelsHidden()
                            .toggleStyle(.switch)
                            .controlSize(.small)
                            .tint(colors.first ?? IadenteTheme.ocean)
                    }
                    .padding(.leading, 28)
                }
            }
        }
    }

    // MARK: - 自定义条目

    private var customSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                sectionHeader(
                    IadenteL10n.t("其他软件", "Other Apps"),
                    subtitle: IadenteL10n.t(
                        "按软件分组记录快捷键，一个软件可记多条；一起显示在速查里（只记录展示，不会让 macall 去绑定）。",
                        "Group shortcuts by app — one app can hold several. Shown alongside in the cheat sheet (display only)."),
                    icon: "square.grid.2x2")
                Spacer(minLength: 0)
                Button(IadenteL10n.t("添加", "Add")) {
                    editorTarget = EditorTarget(entry: nil, presetGroup: "")
                }
                .controlSize(.small)
                .buttonStyle(IadenteActionButtonStyle(colors: colors))
            }

            if model.config.cheatSheetCustomEntries.isEmpty {
                emptyHint(IadenteL10n.t(
                    "还没有自定义条目。点「添加」记一条，比如 Figma 的某个快捷键。",
                    "Nothing yet. Hit Add to record one — a Figma shortcut, for example."))
            } else {
                // 先取值再枚举：customGroups 是计算属性，放进闭包里会被反复重算。
                let groups = customGroups
                ForEach(groups) { grp in
                    customGroupBlock(grp)
                    IadenteRowDivider()
                }
            }
        }
    }

    /// 把自定义条目按 `group` 聚合成分组区块：一个软件一条标题，组内可有多条。
    /// 空分组名回落到本地化「自定义」，与浮层 `customGroups` 的聚合口径一致。
    private var customGroups: [CustomGroup] {
        let fallback = IadenteL10n.t("自定义", "Custom")
        var buckets: [String: [CheatSheetEntry]] = [:]
        var order: [String] = []
        for item in model.config.cheatSheetCustomEntries {
            let trimmed = item.group.trimmingCharacters(in: .whitespacesAndNewlines)
            let key = trimmed.isEmpty ? fallback : trimmed
            if buckets[key] == nil { order.append(key) }
            buckets[key, default: []].append(item)
        }
        return order.map { key in
            let raw = (key == fallback) ? "" : key
            return CustomGroup(id: key, rawGroup: raw, displayName: key,
                               entries: buckets[key] ?? [])
        }
    }

    private func customGroupBlock(_ grp: CustomGroup) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: "command")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                Text(grp.displayName)
                    .font(.system(size: 13, weight: .semibold))
                Text(IadenteL10n.t("\(grp.entries.count) 条", "\(grp.entries.count) keys"))
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                Spacer(minLength: 8)
                Button {
                    editorTarget = EditorTarget(entry: nil, presetGroup: grp.rawGroup)
                } label: {
                    Image(systemName: "plus")
                }
                .controlSize(.small)
                .help(IadenteL10n.t("在本组再加一条", "Add one to this group"))
            }
            ForEach(grp.entries) { entry in
                HStack(spacing: 10) {
                    Text(entry.label)
                        .font(.system(size: 12.5, weight: .medium))
                        .lineLimit(1)
                    Spacer(minLength: 8)
                    comboChip(entry.spec)
                    Button(IadenteL10n.t("编辑", "Edit")) {
                        editorTarget = EditorTarget(entry: entry)
                    }
                    .controlSize(.small)
                    Button(IadenteL10n.t("删除", "Delete")) { deleteEntry(entry) }
                        .controlSize(.small)
                }
                IadenteRowDivider()
            }
        }
    }

    // MARK: - 底部

    private var footer: some View {
        HStack {
            Text(IadenteL10n.t(
                "改动即时生效，下次唤出速查即为最新。",
                "Changes apply immediately — the next cheat sheet reflects them."))
                .font(.system(size: 10.5))
                .foregroundStyle(.secondary)
            Spacer(minLength: 8)
            Button(IadenteL10n.t("完成", "Done")) { onClose() }
                .controlSize(.small)
                .buttonStyle(IadenteActionButtonStyle(colors: colors))
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    private func sectionHeader(_ title: String, subtitle: String, icon: String) -> some View {
        IadenteSectionHeader(title, subtitle: subtitle, icon: icon, colors: colors, trailingSpacer: false)
    }

    private func emptyHint(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 11.5))
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, 6)
    }

    // MARK: - 数据

    /// 与速查浮层同一口径：已启用 + 有 hotkeyPrefixes + 快捷键本身没被禁用。
    /// 三级（大分类 / 小功能 / 条目）都走 `HotkeyCheatSheetFeature.applyOrder`——
    /// 和浮层用同一个函数，保证「这里看到的顺序」就是「⌃⌥H 弹出来的顺序」。
    private var categories: [SheetCategory] {
        var buckets: [MacallSettingsTab: [SheetModule]] = [:]
        var order: [MacallSettingsTab] = []
        // 小功能先按用户顺序遍历，这样同一大分类内的先后也跟着用户排的走。
        let features = HotkeyCheatSheetFeature.applyOrder(
            Array(model.registry.all), order: model.config.cheatSheetModuleOrder) { $0.id }
        for feature in features {
            guard model.registry.isEnabled(feature.id) else { continue }
            let meta = FeatureCatalog.meta(feature.id)
            guard !meta.hotkeyPrefixes.isEmpty else { continue }
            var items: [SheetItem] = []
            for prefix in meta.hotkeyPrefixes {
                for (key, spec) in model.config.hotkeys where key.hasPrefix(prefix) {
                    guard model.config.isHotkeyEnabled(key) else { continue }
                    let raw = Configuration.label(for: key)
                    // 与浮层一致：未登记的键用功能中文标题兜底，别露出 "clipboard.show"。
                    items.append(SheetItem(id: key, label: raw == key ? feature.title : raw, spec: spec))
                }
            }
            guard !items.isEmpty else { continue }
            let tab = HotkeyCheatSheetFeature.tabByFeatureId[feature.id] ?? .general
            if buckets[tab] == nil { order.append(tab) }
            buckets[tab, default: []].append(SheetModule(
                id: feature.id, title: feature.title, icon: meta.icon,
                items: HotkeyCheatSheetFeature.applyOrder(
                    items, order: model.config.cheatSheetEntryOrder) { $0.id }))
        }
        let tabs = HotkeyCheatSheetFeature.applyOrder(
            order, order: model.config.cheatSheetCategoryOrder) { HotkeyCheatSheetFeature.tabId($0) }
        return tabs.compactMap { tab in
            guard let mods = buckets[tab], !mods.isEmpty else { return nil }
            return SheetCategory(id: HotkeyCheatSheetFeature.tabId(tab), tab: tab, modules: mods)
        }
    }

    // MARK: - 排序

    /// 当前实际生效的大分类顺序（用户没动过的排在后面）。
    private var resolvedCategoryOrder: [String] {
        HotkeyCheatSheetFeature.applyOrder(
            categories.map { $0.id }, order: model.config.cheatSheetCategoryOrder) { $0 }
    }

    /// 当前实际生效的小功能顺序（跨大分类铺平，保住相对次序）。
    private var resolvedModuleOrder: [String] {
        HotkeyCheatSheetFeature.applyOrder(
            categories.flatMap { $0.modules.map { $0.id } },
            order: model.config.cheatSheetModuleOrder) { $0 }
    }

    /// 当前实际生效的条目顺序（跨小功能铺平，保住相对次序）。
    private var resolvedEntryOrder: [String] {
        let all = categories.flatMap { $0.modules.flatMap { $0.items.map { $0.id } } }
        return HotkeyCheatSheetFeature.applyOrder(
            all, order: model.config.cheatSheetEntryOrder) { $0 }
    }

    private func moveCategory(_ id: String, by delta: Int) {
        var order = resolvedCategoryOrder
        guard let i = order.firstIndex(of: id) else { return }
        let j = i + delta
        guard order.indices.contains(j) else { return }
        order.swapAt(i, j)
        model.config.cheatSheetCategoryOrder = order
        model.save()
    }

    /// 小功能只在**同一大分类内**上下移动：在全局顺序表里交换它与同组邻居的位置。
    /// 跨大分类移动是无效的（分桶后各排各的），所以限定在同组内交换。
    private func moveModule(_ id: String, in category: SheetCategory, by delta: Int) {
        var order = resolvedModuleOrder
        let siblings = category.modules.map { $0.id }
        guard let localIdx = siblings.firstIndex(of: id) else { return }
        let target = localIdx + delta
        guard siblings.indices.contains(target) else { return }
        let other = siblings[target]
        guard let i = order.firstIndex(of: id), let j = order.firstIndex(of: other) else { return }
        order.swapAt(i, j)
        model.config.cheatSheetModuleOrder = order
        model.save()
    }

    /// 条目只在**同一小功能内**上下移动，道理同上。
    private func moveEntry(_ key: String, in module: SheetModule, by delta: Int) {
        var order = resolvedEntryOrder
        let siblings = module.items.map { $0.id }
        guard let localIdx = siblings.firstIndex(of: key) else { return }
        let target = localIdx + delta
        guard siblings.indices.contains(target) else { return }
        let other = siblings[target]
        guard let i = order.firstIndex(of: key), let j = order.firstIndex(of: other) else { return }
        order.swapAt(i, j)
        model.config.cheatSheetEntryOrder = order
        model.save()
    }

    private func isHidden(_ key: String) -> Bool {
        model.config.cheatSheetHiddenKeys.contains(key)
    }

    /// `false`（隐藏）时才写入集合，让隐藏集合只装「用户主动关掉的」，配置保持干净。
    private func visibilityBinding(_ key: String) -> Binding<Bool> {
        Binding(get: { !isHidden(key) }, set: { on in setHidden(key, !on) })
    }

    private func setHidden(_ key: String, _ hidden: Bool) {
        if hidden {
            model.config.cheatSheetHiddenKeys.insert(key)
        } else {
            model.config.cheatSheetHiddenKeys.remove(key)
        }
        model.save()
    }

    private func updateEntry(_ original: CheatSheetEntry, group: String, label: String, spec: HotkeySpec) {
        guard let idx = model.config.cheatSheetCustomEntries.firstIndex(where: { $0.id == original.id })
        else { return }
        model.config.cheatSheetCustomEntries[idx].group = group
        model.config.cheatSheetCustomEntries[idx].label = label
        model.config.cheatSheetCustomEntries[idx].spec = spec
        model.save()
    }

    private func deleteEntry(_ entry: CheatSheetEntry) {
        model.config.cheatSheetCustomEntries.removeAll { $0.id == entry.id }
        model.save()
    }

    // MARK: - 小组件

    private func comboChip(_ spec: HotkeySpec) -> some View {
        HStack(spacing: 3) {
            Text(modifierSymbols(spec.flags))
            Text(KeyNames.display(for: spec.keyCode))
        }
        .font(.system(size: 11, weight: .bold, design: .monospaced))
        .padding(.horizontal, 6)
        .padding(.vertical, 2)
        .background(RoundedRectangle(cornerRadius: 5).fill(Color.primary.opacity(0.08)))
    }

    private struct SheetCategory: Identifiable {
        /// 大分类标识（`MacallSettingsTab` 的 case 名），用于排序与显隐。
        let id: String
        let tab: MacallSettingsTab
        var modules: [SheetModule]
    }

    private struct SheetModule: Identifiable {
        let id: String
        let title: String
        let icon: String
        var items: [SheetItem]
    }

    private struct SheetItem: Identifiable {
        let id: String
        let label: String
        let spec: HotkeySpec
    }

    /// 自定义条目按 `group` 聚合后的一个分组（一个软件一组）。
    private struct CustomGroup: Identifiable {
        /// 显示名（空分组名回落到本地化「自定义」）。同时用作 ForEach 的 id，
        /// 因为聚合后每个显示名唯一。
        let id: String
        /// 实际存进 config 的 group 值（空分组名为 ""），从本组「+加一条」时用它预填。
        let rawGroup: String
        let displayName: String
        var entries: [CheatSheetEntry]
    }

    private struct EditorTarget: Identifiable {
        let entry: CheatSheetEntry?
        /// 从某分组点「+ 加一条」时带上该分组名，省去手动重输软件名。
        let presetGroup: String
        init(entry: CheatSheetEntry? = nil, presetGroup: String = "") {
            self.entry = entry
            self.presetGroup = presetGroup
        }
        var id: String { entry?.id.uuidString ?? "new:\(presetGroup)" }
    }
}

/// 速查功能卡片里的「管理显示项」入口。通用页与工具箱页共用这一个组件，
/// 避免两处各写一份按钮、日后文案改动对不上。
struct CheatSheetManageButton: View {
    @ObservedObject var model: SettingsModel

    var body: some View {
        HStack(spacing: 8) {
            Button(IadenteL10n.t("管理显示项…", "Manage Items…")) {
                CheatSheetManagerController.shared.show(model: model)
            }
            .controlSize(.small)
            .buttonStyle(IadenteActionButtonStyle(colors: IadenteTheme.generalColors))
            Spacer(minLength: 0)
        }
        .padding(.top, 2)
    }
}

// MARK: - 自定义条目编辑表单

/// 组合键捕获是**内联**的（就地接管键盘），不再叠一层 sheet——
/// 本表单自己就是 sheet，macOS 上嵌套 sheet 行为不稳。
private struct CheatSheetEntryEditor: View {
    let existing: [CheatSheetEntry]
    let editing: CheatSheetEntry?
    /// 新建条目时的预设分组名（从某分组点「+ 加一条」带下来）；编辑时忽略。
    let presetGroup: String
    let onSave: (String, String, HotkeySpec) -> Void
    let onCancel: () -> Void

    @State private var group: String = ""
    @State private var label: String = ""
    @State private var spec: HotkeySpec? = nil
    @State private var capturing = false
    /// 录制期间用全局 head-insert tap 吞掉键盘事件（见 `HotkeyCaptureEngine`），
    /// 避免其它 App 的全局快捷键抢先触发。liveFlags / message 由它持有。
    @StateObject private var engine = HotkeyCaptureEngine()

    /// 预填：编辑时取原条目；新建时取预设分组名（没有就空）。
    init(existing: [CheatSheetEntry], editing: CheatSheetEntry?, presetGroup: String = "",
         onSave: @escaping (String, String, HotkeySpec) -> Void, onCancel: @escaping () -> Void) {
        self.existing = existing
        self.editing = editing
        self.presetGroup = presetGroup
        self.onSave = onSave
        self.onCancel = onCancel
        _group = State(initialValue: editing?.group ?? presetGroup)
        _label = State(initialValue: editing?.label ?? "")
        _spec = State(initialValue: editing?.spec)
    }

    private var colors: [Color] { IadenteTheme.generalColors }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(editing == nil
                 ? IadenteL10n.t("添加快捷键", "Add Shortcut")
                 : IadenteL10n.t("编辑快捷键", "Edit Shortcut"))
                .font(.system(size: 14, weight: .bold))

            field(IadenteL10n.t("分组名", "Group"), text: $group,
                  placeholder: IadenteL10n.t("Figma、VS Code、系统…", "Figma, VS Code, System…"))
            field(IadenteL10n.t("说明", "Label"), text: $label,
                  placeholder: IadenteL10n.t("这条快捷键做什么", "What this shortcut does"))

            VStack(alignment: .leading, spacing: 6) {
                Text(IadenteL10n.t("组合键", "Shortcut"))
                    .font(.system(size: 12, weight: .medium))
                HStack(spacing: 10) {
                    if let spec {
                        HStack(spacing: 3) {
                            Text(modifierSymbols(spec.flags))
                            Text(KeyNames.display(for: spec.keyCode))
                        }
                        .font(.system(size: 12, weight: .bold, design: .monospaced))
                    } else if capturing {
                        Text(modifierSymbols(engine.liveFlags) + (engine.liveFlags == 0 ? "…" : " + ?"))
                            .font(.system(size: 12, weight: .bold, design: .monospaced))
                            .foregroundStyle(.secondary)
                    } else {
                        Text(IadenteL10n.t("未设置", "Not set"))
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 8)
                    Button(capturing ? IadenteL10n.t("取消", "Cancel") : IadenteL10n.t("录制", "Record")) {
                        capturing ? stopCapture() : startCapture()
                    }
                    .controlSize(.small)
                    .buttonStyle(IadenteActionButtonStyle(colors: colors))
                }
                if !engine.message.isEmpty {
                    Text(engine.message)
                        .font(.system(size: 10.5))
                        .foregroundStyle(engine.isError ? IadenteTheme.amber : .secondary)
                }
            }

            HStack {
                Spacer(minLength: 8)
                Button(IadenteL10n.t("取消", "Cancel")) { onCancel() }
                    .controlSize(.small)
                Button(IadenteL10n.t("存储", "Save")) {
                    guard let spec else { return }
                    onSave(group, label, spec)
                }
                .controlSize(.small)
                .buttonStyle(IadenteActionButtonStyle(colors: colors))
                .disabled(spec == nil || label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(18)
        .frame(width: 380)
        .onDisappear(perform: stopCapture)
    }

    private func field(_ title: String, text: Binding<String>, placeholder: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.system(size: 12, weight: .medium))
            TextField(placeholder, text: text)
                .textFieldStyle(.roundedBorder)
        }
    }

    // MARK: - 组合键捕获

    private func startCapture() {
        spec = nil
        capturing = true
        engine.onCommit = { captured in
            self.spec = captured
        }
        engine.onStop = {
            self.capturing = false
        }
        engine.shouldReject = { s in
            if let clash = self.existing.first(where: { $0.id != self.editing?.id && $0.spec == s }) {
                return IadenteL10n.t(
                    "已记录过「\(clash.label)」，换一个组合吧",
                    "Already recorded for \(clash.label); pick another combo")
            }
            return nil
        }
        engine.start()
    }

    private func stopCapture() {
        engine.stop()
        capturing = false
    }
}

/// 排序控件的**横向紧凑版**：沿用项目统一的 `ReorderButtonStyle`，但把 ▲▼ 并排放。
/// 原版 `ReorderControl` 是上下两颗、约 48pt 高——速查条目动辄十几条（窗口吸附 16 条），
/// 逐行用会把列表撑得极长。横排后行高维持在一行以内。
private struct CompactReorderControl: View {
    let isFirst: Bool
    let isLast: Bool
    let onUp: () -> Void
    let onDown: () -> Void

    var body: some View {
        HStack(spacing: 2) {
            Button(action: onUp) { Image(systemName: "chevron.up") }
                .disabled(isFirst)
                .buttonStyle(ReorderButtonStyle())
            Button(action: onDown) { Image(systemName: "chevron.down") }
                .disabled(isLast)
                .buttonStyle(ReorderButtonStyle())
        }
        .frame(width: 62)
    }
}
