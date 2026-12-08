import AppKit
import Combine
import Foundation

// MARK: - 文件中转站（虚拟链接）
//
// 需求：把文件拖到状态栏 macall 图标 → 只登记文件位置（不复制、不移动）；
// 鼠标悬停图标 → 有暂存才弹出清单浮层，没有则完全无显示；点击图标 → 照常弹原菜单；
// 从浮层把条目拖到目标文件夹 → 此刻才真正移动文件，并从清单移除。
//
// 设计要点：
//   1. 暂存项存 URL 的 bookmark（不是纯路径字符串），原文件被改名/挪动后仍可定位；
//      解析失败（真被删除）的项保留在清单里、标灰、可手动删。
//   2. 清单持久化到 ~/.config/macall/file_staging.json，读写各一次、变更即原子落盘。
//   3. 复用现有状态栏图标：只往 button 上挂一层透明 overlay 接收拖放与 tracking，
//      overlay 不拦 mouseDown → 点击自然穿透到 button 原有的 togglePopover。
//   4. 浮层全部用 AppKit（不引入 SwiftUI 宏），避免触发 swift-plugin-server 故障。

// MARK: - 数据模型

struct FileStagingEntry: Codable, Identifiable {
    let id: UUID
    let bookmark: Data
    let name: String
    let addedAt: Date
}

// MARK: - 持久化存储

@MainActor
final class FileStagingStore {
    static let shared = FileStagingStore()

    private(set) var entries: [FileStagingEntry] = []

    private let storageURL: URL = {
        let dir = (NSHomeDirectory() as NSString).appendingPathComponent(".config/macall")
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        return URL(fileURLWithPath: (dir as NSString).appendingPathComponent("file_staging.json"))
    }()

    private let changeSubject = PassthroughSubject<Void, Never>()
    var changes: AnyPublisher<Void, Never> { changeSubject.eraseToAnyPublisher() }

    private init() {
        load()
    }

    // MARK: 读 / 写

    private func load() {
        guard let data = try? Data(contentsOf: storageURL) else { return }
        do {
            entries = try JSONDecoder().decode([FileStagingEntry].self, from: data)
            Log.info("[filestaging] 载入 \(entries.count) 项暂存")
        } catch {
            Log.warning("[filestaging] 清单读取失败，按空处理: \(error.localizedDescription)")
        }
    }

    private func save() {
        do {
            let data = try JSONEncoder().encode(entries)
            try data.write(to: storageURL, options: .atomic)
        } catch {
            Log.error("[filestaging] 清单保存失败: \(error.localizedDescription)")
        }
    }

    // MARK: 解析

    /// 用 bookmark 解析出当前 URL。若 bookmark 已 stale（文件被改名/挪动），
    /// 就地刷新 bookmark 并落盘，避免下次再 stale。真被删除则返回 nil。
    func resolvedURL(for entry: FileStagingEntry) -> URL? {
        var stale = false
        guard let url = try? URL(
            resolvingBookmarkData: entry.bookmark,
            options: [],
            relativeTo: nil,
            bookmarkDataIsStale: &stale
        ) else { return nil }

        if stale,
           let fresh = try? url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil),
           let idx = entries.firstIndex(where: { $0.id == entry.id }) {
            entries[idx] = FileStagingEntry(id: entry.id, bookmark: fresh, name: entry.name, addedAt: entry.addedAt)
            save()
        }
        return url
    }

    // MARK: 增删改

    func add(_ urls: [URL]) {
        var added = 0
        for url in urls {
            let standard = url.standardizedFileURL
            guard FileManager.default.fileExists(atPath: standard.path) else {
                Log.warning("[filestaging] 忽略不存在的文件: \(standard.lastPathComponent)")
                continue
            }
            // 去重：按解析后的真实路径，避免同一文件的不同 URL 形式重复入列。
            let key = standard.path
            if entries.contains(where: { resolvedURL(for: $0)?.standardizedFileURL.path == key }) {
                continue
            }
            guard let data = try? standard.bookmarkData(
                options: [], includingResourceValuesForKeys: nil, relativeTo: nil
            ) else {
                Log.warning("[filestaging] bookmark 创建失败: \(standard.lastPathComponent)")
                continue
            }
            entries.append(FileStagingEntry(
                id: UUID(), bookmark: data, name: standard.lastPathComponent, addedAt: Date()
            ))
            added += 1
            Log.info("[filestaging] 暂存 \(standard.lastPathComponent)（原文件未动）")
        }
        if added > 0 {
            save()
            changeSubject.send()
        }
    }

    func remove(id: UUID) {
        guard let idx = entries.firstIndex(where: { $0.id == id }) else { return }
        let name = entries[idx].name
        entries.remove(at: idx)
        save()
        changeSubject.send()
        Log.info("[filestaging] 移出清单 \(name)")
    }

    func clear() {
        guard !entries.isEmpty else { return }
        let count = entries.count
        entries.removeAll()
        save()
        changeSubject.send()
        Log.info("[filestaging] 清空 \(count) 项暂存（未删除任何原文件）")
    }
}

