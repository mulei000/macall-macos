import AppKit
import Foundation
import SwiftUI

/// 剪贴板历史面板的选中状态。用 @Observable 单例承载，便于键盘监听器
/// （在控制器里）与 SwiftUI 视图共享同一份选中索引。
@Observable
final class ClipboardPanelState {
    var selectedIndex: Int = 0
}

/// 剪贴板历史面板：NSWindow + SwiftUI，由全局快捷键（⌘⇧V）唤起。
/// 点击条目即「复制并自动粘贴」（由 ClipboardHistoryFeature.paste 完成）。
final class ClipboardHistoryPanelController: NSObject, NSWindowDelegate {
    var onPick: ((ClipboardItem) -> Void)?
    var onClose: (() -> Void)?

    private var window: NSWindow?
    private let state = ClipboardPanelState()

    /// 焦点是否在文本输入控件（搜索框）中——用于决定是否拦截方向键。
    var isTextEditing: Bool {
        guard let fr = window?.firstResponder else { return false }
        return fr is NSTextView || fr is NSSearchField
    }

    func moveSelection(_ delta: Int) {
        let count = ClipboardHistoryStore.shared.displayItems.count
        guard count > 0 else { return }
        state.selectedIndex = (state.selectedIndex + delta + count) % count
    }

    func commitSelection() {
        let items = ClipboardHistoryStore.shared.displayItems
        guard items.indices.contains(state.selectedIndex) else { return }
        onPick?(items[state.selectedIndex])
    }

    func show() {
        state.selectedIndex = 0
        let hosting = NSHostingController(
            rootView: ClipboardHistoryView(state: state, onPick: { [weak self] item in
                self?.onPick?(item)
            })
        )
        let newWindow = NSWindow(contentViewController: hosting)
        newWindow.title = IadenteL10n.t("剪贴板历史", "Clipboard History")
        newWindow.styleMask = [.titled, .closable, .resizable, .fullSizeContentView]
        newWindow.titlebarAppearsTransparent = true
        newWindow.titleVisibility = .hidden
        newWindow.isOpaque = false
        newWindow.backgroundColor = .clear
        newWindow.appearance = Defaults[.appearanceMode].nsAppearance
        newWindow.contentView?.wantsLayer = true
        newWindow.contentView?.layer?.cornerRadius = 14
        newWindow.contentView?.layer?.masksToBounds = true
        newWindow.setContentSize(NSSize(width: 440, height: 540))
        newWindow.center()
        newWindow.isReleasedWhenClosed = false
        newWindow.delegate = self
        newWindow.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        window = newWindow
    }

    func close() {
        window?.orderOut(nil)
        window?.close()
        window = nil
    }

    nonisolated func windowWillClose(_ notification: Notification) {
        MainActor.assumeIsolated {
            onClose?()
        }
    }
}

// MARK: - SwiftUI 视图

private struct ClipboardHistoryView: View {
    @Default(.appLanguage) private var appLanguage
    @Environment(\.colorScheme) private var colorScheme

    let state: ClipboardPanelState
    let onPick: (ClipboardItem) -> Void

    @State private var query: String = ""

    /// 已经是「置顶组在前、按置顶时间倒序」的顺序，由 store 统一裁决，
    /// 面板与管理器共用同一份排序逻辑，避免两处显示顺序对不上。
    private var items: [ClipboardItem] {
        ClipboardHistoryStore.shared.displayItems
    }

