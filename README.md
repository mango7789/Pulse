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
  - 左侧展示 AI 模型实时费用 / Token，空闲时为原生静态文本（零定时器），模型运行时自动点亮同色系纯文字明暗流光（Gemini 紫罗兰 / GPT 翡翠绿）。
  - 右侧支持自由组合 `CPU`、`内存`、`实时网速`、`功耗温度`、`电池电量` 及 CPU 迷你走势图，紧凑定宽且高负载/高温时数字与下方标签联动变色；也支持全部取消勾选（全空时自动展示极简原生心电模板图标）。
  - 中间分隔符仅在左右两侧同时有内容时显示，支持在设置面板中自选 `渐隐线 / 圆点 / 无`。
- **「系统 | 模型」双页签面板（带单文件配置与原生自动更新）**：
  - **系统监控**：3 × 2 独立语义色卡片展示 CPU/GPU 双层曲线与 E/P 核心负载、对齐活动监视器真实口径的内存压力与 Swap、按需零盲区 Top 5 CPU 与 `phys_footprint` 物理内存进程排行、主卷与外置卷安全推出及定宽防抖 `读 / 写` 实时吞吐、蓝紫双色网速曲线与 IP/延迟、原生 `AppleSMC` 免 `sudo` 功耗风扇温度、带充电闪电状态的电池健康度及蓝牙外设电量条；底部状态栏集成基于内核 `KERN_BOOTTIME` 的开机时长与上次开机时刻，以及纯事件驱动的隐私安全每日打字统计（含 7 天微缩柱图，点击切换今日 / 日均 / 累计，日均自动排除尚未结束的今天）。
  - **模型监控**：自动聚合本机与可选远端 SSH 服务器的 **GPT（Codex）** 与 **Gemini（Antigravity）** 用量（远端采用「打开面板按需同步 + 10 分钟低频后台轮询」降低开销）；内置原生 AppKit 横向滑动全历史热力图（按 GPT / Gemini 比例混色渲染，支持时段悬浮双端明细与单日锁定）、绿紫分色模型分布圆环与支持按「用量 / 最近」排序的项目归属排行。
  - **配置持久化与自动更新**：支持全局快捷键呼出/收起与面板钉住，全部菜单栏与偏好设置实时持久化至 `~/.config/pulse/config.json`（便于 dotfiles 管理并支持外改热同步）；内置纯原生零依赖的 GitHub Releases 自动检查更新（24 小时节流、零后台 Timer，支持设置面板与右键菜单一键检测与下载）。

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

命令行快速自检与离屏 2x 预览图导出：

```bash
# 本地数据与进程探针
/Applications/Pulse.app/Contents/MacOS/Pulse --probe

# 离屏导出 2x 高清预览图（不干扰正在运行的常驻实例）
/Applications/Pulse.app/Contents/MacOS/Pulse --capture-previews ./assets --warmup 20 --appearance light --tab all

# 本地开发 Debug 增量快速重载（约 2 ~ 3 秒）
./dev_reload.sh
```