// MARK: - 状态栏透明覆盖层

/// 挂在现有状态栏 button 上的透明 view：只负责接收拖放 + 悬停 tracking。
/// 不重写 mouseDown，事件自然穿透到 button 原有的 togglePopover。
@MainActor
final class FileStagingStatusOverlay: NSView {
    var onDrop: (([URL]) -> Void)?
    var onHoverEnter: (() -> Void)?
    var onHoverExit: (() -> Void)?
    var onClick: (() -> Void)?
    /// 状态栏宽度变化（设置改动读数显隐时）回调，用于让已显示的浮层重新定位。
    var onFrameChanged: (() -> Void)?
    /// 点击透传：直接执行 statusBar button 的 target/action。
    /// 不能转发给 NSControl.mouseDown——实测那样不会触发 action（见独立验证）。
    weak var clickTarget: NSStatusBarButton?

    private var tracking: NSTrackingArea?
    /// 拖放结束时鼠标可能一直停在图标上，不会再发 mouseEntered；
    /// 用它判断要不要在暂存成功后主动弹清单。
    private(set) var isHovering = false

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        registerForDraggedTypes([.fileURL])
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// 状态栏内容会随设置变化（显示哪些读数、读数位数），button 宽度随之改变。
    /// autoresizingMask 让 overlay 跟随新 frame，但 trackingArea 不会自动跟着重算——
    /// 必须显式重建，否则悬停热区停留在旧宽度，出现「悬停没反应」或「空白区误触发」。
    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        updateTrackingAreas()
        onFrameChanged?()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let old = tracking { removeTrackingArea(old) }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeAlways],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        tracking = area
    }

    override func mouseEntered(with event: NSEvent) {
        isHovering = true
        Log.info("[filestaging] 状态栏图标 mouseEntered")
        onHoverEnter?()
    }
    override func mouseExited(with event: NSEvent) {
        isHovering = false
        Log.info("[filestaging] 状态栏图标 mouseExited")
        onHoverExit?()
    }

    /// hitTest 会命中这层 overlay，不处理就会把点击吞掉、原弹菜单失效。
    /// 直接 perform button 的 target/action（已实测可靠）。
    /// 左右键都走同一 action：本项目 togglePopover 对左右键行为一致。
    private func forwardClick() {
        onClick?()
        guard let button = clickTarget, let target = button.target, let action = button.action else { return }
        _ = target.perform(action, with: button)
    }
    override func mouseDown(with event: NSEvent) { forwardClick() }
    override func rightMouseDown(with event: NSEvent) { forwardClick() }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        let readable = sender.draggingPasteboard.canReadObject(forClasses: [NSURL.self], options: nil)
        Log.info("[filestaging] draggingEntered, 含 fileURL=\(readable)")
        return readable ? .copy : []
    }

    /// 必须实现：只写 draggingEntered 时，系统默认 draggingUpdated 可能返回空 mask，
    /// 松手就不会调用 performDragOperation（实测踩过）。
    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation { .copy }

    override func prepareForDragOperation(_ sender: NSDraggingInfo) -> Bool {
        Log.info("[filestaging] prepareForDragOperation")
        return true
    }

    override func draggingExited(_ sender: NSDraggingInfo?) {
        Log.info("[filestaging] draggingExited（未落入）")
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        guard let urls = sender.draggingPasteboard.readObjects(
            forClasses: [NSURL.self], options: nil
        ) as? [URL], !urls.isEmpty else {
            Log.warning("[filestaging] performDragOperation 但读不到 fileURL")
            return false
        }
        Log.info("[filestaging] performDragOperation 收到 \(urls.count) 项")
        onDrop?(urls)
        return true
    }
}

