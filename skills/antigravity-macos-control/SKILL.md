---
name: antigravity-macos-control
description: Control macOS fast via the self-contained native Swift engine with SkyLight zero-hijack background input, batched Accessibility snapshots, stale-protected element tokens, deterministic waits, batching, and unified persistent memory. Use when automating desktop apps, windows, text input, menus, shortcuts, clipboard, preferences, or inspecting macOS UI trees.
---

# Antigravity macOS Control

Self-contained native macOS desktop automation plugin (`antigravity-macos-control`, MCP server `antigravity-macos-control_control`) powered by a single modular Swift driver (`bin/antigravity-macos-driver`) with zero external runtime dependencies.

## Tool Selection

| Tool | Role | Typical latency |
| --- | --- | --- |
| `macos_control` | Direct fast actions: text injection (`text.set`), typing (`text.type`), keys (`key.press`/`down`/`up`), mouse (`click`/`move`/`drag`/`scroll`), **`quick`** (zero-overhead deterministic English/Chinese short commands: `"scroll down"`, `"next tab"`, `"find"`, `"again"`, `"a little more"`, `"open Safari"`, etc.), app launch/activate/quit/list/frontmost, window placement/move/resize, URLs, Spotlight, clipboard, `CFPreferences` settings, AX `menu.click`, macOS Shortcuts, **`batch`** (packs control + `element`/`element.<act>` with `"$last"` token chaining or `locator` + `wait`/`wait.<cond>` + `quick` in 1 round trip), **`workflow.list` / `workflow.save` / `workflow.replay`** (replay multi-step UI workflows by live `locator` with zero stale tokens and automatic retry on animating dialogs), `engine.doctor`, and unified `memory.*`. Supports **`return_state`** (`"focused" \| "compact" \| "diff"`) to skip follow-up `macos_inspect` calls, and optional **`indicator: true`** click-through pulse ring (off by default). **Non-hijacking background mode**: pass `background: true` or any target on `mouse.*`/`key.*`/`text.*`/`quick` to route directly via SkyLight with **zero physical cursor movement and zero focus stealing**. | 0.5–80 ms |
| `macos_inspect` | Zero-focus-steal observation: `desktop_state` (1-call displays + cursor + live frontmost + apps + windows), `window_state` (batched AX tree with `snapshot_id` & `element_token`s `sN:eM`, default `max_depth=30`), `find_elements` (filtered AX search with lazy action IPC), `ax_windows` (titles + `window_id`s), and opt-in `screenshot`. Supports `root_token` subtree scoping (<20 ms for dialogs/popups/menus), `visible_only`, `region`, `compact`, and default zero-size clipping exclusion (`include_zero_size: false`). | 4–120 ms |
| `macos_element` | Background element-grounded interaction on an `element_token` **or direct live `locator`** (`{ role, title, label, description, identifier, subrole, query, depth }` + `app`/`bundle_id`/`pid`/`window_id` — 1 round trip, zero prior snapshot, focused-element `<1 ms` shortcut!). Supports `press`, `set_value`, `focus`, `show_menu`, `confirm`, `cancel`, `increment`, `decrement`, `scroll_into_view`, `open`, `pick`, `raise`, `hover`, `double_click`, `scroll`, `custom`, `read`, **`return_state`**, and optional `indicator: true`. | 0.6–80 ms |
| `macos_wait` | Deterministic condition polling (`app_running`, `app_frontmost`, `window_appears`, `window_disappears`, `element_appears`, `element_disappears`, `clipboard_changes`). Callable via `call_mcp_tool` on `antigravity-macos-control_control` (or eager if enabled). | event-driven |

## Fast vs. Slow Path (Fewer LLM Turns)

