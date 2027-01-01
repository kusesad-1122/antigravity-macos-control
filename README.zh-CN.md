<div align="center">

<img src="assets/banner.jpg" width="100%" alt="macOS Control MCP 封面图" />

<br />

# macOS Control MCP

**面向任意 AI Agent 的独立自包含、零外部依赖、不抢鼠标不抢焦点的 macOS 原生桌面控制与后台无障碍 MCP 服务器。**

[![CI](https://github.com/kusesad-1122/macos-control-mcp/actions/workflows/ci.yml/badge.svg)](https://github.com/kusesad-1122/macos-control-mcp/actions/workflows/ci.yml)
[![平台: macOS](https://img.shields.io/badge/platform-macOS-0F172A?logo=apple)](https://www.apple.com/macos/)
[![Swift](https://img.shields.io/badge/native-Swift-F05138?logo=swift&logoColor=white)](native/)
[![Node.js](https://img.shields.io/badge/node-%3E%3D20-339933?logo=node.js&logoColor=white)](package.json)
[![MCP: stdio](https://img.shields.io/badge/MCP-stdio-7C3AED)](#接入任意-ai-agent)
[![外部依赖: 0](https://img.shields.io/badge/dependencies-0-2563EB)](#架构总览)
[![开源协议: MIT](https://img.shields.io/badge/license-MIT-10B981)](LICENSE)

[English](README.md) | 简体中文

</div>

---

## 核心亮点

传统的 macOS 桌面自动化方案要么疯狂抢占鼠标光标和前台焦点、打断用户正常工作，要么每一步都截大图烧掉海量视觉 Token，要么反复拉起 AppleScript 子进程导致极高延迟。

**macOS Control MCP** 可直接接入**任意支持 stdio MCP 协议的 AI Agent**（如 Claude Code、Codex、Cursor、Windsurf、Grok Build、Antigravity 等）：

- **零外部守护进程、零第三方依赖** — 将所有原生 macOS 控制与无障碍观察能力统一整合进一套模块化 Swift 源码（`native/*.swift` → `bin/antigravity-macos-driver`），搭配零依赖 Node.js ESM MCP 服务端（`server/*.mjs`）。克隆后一条命令即可编译使用。
- **真正不抢鼠标、不抢前台焦点** — 通过 macOS SkyLight 后台投递管线（`SLEventPostToPid` + 无抬升焦点切换 + `SLSEventAuthenticationMessage` 键盘认证信封）直接将点击、右键、滚轮、拖拽、快捷键与输入投递到后台目标窗口，并自动识别路由远程 XPC 弹窗（如 `NSOpenPanel` / `NSSavePanel` 与 `AXSheet`）。Agent 在后台操作应用时，你的主屏幕鼠标和当前输入窗口纹丝不动。
- **无障碍优先、极低 Token 消耗** — 单次 `AXUIElementCopyMultipleAttributeValues` 批量抓取属性与子节点，默认 `max_depth=30` 直达 Electron/Chromium 深层侧边栏，`AXVisibleRows` 优先策略避免 3,000+ 行大表格卡死，支持惰性动作 IPC、`root_token` 子树局部扫描、`compact` 精简模式、默认零宽高离屏元素过滤与防过期 `element_token`（`sN:eM`）。截图默认关闭，仅按需开启。
- **修复 macOS 26+ 截图黑屏与超时** — 在 macOS 26+ 上优先走 `/usr/sbin/screencapture` 并在临时文件删除前通过 `CGImageSource` 开启 `kCGImageSourceShouldCacheImmediately: true` 急切解码，避开旧版 `CGDisplayCreateImage` / `CGWindowListCreateImage` 经过 ReplayKit 造成的 9s+ 阻塞与纯黑帧；macOS 26 以下版本仍走高速进程内 CG 截图，并内置纯黑帧检测回退。
- **单文件统一持久化记忆** — 在专属单文件（`~/Library/Application Support/antigravity-macos-control/memory.json`，`0600` 权限原子写入）中自动沉淀应用别名与 `bundle_id`、脱敏 URL、应用 AX 画像（`needs_enhanced_ax`、`recommended_max_depth`）、非敏感控件定位器（`needs_fallback_click`）及多步操作工作流。绝不保存输入文本、密码、`AXValue` 或 URL 查询参数。
- **内置系统级降级兜底** — 传入 `degrade: true` 时，可无缝回退至 macOS 自带系统工具（`osascript`、`open`、`pbcopy`/`pbpaste`、`defaults`、`shortcuts`），全程使用安全参数数组，无需额外安装任何第三方 CLI。

---

## 架构总览

```text
任意 MCP 宿主（Claude Code / Codex / Cursor / Grok Build / Antigravity）
   │  MCP over stdio（JSON-RPC 2.0：支持换行与 Content-Length 帧、原生多模态 text+image）
   ▼
server/mcp-server.mjs  （零第三方依赖 Node.js ESM）
   ├── server/tools.mjs          暴露 4 个 MCP 工具：macos_control / macos_inspect / macos_element / macos_wait
   ├── server/engine-client.mjs  参数校验、记忆命中与过期自愈、批量编排
   ├── server/driver-client.mjs  按需常驻 stdio NDJSON 通信 + 超时自恢复
   ├── server/memory-store.mjs   统一 0600 原子持久化记忆（~/Library/Application Support/antigravity-macos-control/memory.json）
   └── server/fallback.mjs       可选内置系统降级（osascript / open / pbcopy / defaults / shortcuts）
         │
         ▼  常驻 stdio NDJSON 通道（<0.3 ms 往返）
bin/antigravity-macos-driver  （由模块化 native/*.swift 编译生成）
   ├── native/Core.swift              高速 UTF-8 JSON 编码、TCC 权限缓存、零睡眠 RunLoop、AX 基础原语
   ├── native/AppWindow.swift         proc_listallpids 增量进程注册表、多屏窗口分屏、AXMenu 菜单点击
   ├── native/SkyLight.swift          SLEventPostToPid、无抬升焦点切换、窗口坐标盖章、极速远程 XPC 路由
   ├── native/Input.swift             缓存式 UCKeyTranslate 布局、UTF-16 分块输入、前台 HID 与后台投递
   ├── native/AXTree.swift            4 线程并发层级 BFS、谓词下推、AXVisibleRows 优先遍历与防过期快照
   ├── native/SystemAndCapture.swift  macOS 26+ 急切解码 CLI 截屏 + 旧系统进程内 CG + 黑帧回退、应用/偏好/诊断
   ├── native/Overlay.swift           无焦点穿透式动画虚拟光标与可选脉冲环覆盖层
   ├── native/SelfTest.swift          148 项无头 CI 安全的原生自检（--self-test）
   └── native/main.swift              缓冲 C getline NDJSON 主循环 + 每请求 autoreleasepool + 原生批量执行
```

> **向后兼容说明**：GitHub 仓库已从 `antigravity-macos-control` 重命名为 `macos-control-mcp`（GitHub 会自动重定向旧地址）。为避免破坏现有 TCC 授权、脚本与本地宿主配置，内部二进制名（`bin/antigravity-macos-driver`）、MCP `serverInfo.name`、`plugin.json` 的 `name`、环境变量前缀（`ANTIGRAVITY_MACOS_*`）及记忆文件路径（`~/Library/Application Support/antigravity-macos-control/memory.json`）暂保持不变。

---

## 与传统方案对比

| 能力维度 | macOS Control MCP | AppleScript / `osascript` | 纯截图 + 视觉模型（VLM） | 前台 HID 模拟（`pyautogui` / `cliclick`） |
| --- | --- | --- | --- | --- |
| **执行延迟** | **0.2–3 ms**（常驻原生引擎） | 每次子进程 250–900 ms | 1,500–4,000+ ms（截图 + 识图） | 15–120 ms |
| **不抢用户物理鼠标** | **支持**（SkyLight 后台投递 + `preserve_cursor`） | 部分支持（点击仍会移动鼠标） | 不支持 | 不支持 |
| **后台无抢焦操控窗口** | **支持**（无抬升焦点 + 同应用多窗口安全切换） | 能力有限 | 不支持 | 不支持 |
| **远程 XPC 面板（`NSOpenPanel` / `AXSheet`）** | **自动识别并路由** | 极不稳定 | 坐标脆弱 | 必须抢占前台 |
| **Electron / Chromium 深层 UI** | **支持**（自动 `AXManualAccessibility` + `max_depth=30`） | 较差 | 纯像素识别（高 Token） | 盲点坐标 |
| **防界面变化误操作** | **支持**（`STALE_ELEMENT_TOKEN` + `AX_NO_TEXT_TARGET`） | 无 | 无 | 无 |
| **日常操作需要录屏权限** | **不需要**（仅截图时按需使用） | 不需要 | 始终需要 | 不需要 |
| **外部运行时依赖** | **零依赖**（仓库内置 Swift 源码一键编译） | 无 | 视觉模型链路 | Python / Homebrew 工具链 |

---

## 实测延迟数据

在 macOS 实机上通过完整 MCP 工具调用链（`server/mcp-server.mjs` → `bin/antigravity-macos-driver`，常驻热态，5–10 次中位数）实测：

| 操作 | 中位数延迟 | 最低延迟 | 说明 |
| --- | ---: | ---: | --- |
| `driver.request("ping")` | **0.04 ms** | 0.03 ms | 常驻 NDJSON 往返（驱动内仅 `0.011 ms`） |
| `macos_control({ action: "clipboard.get" })` | **0.20 ms** | 0.08 ms | 原生 `NSPasteboard` 读取 |
| `macos_control({ action: "screen.info" })` | **0.27 ms** | 0.17 ms | 显示器列表、可用区域与光标位置 |
| `macos_control({ action: "app.frontmost" })` | **0.28 ms** | 0.11 ms | 零睡眠 RunLoop 实时刷新的前台应用 |
| `driver.request("app.list")` | **0.31 ms** | 0.19 ms | `proc_listallpids` 增量同步 + 进程元数据缓存 |
| `macos_inspect({ mode: "ax_windows", bundle_id: "com.apple.finder" })` | **2.04 ms** | 1.61 ms | 批量 AX 窗口标题、几何与 `window_id` |
| `macos_inspect({ mode: "desktop_state" })` | **2.11 ms** | 1.55 ms | 单次调用获取完整桌面全局状态（4 合 1） |
| `macos_inspect({ mode: "find_elements", role: "AXButton" })` | **75.01 ms** | 69.28 ms | 投影下推 + 4 线程并发 BFS 检索 Electron 窗口按钮 |
| `macos_inspect({ mode: "window_state", interactive_only: true, compact: true })` | **163.06 ms** | 129.02 ms | 30 层深度遍历 + 精简输出（实机 Electron 窗口） |
| `macos_inspect({ mode: "screenshot", max_width: 1280 })` | **104–423 ms** | 83.97 ms | macOS 26 以下进程内 CG（`104–186 ms`）；macOS 26.7.3 急切解码 `screencapture`（窗口 `~227 ms` / 桌面 `~423 ms`） |

> 提示：传入 `root_token` 对弹窗、`AXSheet` 或侧边栏做局部扫描时，通常可在 `< 20 ms` 内返回，且不会使父窗口快照过期。

---

## 快速开始

### 环境要求

- **macOS**（Apple Silicon 或 Intel）
- **Xcode Command Line Tools**（用于 `swiftc` 编译，可执行 `xcode-select --install` 安装）
- **Node.js >= 20**

### 通用编译与自检

```bash
git clone https://github.com/kusesad-1122/macos-control-mcp.git
cd macos-control-mcp
./scripts/install.sh --no-link
```

`--no-link` 会编译 `native/*.swift` 生成 `bin/antigravity-macos-driver`、执行全部 `148` 项原生 `--self-test` 自检并运行 `scripts/doctor.mjs`，不会写入任何特定宿主的插件目录。

> 如使用 Antigravity，直接运行 `./scripts/install.sh`（不带 `--no-link`）即可自动软链接到 `~/.gemini/config/plugins/antigravity-macos-control`。

---

## 接入任意 AI Agent

将下方示例中的 `/ABS/PATH/TO/macos-control-mcp` 替换为实际克隆路径（如果宿主应用环境变量精简，可将 `node` 替换为 `command -v node` 输出的绝对路径）。

### 通用 MCP JSON 配置（Claude Code / Cursor / Windsurf / Cline 等）

```json
{
  "mcpServers": {
    "macos_control": {
      "command": "node",
      "args": ["/ABS/PATH/TO/macos-control-mcp/server/mcp-server.mjs"]
    }
  }
}
```

### TOML 配置（Grok Build `~/.grok/config.toml` / Codex `~/.codex/config.toml`）

```toml
[mcp_servers.macos_control]
command = "node"
args = ["/ABS/PATH/TO/macos-control-mcp/server/mcp-server.mjs"]
startup_timeout_sec = 30
tool_timeout_sec = 60
```

### Antigravity 插件一键安装

```bash
./scripts/install.sh
```

安装完成后重启 Antigravity，4 个 MCP 工具与内置 Skill 即刻生效。

### 可选 Skill 挂载

若宿主支持 `SKILL.md` 技能目录，可将 `skills/antigravity-macos-control` 软链接到宿主技能目录（例如 `~/.grok/skills/`）。

### 卸载

```bash
./scripts/uninstall.sh                  # 移除 Antigravity 插件软链接（保留记忆文件）
./scripts/uninstall.sh --purge-memory   # 同时删除 ~/Library/Application Support/antigravity-macos-control
```

---

## macOS 系统权限指南

| 权限项 | 是否必需 | 设置路径 | 用途 |
| --- | --- | --- | --- |
| **辅助功能（Accessibility）** | **必需** | **系统设置 → 隐私与安全性 → 辅助功能** | 读取无障碍树、后台点击/输入/滚轮、窗口分屏与移动、菜单点击 |
| **屏幕录制（Screen Recording）** | **可选** | **系统设置 → 隐私与安全性 → 录屏与系统录音** | 仅在显式调用 `mode: "screenshot"` 或 `include_screenshot: true` 时需要 |

### 权限排错建议

1. **优先给宿主应用授权**：在“辅助功能”中勾选启动该 MCP 服务的宿主应用（如 **Claude**、**Cursor**、**Grok Build**、**Antigravity**，在终端跑测试时同时勾选 **终端 / iTerm**）。
2. **重新编译驱动后**：macOS TCC 权限与代码签名绑定，由已授权的宿主应用拉起驱动时会自动继承信任，无需反复重授权；若曾手动单独添加驱动二进制文件，重新编译后可在辅助功能列表中取消勾选再重新勾选一次。
3. **macOS 26+ 截图黑屏或超时**：已在 `native/SystemAndCapture.swift` 中修复；拉取最新代码后执行 `npm run build` 即可生效。
4. **随时自检**：
   ```bash
   npm run doctor
   ```
   或在任意 Agent 中调用 `macos_control({ action: "engine.doctor" })`。

---

## 暴露的 4 个 MCP 工具

### 1. `macos_control`（默认 eager 加载）

高速桌面控制 + SkyLight 后台无抢鼠模式 + 批量编排 + 统一持久化记忆：

- **不抢鼠标的后台模式**：对 `mouse.click` / `mouse.move` / `mouse.drag` / `mouse.scroll` / `key.press` / `key.down` / `key.up` / `text.type` / `text.set` 传入 `background: true` 或目标标识（`app`、`bundle_id`、`pid`、`window_id`、`window_title`、`window_index`）时，自动通过 SkyLight 直接投递到目标窗口，**物理鼠标 0 像素移动、不抢前台焦点**，并自动识别路由 `NSOpenPanel`/`NSSavePanel` 等远程 XPC 面板。
- **前台光标恢复保护**：前台全局 HID 鼠标操作及前台 `batch` 支持 `preserve_cursor: true`，执行完毕后自动恢复用户原光标位置。
- **应用与窗口**：`app.open`、`app.activate`、`app.quit`（强制显式指定目标，绝不隐式关闭当前前台应用）、`app.list`、`app.frontmost`、`window.list`、`window.list.ax`、`window.action`（`left-half`、`right-half`、`top-half`、`bottom-half`、`maximize`、`center`、`fullscreen`）、`window.move`、`window.resize`。
- **系统能力**：`browser.open`、`spotlight`、`clipboard.get`、`clipboard.set`、`settings.read`/`write`/`delete`（`CFPreferences`）、`menu.click`、`shortcut.list`、`shortcut.run`、`screen.info`、`ax.info`、`ax.prompt`、`sleep`、**`quick`**（零开销中英文确定性短指令，支持重复滚动与危险组合键拦截）、**`batch`**（支持 `element`/`element.<act>` + `"$last"` 令牌串联、`quick` 与 `sleep`）、`engine.doctor`。
- **操作即观察与虚拟光标**：支持 `return_state: "focused" | "compact" | "diff"`（可配 `settle_ms`）在同一次调用中直接返回动作后的 UI 变化，支持可选 `indicator: true` 脉冲环；默认开启穿透式动画虚拟光标（设 `ANTIGRAVITY_MACOS_VIRTUAL_CURSOR=0` 可关闭）。
- **持久化记忆与工作流**：`memory.list`、`memory.forget`、`memory.clear`、**`workflow.list`**、**`workflow.save`**、**`workflow.replay`**（基于实时 `locator` 回放，支持弹窗动画重试）。
- **内置系统降级**：传入 `degrade: true` 可在原生引擎失败时自动回退到 macOS 内置工具（`osascript`/`open`/`pbcopy`/`defaults`/`shortcuts`）。

```json
{
  "action": "batch",
  "background": true,
  "app": "TextEdit",
  "ops": [
    { "action": "key.press", "combo": "cmd+a" },
    { "action": "key.press", "combo": "delete" },
    { "action": "text.type", "text": "在后台静默输入，完全不抢前台焦点和鼠标！" }
  ]
}
```

### 2. `macos_inspect`（默认 eager 加载）

零抢焦观察层：

- `desktop_state` — 单次调用返回显示器、光标、实时前台应用、全部运行应用与窗口列表。
- `window_state` — 批量抓取结构化 AX 树，返回 `snapshot_id`、防过期 `element_token`（`sN:eM`）、窗口几何与当前焦点元素（默认 `max_depth=30`）。支持 `interactive_only`、`compact`、`visible_only`、`region: { x, y, w, h }`、`root_token`、`include_zero_size` 与 `enable_enhanced_ax`。
- `find_elements` — 按 `query` / `role` 过滤检索 UI 元素并惰性查询动作，极大降低 IPC 与 Token 开销。
- `ax_windows` — 通过 AX 获取窗口标题与 `window_id`（无录屏权限也可用）。
- `screenshot` — 显式按需捕获窗口或屏幕图像，通过原生 MCP 多模态 `image` 块返回。

### 3. `macos_element`（默认 eager 加载）

基于 `element_token`（如 `s1:e12`）**或实时 `locator`**（`{ role, title, label, description, identifier, subrole, query, depth }` + 目标，免前置快照、焦点元素 `<1 ms` 直达）的后台元素级交互：

- **原生 AX 动作**：`press`、`set_value`（支持 `append` 与回读校验）、`focus`、`show_menu`、`confirm`、`cancel`、`increment`、`decrement`、`scroll_into_view`、`open`、`pick`、`raise`、`custom`、`read`。
- **后台 SkyLight 手势**：`hover`（`AXShowAlternateUI` + 后台 `mouseMoved`）、`double_click`、`scroll`（`dy`、`dx`）。
- **防过期令牌保护**：界面重抓或元素失效后拒绝执行并返回 `STALE_ELEMENT_TOKEN`。
- **智能后台 `fallback_click`**：当自定义控件不支持 `AXPress`/`AXShowMenu` 或拒绝 `AXValue` 时，`fallback_click: true` 默认走 `delivery: "background"`（SkyLight 后台投递，绝不抢鼠抢焦），并在 `memory.json` 自动记录 `needs_fallback_click: true`，下次操作同一控件自动生效（传入 `fallback_click: false` 可关闭，OpenGL/Metal 画面可显式传 `delivery: "foreground"`）。

### 4. `macos_wait`（默认 lazy 按需加载）

确定性条件轮询等待，告别盲目 `sleep`：
- `app_running`、`app_frontmost`、`window_appears`、`window_disappears`、`element_appears`（命中即刻返回可用 `element_token`）、`element_disappears`、`clipboard_changes`。

---

## 统一持久化记忆与隐私保护

所有学习到的上下文都统一保存在单文件中：

```text
~/Library/Application Support/antigravity-macos-control/memory.json   （0600 权限，原子写入）
```

支持通过环境变量自定义路径：
- `ANTIGRAVITY_MACOS_HOME` — 数据目录（默认 `~/Library/Application Support/antigravity-macos-control`）
- `ANTIGRAVITY_MACOS_MEMORY` — 指定 `memory.json` 完整路径
- `ANTIGRAVITY_MACOS_DRIVER` — 指定原生 Swift 驱动二进制路径

**隐私与安全承诺**：
- 绝不存储任何用户输入文本（`text.type` / `text.set`）、`AXValue`、密码框内容或剪贴板数据。
- 所有记住的 URL 自动剥离查询参数与锚点（`https://host/path?token=xyz#frag` → `https://host/path`）。
- 自动过滤临时远程 XPC 服务进程，不污染应用记忆。
- 可随时通过 `memory.list` / `memory.forget` / `memory.clear` 查看或清理。

---

## 工具加载模式切换

默认使用 `core-eager` 模式（3 个核心工具常驻，`macos_wait` 按需加载以节省上下文 Token），可按需切换：

```bash
npm run tool-loading:core-eager   # 默认：3 个核心工具 eager，macos_wait lazy
npm run tool-loading:eager        # 4 个工具全部 eager
npm run tool-loading:lazy         # 4 个工具全部按需 lazy 加载
```

---

## 开发与测试

```bash
npm run build         # 编译 native/*.swift -> bin/antigravity-macos-driver
npm run self-test     # 运行 148 项原生 Swift 自检（无需 TCC 权限）
npm run test:unit     # 运行协议、记忆、fast-path 与 MCP 服务端单元测试（适用于无头 CI）
npm test              # 运行全量测试（含真实 macOS 后台窗口、XPC 面板与大表格实机集成测试）
npm run doctor        # 检查原生驱动、权限、SkyLight SPI 与 MCP 握手
```

> 提示：如果当前 Shell 启用了会剥离父进程 TCC 信任的 CLI 包装器（如 `rtk`），请直接运行 `node --test tests/*.test.mjs` 和 `node scripts/doctor.mjs`。

---

## 开源协议

[MIT](LICENSE)