// MARK: - 浮层里的可拖出行

/// 一行 = 一个暂存文件。自身是 NSDraggingSource，拖出时声明 .move 且忽略修饰键，
/// 交给 Finder 执行真移动；只有 Finder 回报 .move 才从清单移除。
@MainActor
final class StagingFileRow: NSView, NSDraggingSource {
    let entry: FileStagingEntry
    var onRemove: (() -> Void)?
    private let url: URL?

    private static let rowHeight: CGFloat = 38

    init(entry: FileStagingEntry, width: CGFloat) {
        self.entry = entry
        self.url = FileStagingStore.shared.resolvedURL(for: entry)
        super.init(frame: NSRect(x: 0, y: 0, width: width, height: Self.rowHeight))

        let icon = NSImageView(frame: NSRect(x: 10, y: 7, width: 24, height: 24))
        icon.image = url.map { NSWorkspace.shared.icon(forFile: $0.path) }
        icon.imageScaling = .scaleProportionallyUpOrDown
        addSubview(icon)

        let nameField = NSTextField(labelWithString: entry.name)
        nameField.frame = NSRect(x: 42, y: 17, width: width - 42 - 30, height: 16)
        nameField.font = .systemFont(ofSize: 12, weight: .medium)
        nameField.lineBreakMode = .byTruncatingMiddle
        nameField.textColor = url == nil ? .secondaryLabelColor : .labelColor
        addSubview(nameField)

        let detail: String
        if url == nil {
            detail = "原文件已不存在"
        } else {
            let formatter = DateFormatter()
            formatter.dateStyle = .short
            formatter.timeStyle = .short
            detail = "暂存于 \(formatter.string(from: entry.addedAt)) · 拖出即移动"
        }
        let detailField = NSTextField(labelWithString: detail)
        detailField.frame = NSRect(x: 42, y: 3, width: width - 42 - 30, height: 14)
        detailField.font = .systemFont(ofSize: 10)
        detailField.textColor = .secondaryLabelColor
        addSubview(detailField)

        let removeButton = NSButton(title: "×", target: self, action: #selector(removeTapped))
        removeButton.frame = NSRect(x: width - 28, y: 9, width: 20, height: 20)
        removeButton.bezelStyle = .inline
        removeButton.font = .systemFont(ofSize: 14)
        removeButton.contentTintColor = .secondaryLabelColor
        addSubview(removeButton)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    @objc private func removeTapped() { onRemove?() }

    override func mouseDown(with event: NSEvent) {
        // 删除按钮是 subview，点它会走自己的 action；其余区域才启动拖拽。
        guard let url else { return }
        let pasteboardItem = NSDraggingItem(pasteboardWriter: url as NSURL)
        pasteboardItem.setDraggingFrame(bounds, contents: nil)
        beginDraggingSession(with: [pasteboardItem], event: event, source: self)
    }

    // MARK: NSDraggingSource

    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        // 只声明 move：Finder 收到后应执行真移动而非复制。
        .move
    }

    func ignoreModifierKeys(for session: NSDraggingSession) -> Bool {
        // 防止用户误按 Option 把它变成复制。
        true
    }

    func draggingSession(_ session: NSDraggingSession, endedAt point: NSPoint, operation: NSDragOperation) {
        Log.info("[filestaging] 拖出 \(entry.name) operation=\(operation.rawValue)")
        if operation.contains(.move) {
            onRemove?()
        }
    }

    static func height() -> CGFloat { rowHeight }
}

// MARK: - 浮层内容

@MainActor
final class FileStagingPanelContentView: NSView {
    var onHoverEnter: (() -> Void)?
    var onHoverExit: (() -> Void)?
    var onClear: (() -> Void)?

