# Antigravity Computer Use

> 极轻量、超低延迟、零外部依赖、极省流量的原生桌面 Computer Use MCP 插件，专为 Antigravity 打造（支持 **macOS 13.0+** 与 **Windows 10/11**）。

[English](README.md) · [文档导航](docs/README.md) · [快速开始](docs/getting-started.md) · [工具参考](docs/tools-reference.md)

Antigravity Computer Use 通过统一的 Model Context Protocol (MCP) 接口，为 AI Agent 提供对原生桌面应用的低延迟控制能力，**不依赖任何第三方库、Node.js 或 Python 运行时**。按平台提供单一原生可执行文件（macOS 为 ~1.7 MB Universal2 Swift 二进制，Windows 为单一零依赖 Rust `.exe`），共享完全一致的 8 个 `cu_*` 工具契约。

默认采用 **智能分级模式（`AG_CU_INPUT_MODE=auto`）**：所有支持无障碍/UI 自动化的动作优先纯后台静默执行，不碰鼠标与焦点；仅当遇到自绘界面或拖拽/滚轮需要降级时，才启用人类操作礼让、~50ms 原子防撞车窗口（macOS `CGEventTap` / Windows `WH_MOUSE_LL`）、常驻平滑 AI 虚拟鼠标与目标屏状态胶囊，并在结束后立即归还鼠标与原前台窗口。如需绝对锁死零抢占，可配置 `AG_CU_INPUT_MODE=background`。

## 平台支持情况

| 平台 | 当前状态 | 原生后端实现 |
| :--- | :--- | :--- |
| **macOS 13.0+**（`arm64` 与 `x86_64`） | **已支持** | 单一 Swift 原生二进制，直接链接 `ApplicationServices`、`CoreGraphics`、`ScreenCaptureKit`、`Vision`、`ImageIO`、`AppKit` |
| **Windows 10/11**（`x64`） | **已支持** | 单一 Rust 原生 `.exe`，直接调用 Win32、DWM、COM `IUIAutomation`、WinRT `Windows.Media.Ocr`、`PrintWindow` + `Windows.Graphics.Capture` |

## 核心优势

- **极致轻量与超低延迟。** 直接链接操作系统原生框架（当前 macOS 13.0+ Universal2 冷启动 <15 ms，零外部运行时依赖）。
- **智能分级零打扰 + 防撞车礼让体验。** `auto` 模式下能后台绝不抢占；自绘界面或手势降级时会自动检测你的键鼠活动并礼让最多 `15s`（`AG_CU_USER_YIELD=true`，持续操作时返回 `user_busy` 自动重试而非中止会话），以 ~50ms 原子 `CGEventTap` 窗口防止抖动撞车，配合常驻平滑滑行的 Figma 风格 AI 虚拟鼠标与目标屏毛玻璃状态药丸（`AG_CU_OVERLAY=true`、`AG_CU_CURSOR_IDLE_MS`，随时按 **`Esc`** 秒停）并在结束后立即归还现场。宿主端配置 `AG_CU_INPUT_MODE=background` 可严格锁定仅允许后台交互。
- **三层省流高准感知。**
  1. **L1 原生无障碍树（`cu_ui_tree`）**：智能剪枝空容器生成紧凑 `@eN` 句柄（默认 `max_depth: 24`、最高 `40` 穿透 Electron/Chromium），控件稀疏时无缝自动触发本地 OCR（`auto_ocr: true`）。
  2. **L2 分区本地 OCR（`cu_find_text`）**：端侧识字（**0 字节图片上传**），支持 `zone` 局部裁剪（`top`、`bottom`、`left`、`right`、`top_half`、`bottom_half`），并自动为中日韩（CJK）开启 `.accurate` 防止乱码。
  3. **L3 按需窗口压缩截屏（`cu_screenshot`）**：默认只截目标窗口并硬件缩放到 `max_dim: 1280`（约 40–170 KB JPEG），支持 `@eN` Set-of-Mark 标注框（`annotate: true`）、`100px` 边缘标尺与 `200px` 内部交点坐标网格（`grid: true`）、SHA-256 去重（`skip_if_unchanged: true`）以及 `image_x`/`image_y` 自动全局坐标反算。
