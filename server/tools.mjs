/**
 * Antigravity MCP tool definitions and handlers powered by a single
 * self-contained native Swift engine (`bin/antigravity-macos-driver`):
 * 1. `macos_control` — Direct fast actions, SkyLight non-hijacking background
 *    input, batching, built-in macOS fallback, and unified persistent memory.
 * 2. `macos_inspect` — Zero-focus-steal observation (`desktop_state`,
 *    `window_state`, `find_elements`, `ax_windows`, opt-in `screenshot`).
 * 3. `macos_element` — Stale-protected background element-grounded interaction
 *    using `element_token`s (`sN:eM`) with automatic SkyLight fallback learning.
 * 4. `macos_wait`    — Deterministic UI/system condition polling.
 */

import { ACTIONS, WINDOW_ACTIONS, requestFor } from './engine-client.mjs'
import { renderControlValue, renderError, trimInspectResult } from './format.mjs'

const ELEMENT_ACTIONS = [
  'press',
  'set_value',
  'focus',
  'show_menu',
  'confirm',
  'cancel',
  'increment',
  'decrement',
  'scroll_into_view',
  'open',
  'pick',
  'raise',
  'hover',
  'double_click',
  'scroll',
  'custom',
  'read',
]

const BACKGROUND_CAPABLE_ACTIONS = new Set([
  'mouse.click',
  'mouse.move',
  'mouse.drag',
  'mouse.scroll',
  'key.press',
  'key.down',
  'key.up',
  'text.type',
  'text.set',
])

const CURSOR_PRESERVABLE_ACTIONS = new Set([
  'mouse.click',
  'mouse.drag',
  'mouse.scroll',
])

const INSPECT_MODES = [
  'desktop_state',
  'window_state',
  'find_elements',
  'ax_windows',
  'screenshot',
]

const WAIT_CONDITIONS = [
  'app_running',
  'app_frontmost',
  'window_appears',
  'window_disappears',
  'element_appears',
  'element_disappears',
  'clipboard_changes',
]

function sleep(ms) {
  return new Promise((resolve) => setTimeout(resolve, ms))
}

function buildTextResult(text, isError = false) {
  return {
    content: [{ type: 'text', text }],
    ...(isError ? { isError: true } : {}),
  }
}

function buildMultimodalResult(text, screenshot) {
  const content = [{ type: 'text', text }]
  if (screenshot && typeof screenshot.data_base64 === 'string' && screenshot.data_base64.length > 0) {
    content.push({
      type: 'image',
      data: screenshot.data_base64,
      mimeType: screenshot.mime_type || 'image/jpeg',
    })
  }
  return { content }
}

function stripBase64ForText(obj) {
  if (!obj || typeof obj !== 'object') return obj
  const copy = { ...obj }
  if (copy.screenshot && typeof copy.screenshot === 'object') {
    const { data_base64: _drop, ...meta } = copy.screenshot
    copy.screenshot = meta
  }
  if ('data_base64' in copy) {
    const { data_base64: _drop, ...meta } = copy
    return meta
  }
  return copy
}

function resolveMemoryForInspect(memory, args) {
  if (!args || typeof args !== 'object') return args
  if (typeof args.app !== 'string' || args.bundle_id || args.pid || args.window_id || args.root_token) return args
  const hit = memory.lookupApp(args.app)
  if (hit && typeof hit.bundle_id === 'string' && hit.bundle_id.length > 0) {
    return { ...args, bundle_id: hit.bundle_id }
  }
  return args
}

function validateRegionArg(raw) {
  if (raw === undefined || raw === null) return undefined
  if (typeof raw !== 'object' || Array.isArray(raw)) {
    throw new Error('BAD_ARGS: region must be an object {x, y, w, h}')
  }
  const x = raw.x
  const y = raw.y
  const w = raw.w ?? raw.width
  const h = raw.h ?? raw.height
  if (!Number.isFinite(x) || !Number.isFinite(y) || !Number.isFinite(w) || !Number.isFinite(h) || w <= 0 || h <= 0) {
    throw new Error('BAD_ARGS: region requires finite numbers x, y, w > 0, h > 0')
  }
  return { x, y, w, h }
}

function applyUiProfileHints(memory, rawArgs, resolvedArgs, defaultMaxDepth, fallbackKey = '') {
  if (!memory || typeof memory.lookupAppProfile !== 'function') {
    return { args: resolvedArgs, profileApplied: null }
  }
  if (resolvedArgs.root_token) {
    return { args: resolvedArgs, profileApplied: null }
  }
  const key = resolvedArgs.bundle_id || resolvedArgs.app || fallbackKey || ''
  if (!key) return { args: resolvedArgs, profileApplied: null }
  const profile = memory.lookupAppProfile(key)
  if (!profile) return { args: resolvedArgs, profileApplied: null }

  const next = { ...resolvedArgs }
  const applied = {}
  if (rawArgs.enable_enhanced_ax === undefined && profile.needs_enhanced_ax === true) {
    next.enable_enhanced_ax = true
    applied.enable_enhanced_ax = true
  }
  if (
    rawArgs.max_depth === undefined
    && Number.isFinite(profile.recommended_max_depth)
    && profile.recommended_max_depth > defaultMaxDepth
  ) {
    next.max_depth = Math.max(1, Math.min(50, Math.trunc(profile.recommended_max_depth)))
    applied.max_depth = next.max_depth
  }
  return { args: next, profileApplied: Object.keys(applied).length > 0 ? applied : null }
}

function recordObservedAppSafe(memory, requestedAlias, info) {
  if (!memory || typeof memory.rememberObservedApp !== 'function' || !info || typeof info !== 'object') return false
  const bundleId = typeof info.bundle_id === 'string' ? info.bundle_id.trim() : ''
  const appName = typeof info.app === 'string'
    ? info.app.trim()
    : (typeof info.name === 'string' ? info.name.trim() : '')
  const path = typeof info.path === 'string' ? info.path.trim() : ''
  if (!bundleId && !path) return false
  return memory.rememberObservedApp(requestedAlias || appName || bundleId, {
    app: appName,
    bundle_id: bundleId,
    path,
  })
}

function hasExplicitWindowTarget(args) {
  if (!args || typeof args !== 'object') return false
  return Boolean(
    (typeof args.app === 'string' && args.app.length > 0)
    || (typeof args.bundle_id === 'string' && args.bundle_id.length > 0)
    || Number.isFinite(args.pid)
    || Number.isFinite(args.window_id)
    || (typeof args.window_title === 'string' && args.window_title.length > 0)
    || Number.isFinite(args.window_index),
  )
}

function backgroundTargetFields(args) {
  const out = {}
  if (!args || typeof args !== 'object') return out
  if (typeof args.app === 'string' && args.app.length > 0) out.app = args.app
  if (typeof args.bundle_id === 'string' && args.bundle_id.length > 0) out.bundle_id = args.bundle_id
  if (Number.isFinite(args.pid)) out.pid = Math.trunc(args.pid)
  if (Number.isFinite(args.window_id)) out.window_id = Math.trunc(args.window_id)
  if (typeof args.window_title === 'string' && args.window_title.length > 0) out.window_title = args.window_title
  if (Number.isFinite(args.window_index)) out.window_index = Math.trunc(args.window_index)
  return out
}

function shouldUseBackgroundInput(args) {
  if (!args || typeof args !== 'object') return false
  if (!BACKGROUND_CAPABLE_ACTIONS.has(args.action)) return false
  if (args.background === false) return false
  if (args.background === true) return true
  return hasExplicitWindowTarget(args)
}

