# XYZ FanPilot 设计说明

面向开发者：源码结构、省电设计、Apple 芯片上的风扇控制细节和安全机制。使用说明见 [README](../README.md)。

## 源码结构

```
Sources/
  CSMC/          AppleSMC IOKit user client 的 C 封装（保证内核结构体布局正确）
  SMCKit/        Swift 版 SMC 封装：数据类型编解码、风扇读写、传感器发现与命名、助手通信协议、合盖状态
  FanHelper/     fanpilot-helper：以 root 运行的 launchd 守护进程，负责写入风扇转速
  FanPilot/      SwiftUI 应用（数据模型、控制循环、界面）
  smctool/       命令行调试工具
```

为了保证已安装的助手和用户设置都能沿用，以下内部名称在改名为 XYZ FanPilot 后保持不变：

- Bundle ID：`com.fanpilot.app`
- 助手的 launchd label 和安装路径：`com.fanpilot.helper`
- 设置目录：`~/Library/Application Support/FanPilot`
- Swift package、target 和模块名：`FanPilot`

- **应用**轮询 SMC。读取不需要 root。窗口可见时按设置的间隔轮询（默认 1 秒），后台时每 2–3 秒一次。它根据曲线计算每个风扇的目标转速（含迟滞和升降速限制），再通过 Unix socket（`/var/run/com.fanpilot.helper.sock`）发送给助手。
- **助手**以 root 运行，只接受安装者本人 uid 的连接（通过 `getpeereid` 校验），是唯一会写入 SMC 的组件。

macOS 27 SDK 把 `@State` 改成了宏，而宏的实现只随 Xcode 提供。所以代码里通过 `ViewState` 别名使用 SwiftUI 的 `State` 属性包装器，保证只装 Command Line Tools 也能编译。

## 省电设计

应用常驻菜单栏，所以后台开销必须接近于零：

- **窗口不可见就不刷新界面**：主窗口关闭、最小化或被完全遮挡，并且菜单栏面板收起时，界面观察的数据都不再变化。这时 SwiftUI 不做任何布局和绘制，只更新菜单栏文字。菜单栏文字也只在温度变化超过 0.75°C、或转速变化超过 30 RPM 时才重绘。
- **只读需要的传感器**：每次 SMC 读取约 0.15 ms。后台只读取风扇曲线跟随的传感器（例如 23 个 CPU 传感器）和风扇实际转速：曲线控制时每 2 秒一次，否则每 3 秒一次。历史曲线所需的 GPU、SSD、电池温度每 10 秒采样一次。只有打开“传感器”页时才读取全部传感器。风扇转速范围等常量只在启动时读取一次。
- **没有常驻动画**：没有旋转的风扇图标、数字滚动动画和卡片阴影。旧版本曾因为这些在后台持续占用 40–90% CPU。历史曲线用 Canvas 直接绘制，不为每个采样点生成 Swift Charts 标记。Swift Charts 只用在曲线编辑器里。
- **避免菜单式 Picker**：在 Form 之外使用菜单样式的 `Picker` 会让 macOS 持续监听系统的共享扩展变化，多耗约 0.6% CPU。“温度来源”因此改用 `Menu`。
- **合并唤醒**：定时器允许 20% 误差，便于系统合并唤醒。冲突软件检测只在窗口打开时每 10 秒检查一次进程列表。
- **助手**：空闲时每 5 秒才醒一次。控制风扇时，已达到目标的风扇每 3 秒复查一次，过热保护每 3 秒检查一次 CPU/GPU 温度。

## Apple 芯片上的风扇控制（M4 Pro 实测）

| 步骤 | SMC 行为 |
|---|---|
| 写入 `Ftst=1`（解锁） | 约 2 秒后，系统把**所有**风扇的 `FxMd` 设为 0，不再管理它们 |
| 写入 `FxMd=1` 和 `FxTg` | 最初几秒会返回 `0x82`，或者写入被接受却没有生效（读回来仍不是 1，M4 上见过）；助手每秒重试一次，约 3–10 秒后接管成功，最多等 20 秒 |
| 释放：`FxMd=0` + `Ftst=0` | 约 2 秒后，系统把 `FxMd` 设为 3（原生自动模式） |

因此在 Apple 芯片上，无法只接管一个风扇、同时让另一个保持系统自动。如果只接管了部分风扇，其余风扇会跟随被接管风扇中的最高转速。

M5 Pro（Mac17,13）没有 `Ftst`，模式字段是小写的 `F0md`/`F1md`，写入后立即生效，可以单独接管一个风扇。助手按有没有 `Ftst` 自动选择做法。

助手日志的启动行和每次接管、失败时都会记下 Mac 型号和这些字段的原始值（例如 `F0Md=3 Ftst=1`），排查时先看 `/var/log/com.fanpilot.helper.log`。

Intel Mac 使用 `FS! ` 位掩码控制，代码做了兼容，但没有实测。

## 安全机制

1. 退出应用时，会主动把所有风扇交还给系统。
2. 应用崩溃、断开连接或 12 秒没有发送任何消息时，助手会自动把风扇恢复为系统自动。
3. 交还操作如果被 SMC 暂时拒绝，助手会在 20 秒内持续重试，直到 `Ftst` 确实恢复为 0。
4. Mac 睡眠前，助手（通过 `IORegisterForSystemPower`）把它控制的风扇全部交还 macOS，并在最多 3 秒内确认交还成功后才允许睡眠。睡眠期间助手忽略转速请求。合盖时应用也会把风扇交还 macOS（可在设置里关闭）。
5. 过热保护：任一 CPU/GPU 传感器温度 ≥ 98°C 时，助手强制风扇全速；降到 ≤ 88°C 后恢复用户设置。
6. 所有目标转速都会被限制在硬件允许的最小值和最大值之间。

## 调试

```bash
build/smctool fans                 # 查看风扇状态
build/smctool temps                # 列出所有温度传感器
build/smctool list F               # 按前缀导出原始 SMC 键值
build/smctool helper status        # 查看助手状态
APP="build/XYZ FanPilot.app/Contents/MacOS/FanPilot"
FANPILOT_DRY_RUN=1 "$APP"                                  # 演示模式：只计算，不写入风扇
FANPILOT_DEBUG=1 "$APP"                                    # 每次轮询打印读取了多少传感器、间隔多久
FANPILOT_SNAPSHOT_DIR=/tmp/shots FANPILOT_DRY_RUN=1 "$APP" # 把各页面和菜单栏面板渲染成 PNG
```

环境变量名保留了 `FANPILOT_` 前缀，助手日志在 `/var/log/com.fanpilot.helper.log`。