- **Direct `locator` addressing (1 turn, skip `macos_inspect`)**: When you already know a control's role/title/identifier (e.g. from `memory.json`), call `macos_element({ app: "ChatGPT", locator: { role: "AXTextArea", title: "和 Codex 一起工作" }, action: "set_value", text: "hi" })` directly — resolves in Swift with a `<1 ms` focused-element fast path and zero `STALE_ELEMENT_TOKEN`.
- **Replay remembered workflows (1 turn for multi-step flows)**: Call `macos_control({ action: "workflow.replay", workflow: "...", inputs: ["..."], ensure_app: true, return_state: "focused" })` to execute an auto-captured or named (`workflow.save`) multi-step sequence end-to-end with automatic `ELEMENT_NOT_FOUND` retry polling on animating dialogs.
- **Fast path (1 turn, no AX tree scan)**: For predictable short commands (scroll, tabs, zoom, find, reload, undo, open app/URL, repeat last scroll), call `macos_control({ action: "quick", command: "...", app: "..." })` directly instead of inspecting first.
- **Merge act + observe (`return_state`)**: Pass `return_state: "focused" | "compact" | "diff"` (with optional `settle_ms`, default `35`) on `macos_element` and `macos_control` so you receive the post-action UI change immediately and skip the extra `macos_inspect` turn. `"focused"` does not invalidate existing tokens; `"diff"` takes a `no_commit` baseline before acting and returns live tokens for added/changed controls.
- **Collapse multi-step flows into one `batch`**: Pack predictable sequences (including `element` / `element.<act>` with `element_token: "$last"` chained from a prior `wait` `element_appears`, plus `quick` and `sleep`) into a single `macos_control({ action: "batch", ... })` call with `return_state: "diff"`.
- **Animated virtual cursor (on by default, 0 ms IPC overhead)**: Background pointer, scroll, drag, typing, and AX element actions automatically drive a smooth click-through floating arrow overlay that never steals focus or moves the physical cursor, plays crisp action ripples/direction indicators, and auto-fades when idle (disable via `ANTIGRAVITY_MACOS_VIRTUAL_CURSOR=0` or native `overlay.config`).
- **Optional visual ring (`indicator: true`)**: Pass `indicator: true` (and optional `indicator_label`) to flash an additional click-through pulse ring with label at the action point (off by default).

## Recommended Workflow (Background-First, Zero Main-Screen Cursor Hijack)

1. **Observe cheaply first** (Accessibility-first, no screenshots by default):
   - Call `macos_inspect({ mode: "desktop_state" })` to see displays, cursor, live frontmost app, running apps, and windows in one round trip.
   - To inspect a specific app or background window without bringing it forward, call:
     - `macos_inspect({ mode: "find_elements", app: "Finder", query: "Search", interactive_only: true })` (smallest output; zero-width/zero-height clipped controls are excluded by default), OR
     - `macos_inspect({ mode: "window_state", bundle_id: "com.apple.finder", interactive_only: true, compact: true })` (default `max_depth=30` covers deep Electron/Chromium sidebars; `compact: true` omits `frame`/`actions`/`depth` for ~50% smaller output and lower AX IPC; oversized snapshots auto-compact and trim cleanly without breaking JSON or losing `focused`).
   - **Subtree & viewport scoping**: Pass `root_token` (e.g. a dialog, `AXSheet`, sidebar, or `focused.token`) to inspect only that subtree in `<20ms` without invalidating the parent window snapshot; pass `visible_only: true` and/or `region: { x, y, w, h }` to restrict results to on-screen/regional controls.
   - For Electron/Chromium apps whose AX tree looks empty, pass `enable_enhanced_ax: true` (automatically remembered and reused on future calls via `memory.json`).
2. **Act in the background without touching the user's cursor or focus**:
   - Prefer `macos_element({ element_token: "s1:e12", action: "press" })`, `set_value`, `hover` (`AXShowAlternateUI` + stamped background `mouseMoved`), `double_click`, or `scroll` (`dy`, `dx`) directly on tokens from `macos_inspect`.
   - If you receive `STALE_ELEMENT_TOKEN`, the window was re-snapshotted or the UI changed — call `macos_inspect` again to get fresh tokens.
   - If an app does not implement `AXPress`/`AXShowMenu` or rejects `AXValue`, retry with `fallback_click: true`: by default (`delivery: "background"`), it delivers stamped SkyLight `SLEventPostToPid` + focus-without-raise events directly to the target `window_id` **without moving the user's hardware cursor or activating the window**, and records `needs_fallback_click: true` in `memory.json` so future calls on that same control auto-apply safe background fallback automatically (unless `fallback_click: false` is passed). Only pass `delivery: "foreground"` (optionally with `preserve_cursor: true`) for OpenGL/Metal viewports that reject per-PID events.
