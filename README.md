# macall

> ⚠️ **Vibe Coding 声明（请先读这一段）**
>
> 本项目由 AI 辅助（**vibe coding**）生成：作者只用自然语言描述想法、由 AI 写代码，并未逐行精读全部实现。
> 因此**代码质量参差、可能存在 bug，仅供学习参考，不保证在你的机器上稳定运行**。
>
> 作者个人的 AI 额度已经用完，**后续 bug 修复、功能迭代只能靠社区自己来**——欢迎提 Issue 讨论、欢迎发 Pull Request 改进，但**请不要期待作者跟修**。
>
> 仓库地址：`https://github.com/mulei000/macall-macos.git`

macall 是一个开源（GPL-3.0）的 macOS **菜单栏「多合一」效率工具**。它把窗口管理、系统监控、剪贴板、音频、屏幕工具等能力装进一个菜单栏 App，按 `Feature` 模块化的方式增量扩展。

---

## 功能一览

### 系统监控
- 电池 / CPU / 内存 / 磁盘 / 网络 / 耗电 App 实时监控（全部用户态读取，**无需任何权限**）

### 窗口管理
- **窗口分屏**：半屏 / 三分之一 / 四等分，带竖向选择器
- **边缘吸附分屏**
- **跨屏移动**
- **隐藏窗口 / 一键显示桌面**
- **窗口置顶**（Always-on-Top）
- **窗口切换**：⌥Tab 类 AltTab 预览
- **场景布局**：保存 / 恢复整套窗口排布（临时场景 + 可命名预设）
- **Dock 反转**

### 剪贴板
- **剪贴板历史**：图文混排 / 文件类型识别 / 置顶 / 搜索
- **文本片段**（Snippets）
- **剪贴板 OCR**：识别剪贴板里图片中的文字并回写

### 音频
- **音量控制**：主音量状态栏 + 逐 App 音量 + 增益
- **输出设备切换**
- **输入设备切换**
- **麦克风静音**（默认 ⌃⌥J）
- **音频设备优先级**：自动路由
- **系统提示音输出设备**选择

### 屏幕 / 视觉
- **屏幕放大镜**（默认 ⌃⌥Z）
- **屏幕预览**（Preview）
- **颜色取色器**（默认 ⌃⌥C）
- **二维码生成**（默认 ⌃⌥Q）

### 电源 / 显示
- **电源动作**：锁屏 / 休眠 / 重启 / 关机 / 深色模式切换（部分走私有 API）
- **DDC 亮度调节**（默认 ⌃⌥, / ⌃⌥.）

### 触控板手势
- **边缘滑入调节**：从触控板左 / 右边缘滑入并上下拖动，调亮度 / 音量；调节过程中数值每跨约 2% 给一次「咔哒」逐级触觉反馈；灵敏度可在设置里自定义

### 工具箱
- 常驻状态栏图标，收纳小工具
- **键盘清洁模式**：锁定键盘 + 鼠标解锁 + 定时自动退出 + 自动熄屏

### 效率
- **快捷键速查**（默认 ⌃⌥H）：弹出浮层查看所有已启用快捷键；可在设置里的快捷键速查卡片上「管理显示项」——按大分类 / 小功能 / 单条三级显隐、记录其他软件的快捷键、并自定义大分类 / 小功能 / 条目的显示顺序

> 多数功能的默认快捷键是 **⌃⌥（Control + Option）+ 某键**，且**全部可在设置里修改**；不确定的组合直接按 ⌃⌥H 看速查面板。

---

## 架构

```
Sources/macall/
  Core/        Feature 协议 + 注册表、配置、权限、日志、版本
  Features/    各功能模块（每个遵守 Feature 协议）
  UI/          设置界面、状态栏弹窗、App 图标
Resources/     图标、entitlements、Info.plist
QuickActions/  （如有）服务类扩展
```

新增一个功能 = 新建一个遵守 `Feature` 的文件，并在 `AppDelegate` 的 `features` 数组里注册一行，其它代码基本无需改动。

---

## 安装

### 方式一：下载 DMG（推荐普通用户）
到 Releases 下载 `macall-0.5.0.dmg`，拖入「应用程序」即可。
> App 使用开发者证书签名（固定证书，TCC 权限跨版本保留）。若系统仍提示「无法验证开发者」，请在「系统设置 → 隐私与安全性」里手动允许。

### 方式二：从源码构建
只需命令行开发者工具（**无需完整 Xcode**）：

```bash
xcode-select --install            # 若尚未安装命令行工具
git clone https://github.com/mulei000/macall-macos.git
cd macall-macos
bash build.sh                     # 编译 + 组装 .app（默认不打包 dmg）
```

构建产物在 `build/macall.app`，可手动拖到 `/Applications`。
需要 DMG 安装包：`MAKE_DMG=1 bash build.sh`。

