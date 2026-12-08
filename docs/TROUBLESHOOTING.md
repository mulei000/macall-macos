# macall 排障手册

按症状查。每节结构：**症状 → 判据（怎么确认）→ 处置（照着做）→ 教训**。
本文记录的是反复踩过的环境坑和功能数据源坑，不是代码教程。

---

## 一、构建失败：`swift-plugin-server produced malformed response`

### 症状
`bash build.sh` 退出码 1，日志里成百上千个 `error:`，但错误内容高度重复，
全指向 `@State` / `@Observable` 等 SwiftUI 宏：

```
error: external macro implementation type 'SwiftUIMacros.StateMacro' could not be found for macro 'State()';
'/Applications/Xcode.app/.../swift-plugin-server' produced malformed response
```

随后级联出 `value of type 'ViewStorage<Value>' has no member '_valueBox'`、
`cannot assign to property: 'self' is immutable` 等次级错误。

### 真正的根因（2026-12-08 定位）
**沙箱嵌套冲突**：`swiftc` 会为宏插件再启动一层 `sandbox-exec`；在已经沙箱化的环境里
内层 `sandbox_apply` 被拒 → `swift-plugin-server` 起不来 → 所有宏展开失败。
日志第一行就是铁证：

```
sandbox-exec: sandbox_apply: Operation not permitted
```

这**不是** Xcode 装坏了，也**不是**代码问题。放开外层沙箱也没用（内层仍会失败）。

### 判据（30 秒确认）
```bash
bash build.sh > /tmp/build.log 2>&1; echo "EXIT=$?"
grep -c "error:" /tmp/build.log                    # 典型 1032
grep -m1 "sandbox_apply" /tmp/build.log             # 有这行 = 坐实沙箱嵌套
grep -n "你改的文件.swift.*error:" /tmp/build.log  # 无输出 = 改动文件零错误
```

最小复现（不用跑全项目）：
```bash
printf 'import SwiftUI\nstruct M:View{@State var v=0; var body:some View{Text("x")}}\n' > /tmp/m.swift
xcrun swiftc -target arm64-apple-macosx15.0 -typecheck -framework SwiftUI /tmp/m.swift 2>&1 | head -3
xcrun swiftc -disable-sandbox -target arm64-apple-macosx15.0 -typecheck -framework SwiftUI /tmp/m.swift
# 第一条报 malformed response，第二条退出码 0 → 根因确定
```

### 处置
`build.sh` 里给 `swiftc` 加 **`-disable-sandbox`**（已修复，见脚本注释）：

```bash
"$SWIFT_BIN" -disable-sandbox -Osize -wmo -Xlinker -dead_strip \
```

只禁用编译器对宏插件的内层隔离，不改变产物行为；Apple 官方宏可安全使用。

### 连环坑：修好宏之后链接失败 `ld: unknown file type in 'smc.c'`
Swift 6.4 起 `swiftc` 不再把直接传入的 `.c` 源文件交给 clang，而是原样丢给链接器。
此前被宏错误掩盖，修好宏才暴露。修法：先用 clang 编成 `.o` 再传给 swiftc：

```bash
clang -target arm64-apple-macosx15.0 -c Sources/macall/SMC/smc.c \
    -I Sources/macall/SMC -o build/smc.o
# swiftc 参数里把 $(find ... -name '*.c') 换成 build/smc.o
```

### 教训
- **判据是 `sandbox_apply` 那一行，不是错误数**。错误数上千只是"宏全挂了"的结果。
- **别把可修的环境故障误判成"只能用户本地构建"**——先做最小复现再下结论。
- `bash build.sh | tail` 会吞掉退出码，永远用 `> log 2>&1; echo $?`。
- 一次构建可能叠着多个坑：修掉第一个之后要重新看错误列表，别停在上一个结论。

---

## 二、GitHub push 失败：`Invalid username or token`

### 症状
`git push origin main` 失败，两种报错先后出现：

```
fatal: unable to access ...: Error in the HTTP2 framing layer        # 先这个
remote: Invalid username or token. Password authentication is not supported for Git operations.
fatal: Authentication failed for 'https://github.com/...'           # 禁 HTTP2 后的真因
```

