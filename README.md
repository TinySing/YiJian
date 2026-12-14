<p align="center">
  <img src="assets/app-icon.png" width="108" height="108" alt="一见 YiJian App Icon" />
</p>

<h1 align="center">一见 · YiJian</h1>

<p align="center">
  <strong>macOS 原生轻量 AI 额度 · 余额 · 待办 · 定时提醒桌面浮窗</strong><br/>
  纯 Swift / AppKit / SwiftUI 编写 · 零第三方依赖 · 无需 Xcode 即可编译 · 常驻内存 ~21 MB · 空闲 0.0% CPU
</p>

<p align="center">
  <a href="https://github.com/TinySing/YiJian/releases/latest">
    <img src="https://img.shields.io/badge/Download-macOS%20DMG-4D8BFF?style=for-the-badge&logo=apple&logoColor=white" alt="Download macOS DMG" />
  </a>
  <img src="https://img.shields.io/badge/macOS-13.0%2B%20(Apple%20Silicon)-30D158?style=for-the-badge" alt="macOS 13+" />
  <img src="https://img.shields.io/badge/Swift-5.9%2B%20Native-F05138?style=for-the-badge&logo=swift&logoColor=white" alt="Swift Native" />
  <a href="LICENSE">
    <img src="https://img.shields.io/badge/License-MIT-A78BFF?style=for-the-badge" alt="MIT License" />
  </a>
</p>

---

## 界面预览

### 悬浮主面板 · 圆球模式 · 贴边吸附胶囊

<p align="center">
  <img src="assets/overview.png" width="100%" alt="一见 YiJian 界面展示：基于最新面板截图合成，展示多源 AI 额度、余额曲线、圆球模式与贴边吸附胶囊" />
</p>

### 深色玻璃强提醒（待办 & 定时任务示意）

<p align="center">
  <img src="assets/reminder.png" width="90%" alt="一见 YiJian 待办与定时任务提醒弹窗示意图" />
</p>

---

## 核心特性

### 1. 多源 AI 额度与余额直读（不推算、不编造）
支持在设置中自由开关各个来源，所有数据均来自官方或本地已授权接口直读：

| 来源 | 展示形式 | 数据说明 |
| --- | --- | --- |
| **Cursor** | 剩余百分比圆环 + 周期重置倒计时 | 读取本机 Cursor 登录态查询月度额度 |
| **Codex** | 5 小时 / 7 天双窗口圆环 | 只读 `~/.codex/auth.json` 查询官方窗口配额 |
| **Antigravity** | 5 小时 / 7 天双窗口圆环 | 本地服务发现直读模型配额窗口 |
| **Grok Bot** | 周期窗口圆环 | 官方配额窗口查询 |
| **Muse** | 周额度 + 额外额度圆环 | 同步浏览器登录态，实时查询订阅与额外额度 |
| **DeepSeek** | 翡翠绿实时余额 + **近 7 天真实花费折线图** | 官方 `/user/balance` 查余额，可选接入官网 `cost` 接口展示 7 日消费曲线 |
| **自定义日耗（DeepBank 等）** | 清透天青花费金额 + 发光横向百分比条 | 一键粘贴接口 cURL（存入钥匙串），自动替换当日日期并按每日上限追踪消耗 |

### 2. 三态桌面浮窗（丝滑无打扰）
- **展开玻璃面板**：深色磨砂紫玻璃外观，所有图标与文案严格一线对齐，透明度 60%–100% 实时可调。
- **贴边吸附胶囊**：拖动靠近屏幕左 / 右 / 顶边缘自动磁吸并收起为精致胶囊，点亮各源状态点；鼠标悬停液态展开、移开自动收回。
- **60×60 悬浮圆球（Orb）**：右键或菜单一键切换为圆球，自动突出显示当前最紧俏窗口剩余百分比，单击原地舒展为完整面板。

