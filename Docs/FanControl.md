# 温度监控与风扇控制

这是 Codex 余量 1.12.0（build 30）的风扇模块。默认只监控，由系统控制；用户明确选择手动或自动后才接管。控制面板沿用 FanFan v2.4.0 的温度主卡、风扇叶片、走势、指标卡、原生分段控件与带标签滑块。用量、远眺和窗口设置继续由宿主原来的对象管理。

## 日常使用

浮窗下方固定显示 CPU／GPU 温度、各风扇实际 RPM 和控制模式。点击摘要，或在原菜单栏菜单选择“风扇控制…”，打开同一应用的贴附面板。

1. 首次使用手动调速，在面板选择“启用后台控制”。
2. 如果显示待授权，在系统设置 → 通用 → 登录项与扩展中允许“Codex 余量”后台运行，再点“检查授权”。程序不会自行打开或移动系统设置窗口。
3. helper 真实应答、关键遥测有效且没有外部控制冲突后，可以选择“手动／自动／系统”。手动不设温度门槛：高温或系统温度压力只显示提示，不禁止进入手动、不强制换模式、不偷偷提高用户目标。每个目标仅按实际硬件范围夹取。
4. 每个滑块独立控制一个风扇；拖动结束时提交目标。实际 RPM 来自 `F<n>Ac`，目标来自请求／`F<n>Tg`，两者始终分别显示。0 RPM 是有效读数；读取失败显示不可用。
5. “自动”使用本应用的温度曲线，提供“省电／均衡／性能”和温度阈值、最高转速滑块。这些策略只影响风扇，不修改 macOS 的电源模式；各策略参数会保留，控制模式不会在启动或唤醒后自行恢复。
6. “系统”或“恢复系统”清除尚未提交的目标，串行发送 AUTO，并核对硬件模式读回。未确认时显示恢复中并继续重试。“自动”和“系统”不是同一种模式。

同一菜单还提供“风扇控制模式”和“自动风扇策略”，可直接选模式、查看勾选状态。锁定后原浮窗仍点击穿透。独立风扇面板不点击穿透，可以通过菜单栏打开。面板只用按钮和滑块，不需要键盘焦点；关闭、隐藏、移动或锁定浮窗不会销毁服务。展开／收起面板不重建远眺会话。

## 构建、签名与安装

请使用本仓库源码构建。下列命令包含离线验证和本地打包，不分发签名身份或钥匙串。Intel Mac 实机兼容性尚未验证。

```sh
swift build
swift run CodexQuotaTests
zsh Scripts/test-app-lifecycle.sh
./Scripts/test-fake-server.sh
zsh Scripts/test-fan-helper.sh
zsh Scripts/package-app.sh ./dist
```

`swift run CodexQuotaApp` 可读监控；特权控制需要运行打包的 `.app`。打包按 helper → 外层 app 的顺序签名，嵌入 helper、LaunchDaemon plist、双向认证约束和 MIT 许可证，最后验证全部签名及双方身份约束。失败不会删除上一份可运行包。

优先使用配置的签名身份，也可显式指定：

```sh
CODEX_QUOTA_SIGN_IDENTITY='证书名称或 SHA-1' \
CODEX_QUOTA_SIGN_KEYCHAIN='/绝对路径/签名.keychain-db' \
  zsh Scripts/package-app.sh ./dist
```

本地开发可以先执行 `python3 Scripts/create-local-signing-identity.py`。它在 `~/Library/Application Support/CodexQuota/Signing/` 创建本应用专用的私有钥匙串和本地代码签名身份；不添加系统信任、不导入作者证书、不关闭 SIP 或签名校验。之后打包会复用它。私钥、密码和钥匙串不进仓库，日志不输出凭据。这不是 Developer ID 分发或公证。

没有签名身份时，仍可打包临时签名的只读监控应用；控制模块会明确不可用，绝不跳过认证。创建了签名身份、签名验证成功、系统服务获准、XPC 握手成功和实际风扇写入成功，是分开的验证阶段。

建议安装到 `/Applications/Codex 余量.app`。安装前通过菜单退出旧应用，保留旧 `.app` 备份，再替换整包，不能只拷贝主可执行文件。新包包含：

```text
Contents/MacOS/CodexQuotaApp
Contents/Library/HelperTools/codexquota-fan-helper
Contents/Library/LaunchDaemons/com.xiazhibin.codexquota.fan-helper.plist
Contents/Resources/FanHelperSecurity.plist
Contents/Resources/FanFan-LICENSE.txt
```