    private var tracking: NSTrackingArea?
    private let titleField = NSTextField(labelWithString: "暂存文件")
    private let countField = NSTextField(labelWithString: "")
    private let hintField = NSTextField(labelWithString: "拖到文件夹即移动 · 点图标照常打开菜单")
    private let clearButton = NSButton(title: "清空", target: nil, action: nil)

    static let width: CGFloat = 300
    static let topHeight: CGFloat = 36
    static let bottomHeight: CGFloat = 30
    static let padding: CGFloat = 8

    var requiredHeight: CGFloat {
        Self.topHeight
            + CGFloat(FileStagingStore.shared.entries.count) * StagingFileRow.height()
            + Self.bottomHeight
            + Self.padding * 2
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor
        layer?.cornerRadius = 12
        layer?.masksToBounds = true

        titleField.font = .systemFont(ofSize: 13, weight: .medium)
        titleField.textColor = .labelColor
        addSubview(titleField)

        countField.font = .systemFont(ofSize: 11)
        countField.textColor = .secondaryLabelColor
        countField.alignment = .right
        addSubview(countField)

        hintField.font = .systemFont(ofSize: 10)
        hintField.textColor = .tertiaryLabelColor
        hintField.alignment = .center
        addSubview(hintField)

        clearButton.bezelStyle = .inline
        clearButton.font = .systemFont(ofSize: 11)
        clearButton.contentTintColor = .controlAccentColor
        clearButton.target = self
        clearButton.action = #selector(clearTapped)
        addSubview(clearButton)

        rebuild()
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    @objc private func clearTapped() { onClear?() }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let old = tracking { removeTrackingArea(old) }
        let area = NSTrackingArea(
            rect: bounds, options: [.mouseEnteredAndExited, .activeAlways], owner: self, userInfo: nil
        )
        addTrackingArea(area)
        tracking = area
    }
    override func mouseEntered(with event: NSEvent) { onHoverEnter?() }
    override func mouseExited(with event: NSEvent) { onHoverExit?() }

    func rebuild() {
        subviews.compactMap { $0 as? StagingFileRow }.forEach { $0.removeFromSuperview() }

        let entries = FileStagingStore.shared.entries
        countField.stringValue = "\(entries.count) 项"

        let width = Self.width
        let top = Self.topHeight
        let rowH = StagingFileRow.height()
        for (index, entry) in entries.enumerated() {
            let row = StagingFileRow(entry: entry, width: width)
            row.frame.origin = CGPoint(x: 0, y: bounds.height - top - CGFloat(index + 1) * rowH)
            row.onRemove = { [weak self] in
                Task { @MainActor in FileStagingStore.shared.remove(id: entry.id) }
                _ = self
            }
            addSubview(row)
        }

        titleField.frame = NSRect(x: 12, y: bounds.height - 26, width: 160, height: 18)
        countField.frame = NSRect(x: width - 100, y: bounds.height - 26, width: 60, height: 18)
        clearButton.frame = NSRect(x: width - 42, y: bounds.height - 28, width: 34, height: 20)
        hintField.frame = NSRect(x: 8, y: 6, width: width - 16, height: 16)
    }
}

// MARK: - 浮层面板

@MainActor
final class FileStagingPanel: NSPanel {
    let stageContentView: FileStagingPanelContentView

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    init() {
        let content = FileStagingPanelContentView(
            frame: NSRect(x: 0, y: 0, width: FileStagingPanelContentView.width, height: 100)
        )
        stageContentView = content
        super.init(
            contentRect: NSRect(x: 0, y: 0, width: FileStagingPanelContentView.width, height: 100),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        contentView = content
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        level = .statusBar
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        animationBehavior = .none
        isMovable = false
        isMovableByWindowBackground = false
    }
}

// MARK: - 管理器（挂载 / 显示 / 隐藏）

@MainActor
final class FileStagingManager {
    static let shared = FileStagingManager()

