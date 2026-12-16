<sub>[← 返回 XYZ 全家桶](https://github.com/jasminethurder/XYZ-Suite)</sub>

# XYZ FanPilot

Mac 风扇控制与温度监控工具：按你画的“温度 → 转速”曲线控制风扇，常驻菜单栏，后台几乎不耗电。用 SwiftUI 原生编写，不依赖任何第三方库。

已在 MacBook Pro（M4 Pro，2 个风扇）上测试。Intel Mac 的风扇写入方式代码里做了兼容，但没有实测。

## 主要功能

- **风扇控制**：系统自动、固定转速、温度曲线三种模式。曲线直接拖动控制点编辑，内置静音、均衡、性能三个预设。
- **温度监控**：读取全部 SMC 温度传感器（CPU、GPU、SSD、电池等），按类别分组，每个都带走势图和最高/最低值。常用的可以固定到概览页。
- **历史曲线**：最近 1、5、15、60 分钟的温度变化，鼠标悬停可查看具体数值。
- **菜单栏**：显示温度和转速，展开面板可以一键切换预设。
- **合盖与睡眠**：Mac 睡眠前、合上盖子时，把风扇交还 macOS；唤醒或开盖后自动恢复你的设置。
- **省电**：窗口关闭后不再刷新界面，只读取控制风扇需要的几个传感器，后台 CPU 占用约 0.1–0.3%。
- **自动更新**：每天检查一次 GitHub 上有没有新版本，有的话弹窗提示，菜单栏面板里也会显示。点“立即更新”就会下载、验证签名、替换并重新打开。想马上检查，点主窗口右上角或菜单栏面板底部的“检查更新”按钮即可。“设置 → 软件更新”里可以关掉自动检查。

## 安装

需要 macOS 14 或更高版本，支持 Apple 芯片和 Intel（Intel Mac 未实测）。

### 下载安装

从 [Releases](https://github.com/jasminethurder/XYZ-FanPilot/releases/latest) 下载 zip，解压后把 “XYZ FanPilot” 拖进“应用程序”文件夹。第一次打开会被系统拦下，处理方法见本节末尾。

### 从源码构建

需要 Command Line Tools（`xcode-select --install`），不需要 Xcode。

```bash
git clone https://github.com/jasminethurder/XYZ-FanPilot.git
cd XYZ-FanPilot
./scripts/build-app.sh
```

生成的应用在 `build/XYZ FanPilot.app`，双击即可运行。想长期使用就把它放进“应用程序”文件夹。以后重新构建时，先退出 XYZ FanPilot，再用下面的命令覆盖旧版本：

```bash
rm -rf "/Applications/XYZ FanPilot.app" && ditto "build/XYZ FanPilot.app" "/Applications/XYZ FanPilot.app"
```

### 首次打开与升级

**从旧版 FanPilot 升级**：先退出旧版，删除旧的 `FanPilot.app`，再装新版。设置和已安装的助手会继续使用，不用重新配置。1.1.0 及更早的版本没有自动更新，需要这样手动换一次，之后就可以在应用里一键更新。

应用使用临时签名，没有经过 Apple 公证。在自己电脑上构建的可以直接打开；从 Releases 下载的、或拷到别的 Mac 上的，第一次打开会被系统拦下，这时打开“系统设置 → 隐私与安全性”，在页面下方点“仍要打开”即可。如果提示“已损坏”，在终端运行下面的命令后再打开：

```bash
xattr -dr com.apple.quarantine "/Applications/XYZ FanPilot.app"
```

## 使用

1. 第一次打开时，在概览页点“安装助手”，输入管理员密码（原因见下文“权限与助手”）。不装助手也能看温度，只是不能控制风扇。
2. 在概览页或菜单栏选一个预设（静音、均衡、性能）。想自己调，就到“风扇控制”页编辑温度曲线：拖动控制点调整，双击空白处添加点，右键删除点。
3. 关掉主窗口后，XYZ FanPilot 会继续在菜单栏里工作。点菜单栏图标可以查看温度、切换预设，或重新打开主窗口。
4. 退出 XYZ FanPilot 时，风扇自动交还 macOS 控制。

想开机自动运行：在“设置”页打开“登录时启动 XYZ FanPilot”。

## 权限与助手

- **读取温度和转速**不需要任何权限。
- **写入风扇转速**需要 root 权限，所以 XYZ FanPilot 会安装一个很小的特权助手。助手文件是 `/Library/PrivilegedHelperTools/com.fanpilot.helper`，由 launchd 守护进程 `com.fanpilot.helper` 启动。安装、更新和卸载助手时，macOS 都会弹窗要求输入管理员密码。
- 助手只做一件事：按应用的请求写入风扇转速，并且只接受安装者本人账户的连接。它还负责兜底安全：
  - 应用退出、崩溃或 12 秒没有响应时，把风扇交还 macOS；
  - Mac 睡眠前把风扇交还 macOS，确认交还成功后才允许睡眠；
  - 任一 CPU/GPU 温度达到 98°C 时强制全速，降到 88°C 以下后恢复你的设置；
  - 所有目标转速都限制在硬件允许的范围内。
- 升级应用后，如果提示“助手需要更新”，点“更新助手”即可。

> 不要同时用 Macs Fan Control、TG Pro 等软件控制风扇，两者会互相覆盖。XYZ FanPilot 检测到这种情况时会提醒你。

## 卸载

先在“设置”页点“卸载助手”，然后退出应用，删除 `XYZ FanPilot.app`。也可以在终端手动卸载：

```bash
sudo launchctl bootout system/com.fanpilot.helper
sudo rm -f /Library/LaunchDaemons/com.fanpilot.helper.plist /Library/PrivilegedHelperTools/com.fanpilot.helper
rm -rf ~/Library/Application\ Support/FanPilot
```

## 开发

源码结构、省电设计和 Apple 芯片上的风扇控制细节见 [docs/DESIGN.md](docs/DESIGN.md)。

### 发布新版本

更新包用 Ed25519 签名，已安装的 XYZ FanPilot 只接受这把密钥签过的版本。

```bash
./scripts/release.sh --setup-key   # 只需一次：生成签名密钥，存进“钥匙串”，公钥写进 Info.plist
./scripts/release.sh 1.3           # 发布 1.3：跑测试、改版本号、打包（Apple 芯片 + Intel 通用版）、签名、发布到 GitHub Releases
./scripts/update-check.sh <空目录>  # 发布前可选：在本机实测一次一键更新（演示模式，不碰正在用的 XYZ FanPilot 和风扇）
```

签名密钥在“钥匙串访问”里，名称是 “FanPilot Update Signing”，请自行备份。如果密钥丢了，已经安装的版本就收不到后续更新。

### 调试

几个常用的调试命令：

```bash
build/smctool fans                                                   # 风扇状态
build/smctool temps                                                  # 全部温度传感器
FANPILOT_DRY_RUN=1 "build/XYZ FanPilot.app/Contents/MacOS/FanPilot"  # 演示模式：只计算，不写入风扇
```

## 许可证

[MIT](LICENSE)
