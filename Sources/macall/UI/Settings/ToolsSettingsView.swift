import AppKit
import SwiftUI

/// 工具箱设置页：文字片段 / 二维码 / 电源与外观。
/// 这些都是「按一下就出面板」的小工具，各自的总开关在自己卡片右上角。
struct ToolsSettingsView: View {
    @ObservedObject var model: SettingsModel

    var body: some View {
        IadenteSettingsPage {
            FeatureModuleCard(model: model, featureID: "snippets") {
                SnippetLibraryEntry()
            }

            FeatureModuleCard(model: model, featureID: "qr")

            FeatureModuleCard(model: model, featureID: "power") {
                PowerTestRows(model: model)
            }
        }
    }
}

// MARK: - 文字片段库入口

/// 片段可能有几十条，全部铺在设置卡片里会把页面撑得很长。
/// 这里只留「有多少条 + 一个管理按钮」，编辑放进独立的管理窗口。
private struct SnippetLibraryEntry: View {
    @State private var count: Int = SnippetStore.shared.snippets.count

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            IadenteRowDivider()

            IadenteNotice(
                text: IadenteL10n.t(
                    "用途：把常写的内容（邮箱、地址、签名、常用回复…）存成模板。按快捷键唤起面板，输入关键字筛选，回车后 macall 会自动替你粘贴到当前输入框。",
                    "Store text you type often (email, address, signature, canned replies). Summon the panel, filter, hit Return and macall pastes it for you."),
                icon: "lightbulb.fill",
                colors: IadenteTheme.aboutColors
            )

            IadenteControlRow(
                IadenteL10n.t("片段库", "Snippet library"),
                subtitle: IadenteL10n.t(
                    "已保存 \(count) 条片段。新建、编辑与删除都在管理窗口里完成。",
                    "\(count) snippets saved. Create, edit and delete them in the manager."),
                icon: "text.quote",
                colors: IadenteTheme.aboutColors
            ) {
                Button(IadenteL10n.t("管理…", "Manage…")) {
                    SnippetsManagerWindowController.shared.show { count = SnippetStore.shared.snippets.count }
                }
                .controlSize(.small)
                .buttonStyle(IadenteActionButtonStyle(colors: IadenteTheme.aboutColors))
            }
        }
        .onAppear { count = SnippetStore.shared.snippets.count }
    }
}

// MARK: - 电源动作实测入口

/// 锁屏 / 睡眠 / 熄屏 / 深色模式都属于「不按快捷键就没法验证」的动作，
/// 这里给出直接触发按钮（危险动作二次确认）。
private struct PowerTestRows: View {
    @ObservedObject var model: SettingsModel
    @State private var confirming: PowerAction? = nil

    private enum PowerAction: String, Identifiable {
        case lock = "power.lock"
        case sleep = "power.sleep"
        case displaySleep = "power.displaySleep"
        var id: String { rawValue }

        var title: String {
            switch self {
            case .lock: return IadenteL10n.t("锁屏", "Lock screen")
            case .sleep: return IadenteL10n.t("系统睡眠", "System sleep")
            case .displaySleep: return IadenteL10n.t("熄屏", "Display sleep")
            }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            IadenteRowDivider()

            IadenteControlRow(
                IadenteL10n.t("切换深色模式", "Toggle dark mode"),
                subtitle: IadenteL10n.t(
                    "立即在浅色 / 深色之间切换，可用来确认该动作是否生效。",
                    "Switch between light and dark right now to verify the action."),
                icon: "circle.lefthalf.filled",
                colors: IadenteTheme.aboutColors
            ) {
                Button(IadenteL10n.t("立即切换", "Toggle")) { run("power.toggleDark") }
                    .controlSize(.small)
                    .buttonStyle(IadenteActionButtonStyle(colors: IadenteTheme.aboutColors))
            }

            IadenteRowDivider()

            IadenteControlRow(
                IadenteL10n.t("电源动作实测", "Test power actions"),
                subtitle: IadenteL10n.t(
                    "点击会真的执行对应动作，请先保存好手上的工作。",
                    "These really do execute — save your work first."),
                icon: "bolt.badge.clock",
                colors: IadenteTheme.aboutColors
            ) {
                HStack(spacing: 6) {
                    Button(PowerAction.lock.title) { confirming = .lock }
                        .controlSize(.small)
                    Button(PowerAction.displaySleep.title) { confirming = .displaySleep }
                        .controlSize(.small)
                    Button(PowerAction.sleep.title) { confirming = .sleep }
                        .controlSize(.small)
                }
            }
        }
        .alert(item: $confirming) { action in
            Alert(
                title: Text(IadenteL10n.t("执行「\(action.title)」？", "Run \(action.title)?")),
                message: Text(IadenteL10n.t(
                    "该动作会立即改变系统状态。",
                    "This will change the system state immediately.")),
                primaryButton: .destructive(Text(IadenteL10n.t("执行", "Run"))) {
                    run(action.rawValue)
                },
                secondaryButton: .cancel(Text(IadenteL10n.t("取消", "Cancel")))
            )
        }
    }

    private func run(_ action: String) {
        model.registry.feature("power")?.handle(action: action)
    }
}