### 判据
```bash
git -c http.version=HTTP/1.1 push origin main   # 绕过 HTTP2，暴露真实认证错误
which gh; ls ~/.ssh/*.pub 2>/dev/null           # 查有没有现成凭据
printf "protocol=https\nhost=github.com\n\n" | git credential-osxkeychain get  # 查钥匙串
```

**确认条件**：HTTP/1.1 下报 `Invalid username or token` → GitHub 凭据过期/失效。
**注意**：HTTP2 framing 错误是假象，别在上面浪费时间。

### 处置（任选其一）

**方案 A：有 gh CLI（最省事）**
```bash
gh auth login     # GitHub.com → HTTPS → Login with web browser
git push origin main
```

**方案 B：手动 PAT**
1. 浏览器打开 `https://github.com/settings/tokens/new`：
   - Note 随意，Expiration 选 90 days，Scopes 勾 `repo`
   - Generate token，**立刻复制**（只显示一次）
2. 终端：
   ```bash
   printf "protocol=https\nhost=github.com\n\n" | git credential-osxkeychain erase
   git push origin main
   # Username: mulei000
   # Password: 粘贴 token（不是 GitHub 登录密码）
   ```
3. 验证：`git log origin/main --oneline -1` 应显示刚 commit 的 hash。

### 教训
- GitHub 早就不认密码，只认 token / SSH key。
- 沙箱内无 gh CLI、无 SSH key、钥匙串为空 → **push 必须交用户本地终端**，别在沙箱里反复试。
- commit 可以在沙箱做，push 必须用户来——分工要清楚。

---

## 三、电池健康度显示不准（功能数据源坑）

### 症状
面板里「电池健康」显示一个百分比，但和系统设置/⌥点菜单栏电池显示的数字对不上。

### 判据（拿系统自报值当基准）
```bash
# 系统自报的健康度（权威）
system_profiler SPPowerDataType -json 2>/dev/null | python3 -c "
import json,sys
d=json.load(sys.stdin)
for i in d['SPPowerDataType']:
    h=i.get('sppower_battery_health_info')
    if h: print('系统健康度:', h['sppower_battery_health_maximum_capacity'])
"
# ioreg 原始值
ioreg -rn AppleSmartBattery 2>/dev/null | grep -E 'DesignCapacity|AppleRawMaxCapacity|MaxCapacity|CycleCount'
```

**确认条件**：系统报 100%，而 `AppleRawMaxCapacity / DesignCapacity ≈ 94%`。
Apple Silicon 上这个比值**系统性偏低**，不等于系统显示值。不是玄学，是数据源选错。

### 处置
健康度主数据源改成 `system_profiler SPPowerDataType -json` 的
`sppower_battery_health_maximum_capacity`（"100%"），读不到才回退旧比值算法。
详见 `Sources/macall/Features/Monitor/MonitorModels.swift` 的 `readBatteryHealth()` /
`readSystemBatteryHealthPercent()`。循环次数与容量仍取自 ioreg。

关键 JSON 路径（实测结构）：
```
SPPowerDataType[] → sppower_battery_health_info → sppower_battery_health_maximum_capacity ("100%")
```
耗时约 0.13s，单次开机缓存一次，不增加每 2 秒轮询开销。

### 教训
- **显示"百分比"的系统指标，优先找系统自己算好的字段**，别自己拿两个原始值相除。
  系统可能有校准/舍入/隐藏算法，硬算必然对不上。
- 排查这类"数字不准"，第一步永远是**找到权威基准**（这里是 `system_profiler`），
  再对比本地算法，而不是猜。

---

## 四、通用：怎么判断"跑的是不是新版本"

用户报告的问题，很多其实来自从未重建的旧二进制。动逻辑前先验版本：

```bash
grep '启动 — 版本' ~/Library/Logs/macall/macall.log | tail -3
# App 启动会打: macall 启动 — 版本 x.y.z (build NNN)
```

次选：给新版日志文案做指纹，`grep -c` 计数为 0 即未生效。

**铁律**：macall 是编译产物，**改源码必须重新构建并重启 App**，
重启前内存里跑的还是旧代码/旧配置（磁盘 config 改了也不会被运行中进程重载）。