- **执行与观察合一。** `cu_act` 支持单次最多 20 步原子动作（`launch_app`、`click`、`type`、`key`、`double_click`、`right_click`、`move`、`scroll`、`drag`、`wait`、`focus_app`），配合 `observe_after` 可在同一次调用内直接返回更新后的界面状态，砍半交互轮次。

## 工具概览

| 工具名 | 作用 |
| :--- | :--- |
| `cu_status` | 检查系统辅助功能/录屏权限、显示器几何与缩放、前台应用、`input_mode` 与礼让/浮窗开关 |
| `cu_ui_tree` | 读取并剪枝原生无障碍树（`@eN` 句柄），控件稀疏时自动触发本地 OCR 兜底 |
| `cu_find_text` | 使用端侧 OCR 识字定位（`@tN` 句柄，支持 `zone` 分区，0 图片流量） |
| `cu_screenshot` | 窗口/屏幕/区域压缩 JPEG 截屏，支持 `@eN` 标注、`100px`/`200px` 坐标网格（`grid`）与哈希去重 |
| `cu_act` | 执行最多 20 步操作，自带人类礼让防撞车、平滑虚拟鼠标与可选 `observe_after` 验证 |
| `cu_read_element` | 读取 `@eN` 或当前聚焦控件的完整文本值、属性与可用动作 |
| `cu_clipboard` | 直接读写系统剪贴板文本 |
| `cu_window` | 聚焦、移动/调整大小、最小化或关闭窗口（严格 `background` 模式禁用 `focus`） |

## 快速开始

### 给 AI Agent 的自动安装指引

如果你是代表用户读取本仓库的 AI 智能体（如 Antigravity、Claude Code、Codex 等），或者用户对你说 *“帮我从 `https://github.com/BorrowLight-AI/antigravity-computer-use` 安装这个 computer-use 插件”*，请按以下步骤自动接入：