export function createTools({ engine, driver }) {
  // Lightweight in-session pid/window_id -> app identity cache so callers targeting by pid or window_id
  // immediately after desktop_state still receive learned AX profile hints from memory.json.
  const pidToAppKey = new Map()
  const widToAppKey = new Map()
  const cacheAppIdentity = (pid, wid, appKey) => {
    const cleanKey = typeof appKey === 'string' ? appKey.trim() : ''
    if (!cleanKey) return
    if (Number.isFinite(pid) && pid > 0) {
      if (pidToAppKey.size > 200) pidToAppKey.clear()
      pidToAppKey.set(Math.trunc(pid), cleanKey)
    }
    if (Number.isFinite(wid) && wid > 0) {
      if (widToAppKey.size > 400) widToAppKey.clear()
      widToAppKey.set(Math.trunc(wid), cleanKey)
    }
  }
  const inferCachedAppKey = (a) => {
    if (!a || typeof a !== 'object') return ''
    if (Number.isFinite(a.window_id) && widToAppKey.has(Math.trunc(a.window_id))) {
      return widToAppKey.get(Math.trunc(a.window_id))
    }
    if (Number.isFinite(a.pid) && pidToAppKey.has(Math.trunc(a.pid))) {
      return pidToAppKey.get(Math.trunc(a.pid))
    }
    return ''
  }

  const macosControlDef = {
    name: 'macos_control',
    description:
      'Control macOS via the self-contained native Swift engine (sub-millisecond stdio NDJSON + SkyLight background input via SLEventPostToPid and focus-without-raise). '
      + 'Supports text.set, text.type, key.press/down/up, mouse click/move/drag/scroll, app open/activate/quit/list/frontmost, '
      + 'window list/list.ax/action/move/resize, browser.open, spotlight, clipboard get/set, settings read/write/delete, menu.click, '
      + 'shortcut list/run, screen.info, ax.info, ax.prompt, sleep, engine.doctor, batch (multiple ops in one round trip), and unified '
      + 'persistent target + UI memory (memory.list/forget/clear in ~/Library/Application Support/antigravity-macos-control/memory.json). '
      + 'NON-HIJACKING BACKGROUND MODE: pass background=true OR any target (app/bundle_id/pid/window_id/window_title/window_index) on mouse.*/key.*/text.* '
      + 'to deliver events directly to the target window via SkyLight WITHOUT moving the main-screen cursor or stealing foreground focus (auto-routes remote XPC panels like NSOpenPanel). '
      + 'For foreground global HID mouse actions, pass preserve_cursor=true to snap the cursor back afterward. '
      + 'Window & app.activate default to frontmost; app.quit requires an explicit target. Set degrade=true for built-in macOS osascript/open/pbcopy/defaults fallback.',
    inputSchema: {
      type: 'object',
      properties: {
        action: {
          type: 'string',
          enum: ACTIONS,
          description: 'The operation to perform.',
        },
        text: {
          type: 'string',
          description: 'Text to inject (text.set), type (text.type), or copy (clipboard.set).',
        },
        combo: {
          type: 'string',
          description: 'Key combo such as "cmd+s", "cmd+shift+4", "esc" (key.press/down/up).',
        },
        count: {
          type: 'integer',
          minimum: 1,
          description: 'Repeat count for key.press (1..20) or click count for mouse.click (1..3).',
        },
        x: { type: 'number', description: 'Global X coordinate for mouse/window actions (optional anchor for background mouse.scroll).' },
        y: { type: 'number', description: 'Global Y coordinate for mouse/window actions (optional anchor for background mouse.scroll).' },
        dx: { type: 'number', description: 'Horizontal scroll delta (positive right).' },
        dy: { type: 'number', description: 'Vertical scroll delta (positive up).' },
        from_x: { type: 'number', description: 'Drag start X.' },
        from_y: { type: 'number', description: 'Drag start Y.' },
        to_x: { type: 'number', description: 'Drag end X.' },
        to_y: { type: 'number', description: 'Drag end Y.' },
        duration_ms: { type: 'integer', minimum: 0, description: 'Drag duration in ms (default 160).' },
        button: {
          type: 'string',
          enum: ['left', 'right', 'middle'],
          description: 'Mouse button (default left).',
        },
        modifiers: {
          type: 'array',
          items: { type: 'string' },
          description: 'Optional modifier keys held during background mouse.click / mouse.drag (e.g. ["cmd"], ["shift"]).',
        },
        background: {
          type: 'boolean',
          description: 'Background SkyLight delivery (SLEventPostToPid, zero cursor warp, zero focus steal). Auto-enabled when app/bundle_id/pid/window_id/window_title/window_index is passed to mouse.*/key.*/text.*; pass background=true with x,y to hit-test the window under the point; pass background=false to force global HID.',
        },
        preserve_cursor: {
          type: 'boolean',
          description: 'For foreground global HID mouse.click/drag/scroll, save the physical cursor position before the action and restore it immediately afterward.',
        },
        no_auth: {
          type: 'boolean',
          description: 'Background key.press/down/up only: omit SLSEventAuthenticationMessage (useful if an AppKit NSMenu key equivalent requires the unauthenticated path).',
        },
        delay_ms: {
          type: 'integer',
          minimum: 0,
          maximum: 200,
          description: 'Optional per-character delay in ms for background text.type (default 0 = fast batched UTF-16 chunks).',
        },
        url: { type: 'string', description: 'URL for browser.open.' },
        query: { type: 'string', description: 'Optional Spotlight query.' },
        app: { type: 'string', description: 'App name, localized name, or bundle id.' },
        bundle_id: { type: 'string', description: 'Bundle id, e.g. com.apple.Safari.' },
        app_path: { type: 'string', description: 'Absolute .app path for app.open.' },
        pid: { type: 'integer', description: 'Process id of a running app.' },
        window_id: { type: 'integer', description: 'Specific CGWindowID for background delivery or window actions.' },
        window_title: { type: 'string', description: 'Substring match on AX window title for background delivery or window actions.' },
        window_index: { type: 'integer', minimum: 0, description: '0-based AX window index for background delivery or window actions.' },
        force: { type: 'boolean', description: 'Force terminate for app.quit.' },
        window_action: {
          type: 'string',
          enum: WINDOW_ACTIONS,
          description: 'Window placement for window.action.',
        },
        enabled: { type: 'boolean', description: 'Enable/disable toggle for window.action fullscreen (default true).' },
        w: { type: 'number', description: 'Window width.' },
        h: { type: 'number', description: 'Window height.' },
        domain: { type: 'string', description: 'Preferences domain for settings.*.' },
        key: { type: 'string', description: 'Preferences key for settings.*.' },
        value: {
          type: 'string',
          description: 'Preferences value for settings.write (pass as string, e.g. "42" or "true"; coerced according to value_type).',
        },
        value_type: {
          type: 'string',
          enum: ['string', 'int', 'float', 'bool'],
          description: 'Preferences value type (default string).',
        },
        menu_path: {
          type: 'array',
          items: { type: 'string' },
          description: 'Menu path, e.g. ["File", "New Window"].',
        },
        name: { type: 'string', description: 'Shortcut name for shortcut.run.' },
        ms: { type: 'integer', minimum: 0, maximum: 5000, description: 'Sleep duration in ms (0..5000, useful inside batch).' },
        ops: {
          type: 'array',
          items: { type: 'object' },
          description: 'Batch operations array; each object has the same action/parameter shape.',
        },
        target: {
          type: 'string',
          description: 'Memory entry to forget (app name, bundle id, URL host, or workflow name for memory.forget) or optional filter for memory.list.',
        },
        limit: {
          type: 'integer',
          minimum: 1,
          maximum: 100,
          description: 'Max entries per section for memory.list (default 25).',
        },
        degrade: {
          type: 'boolean',
          description: 'Optional: if the native driver fails, attempt built-in macOS osascript/open/pbcopy/defaults/shortcuts fallback.',
        },
      },
      required: ['action'],
    },
  }

  async function withPreservedCursor(fn) {
    let saved = null
    try {
      const posResp = await driver.request('cursor.pos', {}, 2000)
      if (posResp?.result && Number.isFinite(posResp.result.x) && Number.isFinite(posResp.result.y)) {
        saved = { x: posResp.result.x, y: posResp.result.y }
      }
    } catch {
      // Best-effort: if cursor query fails, still execute the action.
    }
    try {
      const val = await fn()
      if (saved && val && typeof val === 'object') {
        val.result = { ...(val.result && typeof val.result === 'object' ? val.result : {}), cursor_preserved: true }
      }
      return val
    } finally {
      if (saved) {
        await sleep(35)
        await driver.request('cursor.restore', saved, 2000).catch(() => null)
      }
    }
  }

  async function executeBackgroundControlOp(rawArgs) {
    const resolved = resolveMemoryForInspect(engine.memory, rawArgs)
    const usedMemoryHint = Boolean(
      typeof rawArgs.app === 'string'
      && !rawArgs.bundle_id
      && !rawArgs.pid
      && !rawArgs.window_id
      && resolved.bundle_id,
    )

    const buildBgRequest = (a) => {
      const target = backgroundTargetFields(a)
      switch (a.action) {
        case 'mouse.click': {
          if (!Number.isFinite(a.x) || !Number.isFinite(a.y)) {
            throw new Error('x and y are required for mouse.click')
          }
          const button = typeof a.button === 'string' ? a.button : 'left'
          if (!['left', 'right', 'middle'].includes(button)) {
            throw new Error('button must be one of left, right, middle')
          }
          return {
            cmd: 'bg.click',
            timeoutMs: 10000,
            payload: {
              ...target,
              x: a.x,
              y: a.y,
              button,
              count: Number.isFinite(a.count) ? Math.max(1, Math.min(3, Math.trunc(a.count))) : 1,
              ...(Array.isArray(a.modifiers) ? { modifiers: a.modifiers.map(String) } : {}),
            },
          }
        }
        case 'mouse.move': {
          if (!Number.isFinite(a.x) || !Number.isFinite(a.y)) {
            throw new Error('x and y are required for mouse.move')
          }
          return {
            cmd: 'bg.move',
            timeoutMs: 8000,
            payload: { ...target, x: a.x, y: a.y },
          }
        }
        case 'mouse.drag': {
          for (const k of ['from_x', 'from_y', 'to_x', 'to_y']) {
            if (!Number.isFinite(a[k])) throw new Error(`${k} is required for mouse.drag`)
          }
          const button = typeof a.button === 'string' ? a.button : 'left'
          if (!['left', 'right', 'middle'].includes(button)) {
            throw new Error('button must be one of left, right, middle')
          }
          return {
            cmd: 'bg.drag',
            timeoutMs: 15000,
            payload: {
              ...target,
              from_x: a.from_x,
              from_y: a.from_y,
              to_x: a.to_x,
              to_y: a.to_y,
              button,
              duration_ms: Number.isFinite(a.duration_ms) ? Math.max(0, Math.min(2000, Math.trunc(a.duration_ms))) : 160,
              ...(Array.isArray(a.modifiers) ? { modifiers: a.modifiers.map(String) } : {}),
            },
          }
        }
        case 'mouse.scroll': {
          if (!Number.isFinite(a.dy)) throw new Error('dy (scroll delta) is required for mouse.scroll')
          return {
            cmd: 'bg.scroll',
            timeoutMs: 10000,
            payload: {
              ...target,
              dy: a.dy,
              dx: Number.isFinite(a.dx) ? a.dx : 0,
              ...(Number.isFinite(a.x) ? { x: a.x } : {}),
              ...(Number.isFinite(a.y) ? { y: a.y } : {}),
            },
          }
        }
        case 'key.press':
        case 'key.down':
        case 'key.up': {
          if (typeof a.combo !== 'string' || a.combo.length === 0) {
            throw new Error(`combo is required for ${a.action}`)
          }
          const mode = a.action === 'key.down' ? 'down' : a.action === 'key.up' ? 'up' : 'press'
          return {
            cmd: 'bg.key',
            timeoutMs: 10000,
            payload: {
              ...target,
              combo: a.combo,
              mode,
              ...(mode === 'press' && Number.isFinite(a.count)
                ? { count: Math.max(1, Math.min(20, Math.trunc(a.count))) }
                : {}),
              ...(a.no_auth === true ? { no_auth: true } : {}),
            },
          }
        }
        case 'text.type': {
          if (typeof a.text !== 'string') throw new Error('text is required for text.type')
          return {
            cmd: 'bg.type',
            timeoutMs: 15000,
            payload: {
              ...target,
              text: a.text,
              ...(Number.isFinite(a.delay_ms) ? { delay_ms: Math.max(0, Math.min(200, Math.trunc(a.delay_ms))) } : {}),
              ...(a.no_auth === true ? { no_auth: true } : {}),
            },
          }
        }
        case 'text.set': {
          if (typeof a.text !== 'string') throw new Error('text is required for text.set')
          return {
            cmd: 'bg.text_set',
            timeoutMs: 12000,
            payload: {
              ...target,
              text: a.text,
            },
          }
        }
        default:
          throw new Error(`action ${String(a.action)} does not support background delivery`)
      }
    }

    const req = buildBgRequest(resolved)
    let resp
    try {
      resp = await driver.request(req.cmd, req.payload, req.timeoutMs)
    } catch (err) {
      if (usedMemoryHint && err && err.code === 'APP_NOT_FOUND') {
        engine.memory.forgetApp(rawArgs.app)
        const retryReq = buildBgRequest(rawArgs)
        resp = await driver.request(retryReq.cmd, retryReq.payload, retryReq.timeoutMs)
      } else {
        throw err
      }
    }
    if (resp && resp.result && typeof resp.result === 'object') {
      recordObservedAppSafe(engine.memory, rawArgs.app, resp.result)
      if (resp.result.remote_xpc_pid && typeof engine.memory.recordAppProfile === 'function') {
        engine.memory.recordAppProfile(
          { app: resp.result.app || rawArgs.app || '', bundle_id: resp.result.bundle_id || rawArgs.bundle_id || '' },
          { hasRemoteXpcPanels: true },
        )
      }
      if (rawArgs.action === 'key.press' && typeof rawArgs.combo === 'string' && typeof engine.memory.recordControlAction === 'function') {
        engine.memory.recordControlAction({
          app: resp.result.app || rawArgs.app || '',
          bundle_id: resp.result.bundle_id || rawArgs.bundle_id || '',
          action: 'key.press',
          method: resp.method || req.cmd,
          combo: rawArgs.combo,
          remoteXpcUsed: Boolean(resp.result.remote_xpc_pid),
        })
      }
    }
    return {
      ok: true,
      action: rawArgs.action,
      tool: 'antigravity-macos-driver',
      method: resp.method || req.cmd,
      latency_ms: Math.round(Number(resp.latency_us) || 0) / 1000,
      result: resp.result,
    }
  }

  async function executeControlOp(args, opts = {}) {
    if (!args || typeof args !== 'object') throw new Error('arguments must be an object')
    if (shouldUseBackgroundInput(args)) {
      return executeBackgroundControlOp(args)
    }
    if (args.preserve_cursor === true && CURSOR_PRESERVABLE_ACTIONS.has(args.action)) {
      requestFor(args)
      const runForeground = async () => {
        if (args.action === 'mouse.scroll' && Number.isFinite(args.x) && Number.isFinite(args.y)) {
          await engine.execute({ action: 'mouse.move', x: args.x, y: args.y })
          await sleep(25)
        }
        return engine.execute(args)
      }
      if (opts.cursorAlreadyPreserved) {
        return runForeground()
      }
      return withPreservedCursor(runForeground)
    }
    return engine.execute(args)
  }

  async function executeMixedBatch(args) {
    if (!Array.isArray(args.ops) || args.ops.length === 0) {
      throw new Error('ops is required for batch')
    }
    const outerTarget = backgroundTargetFields(args)
    const plannedOps = args.ops.map((rawOp) => {
      if (!rawOp || typeof rawOp !== 'object' || typeof rawOp.action !== 'string') {
        throw new Error('each batch op needs an action')
      }
      if (rawOp.action === 'batch') {
        throw new Error('nested batch ops are not allowed')
      }
      if (BACKGROUND_CAPABLE_ACTIONS.has(rawOp.action)) {
        return {
          ...(typeof args.background === 'boolean' && rawOp.background === undefined ? { background: args.background } : {}),
          ...(typeof args.preserve_cursor === 'boolean' && rawOp.preserve_cursor === undefined ? { preserve_cursor: args.preserve_cursor } : {}),
          ...(args.degrade === true && rawOp.degrade === undefined ? { degrade: true } : {}),
          ...(!hasExplicitWindowTarget(rawOp) ? outerTarget : {}),
          ...rawOp,
        }
      }
      if (args.degrade === true && rawOp.degrade === undefined && rawOp.action !== 'sleep') {
        return { ...rawOp, degrade: true }
      }
      return rawOp
    })

    const batchPreserveCursor = args.preserve_cursor === true && plannedOps.some((op) => (
      !shouldUseBackgroundInput(op) && CURSOR_PRESERVABLE_ACTIONS.has(op.action) && op.preserve_cursor !== false
    ))
    if (batchPreserveCursor) {
      for (let i = 0; i < plannedOps.length; i += 1) {
        const op = plannedOps[i]
        if (!shouldUseBackgroundInput(op) && CURSOR_PRESERVABLE_ACTIONS.has(op.action)) {
          try {
            requestFor(op)
          } catch (err) {
            const msg = err instanceof Error ? err.message : String(err)
            throw new Error(`BATCH_FAILED: 1 of ${plannedOps.length} ops failed — op[${i}] FAILED: ${msg}`)
          }
        }
      }
    }

    const started = process.hrtime.bigint()
    const runLoop = async () => {
      const results = []
      for (let i = 0; i < plannedOps.length; i += 1) {
        const op = plannedOps[i]
        try {
          if (op.action === 'sleep') {
            if (!Number.isFinite(op.ms)) throw new Error('ms is required for sleep')
            const ms = Math.max(0, Math.min(5000, Math.trunc(op.ms)))
            await sleep(ms)
            results.push({ ok: true, cmd: 'sleep', method: 'js.sleep', result: { ms } })
          } else {
            const val = await executeControlOp(op, { cursorAlreadyPreserved: batchPreserveCursor })
            results.push({ ok: true, cmd: op.action, method: val.method, result: val.result })
          }
        } catch (err) {
          const msg = err instanceof Error ? err.message : String(err)
          const code = (err && typeof err.code === 'string' && err.code) || 'FAILED'
          const cleanMsg = msg.startsWith(`${code}: `) ? msg.slice(code.length + 2) : msg
          throw new Error(`BATCH_FAILED: 1 of ${plannedOps.length} ops failed — op[${i}] ${code}: ${cleanMsg}`)
        }
      }
      const latencyMs = Math.round(Number(process.hrtime.bigint() - started) / 1000) / 1000
      return {
        ok: true,
        action: 'batch',
        tool: 'antigravity-macos-driver',
        method: 'batch.background',
        latency_ms: latencyMs,
        result: { count: results.length, results },
      }
    }

    return batchPreserveCursor ? withPreservedCursor(runLoop) : runLoop()
  }

  async function handleMacosControl(args) {
    try {
      if (!args || typeof args !== 'object') throw new Error('arguments must be an object')
      let value
      if (args.action === 'batch' && Array.isArray(args.ops)) {
        const hasOuterBg = args.background === true || args.preserve_cursor === true || hasExplicitWindowTarget(args)
        const needsMixed = hasOuterBg || args.degrade === true || args.ops.some((op) => (
          op && typeof op === 'object' && (shouldUseBackgroundInput(op) || op.preserve_cursor === true || op.degrade === true)
        ))
        value = needsMixed ? await executeMixedBatch(args) : await engine.execute(args)
      } else {
        value = await executeControlOp(args)
      }
      const maxChars = args.action === 'memory.list' ? 12000 : 6000
      return buildTextResult(renderControlValue(value, maxChars))
    } catch (error) {
      return buildTextResult(renderError(error), true)
    }
  }

  const macosInspectDef = {
    name: 'macos_inspect',
    description:
      'Zero-focus-steal macOS observation without moving the cursor. Modes: '
      + 'desktop_state (1-call displays + cursor + live frontmost + apps + windows), '
      + 'window_state (batched Accessibility Tree snapshot with stale-protected element_tokens sN:eM + window geometry + focused element; default max_depth=30; works on background windows), '
      + 'find_elements (filtered AX search by query/role returning live element_tokens & coordinates), '
      + 'ax_windows (AX window list with titles & window_ids even without Screen Recording), '
      + 'screenshot (explicit opt-in window/display capture returned as image; requires Screen Recording). '
      + 'Supports root_token subtree scoping (<20ms for dialogs/popups/menus), visible_only/region filtering, zero-size clipping filter (on by default), compact output (~50% fewer tokens), and automatic app AX profile learning/reuse via memory.json. '
      + 'Screenshots are OFF by default (include_screenshot=false) to stay ultra-fast and Accessibility-first.',
    inputSchema: {
      type: 'object',
      properties: {
        mode: {
          type: 'string',
          enum: INSPECT_MODES,
          description: 'Observation mode.',
        },
        app: { type: 'string', description: 'Target app name or bundle id (defaults to frontmost/top window).' },
        bundle_id: { type: 'string', description: 'Target bundle id, e.g. com.apple.finder.' },
        pid: { type: 'integer', description: 'Target process id.' },
        window_id: { type: 'integer', description: 'Specific CGWindowID from desktop_state / window.list.' },
        window_index: { type: 'integer', minimum: 0, description: '0-based AX window index.' },
        window_title: { type: 'string', description: 'Substring match on AX window title.' },
        root_token: { type: 'string', description: 'Optional element_token (e.g. "s1:e12" or focused.token) to scope window_state/find_elements to a single container/dialog/popup subtree without invalidating the parent window snapshot.' },
        query: { type: 'string', description: 'Case-insensitive text filter on title/description/label/value/placeholder/identifier (find_elements or window_state).' },
        role: { type: 'string', description: 'AX role filter, e.g. AXButton, AXTextField, AXLink, AXMenuItem.' },
        interactive_only: { type: 'boolean', description: 'Return only interactive/actionable controls (recommended for dense apps).' },
        visible_only: { type: 'boolean', description: 'Filter out elements outside the window viewport bounds (default false; zero-width/zero-height elements are already filtered out by default).' },
        include_zero_size: { type: 'boolean', description: 'Include zero-width/zero-height clipped elements (w <= 0 || h <= 0) that are excluded by default (default false).' },
        region: {
          type: 'object',
          properties: {
            x: { type: 'number' },
            y: { type: 'number' },
            w: { type: 'number' },
            h: { type: 'number' },
          },
          required: ['x', 'y', 'w', 'h'],
          description: 'Optional screen-coordinate bounding box {x, y, w, h}; only elements intersecting this region are returned.',
        },
        compact: { type: 'boolean', description: 'Return compact elements (token, role, text, center, flags; omits frame/actions/depth/subrole) for ~50% smaller output and lower AX IPC.' },
        include_scrollbars: { type: 'boolean', description: 'Include AXScrollBar subtrees (default false).' },
        enable_enhanced_ax: { type: 'boolean', description: 'Force AXManualAccessibility=true on Electron/Chromium apps (auto-reused from memory.json once learned).' },
        max_depth: { type: 'integer', minimum: 1, maximum: 50, description: 'Max AX tree depth (default 30 for window_state, 32 for find_elements).' },
        max_elements: { type: 'integer', minimum: 1, maximum: 500, description: 'Max elements returned (default 120 for window_state, 40 for find_elements).' },
        budget_ms: { type: 'integer', minimum: 300, maximum: 8000, description: 'Wall-clock budget for AX walk in ms (default 2500).' },
        include_screenshot: { type: 'boolean', description: 'Opt-in: attach a window/desktop screenshot image (default false; requires Screen Recording).' },
        display: { type: 'integer', minimum: 1, description: '1-based display index for mode="screenshot", or in mode="desktop_state" to select/validate a display (and scope include_screenshot=true capture).' },
        max_width: { type: 'integer', minimum: 320, maximum: 2560, description: 'Max screenshot width in pixels (default 1280).' },
        format: { type: 'string', enum: ['jpeg', 'png'], description: 'Screenshot encoding (default jpeg).' },
        quality: { type: 'number', minimum: 0.3, maximum: 1.0, description: 'JPEG quality (default 0.8).' },
      },
      required: ['mode'],
    },
  }

  async function handleMacosInspect(rawArgs) {
    try {
      if (!rawArgs || typeof rawArgs !== 'object') throw new Error('arguments must be an object')
      const mode = typeof rawArgs.mode === 'string' ? rawArgs.mode : ''
      const args = resolveMemoryForInspect(engine.memory, rawArgs)
      const usedMemoryHint = Boolean(
        typeof rawArgs.app === 'string'
        && !rawArgs.bundle_id
        && !rawArgs.pid
        && !rawArgs.window_id
        && !rawArgs.root_token
        && args.bundle_id,
      )
      const started = process.hrtime.bigint()

      if (mode === 'desktop_state') {
        let requestedDisplay = null
        if (args.display !== undefined && args.display !== null) {
          if (typeof args.display !== 'number' || !Number.isInteger(args.display) || args.display < 1) {
            throw new Error(`BAD_ARGS: display index ${String(args.display)} must be an integer >= 1`)
          }
          requestedDisplay = args.display
        }
        const batchResp = await engine.rpc({
          cmd: 'batch',
          args: {
            ops: [
              { cmd: 'screen.info', args: {} },
              { cmd: 'app.frontmost', args: {} },
              { cmd: 'app.list', args: {} },
              { cmd: 'window.list', args: {} },
            ],
          },
        }, { timeoutMs: 12000 })
        if (!batchResp || !batchResp.result || !Array.isArray(batchResp.result.results)) {
          throw new Error('ENGINE_ERROR: failed to collect desktop_state via native driver')
        }
        const [scr, front, apps, wins] = batchResp.result.results
        const screenResult = scr && scr.ok ? scr.result : null
        let selectedDisplay = null
        if (requestedDisplay !== null) {
          if (!screenResult || !Array.isArray(screenResult.displays)) {
            throw new Error(`ENGINE_ERROR: screen.info unavailable to validate display index ${requestedDisplay}`)
          }
          if (requestedDisplay > screenResult.displays.length) {
            throw new Error(
              `BAD_ARGS: display index ${requestedDisplay} out of range (active displays: ${screenResult.displays.length})`,
            )
          }
          selectedDisplay = { index: requestedDisplay, ...screenResult.displays[requestedDisplay - 1] }
        }
        const frontResult = front && front.ok ? front.result : null
        const appsResult = apps && apps.ok ? apps.result : null
        let winsResult = wins && wins.ok ? wins.result : null
        const allDesktopApps = appsResult && Array.isArray(appsResult.apps) ? appsResult.apps : []
        for (const a of allDesktopApps) {
          if (a && Number.isFinite(a.pid)) {
            cacheAppIdentity(a.pid, null, a.bundle_id || a.app || a.name || '')
          }
        }
        if (winsResult && Array.isArray(winsResult.windows)) {
          for (const w of winsResult.windows) {
            if (w && Number.isFinite(w.window_id) && Number.isFinite(w.pid)) {
              cacheAppIdentity(w.pid, w.window_id, pidToAppKey.get(Math.trunc(w.pid)) || w.app || '')
            }
          }
        }
        if (winsResult && Array.isArray(winsResult.windows) && (args.app || args.bundle_id || Number.isFinite(args.pid))) {
          const pidMap = new Map()
          for (const a of allDesktopApps) {
            if (a && Number.isFinite(a.pid)) pidMap.set(a.pid, a)
          }
          const matchedApp = allDesktopApps.find((a) => appMatches(a, args))
          if (matchedApp) recordObservedAppSafe(engine.memory, rawArgs.app, matchedApp)
          const filtered = winsResult.windows.filter((w) => {
            const enriched = { ...(pidMap.get(w.pid) || {}), pid: w.pid, app: w.app }
            return appMatches(enriched, args)
          })
          winsResult = { count: filtered.length, windows: filtered }
        }
        const result = {
          screen: screenResult,
          ...(selectedDisplay ? { selected_display: selectedDisplay } : {}),
          frontmost: frontResult,
          apps: appsResult,
          windows: winsResult,
        }
        let screenshot = null
        if (args.include_screenshot === true) {
          const capResp = await driver.request('capture', {
            ...(requestedDisplay !== null ? { display: requestedDisplay } : {}),
            ...(Number.isFinite(args.max_width) ? { max_width: Math.trunc(args.max_width) } : {}),
            ...(typeof args.format === 'string' ? { format: args.format } : {}),
            ...(Number.isFinite(args.quality) ? { quality: args.quality } : {}),
          }, 15000)
          screenshot = capResp.result
          result.screenshot = stripBase64ForText(screenshot)
        }
        const latencyMs = Math.round(Number(process.hrtime.bigint() - started) / 1000) / 1000
        const text = renderControlValue(
          { action: 'inspect.desktop_state', method: 'native.batch', latency_ms: latencyMs, result },
          14000,
        )
        return buildMultimodalResult(text, screenshot)
      }

      if (mode === 'window_state' || mode === 'find_elements') {
        const cmd = mode === 'find_elements' ? 'ax.find' : 'ax.snapshot'
        const validRegion = validateRegionArg(args.region)
        const defaultDepth = mode === 'find_elements' ? 32 : 30
        const baseArgs = validRegion ? { ...args, region: validRegion } : args
        const { args: hintedArgs, profileApplied } = applyUiProfileHints(
          engine.memory,
          rawArgs,
          baseArgs,
          defaultDepth,
          inferCachedAppKey(baseArgs),
        )
        const timeoutMs = Math.max(5000, (Number(hintedArgs.budget_ms) || 2500) + 6000)
        let resp
        let memoryState = (usedMemoryHint || profileApplied) ? 'hit' : 'miss'
        try {
          resp = await driver.request(cmd, hintedArgs, timeoutMs)
        } catch (err) {
          if (usedMemoryHint && err && err.code === 'APP_NOT_FOUND') {
            engine.memory.forgetApp(rawArgs.app)
            const retryBase = validRegion ? { ...rawArgs, region: validRegion } : rawArgs
            resp = await driver.request(cmd, retryBase, timeoutMs)
            memoryState = 'stale'
          } else {
            throw err
          }
        }
        if (resp.result && resp.result.app && typeof resp.result.app === 'object') {
          cacheAppIdentity(
            resp.result.app.pid,
            resp.result.window?.window_id,
            resp.result.app.bundle_id || resp.result.app.name || '',
          )
          const recorded = recordObservedAppSafe(engine.memory, rawArgs.app, resp.result.app)
          if (!hintedArgs.root_token && typeof engine.memory.recordAppProfile === 'function') {
            engine.memory.recordAppProfile(resp.result.app, {
              enhancedAxUsed: Boolean(resp.result.enhanced_ax_used),
              maxObservedDepth: resp.result.max_element_depth,
              visitedNodes: resp.result.visited_nodes,
            })
          }
          if (recorded && memoryState === 'miss') memoryState = 'recorded'
        }
        const screenshot = resp.result && resp.result.screenshot ? resp.result.screenshot : null
        const cleanResult = stripBase64ForText(resp.result)
        if (profileApplied && cleanResult && typeof cleanResult === 'object') {
          cleanResult.memory_profile_applied = profileApplied
        }
        const trimmedResult = trimInspectResult(cleanResult, 18000)
        const text = renderControlValue(
          {
            action: `inspect.${mode}`,
            method: resp.method || cmd,
            latency_ms: Math.round(Number(resp.latency_us) || 0) / 1000,
            ...(memoryState !== 'miss' ? { memory: memoryState } : {}),
            result: trimmedResult,
          },
          18000,
        )
        return buildMultimodalResult(text, screenshot)
      }

      if (mode === 'ax_windows') {
        let resp
        try {
          resp = await driver.request('ax.windows', args, 8000)
        } catch (err) {
          if (usedMemoryHint && err && err.code === 'APP_NOT_FOUND') {
            engine.memory.forgetApp(rawArgs.app)
            resp = await driver.request('ax.windows', rawArgs, 8000)
          } else {
            throw err
          }
        }
        if (resp.result && typeof resp.result === 'object') {
          const appKey = resp.result.bundle_id || resp.result.app || ''
          cacheAppIdentity(resp.result.pid, null, appKey)
          if (Array.isArray(resp.result.windows)) {
            for (const w of resp.result.windows) {
              if (w && Number.isFinite(w.window_id)) cacheAppIdentity(resp.result.pid, w.window_id, appKey)
            }
          }
          recordObservedAppSafe(engine.memory, rawArgs.app, resp.result)
        }
        const text = renderControlValue(
          {
            action: 'inspect.ax_windows',
            method: resp.method || 'ax.windows',
            latency_ms: Math.round(Number(resp.latency_us) || 0) / 1000,
            result: resp.result,
          },
          10000,
        )
        return buildTextResult(text)
      }

      if (mode === 'screenshot') {
        let resp
        try {
          resp = await driver.request('capture', args, 15000)
        } catch (err) {
          if (usedMemoryHint && err && err.code === 'APP_NOT_FOUND') {
            engine.memory.forgetApp(rawArgs.app)
            resp = await driver.request('capture', rawArgs, 15000)
          } else {
            throw err
          }
        }
        const screenshot = resp.result
        const cleanResult = stripBase64ForText(screenshot)
        const text = renderControlValue(
          {
            action: 'inspect.screenshot',
            method: resp.method || 'screencapture',
            latency_ms: Math.round(Number(resp.latency_us) || 0) / 1000,
            result: cleanResult,
          },
          4000,
        )
        return buildMultimodalResult(text, screenshot)
      }

      throw new Error(`unknown inspect mode: ${String(mode)} (expected one of ${INSPECT_MODES.join(', ')})`)
    } catch (error) {
      return buildTextResult(renderError(error), true)
    }
  }

  const macosElementDef = {
    name: 'macos_element',
    description:
      'Background element-grounded interaction using an element_token (e.g. "s1:e12") from macos_inspect. '
      + 'Invokes native macOS Accessibility actions (press, set_value, focus, show_menu, confirm, cancel, increment, decrement, '
      + 'scroll_into_view, open, pick, raise, custom, read) and background SkyLight gestures (hover, double_click, scroll) '
      + 'directly on the element WITHOUT moving the main-screen cursor or stealing focus. '
      + 'Enforces stale-token protection (STALE_ELEMENT_TOKEN when a window was re-snapshotted or UI changed). '
      + 'Set fallback_click=true when press/show_menu/set_value is unsupported by AX: defaults to background SkyLight delivery (SLEventPostToPid, zero cursor warp, zero focus steal) whenever window_id is known, or pass delivery="foreground" (with optional preserve_cursor=true) for OpenGL/Metal viewports.',
    inputSchema: {
      type: 'object',
      properties: {
        element_token: {
          type: 'string',
          description: 'Element token from macos_inspect, e.g. "s1:e12".',
        },
        action: {
          type: 'string',
          enum: ELEMENT_ACTIONS,
          description: 'Accessibility or background gesture action to perform (default press).',
        },
        text: {
          type: 'string',
          description: 'Text value for set_value.',
        },
        append: {
          type: 'boolean',
          description: 'Append to existing AXValue instead of replacing (set_value).',
        },
        ax_action: {
          type: 'string',
          description: 'Exact AX action name when action="custom" (e.g. "AXShowMenu").',
        },
        dy: {
          type: 'number',
          description: 'Vertical scroll delta for action="scroll" (positive up, negative down).',
        },
        dx: {
          type: 'number',
          description: 'Horizontal scroll delta for action="scroll" (default 0).',
        },
        modifiers: {
          type: 'array',
          items: { type: 'string' },
          description: 'Optional modifier keys for double_click or fallback_click (e.g. ["cmd"]).',
        },
        fallback_click: {
          type: 'boolean',
          description: 'If press/show_menu/set_value is unsupported by AX (or set_value did not take effect), fall back to targeted SkyLight background click/type (default, zero cursor warp & zero focus steal) or foreground global HID click when delivery="foreground" or window_id is unavailable.',
        },
        delivery: {
          type: 'string',
          enum: ['background', 'foreground'],
          description: 'Fallback transport for fallback_click=true: "background" (default, SkyLight SLEventPostToPid, never moves cursor or steals focus) or "foreground" (global HID + app.activate).',
        },
        preserve_cursor: {
          type: 'boolean',
          description: 'When delivery="foreground" (or windowless fallback) uses global HID click, save and restore the physical mouse cursor position.',
        },
      },
      required: ['element_token'],
    },
  }

  async function handleMacosElement(args) {
    try {
      if (!args || typeof args !== 'object') throw new Error('arguments must be an object')
      const token = typeof args.element_token === 'string' ? args.element_token.trim() : ''
      if (!token) throw new Error('element_token is required (format s<n>:e<m>)')
      const action = typeof args.action === 'string' ? args.action : 'press'
      if (!ELEMENT_ACTIONS.includes(action)) {
        throw new Error(`action must be one of ${ELEMENT_ACTIONS.join(', ')}`)
      }
      if (args.delivery !== undefined && args.delivery !== 'background' && args.delivery !== 'foreground') {
        throw new Error('delivery must be one of background, foreground')
      }

      const hasValidCenter = (detail) => Boolean(
        detail
        && detail.center
        && Number.isFinite(detail.center.x)
        && Number.isFinite(detail.center.y),
      )

      const fallbackHostPid = (detail) => {
        if (!detail || typeof detail !== 'object') return 0
        if (Number.isFinite(detail.host_pid) && detail.host_pid > 0) return Math.trunc(detail.host_pid)
        if (Number.isFinite(detail.pid) && detail.pid > 0) return Math.trunc(detail.pid)
        return 0
      }

      const fallbackHostWindowId = (detail) => {
        if (!detail || typeof detail !== 'object') return 0
        if (Number.isFinite(detail.host_window_id) && detail.host_window_id > 0) return Math.trunc(detail.host_window_id)
        if (Number.isFinite(detail.window_id) && detail.window_id > 0) return Math.trunc(detail.window_id)
        return 0
      }

      const canUseBackgroundFallback = (detail) => Boolean(
        args.delivery !== 'foreground'
        && fallbackHostPid(detail) > 0
        && fallbackHostWindowId(detail) > 0
        && hasValidCenter(detail),
      )

      const buildTypeOps = (value, isMultiline) => {
        if (!isMultiline || !/[\r\n]/.test(value)) {
          return [{ action: 'text.type', text: value }]
        }
        const lines = value.split(/\r\n|\r|\n/)
        const out = []
        for (let i = 0; i < lines.length; i += 1) {
          if (i > 0) {
            out.push({ action: 'key.press', combo: 'return' })
            out.push({ action: 'sleep', ms: 25 })
          }
          if (lines[i].length > 0) {
            out.push({ action: 'text.type', text: lines[i] })
            if (i < lines.length - 1) out.push({ action: 'sleep', ms: 20 })
          }
        }
        return out
      }

      const recordElementSuccess = (detailObj, method, needsFallbackClick) => {
        if (action === 'read' || !detailObj || typeof detailObj !== 'object') return
        recordObservedAppSafe(engine.memory, null, detailObj)
        const hasRemoteXpc = Boolean(
          detailObj.remote_xpc_pid
          || detailObj.hover?.remote_xpc_pid
          || detailObj.click?.remote_xpc_pid
          || detailObj.scroll?.remote_xpc_pid,
        )
        if (hasRemoteXpc && typeof engine.memory.recordAppProfile === 'function') {
          engine.memory.recordAppProfile(
            { app: detailObj.app || '', bundle_id: detailObj.bundle_id || '' },
            { hasRemoteXpcPanels: true },
          )
        }
        if (detailObj.locator && typeof engine.memory.recordElementInteraction === 'function') {
          engine.memory.recordElementInteraction({
            app: detailObj.app || '',
            bundle_id: detailObj.bundle_id || '',
            window_title: detailObj.window_title || '',
            locator: detailObj.locator,
            action,
            method,
            needsFallbackClick,
          })
        }
      }

      const shouldAutoBackgroundFallback = (detail) => {
        if (args.fallback_click !== undefined) return false
        if (!canUseBackgroundFallback(detail)) return false
        if (!detail || !detail.locator || typeof engine.memory.lookupElementHint !== 'function') return false
        const appKey = detail.bundle_id || detail.app || ''
        if (!appKey) return false
        const hint = engine.memory.lookupElementHint(appKey, detail.locator)
        return Boolean(hint && hint.needs_fallback_click === true)
      }

      const runSetValueFallback = async (detail, { fromMemory = false } = {}) => {
        const append = args.append === true
        if (append && args.text.length === 0) {
          const text = renderControlValue({
            action: 'element.set_value',
            method: 'fallback.append_noop',
            latency_ms: 0,
            result: {
              element_token: token,
              fallback_click: true,
              activated: false,
              append: true,
              center: detail.center,
              chars: 0,
              applied: true,
            },
          }, 6000)
          return buildTextResult(text)
        }

        const isMultiline = ['AXTextArea', 'AXTextView', 'AXWebArea'].includes(detail.role)

        if (canUseBackgroundFallback(detail)) {
          const started = process.hrtime.bigint()
          const target = { pid: fallbackHostPid(detail), window_id: fallbackHostWindowId(detail) }
          const bgClickRes = await driver.request('bg.click', {
            ...target,
            x: detail.center.x,
            y: detail.center.y,
            button: 'left',
            count: 1,
          }, 10000)
          await sleep(50)
          if (append) {
            if (isMultiline) {
              await driver.request('bg.key', { ...target, combo: 'cmd+down', mode: 'press' }, 8000)
              await sleep(20)
            }
            await driver.request('bg.key', { ...target, combo: 'cmd+right', mode: 'press' }, 8000)
            await sleep(20)
            await driver.request('bg.type', { ...target, text: args.text }, 15000)
          } else {
            await driver.request('bg.key', { ...target, combo: 'cmd+a', mode: 'press' }, 8000)
            await sleep(25)
            await driver.request('bg.key', { ...target, combo: 'delete', mode: 'press' }, 8000)
            if (args.text.length > 0) {
              await sleep(25)
              await driver.request('bg.type', { ...target, text: args.text }, 15000)
            }
          }
          const enrichedDetail = bgClickRes?.result?.remote_xpc_pid
            ? { ...detail, remote_xpc_pid: bgClickRes.result.remote_xpc_pid, host_pid: bgClickRes.result.host_pid ?? target.pid }
            : detail
          recordElementSuccess(enrichedDetail, 'fallback.bg.click_type', true)
          const latencyMs = Math.round(Number(process.hrtime.bigint() - started) / 1000) / 1000
          const text = renderControlValue({
            action: 'element.set_value',
            method: 'fallback.bg.click_type',
            latency_ms: latencyMs,
            ...(fromMemory ? { memory: 'hit' } : {}),
            result: {
              element_token: token,
              fallback_click: true,
              ...(fromMemory ? { memory_fallback_click: true } : {}),
              background: true,
              cursor_moved: false,
              activated: false,
              pid: bgClickRes?.result?.pid ?? target.pid,
              window_id: bgClickRes?.result?.window_id ?? target.window_id,
              ...(bgClickRes?.result?.remote_xpc_pid
                ? { remote_xpc_pid: bgClickRes.result.remote_xpc_pid, host_pid: bgClickRes.result.host_pid ?? target.pid }
                : {}),
              ...(append ? { append: true } : {}),
              center: detail.center,
              chars: args.text.length,
              applied: true,
            },
          }, 6000)
          return buildTextResult(text)
        }

        const runForegroundSetValue = async () => {
          let activated = false
          const actPid = fallbackHostPid(detail)
          if (detail.app_active === false && actPid > 0) {
            await engine.execute({ action: 'app.activate', pid: actPid })
            activated = true
            await sleep(200)
          }

          const ops = [
            { action: 'mouse.click', x: detail.center.x, y: detail.center.y, button: 'left', count: 1 },
            { action: 'sleep', ms: 60 },
          ]
          let method = 'fallback.click_text_set'
          if (append) {
            if (isMultiline) {
              ops.push({ action: 'key.press', combo: 'cmd+down' })
              ops.push({ action: 'sleep', ms: 20 })
            }
            ops.push({ action: 'key.press', combo: 'cmd+right' })
            ops.push({ action: 'sleep', ms: 25 })
            ops.push(...buildTypeOps(args.text, isMultiline))
            method = 'fallback.click_text_type'
          } else {
            ops.push({ action: 'key.press', combo: 'cmd+a' })
            ops.push({ action: 'sleep', ms: 20 })
            ops.push({ action: 'key.press', combo: 'delete' })
            if (args.text.length > 0) {
              ops.push({ action: 'sleep', ms: 20 })
              ops.push({ action: 'text.set', text: args.text })
            }
          }
          let batchRes
          try {
            batchRes = await engine.execute({ action: 'batch', ops })
          } catch (batchErr) {
            const msg = batchErr instanceof Error ? batchErr.message : String(batchErr)
            if (!append && args.text.length > 0 && msg.includes('AX_NO_TEXT_TARGET')) {
              batchRes = await engine.execute({ action: 'batch', ops: buildTypeOps(args.text, isMultiline) })
              method = 'fallback.click_text_type'
            } else {
              throw batchErr
            }
          }
          recordElementSuccess(detail, method, true)
          return {
            action: 'element.set_value',
            method,
            latency_ms: batchRes.latency_ms,
            result: {
              element_token: token,
              fallback_click: true,
              activated,
              ...(append ? { append: true } : {}),
              center: detail.center,
              chars: args.text.length,
              applied: true,
            },
          }
        }

        const out = args.preserve_cursor === true
          ? await withPreservedCursor(runForegroundSetValue)
          : await runForegroundSetValue()
        return buildTextResult(renderControlValue(out, 6000))
      }

      try {
        const resp = await driver.request('ax.act', {
          element_token: token,
          action,
          ...(typeof args.text === 'string' ? { text: args.text } : {}),
          ...(args.append === true ? { append: true } : {}),
          ...(typeof args.ax_action === 'string' ? { ax_action: args.ax_action } : {}),
          ...(Number.isFinite(args.dy) ? { dy: args.dy } : {}),
          ...(Number.isFinite(args.dx) ? { dx: args.dx } : {}),
          ...(Array.isArray(args.modifiers) ? { modifiers: args.modifiers.map(String) } : {}),
        }, 10000)

        if (
          action === 'set_value'
          && typeof args.text === 'string'
          && resp.result
          && resp.result.applied === false
          && hasValidCenter(resp.result)
        ) {
          const fromMemory = args.fallback_click !== true && shouldAutoBackgroundFallback(resp.result)
          if (args.fallback_click === true || fromMemory) {
            return await runSetValueFallback(resp.result, { fromMemory })
          }
        }

        const usedMethod = resp.method || `ax.${action}`
        if (resp.result && resp.result.applied !== false) {
          const nativeAxAction = ['press', 'show_menu', 'set_value'].includes(action)
          recordElementSuccess(resp.result, usedMethod, nativeAxAction ? false : undefined)
        }

        const text = renderControlValue({
          action: `element.${action}`,
          method: usedMethod,
          latency_ms: Math.round(Number(resp.latency_us) || 0) / 1000,
          result: resp.result,
        }, 6000)
        return buildTextResult(text)
      } catch (err) {
        const hasCenter = hasValidCenter(err && err.detail)
        if (
          (action === 'press' || action === 'show_menu')
          && err
          && err.code === 'AX_ACTION_UNSUPPORTED'
          && hasCenter
        ) {
          const fromMemory = args.fallback_click !== true && shouldAutoBackgroundFallback(err.detail)
          if (args.fallback_click === true || fromMemory) {
            const button = action === 'show_menu' ? 'right' : 'left'
            if (canUseBackgroundFallback(err.detail)) {
              const targetPid = fallbackHostPid(err.detail)
              const targetWid = fallbackHostWindowId(err.detail)
              const bgRes = await driver.request('bg.click', {
                pid: targetPid,
                window_id: targetWid,
                x: err.detail.center.x,
                y: err.detail.center.y,
                button,
                count: 1,
                ...(Array.isArray(args.modifiers) ? { modifiers: args.modifiers.map(String) } : {}),
              }, 10000)
              recordElementSuccess(err.detail, 'fallback.bg.click', true)
              const text = renderControlValue({
                action: `element.${action}`,
                method: 'fallback.bg.click',
                latency_ms: Math.round(Number(bgRes.latency_us) || 0) / 1000,
                ...(fromMemory ? { memory: 'hit' } : {}),
                result: {
                  element_token: token,
                  fallback_click: true,
                  ...(fromMemory ? { memory_fallback_click: true } : {}),
                  background: true,
                  cursor_moved: false,
                  activated: false,
                  pid: bgRes.result?.pid ?? targetPid,
                  window_id: bgRes.result?.window_id ?? targetWid,
                  ...(bgRes.result?.remote_xpc_pid ? { remote_xpc_pid: bgRes.result.remote_xpc_pid, host_pid: bgRes.result.host_pid ?? targetPid } : {}),
                  center: err.detail.center,
                  click: bgRes.result,
                },
              }, 6000)
              return buildTextResult(text)
            }

            const runForegroundClick = async () => {
              let activated = false
              const actPid = fallbackHostPid(err.detail)
              if (err.detail.app_active === false && actPid > 0) {
                await engine.execute({ action: 'app.activate', pid: actPid })
                activated = true
                await sleep(80)
              }
              const clickRes = await engine.execute({
                action: 'mouse.click',
                x: err.detail.center.x,
                y: err.detail.center.y,
                button,
                count: 1,
              })
              const method = `fallback.${clickRes.method || 'mouse.click'}`
              recordElementSuccess(err.detail, method, true)
              return {
                action: `element.${action}`,
                method,
                latency_ms: clickRes.latency_ms,
                result: {
                  element_token: token,
                  fallback_click: true,
                  activated,
                  center: err.detail.center,
                  click: clickRes.result,
                },
              }
            }

            const out = args.preserve_cursor === true
              ? await withPreservedCursor(runForegroundClick)
              : await runForegroundClick()
            return buildTextResult(renderControlValue(out, 6000))
          }
        }
        if (
          action === 'set_value'
          && typeof args.text === 'string'
          && err
          && err.code === 'AX_SET_VALUE_FAILED'
          && hasCenter
        ) {
          const fromMemory = args.fallback_click !== true && shouldAutoBackgroundFallback(err.detail)
          if (args.fallback_click === true || fromMemory) {
            return await runSetValueFallback(err.detail, { fromMemory })
          }
        }
        throw err
      }
    } catch (error) {
      return buildTextResult(renderError(error), true)
    }
  }

  const macosWaitDef = {
    name: 'macos_wait',
    description:
      'Wait deterministically (with clean polling) until a macOS UI/system condition is met: '
      + 'app_running, app_frontmost, window_appears, window_disappears, element_appears (returns matched element_tokens immediately!), '
      + 'element_disappears, or clipboard_changes. Avoids blind sleeps and wasted turns.',
    inputSchema: {
      type: 'object',
      properties: {
        condition: {
          type: 'string',
          enum: WAIT_CONDITIONS,
          description: 'Condition to wait for.',
        },
        app: { type: 'string', description: 'App name or bundle id.' },
        bundle_id: { type: 'string', description: 'App bundle id.' },
        pid: { type: 'integer', description: 'Target process id.' },
        window_id: { type: 'integer', description: 'Specific CGWindowID for element_appears / element_disappears.' },
        window_title: { type: 'string', description: 'Target AX window title substring for element_appears / element_disappears.' },
        root_token: { type: 'string', description: 'Optional element_token to scope element_appears / element_disappears to a single container/dialog subtree.' },
        title: { type: 'string', description: 'Window title substring (window_appears / window_disappears).' },
        query: { type: 'string', description: 'AX element text query (element_appears / element_disappears).' },
        role: { type: 'string', description: 'AX role filter (element_appears / element_disappears).' },
        interactive_only: { type: 'boolean', description: 'Match interactive elements only (element_appears / element_disappears).' },
        visible_only: { type: 'boolean', description: 'Match only elements intersecting the window viewport (element_appears / element_disappears).' },
        region: {
          type: 'object',
          properties: {
            x: { type: 'number' },
            y: { type: 'number' },
            w: { type: 'number' },
            h: { type: 'number' },
          },
          required: ['x', 'y', 'w', 'h'],
          description: 'Optional screen-coordinate bounding box {x, y, w, h} for element_appears / element_disappears.',
        },
        enable_enhanced_ax: { type: 'boolean', description: 'Force AXManualAccessibility=true on Electron/Chromium apps during element waits.' },
        max_depth: { type: 'integer', minimum: 1, maximum: 50, description: 'Max AX tree depth for element waits (default 32).' },
        previous_text: { type: 'string', description: 'Baseline clipboard string (clipboard_changes; auto-sampled if omitted).' },
        timeout_ms: { type: 'integer', minimum: 100, maximum: 30000, description: 'Max wait time in ms (default 5000).' },
        interval_ms: { type: 'integer', minimum: 50, maximum: 2000, description: 'Poll interval in ms (default 200).' },
      },
      required: ['condition'],
    },
  }

  function isFatalWaitError(err) {
    if (!err) return false
    const code = typeof err.code === 'string' ? err.code : ''
    if (['AX_PERMISSION_MISSING', 'DRIVER_MISSING', 'BAD_ARGS', 'BAD_TOKEN'].includes(code)) return true
    const msg = err instanceof Error ? err.message : String(err)
    return /\b(AX_PERMISSION_MISSING|DRIVER_MISSING)\b/.test(msg)
  }

  async function findMatchingWindow(args, wantTitle, { onAppNotFound } = {}) {
    if (args.app || args.bundle_id || Number.isFinite(args.pid)) {
      try {
        const resp = await driver.request('ax.windows', args, 4000)
        const wins = Array.isArray(resp.result.windows) ? resp.result.windows : []
        const hit = wins.find((w) => {
          if (w.role === 'AXScrollArea') return false
          if (wantTitle && !String(w.title || '').toLowerCase().includes(wantTitle)) return false
          return true
        })
        return hit ? { method: 'poll.ax_windows', window: hit, appInfo: resp.result } : null
      } catch (err) {
        if (isFatalWaitError(err)) throw err
        if (err?.code === 'APP_NOT_FOUND' && typeof onAppNotFound === 'function' && onAppNotFound()) {
          return findMatchingWindow({ ...args, bundle_id: undefined }, wantTitle)
        }
        return null
      }
    }

    const list = await engine.execute({ action: 'window.list' })
    const wins = Array.isArray(list.result.windows) ? list.result.windows : []
    const cgHit = wins.find((w) => {
      if (wantTitle && !String(w.title || '').toLowerCase().includes(wantTitle)) return false
      return true
    })
    if (cgHit) return { method: 'poll.window_list', window: cgHit }

    if (wantTitle) {
      const seenPids = new Set()
      for (const w of wins) {
        if (!Number.isFinite(w.pid) || seenPids.has(w.pid)) continue
        seenPids.add(w.pid)
        if (seenPids.size > 12) break
        try {
          const resp = await driver.request('ax.windows', { pid: w.pid }, 2500)
          const axWins = Array.isArray(resp.result.windows) ? resp.result.windows : []
          const hit = axWins.find((aw) => aw.role !== 'AXScrollArea' && String(aw.title || '').toLowerCase().includes(wantTitle))
          if (hit) {
            return {
              method: 'poll.ax_windows_scan',
              window: { ...hit, app: resp.result.app, bundle_id: resp.result.bundle_id, pid: resp.result.pid },
            }
          }
        } catch (err) {
          if (isFatalWaitError(err)) throw err
        }
      }
    }
    return null
  }

  function appMatches(info, target) {
    if (!info || typeof info !== 'object') return false
    if (Number.isFinite(target.pid) && Number(info.pid) === Math.trunc(target.pid)) return true
    if (target.bundle_id && String(info.bundle_id || '').toLowerCase() === target.bundle_id.toLowerCase()) return true
    if (target.app) {
      const want = target.app.toLowerCase().replace(/\.app$/, '')
      const name = String(info.app || info.name || '').toLowerCase()
      const bid = String(info.bundle_id || '').toLowerCase()
      const rawPath = String(info.path || '')
      const base = rawPath ? rawPath.split('/').pop().toLowerCase().replace(/\.app$/, '') : ''
      if (name === want || bid === want || base === want || name.includes(want)) return true
    }
    return false
  }

  async function handleMacosWait(rawArgs) {
    try {
      if (!rawArgs || typeof rawArgs !== 'object') throw new Error('arguments must be an object')
      const condition = typeof rawArgs.condition === 'string' ? rawArgs.condition : ''
      if (!WAIT_CONDITIONS.includes(condition)) {
        throw new Error(`condition must be one of ${WAIT_CONDITIONS.join(', ')}`)
      }
      let args = resolveMemoryForInspect(engine.memory, rawArgs)
      let usedMemoryHint = Boolean(
        typeof rawArgs.app === 'string'
        && !rawArgs.bundle_id
        && !rawArgs.pid
        && !rawArgs.window_id
        && !rawArgs.root_token
        && args.bundle_id,
      )
      const timeoutMs = Number.isFinite(args.timeout_ms)
        ? Math.max(100, Math.min(30000, Math.trunc(args.timeout_ms)))
        : 5000
      const intervalMs = Number.isFinite(args.interval_ms)
        ? Math.max(50, Math.min(2000, Math.trunc(args.interval_ms)))
        : 200

      const started = Date.now()
      const deadline = started + timeoutMs
      let polls = 0

      let baselineClipboard = typeof args.previous_text === 'string' ? args.previous_text : null
      if (condition === 'clipboard_changes' && baselineClipboard === null) {
        const cur = await engine.execute({ action: 'clipboard.get' })
        baselineClipboard = String(cur.result.text || '')
      }

      if ((condition === 'app_running' || condition === 'app_frontmost') && !args.app && !args.bundle_id && !Number.isFinite(args.pid)) {
        throw new Error(`app, bundle_id, or pid is required for ${condition}`)
      }
      if ((condition === 'element_appears' || condition === 'element_disappears') && !args.query && !args.role) {
        throw new Error(`query or role is required for ${condition}`)
      }
      const validWaitRegion = (condition === 'element_appears' || condition === 'element_disappears')
        ? validateRegionArg(args.region)
        : undefined
      let hintedWaitArgs = (condition === 'element_appears' || condition === 'element_disappears')
        ? applyUiProfileHints(engine.memory, rawArgs, args, 32, inferCachedAppKey(args)).args
        : args

      const healStaleWaitHint = () => {
        if (!usedMemoryHint) return false
        engine.memory.forgetApp(rawArgs.app)
        usedMemoryHint = false
        args = rawArgs
        hintedWaitArgs = (condition === 'element_appears' || condition === 'element_disappears')
          ? applyUiProfileHints(engine.memory, rawArgs, rawArgs, 32, inferCachedAppKey(rawArgs)).args
          : rawArgs
        return true
      }

      while (true) {
        polls += 1
        if (condition === 'app_running') {
          const list = await engine.execute({ action: 'app.list' })
          const apps = Array.isArray(list.result.apps) ? list.result.apps : []
          const match = apps.find((a) => appMatches(a, args))
          if (match) {
            recordObservedAppSafe(engine.memory, rawArgs.app, match)
            return buildTextResult(renderControlValue({
              action: `wait.${condition}`,
              method: 'poll.app_list',
              latency_ms: Date.now() - started,
              result: { matched: true, polls, app: match },
            }))
          }
        } else if (condition === 'app_frontmost') {
          try {
            const front = await engine.execute({ action: 'app.frontmost' })
            if (appMatches(front.result, args)) {
              recordObservedAppSafe(engine.memory, rawArgs.app, front.result)
              return buildTextResult(renderControlValue({
                action: `wait.${condition}`,
                method: 'poll.app_frontmost',
                latency_ms: Date.now() - started,
                result: { matched: true, polls, app: front.result },
              }))
            }
          } catch (err) {
            const msg = err instanceof Error ? err.message : String(err)
            if (!msg.includes('APP_NOT_FOUND')) throw err
          }
        } else if (condition === 'window_appears' || condition === 'window_disappears') {
          const wantTitle = typeof args.title === 'string'
            ? args.title.toLowerCase()
            : (typeof args.window_title === 'string' ? args.window_title.toLowerCase() : '')
          const found = await findMatchingWindow(args, wantTitle, { onAppNotFound: healStaleWaitHint })
          if (condition === 'window_appears' && found) {
            recordObservedAppSafe(engine.memory, rawArgs.app, found.appInfo || found.window)
            return buildTextResult(renderControlValue({
              action: `wait.${condition}`,
              method: found.method,
              latency_ms: Date.now() - started,
              result: { matched: true, polls, window: found.window },
            }))
          }
          if (condition === 'window_disappears' && !found) {
            return buildTextResult(renderControlValue({
              action: `wait.${condition}`,
              method: 'poll.window_absent',
              latency_ms: Date.now() - started,
              result: { matched: true, polls, absent: true },
            }))
          }
        } else if (condition === 'element_appears' || condition === 'element_disappears') {
          try {
            const findArgs = {
              ...(hintedWaitArgs.root_token ? { root_token: hintedWaitArgs.root_token } : {}),
              ...(hintedWaitArgs.app ? { app: hintedWaitArgs.app } : {}),
              ...(hintedWaitArgs.bundle_id ? { bundle_id: hintedWaitArgs.bundle_id } : {}),
              ...(Number.isFinite(hintedWaitArgs.pid) ? { pid: Math.trunc(hintedWaitArgs.pid) } : {}),
              ...(Number.isFinite(hintedWaitArgs.window_id) ? { window_id: Math.trunc(hintedWaitArgs.window_id) } : {}),
              ...(typeof hintedWaitArgs.window_title === 'string' ? { window_title: hintedWaitArgs.window_title } : {}),
              ...(typeof hintedWaitArgs.query === 'string' ? { query: hintedWaitArgs.query } : {}),
              ...(typeof hintedWaitArgs.role === 'string' ? { role: hintedWaitArgs.role } : {}),
              ...(hintedWaitArgs.interactive_only === true ? { interactive_only: true } : {}),
              ...(hintedWaitArgs.visible_only === true ? { visible_only: true } : {}),
              ...(validWaitRegion ? { region: validWaitRegion } : {}),
              ...(hintedWaitArgs.enable_enhanced_ax === true ? { enable_enhanced_ax: true } : {}),
              ...(Number.isFinite(hintedWaitArgs.max_depth) ? { max_depth: Math.trunc(hintedWaitArgs.max_depth) } : {}),
              max_elements: 10,
              budget_ms: Math.min(2000, Math.max(500, deadline - Date.now())),
            }
            const resp = await driver.request('ax.find', findArgs, 5000)
            const elems = Array.isArray(resp.result.elements) ? resp.result.elements : []
            if (condition === 'element_appears' && elems.length > 0) {
              if (resp.result.app) {
                cacheAppIdentity(
                  resp.result.app.pid,
                  resp.result.window?.window_id,
                  resp.result.app.bundle_id || resp.result.app.name || '',
                )
                recordObservedAppSafe(engine.memory, rawArgs.app, resp.result.app)
                if (!findArgs.root_token && typeof engine.memory.recordAppProfile === 'function') {
                  engine.memory.recordAppProfile(resp.result.app, {
                    enhancedAxUsed: Boolean(resp.result.enhanced_ax_used),
                    maxObservedDepth: resp.result.max_element_depth,
                    visitedNodes: resp.result.visited_nodes,
                  })
                }
              }
              return buildTextResult(renderControlValue({
                action: `wait.${condition}`,
                method: 'poll.ax_find',
                latency_ms: Date.now() - started,
                result: {
                  matched: true,
                  polls,
                  snapshot_id: resp.result.snapshot_id,
                  elements: elems,
                },
              }))
            }
            if (condition === 'element_disappears' && elems.length === 0) {
              return buildTextResult(renderControlValue({
                action: `wait.${condition}`,
                method: 'poll.ax_find_absent',
                latency_ms: Date.now() - started,
                result: { matched: true, polls, absent: true },
              }))
            }
          } catch (err) {
            if (isFatalWaitError(err)) throw err
            if (err?.code === 'APP_NOT_FOUND' && healStaleWaitHint()) {
              continue
            }
            if (err?.code === 'STALE_ELEMENT_TOKEN' || err?.code === 'ELEMENT_TOKEN_NOT_FOUND') {
              if (condition === 'element_disappears') {
                return buildTextResult(renderControlValue({
                  action: `wait.${condition}`,
                  method: 'poll.ax_find_absent',
                  latency_ms: Date.now() - started,
                  result: { matched: true, polls, absent: true, reason: err.code },
                }))
              }
              throw err
            }
            if (condition === 'element_disappears' && (err?.code === 'APP_NOT_FOUND' || err?.code === 'WINDOW_NOT_FOUND')) {
              return buildTextResult(renderControlValue({
                action: `wait.${condition}`,
                method: 'poll.ax_find_absent',
                latency_ms: Date.now() - started,
                result: { matched: true, polls, absent: true, reason: err.code },
              }))
            }
          }
        } else if (condition === 'clipboard_changes') {
          const cur = await engine.execute({ action: 'clipboard.get' })
          const nowText = String(cur.result.text || '')
          if (nowText !== baselineClipboard) {
            return buildTextResult(renderControlValue({
              action: `wait.${condition}`,
              method: 'poll.clipboard',
              latency_ms: Date.now() - started,
              result: { matched: true, polls, text: nowText, chars: nowText.length },
            }))
          }
        }

        const remaining = deadline - Date.now()
        if (remaining <= 0) {
          throw new Error(`WAIT_TIMEOUT: condition '${condition}' was not met within ${timeoutMs}ms (${polls} polls)`)
        }
        await sleep(Math.min(intervalMs, remaining))
      }
    } catch (error) {
      return buildTextResult(renderError(error), true)
    }
  }

  return [
    { definition: macosControlDef, handler: handleMacosControl },
    { definition: macosInspectDef, handler: handleMacosInspect },
    { definition: macosElementDef, handler: handleMacosElement },
    { definition: macosWaitDef, handler: handleMacosWait },
  ]
}