    private var filtered: [ClipboardItem] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return items }
        return items.filter {
            $0.previewText.localizedCaseInsensitiveContains(q)
                || $0.detailText.localizedCaseInsensitiveContains(q)
                || $0.appName.localizedCaseInsensitiveContains(q)
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            header

            Divider().background(.primary.opacity(0.11))

            if items.isEmpty {
                emptyState
            } else {
                ScrollViewReader { proxy in
                    ScrollView(.vertical, showsIndicators: true) {
                        LazyVStack(spacing: 8) {
                            ForEach(Array(filtered.enumerated()), id: \.element.id) { index, item in
                                row(item: item, index: index)
                                    .id(item.id)
                            }
                        }
                        .padding(12)
                    }
                    .onChange(of: state.selectedIndex) { _, _ in
                        if let sel = filtered[safe: state.selectedIndex] {
                            proxy.scrollTo(sel.id, anchor: .center)
                        }
                    }
                }
            }

            Divider().background(.primary.opacity(0.11))

            footer
        }
        .frame(width: 440, height: 540)
        .background(IadenteWindowBackdrop())
        .tint(IadenteTheme.jade)
        .onChange(of: query) { _, _ in
            state.selectedIndex = 0
        }
    }

    // MARK: header

    private var header: some View {
        HStack(spacing: 10) {
            IadenteIconBadge(
                icon: "doc.on.clipboard",
                colors: [IadenteTheme.ocean, IadenteTheme.sky],
                size: 30
            )
            VStack(alignment: .leading, spacing: 2) {
                Text(IadenteL10n.t("剪贴板历史", "Clipboard History"))
                    .font(.system(size: 14, weight: .semibold))
                Text(IadenteL10n.t("点击条目即粘贴 · ⌘⇧V 唤起 · ↑↓ 选择 · ↵ 粘贴 · Esc 关闭",
                                   "Click to paste · ⌘⇧V to open · ↑↓ navigate · ↵ paste · Esc close"))
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
    }

    // MARK: row

    private func row(item: ClipboardItem, index: Int) -> some View {
        let selected = index == state.selectedIndex
        return Button {
            onPick(item)
        } label: {
            HStack(spacing: 11) {
                kindIcon(item)
                    .font(.system(size: 14, weight: .medium))
                    .frame(width: 22, alignment: .center)
                    .foregroundStyle(selected ? Color.white : IadenteTheme.ocean)

                VStack(alignment: .leading, spacing: 2) {
                    Text(item.previewText.isEmpty ? item.detailText : item.previewText)
                        .font(.system(size: 12.5, weight: selected ? .semibold : .regular))
                        .lineLimit(1)
                        .foregroundStyle(selected ? Color.white : .primary)
                    HStack(spacing: 6) {
                        Text(item.timestampText)
                            .font(.system(size: 10))
                        if !item.appName.isEmpty {
                            Text("· \(item.appName)")
                                .font(.system(size: 10))
                        }
                    }
                    .foregroundStyle(selected ? Color.white.opacity(0.85) : .secondary)
                }
                Spacer(minLength: 0)

                Button {
                    ClipboardHistoryStore.shared.togglePin(item)
                } label: {
                    let pinned = ClipboardHistoryStore.shared.isPinned(item)
                    Image(systemName: pinned ? "star.fill" : "star")
                        .font(.system(size: 13))
                        .foregroundStyle(
                            pinned ? Color.yellow
                                : (selected ? Color.white.opacity(0.85) : Color.secondary))
                }
                .buttonStyle(.plain)
                .help(IadenteL10n.t("置顶 / 取消置顶", "Pin / unpin"))
            }
            .padding(.horizontal, 11)
            .padding(.vertical, 8)
            .background {
                if selected {
                    RoundedRectangle(cornerRadius: 9)
                        .fill(IadenteTheme.ocean)
                } else {
                    RoundedRectangle(cornerRadius: 9)
                        .fill(Color.primary.opacity(colorScheme == .dark ? 0.08 : 0.04))
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private func kindIcon(_ item: ClipboardItem) -> some View {
        switch item.kind {
        case .text: Image(systemName: "text.alignleft")
        case .image: Image(systemName: "photo")
        case .file: Image(systemName: "doc")
        }
    }

    // MARK: footer

    private var footer: some View {
        HStack(spacing: 10) {
            Button {
                ClipboardHistoryStore.shared.clear()
                state.selectedIndex = 0
            } label: {
                Label(IadenteL10n.t("清空历史", "Clear"), systemImage: "trash")
                    .font(.system(size: 11, weight: .medium))
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            .help(IadenteL10n.t("清除全部剪贴板历史", "Clear all clipboard history"))

            Spacer(minLength: 0)

            Text(IadenteL10n.t("\(items.count) 条", "\(items.count) items"))
                .font(.system(size: 10))
                .foregroundStyle(.tertiary)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
    }

    private var emptyState: some View {
        VStack(spacing: 8) {
            Spacer()
            Image(systemName: "doc.on.clipboard")
                .font(.system(size: 34))
                .foregroundStyle(.tertiary)
            Text(IadenteL10n.t("还没有记录。复制点什么试试。", "Nothing yet. Copy something to start."))
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
            Spacer()
        }
        .frame(maxWidth: .infinity)
    }
}

// MARK: - 小工具

private extension ClipboardItem {
    var timestampText: String {
        let fmt = DateFormatter()
        fmt.dateStyle = .none
        fmt.timeStyle = .short
        return fmt.string(from: timestamp)
    }
}
