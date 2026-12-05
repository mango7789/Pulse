<p align="center">
  <img src="assets/icon.png" width="88" alt="Pulse Icon" />
</p>

<h1 align="center">Pulse</h1>

<p align="center">
  轻量、零第三方依赖的 macOS 原生菜单栏「硬件系统 + AI 模型用量」二合一监控工具（Swift 6 + AppKit + SwiftUI）。
</p>

<p align="center">
  <a href="https://github.com/mango7789/Pulse/releases/latest">下载最新 Universal 安装包（DMG / ZIP）</a>
</p>

<p align="center">
  <img src="assets/preview-system.jpg" width="47%" alt="Pulse 系统监控面板" />
  &nbsp;&nbsp;
  <img src="assets/preview-model.jpg" width="47%" alt="Pulse 模型用量面板" />
</p>

## 核心特性

- **极致轻量低耗**：纯原生 Swift 6 构建，无 WebKit 与第三方依赖，常驻内存仅约 `14 ~ 16 MB`、2 秒后台空闲唤醒仅 `1` 次；弹窗关闭 2 秒后自动销毁 `NSPopover` 窗口纹理与视图树并归还堆内存，停留在非系统页签时自动关闭冗余硬件采样。
- **一体式对称菜单栏**：
  - 左侧展示 AI 模型实时费用 / Token / 生成速率，空闲时为原生静态文本（零定时器），模型运行时自动点亮品牌色（Gemini 星芒蓝紫 / GPT 翡翠绿）并同步扫过极光白核与底部脉冲流光线。
  - 右侧支持自由组合 `CPU`、`内存`、`实时网速`、`功耗温度`、`电池电量` 及 CPU 迷你走势图，随负载动态变色。
- **「系统 | 模型」双页签面板（带完整状态记忆）**：
  - **系统监控**：3 × 2 卡片展示 CPU/GPU 双层曲线与 E/P 核心负载、对齐活动监视器真实口径的内存压力与 Swap、按需零盲区 Top 5 CPU 与 `phys_footprint` 物理内存进程排行、主卷与外置卷安全推出、双色网速曲线与 Wi-Fi/IP/延迟、原生 `AppleSMC` 免 `sudo` 功耗风扇温度、电池健康度及蓝牙外设电量条。
  - **模型监控**：自动聚合本机与可选远端 SSH 服务器的 **GPT（Codex）** 与 **Gemini（Antigravity）** 用量及 Codex 窗口额度；内置瓦片化惰性 `Canvas` 全历史横向滑动热力图（支持单日锁定查看，显存小于 `2 MB`）、多色模型分布圆环与全量可滚动项目归属排行（自动解析工作区与父子代理归属）。

## 安装与构建

### 方式一：直接下载

前往 [GitHub Releases](https://github.com/mango7789/Pulse/releases) 下载最新 Universal 通用版（支持 Apple Silicon 与 Intel Mac）：

- `Pulse-x.y.z-universal.dmg`：打开后将 `Pulse.app` 拖入 `Applications`。
- `Pulse-x.y.z-universal.zip`：解压后将 `Pulse.app` 移入 `/Applications`。

> 首次打开若提示未公证，可在终端执行 `xattr -cr /Applications/Pulse.app`。

### 方式二：源码编译

要求：macOS 14+，Xcode / Swift 6 工具链。

```bash
git clone https://github.com/mango7789/Pulse.git
cd Pulse
./build_app.sh
ditto Pulse.app /Applications/Pulse.app
open /Applications/Pulse.app
```

命令行快速自检：

```bash
/Applications/Pulse.app/Contents/MacOS/Pulse --probe
```