1. **检查系统环境**：确认当前宿主机操作系统（macOS 13.0+ 或 Windows 10/11 x64）。
2. **选择安装路径**：
   - **macOS**：
     - 若本机已有 `swiftc`：进入仓库目录运行 `./scripts/install.sh`（或 `./scripts/install.sh --universal`）。
     - 若无 `swiftc`：从 [GitHub Releases](https://github.com/BorrowLight-AI/antigravity-computer-use/releases) 下载 `antigravity-computer-use-<version>-macos-universal.tar.gz` 与 `SHA256SUMS`，校验解压后运行 `./install.sh`。
   - **Windows**：
     - 若本机已有 `cargo`：进入仓库目录运行 `powershell -NoProfile -ExecutionPolicy Bypass -File scripts\install.ps1`。
     - 若无 `cargo`：从 [GitHub Releases](https://github.com/BorrowLight-AI/antigravity-computer-use/releases) 下载 `antigravity-computer-use-<version>-windows-x64.zip` 与 `SHA256SUMS`，校验解压后运行 `.\install.ps1`。
   - **安全护栏**：**禁止**手动编辑 `~/.gemini/config/config.json`，也**不要**手动覆写正在运行中的 `ag-cu-mcp` 二进制（安装脚本已自带内容寻址命名与安全替换）。
3. **自检与权限确认**：
   - 运行 `"$(jq -r '.mcpServers["computer-use"].command' "$HOME/.gemini/config/plugins/computer-use/mcp_config.json")" --self-test`（如果在源码仓库内可加跑 `./scripts/smoke-mcp.sh --bin "$(jq -r '.mcpServers["computer-use"].command' "$HOME/.gemini/config/plugins/computer-use/mcp_config.json")"`）。也可附加 `--demo-overlay` 在屏幕上预览无焦点虚拟鼠标效果。
   - 若输出显示 `accessibility=false` 或 `screen_recording=false`，立即引导用户前往 **系统设置 → 隐私与安全性**，为 Antigravity 宿主应用开启**辅助功能**与**录屏与系统录音**权限。
4. **生效提示**：提示用户在 Antigravity 插件页面切换刷新一次 `computer-use`（或重启 Antigravity）以加载新安装的 MCP 服务。

### 方式一：直接下载预编译 Release 包（macOS，免编译工具）

1. 前往 [GitHub Releases](https://github.com/BorrowLight-AI/antigravity-computer-use/releases) 下载 `antigravity-computer-use-<version>-macos-universal.tar.gz`（或 `.zip`）与 `SHA256SUMS`。
2. 校验哈希并运行包内安装脚本：

```bash
shasum -a 256 -c SHA256SUMS
VERSION=0.1.0
tar -xzf "antigravity-computer-use-${VERSION}-macos-universal.tar.gz"
cd "antigravity-computer-use-${VERSION}-macos-universal"
./install.sh
```

### 方式二：从源码编译安装

- **macOS 13.0+**（需要 Xcode Command Line Tools）：
  ```bash
  ./scripts/install.sh --universal
  ```
- **Windows 10/11 x64**（需要 Rust 与 MSVC 构建工具）：
  ```powershell
  powershell -NoProfile -ExecutionPolicy Bypass -File scripts\install.ps1
  ```

### 开启系统隐私权限（macOS）

首次使用桌面控制前，请在 **系统设置 → 隐私与安全性** 中为启动 Antigravity 的宿主应用（或终端）开启以下两项权限：

1. **辅助功能（Accessibility）** — 用于读取无障碍树、派发键鼠事件，以及礼让/Esc 急停事件监测。
2. **录屏与系统录音（Screen & System Audio Recording）** — 用于 `ScreenCaptureKit` 截屏与本地 Vision OCR。

可随时执行以下命令自检权限与显示器配置：

```bash
"$(jq -r '.mcpServers["computer-use"].command' ~/.gemini/config/plugins/computer-use/mcp_config.json)" --self-test
```

## 架构与安全边界

```text
Antigravity Host Agent
  ├── rules/AGENTS.md               (常驻极简路由规则)
  ├── skills/computer-use/SKILL.md  (按需渐进加载 SOP 与内联速查表)
  ├── hooks.json                    (可选 PreToolUse 审计钩子，默认关闭)
  └── MCP Stdio ──▶ ag-cu-mcp (原生系统后端：macOS Swift Universal2 与 Windows Rust x64)
                      ├── L1 AX / UIA 引擎       (macOS AXUIElement / Windows COM IUIAutomation)
                      ├── L2 OCR 引擎            (Apple Vision / WinRT Windows.Media.Ocr + CJK 防乱码)
                      ├── L3 截屏引擎            (ScreenCaptureKit / PrintWindow + WGC + Set-of-Mark + 100px/200px 网格)
                      ├── InputEngine            (后台优先 + UserActivityGuard + VirtualCursorOverlay)
                      └── SafetyGuard            (拦截敏感应用、密码框与高危快捷键)
```

内置 `SafetyGuard` 默认拦截对 `SecurityAgent`、`Keychain Access`、`1Password`、`Bitwarden`、`KeePassXC`、`CredentialUIBroker` 的写入、向密码框（`AXSecureTextField` / `UIA_Password`）输入，以及高危快捷键（`cmd+q`、`cmd+option+esc`、`cmd+shift+delete`、`alt+f4`、`ctrl+alt+delete`、`win+l`、`shift+delete`），仅在用户明确授权并传入 `confirmed: true` 时放行。

## 文档导航

- [文档中心](docs/README.md) — 完整文档索引。
- [快速开始与安装指南](docs/getting-started.md) — Release 与源码安装、权限开启、环境变量开关、更新与排障。
- [MCP 工具参考](docs/tools-reference.md) — 8 个工具的参数契约、坐标系说明、`observe_after` 与防撞车机制。
- [开发与构建指南](docs/development.md) — TDD 测试流程（29 项测试）、Universal2 构建、打包发布与 CI 检查。
- [更新日志](CHANGELOG.md) — 版本变更记录。

## 参与贡献

欢迎提交 Issue 与 PR（也非常欢迎贡献 Windows 后端实现！）。请在贡献前阅读 [CONTRIBUTING.md](CONTRIBUTING.md) 与[行为准则](CODE_OF_CONDUCT.md)；安全漏洞请通过 [SECURITY.md](SECURITY.md) 说明的私密渠道上报。

## 许可证

本项目基于 [Apache License 2.0](LICENSE) 开源。
