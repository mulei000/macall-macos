# macall

开源（GPL-3.0）的 macOS 多合一效率工具。把多个独立能力装进一个菜单栏应用，
按 `Feature` 模块化的方式增量扩展。

**起点 = 你的两个自有项目合并：**
- **Macindow**（内部名 MacTiler，MIT）：窗口管理能力的落点（容器架构源自它）。
- **maconitor**（GPL-3.0）：系统监控能力的来源（本骨架已接入其 IOKit 电池读取链路）。

## 架构

```
Sources/macall/
  Core/        Feature 协议 + 注册表、配置、权限、日志、版本
  Features/
    Monitor/   监控功能（SystemMonitor + MonitorFeature）—— 电池(IOKit) + CPU/Memory(Disk/Network(host_statistics/sysctl/statfs/getifaddrs)，全部用户态、无需权限
    Window/    窗口管理功能（分屏 / 隐藏其他·全部 / 跨屏移动 已实现；Dock 反转 / 边缘吸附 / 预览 / 切换器 待移植）
  UI/          设置界面、仪表盘 popover、App 图标
```

新增一个功能 = 新建一个遵守 `Feature` 的文件，在 `defaultFeatures()` 注册一行，
其它代码无需改动。

## 构建与运行

只需命令行开发者工具（无需完整 Xcode）：

```bash
xcode-select --install      # 若尚未安装
bash build.sh               # 编译 + 组装 .app（默认不打 dmg）
MAKE_DMG=1 bash build.sh    # 额外打包 dmg 到桌面（按需）
```

把 `build/macall.app` 拖到 `/Applications` 双击启动。
未公证，若首次打开被拦截：右键「打开」，或 `xattr -cr /Applications/macall.app`。

## 当前 MVP 已具备

- 菜单栏常驻应用（`LSUIElement`，无 Dock 图标）
  - 菜单栏图标为手绘单色 glyph（带竖向分隔线的圆角矩形，非彩色 AppIcon，避免被渲染成实心剪影）
  - **首次启动自动弹出设置窗口**，确保用户能立刻「看到」应用并顺势授权
  - 左键点击弹出仪表盘（电池 / CPU / 内存 / 磁盘 / 网络），仪表盘内也有「设置…」按钮
  - 右键弹出菜单（打开设置 / 退出）
  - 标题显示电池百分比（可在设置关闭）
  - popover 显示前会 `NSApp.activate` 并给定明确 `contentSize`，解决「弹窗位置偏移」问题
- **系统监控（全部用户态，无需任何权限 / 特权 Helper）**：
  - 电池：电量 / 充电状态 / 外接电源 / 预计时间（IOKit）
  - CPU 占用（用户 / 系统占比，按采样差计算）
  - 内存占用（对齐 Activity Monitor 的「已用」语义）
  - 磁盘使用（根卷）
  - 网络吞吐（下行 / 上行每秒，累计收发）
- **窗口管理（需辅助功能 + 输入监控权限）**：
  - 分屏：左/右半屏、上/下半屏、四角 1/4、左/中/右 1/3、最大化、居中、还原
  - 隐藏其他 / 隐藏全部（最小化）
  - 跨屏移动（多显示器间保持相对尺寸与位置）
  - 全局快捷键（CGEventTap）+ 设置界面查看/跳转权限、查看快捷键
- 正式 App 图标（`Resources/AppIcon.icns`，含完整 Retina 尺寸）
- 规范版本号（`Version.swift` 与 `Info.plist` 一致，由 `build.sh` 注入）
- 设置界面：功能总开关 + 快捷键列表 + 监控偏好（轮询间隔、百分比、分屏间隙）+ 权限诊断 + 关于
- Feature 容器：可运行时启停任意功能

### 默认快捷键（⌃⌥ = Control+Option，⌃⌥⌘ = Control+Option+Command）

| 动作 | 快捷键 |
| --- | --- |
| 左/右/上/下半屏 | ⌃⌥← / → / ↑ / ↓ |
| 左上/右上/左下/右下 1/4 | ⌃⌥1 / 2 / 3 / 4 |
| 左/中/右 1/3 | ⌃⌥[ / \\ / ] |
| 最大化 / 居中 / 还原 | ⌃⌥M / C / R |
| 隐藏其他 / 隐藏全部 | ⌃⌥O / A |
| 移到下一屏 / 上一屏 | ⌃⌥⌘→ / ← |

## 后续 TODO（按价值排序，逐个加为 Feature）

1. **窗口管理（补全）**：把 Macindow 的 Dock 反转 / 边缘吸附（鼠标拖拽）/ 预览 / 切换器 移植为独立 Feature（Dock 反转、预览需额外权限与设计）。
2. **SMC 温度 / 风扇 / 功率**：接入 maconitor 的特权 Helper（XPC）读取 SMC，
   把 `SystemMonitor` 扩展为含温度、风扇 RPM、实时功率。这部分需要独立的
   `Helper` 目标与正式签名/公证，本骨架暂未包含。
3. 窗口置顶（自研 ScreenCaptureKit，避开停更的 Topit / AGPL）
4. 滚动平滑（借鉴 Mos 算法自研，避开 CC BY-NC）
5. Finder 右键（参考 RClick 思路）
6. 音频混音（借鉴 FineTune；GPL 需保持整包开源）

## 故障排查

- **设置窗口闪退（v0.2.4 已修复）**：根因是快捷键列表的 `KeyNames.layoutCharacter`
  把 `TISGetInputSourceProperty` 返回的内部 `CFData` 误用 `takeRetainedValue()` 多 release
  了一次，导致访问已释放内存而 `SIGSEGV`。已改为 `takeUnretainedValue()`。
- **状态栏弹窗位置错误（v0.2.4 已加固）**：菜单栏代理应用（`LSUIElement`）必须先
  `NSApp.activate` 再显示 popover，并已给 `NSPopover` 设置明确 `contentSize`，避免
  SwiftUI 自 sizing 失败导致位置偏移。
- **菜单栏图标只显示一半**：手绘 glyph 画在 18×18 并设 `scaleProportionallyDown`。
- **窗口操作 / 快捷键不生效**：需到「系统设置 › 隐私与安全性」授予 macall
  「辅助功能」+「输入监控」权限（代码在缺权限时优雅降级，只记日志不崩）。

## 许可证

GPL-3.0。基于自有项目 Macindow（MIT）与 maconitor（GPL-3.0，源自 Stasis）合并开发。