3. **Background coordinate, scroll, drag, and keyboard control**:
   - Always pass the target (`window_id`, `pid`, `bundle_id`, or `app`) — or `background: true` to auto-hit-test the layer-0 window under `(x, y)` — on `macos_control` `mouse.click`, `mouse.move`, `mouse.drag`, `mouse.scroll`, `key.press`/`down`/`up`, `text.type`, and `text.set` so they route through SkyLight `SLEventPostToPid` (with `SLSEventAuthenticationMessage` for Chromium/Electron keyboard trust, layout-aware `UCKeyTranslate` keycodes, in-app multi-window key switching, and automatic remote XPC routing for macOS `NSOpenPanel`/`NSSavePanel` dialogs and `AXSheet`s) without moving the physical cursor or stealing focus.
   - Multi-window apps: pointer ops with `app`/`pid` automatically hit-test the app's window containing `(x, y)`; keyboard ops with an explicit `window_id`/`window_title`/`window_index` switch in-app key focus safely and refuse with `WINDOW_FOCUS_BLOCKED` if a modal dialog/sibling blocks focus (preventing keystroke leakage).
   - Non-BMP emoji (e.g. `😀`): Chromium and AppKit accept it via `text.type`, while WebKit (`WKWebView`) drops astral characters in `CGEventKeyboardSetUnicodeString` — prefer `macos_element(set_value)` or `text.set` (AX path) for emoji in WebKit apps.
   - Pack multi-step background sequences into a single `macos_control({ action: "batch", background: true, app: "...", window_id: ..., ops: [...] })` call.
   - Only omit `background`/target (or pass `background: false`) when you intentionally need global HID input (e.g. macOS Menu Bar, Dock, Desktop, Spotlight, or OpenGL viewports); pass `preserve_cursor: true` on foreground `mouse.click`/`drag`/`scroll` (or foreground `batch`) to snap the user's cursor back immediately afterward.
   - Menus: prefer `macos_control({ action: "menu.click", app: "Safari", menu_path: ["File", "New Window"] })`.
   - Waiting for UI transitions: prefer `macos_wait` (`element_appears`, `window_appears`, `app_running`) instead of blind sleeps.
4. **Screenshots are opt-in fallback only**:
   - Only pass `include_screenshot: true` or `mode: "screenshot"` when the AX tree is genuinely insufficient (e.g. canvas/game/WebGL UI).
   - Requires macOS Screen Recording permission; otherwise returns `SCREEN_RECORDING_PERMISSION_MISSING`.

## Unified Persistent Memory (`memory.json`)

- Stored at `~/Library/Application Support/antigravity-macos-control/memory.json` (mode `0600`, atomic writes, overridable via `ANTIGRAVITY_MACOS_MEMORY` or `ANTIGRAVITY_MACOS_HOME`).
- Automatically learns apps (with alias/localized-name resolution), sanitized URLs (query strings & fragments stripped), per-app AX profiles (`needs_enhanced_ax`, `recommended_max_depth`, `has_remote_xpc_panels`), non-sensitive UI element locators (`needs_fallback_click`, never storing typed text or `AXValue`), and multi-step UI workflow episodes.
- Repeated bare app names reuse the stored `bundle_id` (`memory=hit`); stale entries auto-retry once by name and refresh (`memory=stale`); first success reports `memory=recorded`.
- Use `macos_control({ action: "memory.list" })` (optionally filtered by `app`/`target`), `memory.forget`, and `memory.clear` to inspect or manage stored entries.

## Safety & Permission Remediation

- `app.quit` **always requires an explicit target** (`pid`, `bundle_id`, or `app`) and never closes the frontmost app implicitly.
- Prefer targeting windows by `pid`, `bundle_id`, or `window_id` so focus drift never hits the wrong app.
- On `AX_PERMISSION_MISSING`: run `macos_control({ action: "engine.doctor" })` to inspect the native driver path and TCC flags, then grant Accessibility in **System Settings → Privacy & Security → Accessibility** to your host app (Antigravity / Terminal) or the compiled driver binary.
- If the native engine fails on an action that has built-in macOS CLI fallbacks (`osascript`/`open`/`pbcopy`/`defaults`/`shortcuts`), you may retry with `degrade: true` on `macos_control`.