### 3. 今日待办 · 流光扫过提示 · 最高层级强提醒
- **循环待办**：支持一次性 / 每天 / 工作日 / 周末 / 自定义星期循环，支持提前提醒与间隔追提醒。
- **GPU 流光扫过（Shimmer Glint）**：未完成的今日待办自动带柔和斜向高光扫过（临期 ≤30 分钟或过期切换暖金扫光），使用纯 CoreAnimation GPU 渲染，收起或息屏自动停动画，0% CPU 占用。
- **全屏置顶强提醒**：采用 `.screenSaver` 层级右上角深色玻璃弹窗，无需依赖 macOS 系统通知权限，全屏应用/跨桌面始终可见，支持「稍后提醒 / 不再提醒 / 已完成」。

### 4. 任务调度
- 支持每天、工作日、每周、间隔和应用启动触发，可执行本地 Shell 命令（非阻塞流式管道 + 超时保护）或弹窗提醒。
- 应用启动任务在每次启动一见时执行一次；定时任务在休眠唤醒后自动补跑跨过触发点的到期任务，记录最近执行日志。
- 在「设置 → 通用」中开启登录时自动启动，需要授权时可前往系统登录项设置。

### 5. 极致轻量 & 隐私安全
- **7×24 长期运行友好**：全工程零后台轮询，所有定时提醒与任务均为**单一精准单次 Timer**；监听系统跨午夜 `.NSCalendarDayChanged` 与唤醒事件自动翻新当日待办与日耗；实测常驻内存约 **21 MB**、空闲 CPU **0.0%**。
- **凭证安全**：DeepSeek API Key、官网明细 cURL、自定义接口 cURL 全部通过 `/usr/bin/security -i`（stdin 模式，不暴露于进程参数）加密存入 **macOS 登录钥匙串**，不落盘明文、不进日志。
- **配置集中管理**：普通非敏感配置统一存放在 macOS 标准目录 `~/Library/Application Support/YiJian/`（支持原子写入与损坏自动备份）。

---

## 下载与安装

### 方式一：直接下载 DMG 安装包（推荐）

前往 [GitHub Releases](https://github.com/TinySing/YiJian/releases/latest) 下载最新的 `YiJian-v1.0.2-arm64.dmg`，退出正在运行的一见后，双击打开并将 **一见.app** 拖入 `Applications` 文件夹，替换旧版即可。

> **首次打开提示**：由于开源个人项目使用 ad-hoc 签名（未购 Apple 开发者证书），首次打开若系统提示「无法验证开发者」，在终端执行一次以下命令清除隔离标记即可正常启动：
> ```bash
> xattr -dr com.apple.quarantine /Applications/一见.app
> open /Applications/一见.app
> ```

### 方式二：从源码编译（无需 Xcode）

只需系统自带的 Xcode Command Line Tools（`xcode-select --install`），运行以下命令编译并安装：

```bash
git clone https://github.com/TinySing/YiJian.git
cd YiJian
./build.sh
```

构建成功后会替换 `/Applications/一见.app`，请先退出正在运行的一见。启动应用：

```bash
open /Applications/一见.app
```

---

## 项目结构

```text
YiJian/
├── Sources/
│   ├── App/                 # 应用生命周期、三态浮窗、设置窗口、强提醒弹窗引擎
│   ├── Core/                # 模块注册协议、原子 JSON 存储引擎
│   └── Modules/
│       ├── Quota/           # 多源 AI 额度/余额 Provider、钥匙串管理、圆环与折线图组件
│       ├── Todo/            # 循环待办存储、自定义日历/时钟编辑器
│       └── Scheduler/       # 精准单次调度器、非阻塞 Shell 执行器
├── Resources/               # Info.plist、AppIcon.icns、各 AI 平台图标
├── assets/                  # README 展示图
├── build.sh                 # 零 Xcode 依赖的 swiftc Release 构建与签名脚本
└── LICENSE                  # MIT License
```

---

## 开源协议

本项目基于 [MIT License](LICENSE) 开源。欢迎 Issue 与 PR！