    private var overlay: FileStagingStatusOverlay?
    private var panel: FileStagingPanel?
    private var hideWork: DispatchWorkItem?
    private var cancellable: AnyCancellable?
    /// 记住当前挂载的 button（弱引用），供设置开关重新打开时复用。
    private weak var attachedButton: NSStatusBarButton?

    private init() {
        startEnabledObservation()
    }

    /// 小工具页开关：关闭时只摘掉状态栏 overlay 与浮层，暂存清单原样保留；
    /// 重新打开时复用同一个 button 立即挂回。图标显隐切换由 StatusBarManager 重新调 attach。
    private func startEnabledObservation() {
        Task { [weak self] in
            for await _ in Defaults.updates(.fileStagingEnabled, initial: false) {
                guard let self else { return }
                if Defaults[.fileStagingEnabled] {
                    if let button = self.attachedButton, button.superview != nil {
                        self.attach(to: button)
                    }
                } else {
                    self.detach()
                }
            }
        }
    }

    func detach() {
        overlay?.removeFromSuperview()
        overlay = nil
        hidePanel()
        Log.info("[filestaging] 开关关闭，已摘除状态栏 overlay（暂存清单保留）")
    }

    /// 在 StatusBarManager 挂好 button 后调用。overlay 用 autoresizingMask 跟随 button，
    /// 与已有的 SwiftUI hostingView 共存；点击透传给原 action。
    ///
    /// 图标显隐切换时系统会换掉 button 实例，故不能只挂一次——每次检查 superview
    /// 是否仍是目标 button，不是就重新挂载（旧 overlay 随旧 button 自然释放）。
    func attach(to button: NSStatusBarButton) {
        attachedButton = button
        guard Defaults[.fileStagingEnabled] else {
            detach()
            return
        }
        if let existing = overlay, existing.superview === button { return }
        if cancellable == nil {
            cancellable = FileStagingStore.shared.changes.sink { [weak self] in
                self?.refresh()
            }
        }

        let view = FileStagingStatusOverlay(frame: button.bounds)
        // 关键：绝不用 Auto Layout constraints 挂到 statusBar button 上。
        // button 的宽度由 SwiftUI 的 GeometryReader → applyStatusItemWidth 回传链路控制，
        // 再加一层铺满的 constraints 会干扰宽度求解，导致 item 卡在保底宽度、
        // 内容溢出盖住相邻 App（如微信）的状态栏图标。用 autoresizingMask 跟随即可，
        // 不参与 Auto Layout。
        view.autoresizingMask = [.width, .height]
        view.clickTarget = button
        view.onDrop = { [weak self, weak view] urls in
            FileStagingStore.shared.add(urls)
            // 拖放结束鼠标仍停在图标上时不会再发 mouseEntered，主动补一次显示。
            guard let view, view.isHovering else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
                self?.show(anchor: button)
            }
        }
        view.onHoverEnter = { [weak self] in self?.show(anchor: button) }
        view.onHoverExit = { [weak self] in self?.scheduleHide() }
        view.onClick = { [weak self] in self?.hidePanel() }
        // 状态栏内容/宽度随设置变化时，浮层若正开着就跟着重新定位，避免飘离图标。
        view.onFrameChanged = { [weak self, weak button] in
            guard let self, let button, self.panel?.isVisible == true else { return }
            let height = self.panel?.stageContentView.requiredHeight ?? 120
            self.panel?.setFrame(self.panelFrame(anchor: button, height: height), display: true)
        }
        button.addSubview(view)
        // 保险：不依赖系统自动调用 updateTrackingAreas（状态栏窗口里未必可靠）。
        view.updateTrackingAreas()
        overlay = view
        Log.info("[filestaging] 已挂载，trackingAreas=\(view.trackingAreas.count)，button=\(button.frame)，当前暂存 \(FileStagingStore.shared.entries.count) 项")
        // 诊断：SwiftUI 宽度回传是异步的，延迟打印稳定后的 button 宽度。
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak button] in
            guard let button else { return }
            Log.info("[filestaging] 稳定后 button 宽度=\(button.frame.width)")
        }
    }

    private func ensurePanel() -> FileStagingPanel {
        if let panel { return panel }
        let p = FileStagingPanel()
        p.stageContentView.onHoverEnter = { [weak self] in self?.cancelHide() }
        p.stageContentView.onHoverExit = { [weak self] in self?.scheduleHide() }
        p.stageContentView.onClear = { [weak self] in
            FileStagingStore.shared.clear()
            self?.hidePanel()
        }
        panel = p
        return p
    }

    private func panelFrame(anchor button: NSStatusBarButton, height: CGFloat) -> NSRect {
        let width = FileStagingPanelContentView.width
        guard let window = button.window else {
            let visible = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
            return NSRect(x: visible.midX - width / 2, y: visible.maxY - height, width: width, height: height)
        }
        let buttonRect = window.convertToScreen(button.convert(button.bounds, to: nil))
        let screen = window.screen ?? NSScreen.main
        let visible = screen?.visibleFrame ?? NSScreen.main!.visibleFrame
        let frame = screen?.frame ?? visible

        let top = min(buttonRect.minY - 4, visible.maxY)
        var x = buttonRect.midX - width / 2
        let minX = frame.minX + 4
        let maxX = frame.maxX - width - 4
        if maxX >= minX { x = min(max(x, minX), maxX) }
        let maxHeight = max(120, top - visible.minY - 4)
        let h = min(height, maxHeight)
        return NSRect(x: x.rounded(), y: (top - h).rounded(), width: width, height: h.rounded())
    }

    private func show(anchor button: NSStatusBarButton) {
        cancelHide()
        let count = FileStagingStore.shared.entries.count
        guard count > 0 else {
            Log.info("[filestaging] 悬停但清单为空 → 不弹浮层")
            return
        }
        let p = ensurePanel()
        p.stageContentView.rebuild()
        let frame = panelFrame(anchor: button, height: p.stageContentView.requiredHeight)
        p.setFrame(frame, display: false)
        p.orderFrontRegardless()
        Log.info("[filestaging] 显示浮层 \(count) 项 frame=\(frame)")
    }

    private func refresh() {
        guard let panel, panel.isVisible else { return }
        panel.stageContentView.rebuild()
        if FileStagingStore.shared.entries.isEmpty {
            hidePanel()
        } else if let button = overlay?.superview as? NSStatusBarButton {
            let frame = panelFrame(anchor: button, height: panel.stageContentView.requiredHeight)
            panel.setFrame(frame, display: true)
        }
    }

    private func cancelHide() {
        hideWork?.cancel()
        hideWork = nil
    }

    private func scheduleHide() {
        cancelHide()
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                self?.hidePanel()
            }
        }
        hideWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4, execute: work)
    }

    private func hidePanel() {
        cancelHide()
        guard let panel, panel.isVisible else { return }
        panel.orderOut(nil)
    }
}
