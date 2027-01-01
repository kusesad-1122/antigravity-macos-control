<div align="center">

<img src="assets/banner.jpg" width="100%" alt="macOS Control MCP banner" />

<br />

# macOS Control MCP

**Self-contained, zero-dependency macOS desktop control & zero-hijack background Accessibility MCP server for any AI agent.**

[![CI](https://github.com/kusesad-1122/macos-control-mcp/actions/workflows/ci.yml/badge.svg)](https://github.com/kusesad-1122/macos-control-mcp/actions/workflows/ci.yml)
[![Platform: macOS](https://img.shields.io/badge/platform-macOS-0F172A?logo=apple)](https://www.apple.com/macos/)
[![Swift](https://img.shields.io/badge/native-Swift-F05138?logo=swift&logoColor=white)](native/)
[![Node.js](https://img.shields.io/badge/node-%3E%3D20-339933?logo=node.js&logoColor=white)](package.json)
[![MCP: stdio](https://img.shields.io/badge/MCP-stdio-7C3AED)](#connect-from-any-ai-agent)
[![Dependencies: Zero](https://img.shields.io/badge/dependencies-0-2563EB)](#architecture)
[![License: MIT](https://img.shields.io/badge/license-MIT-10B981)](LICENSE)

English | [简体中文](README.zh-CN.md)

</div>

---

## Why macOS Control MCP?

Traditional desktop automation either hijacks your mouse cursor and foreground window, burns thousands of vision tokens taking screenshots every turn, or crawls through AppleScript subprocesses.

**macOS Control MCP** works with **any stdio MCP client** — Claude Code, Codex, Cursor, Windsurf, Grok Build, Antigravity, or custom agent harnesses:

- **Zero external daemons or dependencies** — One self-contained modular Swift native engine (`native/*.swift` → `bin/antigravity-macos-driver`) plus a zero-dependency Node.js ESM MCP server (`server/*.mjs`). Clone, build, and attach to any agent in minutes.
- **Zero cursor hijack & zero focus steal** — Background pointer, scroll, drag, keyboard, and typing operations route directly to the target window via macOS SkyLight (`SLEventPostToPid` + focus-without-raise + `SLSEventAuthenticationMessage`), including automatic detection and routing for remote XPC panels (`NSOpenPanel` / `NSSavePanel` / `AXSheet`). Keep working in your active window while agents drive background apps.
- **Accessibility-first, low-token observation** — Batched `AXUIElementCopyMultipleAttributeValues` tree walking (default `max_depth=30` for deep Electron/Chromium apps), `AXVisibleRows`-first table traversal (no 3,000-row stalls), lazy action IPC, `root_token` subtree scoping, `compact` mode, zero-size clipping exclusion, and stale-protected `element_token`s (`sN:eM`). Screenshots are strictly opt-in.
- **Reliable macOS 26+ capture** — On macOS 26+, screenshot capture routes through `/usr/sbin/screencapture` with eager `CGImageSource` decoding (`kCGImageSourceShouldCacheImmediately: true`) before temp-file cleanup, avoiding ReplayKit stalls and uniform black frames from legacy `CGDisplayCreateImage` / `CGWindowListCreateImage`. Older macOS releases stay on the fast in-process CG path with automatic uniform-black-frame fallback.
- **Self-learning unified memory** — Automatically remembers app aliases/bundle IDs, sanitized URLs, per-app AX profiles (`needs_enhanced_ax`, `recommended_max_depth`), non-sensitive UI element locators (`needs_fallback_click`), and multi-step workflows in a single `0600` file. Never stores typed text, passwords, `AXValue`, or URL query strings.
- **Built-in macOS degradation** — Passing `degrade: true` transparently falls back to stock macOS utilities (`osascript`, `open`, `pbcopy`/`pbpaste`, `defaults`, `shortcuts`) with safe argv passing when needed.

---

## Architecture

```text
Any MCP-Compatible AI Agent (Claude Code / Codex / Cursor / Grok Build / Antigravity)
   │  MCP over stdio (JSON-RPC 2.0: newline + Content-Length framing, multimodal text+image)
   ▼
server/mcp-server.mjs  (Zero-dependency Node.js ESM)
   ├── server/tools.mjs          4 MCP tools: macos_control, macos_inspect, macos_element, macos_wait
   ├── server/engine-client.mjs  Action validation, memory hints, stale self-healing, batch orchestration
   ├── server/driver-client.mjs  Persistent on-demand stdio NDJSON transport + timeout/respawn recovery
   ├── server/memory-store.mjs   Unified 0600 atomic memory (~/Library/Application Support/antigravity-macos-control/memory.json)
   └── server/fallback.mjs       Optional built-in macOS fallback (osascript / open / pbcopy / defaults / shortcuts)
         │
         ▼  Persistent stdio NDJSON (<0.3 ms round trip)
bin/antigravity-macos-driver  (Compiled from modular native/*.swift)
   ├── native/Core.swift              Fast UTF-8 JSON emitter, cached TCC checks, zero-sleep RunLoop, AX primitives
   ├── native/AppWindow.swift         proc_listallpids LiveAppRegistry, multi-display tiling, AXMenu-aware menu click
   ├── native/SkyLight.swift          SLEventPostToPid, focus-without-raise, window stamping, fast remote XPC routing
   ├── native/Input.swift             Cached UCKeyTranslate layouts, chunked Unicode typing, HID + background input
   ├── native/AXTree.swift            4-worker concurrent BFS, projection pushdown, AXVisibleRows-first, snapshot store
   ├── native/SystemAndCapture.swift  macOS 26+ eager CLI capture + pre-26 in-process CG + black-frame fallback, apps, prefs
   ├── native/Overlay.swift           Click-through floating virtual cursor & optional pulse ring overlay
   ├── native/SelfTest.swift          148 headless-safe native self-tests (--self-test)
   └── native/main.swift              Buffered C getline NDJSON loop + per-request autoreleasepool + native batch
```

> **Backward compatibility:** The repository was renamed from `antigravity-macos-control` to `macos-control-mcp`. Internal identifiers (`bin/antigravity-macos-driver`, `serverInfo.name`, `plugin.json` `name`, `ANTIGRAVITY_MACOS_*` env vars, and `~/Library/Application Support/antigravity-macos-control/memory.json`) are intentionally kept unchanged so existing TCC grants, scripts, and agent configs continue working without breakage. GitHub automatically redirects the old repository URL.

---

## Comparison vs. Traditional Approaches

| Capability | macOS Control MCP | AppleScript / `osascript` | Screenshot + Vision Only | Foreground HID (`pyautogui` / `cliclick`) |
| --- | --- | --- | --- | --- |
| **Control latency** | **0.2–3 ms** (persistent native driver) | 250–900 ms per subprocess | 1,500–4,000+ ms (capture + VLM) | 15–120 ms |
| **Leaves user cursor untouched** | **Yes** (SkyLight `SLEventPostToPid` + `preserve_cursor`) | Partial (clicks still move cursor) | No | No |
| **Drives background windows without focus steal** | **Yes** (focus-without-raise + multi-window safe switching) | Limited | No | No |
| **Remote XPC dialogs (`NSOpenPanel` / `AXSheet`)** | **Auto-routed** | Unreliable | Fragile coordinates | Requires foreground activation |
| **Deep Electron / Chromium UI trees** | **Yes** (auto `AXManualAccessibility` + `max_depth=30`) | Poor | Pixel-only (high tokens) | Blind coordinates |
| **Stale UI protection** | **Yes** (`STALE_ELEMENT_TOKEN` + `AX_NO_TEXT_TARGET`) | No | No | No |
| **Screen Recording required for routine work** | **No** (opt-in screenshots only) | No | Always required | No |
| **External runtime dependencies** | **Zero** (built from included Swift source) | None | Vision pipeline | Python / Homebrew binaries |

---

## Measured Latency Benchmarks

Measured end-to-end through the MCP tool handler (`server/mcp-server.mjs` → `bin/antigravity-macos-driver`) on macOS (warm persistent driver, median of 5–10 runs):

| Operation | Median | Min | Notes |
| --- | ---: | ---: | --- |
| `driver.request("ping")` | **0.04 ms** | 0.03 ms | Persistent NDJSON round trip (`0.011 ms` in-driver) |
| `macos_control({ action: "clipboard.get" })` | **0.20 ms** | 0.08 ms | Native `NSPasteboard` read |
| `macos_control({ action: "screen.info" })` | **0.27 ms** | 0.17 ms | Active displays, visible frame, cursor |
| `macos_control({ action: "app.frontmost" })` | **0.28 ms** | 0.11 ms | Live `NSWorkspace` via zero-sleep RunLoop drain |
| `driver.request("app.list")` | **0.31 ms** | 0.19 ms | Incremental `proc_listallpids` + `LiveAppRegistry` |
| `macos_inspect({ mode: "ax_windows", bundle_id: "com.apple.finder" })` | **2.04 ms** | 1.61 ms | Batched AX window metadata + `window_id` |
| `macos_inspect({ mode: "desktop_state" })` | **2.11 ms** | 1.55 ms | Full desktop state (`screen` + `frontmost` + `apps` + `windows`) in 1 batch |
| `macos_inspect({ mode: "find_elements", role: "AXButton" })` | **75.01 ms** | 69.28 ms | Projection-pushdown + 4-worker concurrent BFS on live Electron window |
| `macos_inspect({ mode: "window_state", interactive_only: true, compact: true })` | **163.06 ms** | 129.02 ms | Deep tree walk (`max_depth=30`) + compact output on live Electron window |
| `macos_inspect({ mode: "screenshot", max_width: 1280 })` | **104–423 ms** | 83.97 ms | Pre-26: in-process CG (`104–186 ms`); macOS 26.7.3: eager `screencapture` decode (`~227 ms` window / `~423 ms` desktop) |

> Tip: Using `root_token` to scope `window_state` / `find_elements` to a single dialog, `AXSheet`, or sidebar typically completes in `< 20 ms` without invalidating the parent window snapshot.

---

## Quick Start

### Prerequisites

- **macOS** (Apple Silicon or Intel)
- **Xcode Command Line Tools** (`xcode-select --install` for `swiftc`)
- **Node.js >= 20**

### Build & Self-Test (Universal)

```bash
git clone https://github.com/kusesad-1122/macos-control-mcp.git
cd macos-control-mcp
./scripts/install.sh --no-link
```

`--no-link` compiles `native/*.swift` into `bin/antigravity-macos-driver`, runs all `148` native `--self-test` checks, and verifies the MCP server via `scripts/doctor.mjs` without symlinking into any host-specific plugin directory.

> Omit `--no-link` (`./scripts/install.sh`) if you also want to symlink into Antigravity's plugin folder (`~/.gemini/config/plugins/antigravity-macos-control`).

---

## Connect from Any AI Agent

Replace `/ABS/PATH/TO/macos-control-mcp` with your cloned directory path (and use the full path from `command -v node` if your host app runs with a minimal `PATH`).

### Standard MCP JSON (Claude Code / Cursor / Windsurf / Cline / Generic Clients)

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

### TOML (Grok Build `~/.grok/config.toml` / Codex `~/.codex/config.toml`)

```toml
[mcp_servers.macos_control]
command = "node"
args = ["/ABS/PATH/TO/macos-control-mcp/server/mcp-server.mjs"]
startup_timeout_sec = 30
tool_timeout_sec = 60
```

### Antigravity Plugin (One-Command Auto-Discovery)

```bash
./scripts/install.sh
```

Restart Antigravity after installation so the 4 MCP tools and built-in skill load cleanly.

### Optional Skill Attachment

For agents that support `SKILL.md` instruction packs, symlink `skills/antigravity-macos-control` into your agent's skills directory (for example `~/.grok/skills/`).

### Uninstall

```bash
./scripts/uninstall.sh                  # Unlinks Antigravity plugin symlink (keeps memory.json)
./scripts/uninstall.sh --purge-memory   # Also deletes ~/Library/Application Support/antigravity-macos-control
```

---

## macOS Permissions Guide

| Permission | Required? | Where to Grant | Purpose |
| --- | --- | --- | --- |
| **Accessibility** | **Yes** | **System Settings → Privacy & Security → Accessibility** | Reading Accessibility trees, clicking/typing/scrolling, window placement, menu clicks, background SkyLight delivery |
| **Screen Recording** | **Optional** | **System Settings → Privacy & Security → Screen & System Audio Recording** | Only required when explicitly passing `mode: "screenshot"` or `include_screenshot: true` |

### Tips & Troubleshooting

1. **Grant Accessibility to the host app**: Add the host app launching the MCP server (e.g., **Claude**, **Cursor**, **Grok Build**, **Antigravity**, and **Terminal** / **iTerm** when running CLI tests).
2. **After rebuilding the native driver**: macOS TCC ties permissions to code signatures. Because `bin/antigravity-macos-driver` inherits trust from its host process, granting Accessibility to the host app avoids re-prompting on every rebuild. If you added the binary directly, toggle it off and back on in Accessibility settings after rebuilding.
3. **macOS 26+ black screenshot or timeout**: Fixed in `native/SystemAndCapture.swift` — pull latest and run `npm run build` so `bin/antigravity-macos-driver` uses the eager `/usr/sbin/screencapture` decode path on macOS 26+.
4. **Check status anytime**:
   ```bash
   npm run doctor
   ```
   Or via MCP: `macos_control({ action: "engine.doctor" })`.

---

## Exposed MCP Tools

### 1. `macos_control` (eager by default)

Direct macOS actions + non-hijacking SkyLight background input + batching + unified memory:

- **Non-hijacking background input**: Pass `background: true` OR any target (`app`, `bundle_id`, `pid`, `window_id`, `window_title`, `window_index`) on `mouse.click`, `mouse.move`, `mouse.drag`, `mouse.scroll`, `key.press`, `key.down`, `key.up`, `text.type`, or `text.set`. Events are delivered straight to the target window via SkyLight without moving the physical cursor or stealing focus (including remote XPC `NSOpenPanel`/`NSSavePanel` dialogs).
- **Foreground cursor preservation**: Pass `preserve_cursor: true` on foreground global HID `mouse.click` / `mouse.drag` / `mouse.scroll` (or foreground `batch`) to snap the cursor back immediately afterward.
- **Apps & Windows**: `app.open`, `app.activate`, `app.quit` (explicit target required — never closes the frontmost app implicitly), `app.list`, `app.frontmost`, `window.list`, `window.list.ax`, `window.action` (`left-half`, `right-half`, `top-half`, `bottom-half`, `maximize`, `center`, `fullscreen`), `window.move`, `window.resize`.
- **System & Productivity**: `browser.open`, `spotlight`, `clipboard.get`, `clipboard.set`, `settings.read`/`write`/`delete` (`CFPreferences`), `menu.click`, `shortcut.list`, `shortcut.run`, `screen.info`, `ax.info`, `ax.prompt`, `sleep`, **`quick`** (zero-overhead deterministic English/Chinese short commands with recent-scroll repeat and dangerous-chord guards), **`batch`** (supports `element`/`element.<act>` with `"$last"` token chaining, `quick`, and `sleep`), `engine.doctor`.
- **Fast act + observe & visual cursor**: Pass `return_state: "focused" | "compact" | "diff"` (with optional `settle_ms`) to inspect post-action UI changes in the same round trip, and `indicator: true` for an optional pulse ring (animated click-through virtual cursor is on by default; disable with `ANTIGRAVITY_MACOS_VIRTUAL_CURSOR=0`).
- **Memory & Workflows**: `memory.list`, `memory.forget`, `memory.clear`, **`workflow.list`**, **`workflow.save`**, **`workflow.replay`** (live `locator` replay with transient dialog retry).
- **Built-in Fallback**: Pass `degrade: true` to fall back to stock macOS utilities (`osascript`/`open`/`pbcopy`/`defaults`/`shortcuts`) if the native path fails.

```json
{
  "action": "batch",
  "background": true,
  "app": "TextEdit",
  "ops": [
    { "action": "key.press", "combo": "cmd+a" },
    { "action": "key.press", "combo": "delete" },
    { "action": "text.type", "text": "Typed in the background without stealing focus!" }
  ]
}
```

### 2. `macos_inspect` (eager by default)

Zero-focus-steal observation:

- `desktop_state` — Displays, cursor, live frontmost app, running apps, and on-screen windows in 1 round trip.
- `window_state` — Batched Accessibility tree snapshot with `snapshot_id`, stale-protected `element_token`s (`sN:eM`), window geometry, and `focused` element (default `max_depth=30`). Supports `interactive_only`, `compact`, `visible_only`, `region: { x, y, w, h }`, `root_token`, `include_zero_size`, and `enable_enhanced_ax`.
- `find_elements` — Filtered AX search by `query` and/or `role` with lazy action IPC.
- `ax_windows` — AX window list with titles and `window_id`s (works even without Screen Recording).
- `screenshot` — Opt-in window or display capture returned as a native MCP multimodal `image` block.

```json
{
  "mode": "window_state",
  "bundle_id": "com.apple.finder",
  "interactive_only": true,
  "compact": true
}
```

### 3. `macos_element` (eager by default)

Background element-grounded interaction on an `element_token` (`s1:e12`) **or direct live `locator`** (`{ role, title, label, description, identifier, subrole, query, depth }` + target — 1 round trip with zero prior snapshot and a `<1 ms` focused-element fast path):

- **AX actions**: `press`, `set_value` (with `append` + readback verification), `focus`, `show_menu`, `confirm`, `cancel`, `increment`, `decrement`, `scroll_into_view`, `open`, `pick`, `raise`, `custom`, `read`.
- **Background SkyLight gestures**: `hover` (`AXShowAlternateUI` + background `mouseMoved`), `double_click`, `scroll` (`dy`, `dx`).
- **Stale-token protection**: Rejects superseded or invalidated tokens with `STALE_ELEMENT_TOKEN`.
- **Smart `fallback_click`**: When a custom control rejects `AXPress`/`AXShowMenu`/`AXValue`, `fallback_click: true` defaults to `delivery: "background"` (SkyLight per-PID delivery — zero cursor warp, zero focus steal) and learns `needs_fallback_click: true` in `memory.json` so future calls automatically succeed in the background (pass `fallback_click: false` to disable, or `delivery: "foreground"` for OpenGL/Metal viewports).

```json
{
  "element_token": "s1:e12",
  "action": "set_value",
  "text": "Hello from background AX",
  "fallback_click": true
}
```

### 4. `macos_wait` (lazy by default)

Deterministic condition polling without blind sleeps:
- `app_running`, `app_frontmost`, `window_appears`, `window_disappears`, `element_appears` (returns live `element_token`s immediately on match), `element_disappears`, `clipboard_changes`.

---

## Unified Persistent Memory & Privacy

All learned state lives in a single JSON file:

```text
~/Library/Application Support/antigravity-macos-control/memory.json   (mode 0600, atomic writes)
```

Override location via environment variables:
- `ANTIGRAVITY_MACOS_HOME` — Base directory (default `~/Library/Application Support/antigravity-macos-control`)
- `ANTIGRAVITY_MACOS_MEMORY` — Exact path to `memory.json`
- `ANTIGRAVITY_MACOS_DRIVER` — Custom path to the compiled native Swift driver binary

**Privacy guarantees**:
- Never persists typed text (`text.type` / `text.set`), `AXValue`, secure text fields, or clipboard contents.
- Strips query strings and fragments from all remembered URLs (`https://host/path?token=xyz#frag` → `https://host/path`).
- Ignores ephemeral remote XPC helper services so they never pollute your app list.
- Manage anytime with `memory.list`, `memory.forget`, and `memory.clear`.

---

## Tool Loading Modes

By default (`core-eager`), `macos_control`, `macos_inspect`, and `macos_element` are loaded eagerly while `macos_wait` is lazy-loaded to save context tokens. Switch modes anytime:

```bash
npm run tool-loading:core-eager   # Default: 3 core tools eager, macos_wait lazy
npm run tool-loading:eager        # All 4 tools eager
npm run tool-loading:lazy         # All 4 tools lazy-loaded on demand
```

---

## Development & Testing

```bash
npm run build         # Compile native/*.swift -> bin/antigravity-macos-driver
npm run self-test     # Run 148 native Swift self-tests (no TCC required)
npm run test:unit     # Run protocol, memory, fast-path, and MCP server unit tests (CI-safe)
npm test              # Run full suite including real macOS live integration tests
npm run doctor        # Health check, permissions, SkyLight SPI, MCP smoke test
```

> Note: If you use a CLI wrapper (such as `rtk`) that strips macOS TCC parent-process trust in your shell, run `node --test tests/*.test.mjs` and `node scripts/doctor.mjs` directly.

### Project Structure

```text
macos-control-mcp/
├── .github/workflows/ci.yml              # macOS CI: syntax, build, --self-test, unit tests, doctor --ci
├── assets/
│   ├── banner.jpg                        # Hero banner (generated with Gemini Nano Banana 3)
│   └── logo.svg                          # Icon
├── bin/                                  # Local build output (gitignored)
├── native/                               # Modular self-contained Swift native engine
│   ├── Core.swift                        # Fast UTF-8 JSON emitter, cached TCC, zero-sleep RunLoop, AX primitives
│   ├── AppWindow.swift                   # proc_listallpids LiveAppRegistry, multi-display tiling, AXMenu click
│   ├── SkyLight.swift                    # SLEventPostToPid, focus-without-raise, fast remote XPC routing
│   ├── Input.swift                       # Cached UCKeyTranslate layouts, HID + SkyLight background input
│   ├── AXTree.swift                      # 4-worker concurrent BFS, projection pushdown, snapshot store
│   ├── SystemAndCapture.swift            # macOS 26+ eager CLI capture + pre-26 CG + black-frame fallback, prefs
│   ├── Overlay.swift                     # Click-through virtual cursor & optional pulse ring overlay
│   ├── SelfTest.swift                    # 148 headless-safe native self-tests
│   └── main.swift                        # Buffered C getline NDJSON loop + autoreleasepool + native batch
├── scripts/
│   ├── build.sh                          # Compile + ad-hoc codesign native driver
│   ├── install.sh                        # Build, self-test, optional Antigravity symlink (--no-link) & doctor
│   ├── uninstall.sh                      # Clean unlink & optional memory purge
│   └── doctor.mjs                        # Diagnostics, MCP smoke test & tool-loading switcher
├── server/
│   ├── mcp-server.mjs                    # Zero-dependency MCP stdio JSON-RPC 2.0 server
│   ├── tools.mjs                         # 4 MCP tool definitions & handlers
│   ├── engine-client.mjs                 # High-level action validation, memory & fallback routing
│   ├── driver-client.mjs                 # Persistent stdio NDJSON driver client
│   ├── memory-store.mjs                  # Unified 0600 atomic memory store
│   ├── fallback.mjs                      # Built-in stock macOS CLI fallback (degrade: true)
│   ├── fast-path.mjs                     # Bilingual quick grammar, AX diff & dangerous-chord guards
│   └── format.mjs                        # Token-efficient rendering & JSON-preserving trimmer
├── skills/antigravity-macos-control/
│   └── SKILL.md                          # Agent skill instructions
├── tests/
│   ├── protocol.test.mjs                 # Action mapping, validation & built-in fallback tests
│   ├── memory.test.mjs                   # Unified memory, sanitization & workflow episode tests
│   ├── mcp-server.test.mjs               # MCP framing, orchestration, trimming & self-test checks
│   ├── fast-path.test.mjs                # Quick grammar, AX diff, locator, workflow & indicator tests
│   └── live-integration.test.mjs         # Live macOS SkyLight, AX, remote XPC & table tests
├── mcp_config.json
├── package.json
├── plugin.json
├── LICENSE
├── README.md
└── README.zh-CN.md
```

---

## License

[MIT](LICENSE)