> **签名说明**：默认用名为 `macall Code Signing` 的固定证书签名（见 `build.sh` 与 `Resources/macall.entitlements`）。
> 若用自己的证书，请改 `build.sh` 里的证书标识；若完全不签名，依赖辅助功能 / 输入监控的功能在受限环境下可能受影响。

---

## 使用

1. 启动后菜单栏出现 macall 图标，点击展开仪表盘弹窗（实时监控 + 功能入口）。
2. 打开设置（状态栏图标菜单或对应快捷键），按模块开关功能、配置快捷键与参数。
3. 首次使用需要授权（在「系统设置 → 隐私与安全性」）：
   - **辅助功能**：全局快捷键、窗口操作、边缘吸附、Dock 扫描
   - **输入监控**：键盘 / 输入类功能
   - **屏幕录制**：需要读取屏幕像素的功能（放大镜 / 取色器 / 剪贴板 OCR 等）
   - **麦克风**：麦克风静音功能
4. 若某功能「点了没反应」，多半是对应的权限没开，或需要完全退出 App 再重开让权限生效。

---

## 所需权限

| 权限 | 用于 |
|------|------|
| 辅助功能 | 全局快捷键、窗口管理、边缘吸附、Dock 操作 |
| 输入监控 | 键盘 / 输入类监听 |
| 屏幕录制 | 放大镜、取色器、剪贴板 OCR 等需读屏像素的功能 |
| 麦克风 | 麦克风静音 |

---

## 致谢 / Acknowledgements

macall 是站在许多优秀开源项目肩膀上的产物。以下项目以**代码复用**或**算法 / 设计参考**的方式被纳入本软件，特此感谢它们的作者与社区贡献者。

### 代码复用 / 集成（含源码）
- **Macindow**（内部名 MacTiler，原 MIT 许可）— 整体架构与证书签名脚本（`setup-cert.sh`）参考。
- **maconitor**（原 GPL-3.0，源自 Stasis 项目）— IOKit 电池读取链路与 SMCKit 封装集成。
- **SMCKit** — SMC 传感器读取封装（随 maconitor 引入）。
- **smc**（MIT，Copyright (c) 2025 Sriman Achanta）— 随 SMC 子系统内置的 `smc.c` / `smc.h`。
- **khashl**（MIT，Copyright (c) 2019– by Attractive Chaos）— 随 SMC 子系统内置的哈希头文件 `khashl.h`。
- **Vorssaint**（ported into Macindow Preview / Vorssaint）— 屏幕预览 / 窗口切换子系统复制移植。

### 算法 / 设计参考（clean-room，无源码拷贝）

鼠标滚动平滑引擎经历两版切换，按实际情况说明参考关系：

- **[MOS](https://github.com/Caldis/Mos)** — CC BY-NC 4.0（Copyright 2017–2026 Caldis）。
  CC BY-NC 4.0 的「非商用 / 不可衍生」与本项目 GPL-3.0 的「必须开源 / 可商用」条款不兼容，
  故按其 `ScrollCore` / `ScrollPoster` / `ScrollDispatchContext` / `ScrollPhase` /
  `ScrollFilter` / `ScrollUtils` 的**算法与数据流** clean-room 复刻：**不复制 Mos 源码**，
  仅按其行为与数学重写：默认参数（speed=2.70 / step=33.6 / duration=4.35 / deadZone=1.0）、
  输入节奏阈值（0.18 / 0.45 / 0.04 / 0.13）、`PhaseValueMapping` 相位列与
  `durationTransition = 1 − √(duration / 5.2)` 公式。源文件头声明「算法参考 / clean-room」与
  Mos 版权。**自 build 145 起为现役引擎**（Mos 在用户机器上快滚 / 慢滚 / 微信均稳定）。

- **[LinearMouse](https://github.com/linearmouse/linearmouse)** — MIT License（Copyright 2021–2026 LinearMouse）。
  build 144 曾直接复用其 `SmoothedScrollingEngine` / `SmoothedScrollEventDelivery` / 滚动事件投递
  实现（`MouseScrollEngine.swift` 顶部保留 MIT 版权头与致谢；该版本已替换，**当前 build 145 源码中
  不再含 LinearMouse 代码**）。实测在用户机器快滚正常、慢滚（尤其微信）有兼容性 bug，故回归 Mos
  clean-room 路线；本节保留此历史使用记录以便回溯。

衷心感谢以上所有项目的作者与开源社区的贡献。

---

## 许可证

[GPL-3.0](LICENSE)。本项目集成了 maconitor（GPL-3.0）的 IOKit 电池读取链路，故整体须保持 GPL-3.0，衍生作品也须开源。

---

## 免责声明

- 本项目为 **vibe coding** 产物：由作者用自然语言驱动 AI 生成，未经过严格的代码审查与测试。
- **不保证无 bug、不保证适用于你的环境**，请自行评估风险。
- 作者 AI 额度已耗尽，**不再跟进 bug 修复与新功能**；欢迎社区在 Issues 讨论、用 Pull Request 改进。
- 使用本软件产生的任何后果由使用者自行承担。