后台服务的 label、Mach service 与签名 identifier 均为 `com.xiazhibin.codexquota.fan-helper`；宿主为 `com.xiazhibin.codexquota`。双方校验打包时实际签名证书的指纹和对端 identifier，Debug 版也不放行未经认证的对端。

## 只读诊断与受控实机检查

```sh
'/Applications/Codex 余量.app/Contents/MacOS/CodexQuotaApp' --fan-diagnostics
'/Applications/Codex 余量.app/Contents/MacOS/CodexQuotaApp' --fan-register-helper
```

第一条只读传感器及 helper 状态，不注册服务、不接管风扇。第二条使用原生 `SMAppService` 注册；需要系统批准时退出码为 2。用户需在系统设置中完成批准。程序不能用签名检查成功代替授权或实际连接成功。

确认其他控扇程序未运行、退出图形应用、helper 已获准后，可执行：

```sh
'/Applications/Codex 余量.app/Contents/MacOS/CodexQuotaApp' --fan-control-check 2500
```

这条显式命令测试首个真实风扇，拒绝关键遥测失效、无有效上限、外部手动控制或超出真实范围的测试值。会持续读取实际 RPM、维持续租约 12 秒，再恢复系统并核对硬件模式。默认启动不会进入该测试。完整实机验收还需验证图形界面退出恢复、实际系统睡眠／唤醒和连接失效；离线测试不代替这些结果。

## 保护与故障行为

- 采用一条持续 XPC 连接。成功 SET 建立 helper 的 10 秒租约，应用每约 3 秒续租。只有租约所属连接可以续租或继续 SET；断连、崩溃、租约过期、部分写入失败和 helper 退出都会请求系统接管。
- AUTO 是命令屏障。旧请求的结果、尚未发送的滑块目标和恢复重试使用代次隔离；恢复后不会重放旧 SET。
- 手动模式在任何有效温度下都可选择；85°C 及以上或系统温度压力仅显示高温提示，不封锁手动、不强制自动、不覆盖手动 RPM。硬件、连接与有效读数仍是控制的必要条件。原始读数和显示滤波保持分离。
- 自动模式复用上游的三条出厂曲线：省电从 80°C、均衡从 75°C、性能从 60°C 开始爬升，对应斜率 0.06／0.06／0.15，上限为统一硬件可用上限的 20%／35%／65%。两条滑块可调整当前策略的阈值和上限；逐策略保存。
- 自动模式保留 EMA、升速／降速死区、8 秒保持、渐降及 30 秒停转延迟。未经滤波的原始温度在 85–95°C 区间通过 smoothstep 提高转速下界和上限；95°C 或系统温度压力时直接使用每个风扇各自的硬件上限，越过曲线、保持与缓升。高温规则仅作用于自动模式。
- 已知关键温度源失效、风扇关键读数缺失、主界面失去心跳或风扇未起转时，两种应用控制模式都交还系统，并清空后续调速命令。有效遥测恢复后可以重新显式选择，不受旧版 80°C 的重新启用门槛限制。
- 读数超过 10 秒未更新会标为不可用；主界面超过 10 秒未提供心跳也停止手动控制。SMC 阻塞时 helper 的租约仍独立生效。
- 睡眠前交还系统控制；唤醒重新打开只读连接，保持系统控制，需要用户重新选择手动。不会因为重新打开面板而重建连接。
- 正常退出异步等待 SET → AUTO 顺序完成，再断开连接。AUTO 失败不显示恢复成功；应用仍运行时按退避间隔重试，helper 也保留自己的恢复重试。
- 硬件最大值缺失时停用调速，不使用 5200／8000 等猜测值。写入上限采用实际 `F<n>Mx`，另受 FPE2 可表示的 16383 RPM 边界约束。部分硬件上限可能超过 8000 RPM。`F<n>Mn` 仅作为初次手动时的合理起转参考，不伪称写入下限。
- 发现硬件处于外部手动模式时不直接接管。只有本应用已注册且硬件处于系统模式、helper 持续不应答时，才对本宿主服务尝试一次重新注册修复。

## 结构与兼容

`Sources/CodexQuotaFans/` 是独立 Swift 6 模块：只读 SMC actor、值类型快照、命令 actor 和窄范围的队列封装 C XPC 传输。没有全局关闭严格并发检查；UI 不执行阻塞 SMC／XPC。

`FanViewModel` 由应用状态持有，`FanSummaryView` 单独观察它。风扇采样不会刷新额度 Provider。旧 `window.frame.v5` 迁移到 v6，保留屏幕、规范化位置和按宽度确定的缩放；卡片基础尺寸由 360×220 改为 360×272。独立控制面板宽度 320，与上游一致；通过 `NSHostingController.sizeThatFits` 测量不同模式的实际高度，并保持在原浮窗所在屏幕内。

宿主最低版本仍为 macOS 13。SwiftPM 按 macOS 13 编译；C helper 也以 `-mmacosx-version-min=13.0` 编译。使用的 SMC／XPC／SMAppService API 均经过可用性编译检查，上游 Liquid Glass 在 macOS 26 及以上才启用，旧系统走平面卡片；采用兼容 macOS 13 的交互 API，没有仅改版本号冒称兼容。实际运行测试仅代表当前 Mac 的 macOS 27；macOS 13–26 的实机行为需要对应系统继续验证。

## 上游来源与本地适配

FanFan 固定到 [v2.4.0](https://github.com/hoobnn/fanfan/tree/v2.4.0)，commit `5d8f6ed25fb3b59a4fd660fdb0ada5da137d5123`；MIT © 2026 hoobnn。完整原文许可证保存在 `ThirdPartyLicenses/FanFan-LICENSE.txt`，也进入应用资源。

| 上游源码 | 本地用途与适配 |
| --- | --- |
| `fanfan/Core/SystemMonitor.swift` | 提取 SMC 布局、数值解码、键枚举、CPU／GPU 分类和读取有效性；改为 actor 独占连接。去掉将目标转速回填实际 RPM 的分支。保留所有候选 die 键以覆盖稍后升温的核心。 |
| `TemperatureDisplayFilter.swift` | 保留逐键中位数及整数回差，显示和原始保护温度分离。 |
| `FanRPMBounds.swift` | 参考 0 RPM 的语义及有限值校验；放弃固定 8000／5200 猜测，使用实测上限。 |
| `SMCDaemonClient.swift` | 复用 V2 协议与长连接设计；改为 Swift 6 队列封装、双向证书固定、无 Debug 校验旁路，避免旧连接错误清掉新连接。 |
| `PermissionsManager.swift` | 参考 SMAppService 注册、批准状态、握手验证及有界修复；不自动打开系统设置，不迁移或删除 FanFan 服务。 |
| `FanController.swift` | 提取代次屏障、SET 合并、串行 AUTO、续租、退出及恢复重试，并适配自动曲线的平滑、死区、保持、渐降与原始热保护。不导入时间表、功耗前馈、macOS 电源模式或上游模式持久化。 |
| `ViewModels/FanControlViewModel.swift` | 参考原始温度、睡眠／唤醒和 UI 状态边界。未导入手动高温切换自动的行为；唤醒不重新接管。 |
| `Core/FanStrategy.swift`、`ResponseCurve` | 提取三条出厂分段线性曲线与 85–95°C smoothstep；按每个真实风扇上限适配，不启用自定义曲线编辑器。 |
| `UI/Theme.swift`、`ControlsCard.swift`、`HeroCard.swift`、`FanBladeView.swift`、`HeatBar.swift`、`TempCurveView.swift`、`MicroMetricCard.swift` | 复用视觉样式、叶片绘制、热条和走势，恢复原生“手动／自动／系统”与“省电／均衡／性能”布局；数据仍来自宿主快照。温度指标只展示当前读取的 CPU／GPU，不伪造 SSD、电池或功耗。 |
| `tools/fanfan-smcd/{fanfan-smcd.c,smc.h}` | 保留 IOKit、Ftst 解锁、延迟模式验证、租约、断连／退出恢复、恢复重试与可执行文件监视；改宿主身份，去除旧 FanFan 文件清理，强化租约所属连接和失败整批回退。 |
| `scripts/tests/SMCModeTransitionRegression.c` | 复用离线延迟读回回归；把部分失败策略更新为整批恢复，并新增上限、所有权、超时、断连和恢复屏障案例。 |

未接入 FanFan 的 Sparkle 地址、AppDelegate、菜单栏、通知、登录项和卸载／迁移代码。

## 历史验收范围

旧版的实机检查范围和待验项见 [1.12.0 验收记录](FanControlVerification.md)。
