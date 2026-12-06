/**
 * Antigravity MCP tool definitions & handlers (`macos_control`, `macos_inspect`,
 * `macos_element`, `macos_wait`) powered by the self-contained native Swift driver.
 */

import { ACTIONS, WINDOW_ACTIONS, requestFor } from './engine-client.mjs'
import { renderControlValue, renderError, trimInspectResult } from './format.mjs'

const ELEMENT_ACTIONS = ['press', 'set_value', 'focus', 'show_menu', 'confirm', 'cancel', 'increment', 'decrement', 'scroll_into_view', 'open', 'pick', 'raise', 'hover', 'double_click', 'scroll', 'custom', 'read']
const BG_ACTIONS = new Set(['mouse.click', 'mouse.move', 'mouse.drag', 'mouse.scroll', 'key.press', 'key.down', 'key.up', 'text.type', 'text.set'])
const CURSOR_PRESERVE_ACTIONS = new Set(['mouse.click', 'mouse.drag', 'mouse.scroll'])
const INSPECT_MODES = ['desktop_state', 'window_state', 'find_elements', 'ax_windows', 'screenshot']
const WAIT_CONDITIONS = ['app_running', 'app_frontmost', 'window_appears', 'window_disappears', 'element_appears', 'element_disappears', 'clipboard_changes']

const p = (type, description, extra) => ({ type, description, ...extra })
const TARGET_PROPS = {
  app: p('string', 'Target app name, localized name, or bundle id.'),
  bundle_id: p('string', 'Target bundle id, e.g. com.apple.finder.'),
  pid: p('integer', 'Target process id.'),
  window_id: p('integer', 'Specific CGWindowID.'),
  window_title: p('string', 'Substring match on AX window title.'),
  window_index: p('integer', '0-based AX window index.', { minimum: 0 }),
}
const REGION_PROP = { type: 'object', properties: { x: { type: 'number' }, y: { type: 'number' }, w: { type: 'number' }, h: { type: 'number' } }, required: ['x', 'y', 'w', 'h'], description: 'Optional screen-coordinate bounding box {x, y, w, h}.' }

const sleep = (ms) => new Promise((r) => setTimeout(r, ms))
const textResult = (text, isError = false) => ({ content: [{ type: 'text', text }], ...(isError ? { isError: true } : {}) })
const multimodalResult = (text, shot) => ({
  content: [{ type: 'text', text }, ...(shot?.data_base64 ? [{ type: 'image', data: shot.data_base64, mimeType: shot.mime_type || 'image/jpeg' }] : [])],
})

function stripBase64(obj) {
  if (!obj || typeof obj !== 'object') return obj
  const copy = { ...obj }
  if (copy.screenshot && typeof copy.screenshot === 'object') { const { data_base64: _, ...m } = copy.screenshot; copy.screenshot = m }
  if ('data_base64' in copy) { const { data_base64: _, ...m } = copy; return m }
  return copy
}

function resolveMemoryTarget(memory, raw) {
  if (!raw || typeof raw !== 'object' || typeof raw.app !== 'string' || raw.bundle_id || raw.pid || raw.window_id || raw.root_token) return { args: raw, usedMemoryHint: false }
  const hit = memory.lookupApp(raw.app)
  return hit?.bundle_id ? { args: { ...raw, bundle_id: hit.bundle_id }, usedMemoryHint: true } : { args: raw, usedMemoryHint: false }
}

function validateRegionArg(raw) {
  if (raw === undefined || raw === null) return undefined
  if (typeof raw !== 'object' || Array.isArray(raw)) throw new Error('BAD_ARGS: region must be an object {x, y, w, h}')
  const { x, y } = raw, w = raw.w ?? raw.width, h = raw.h ?? raw.height
  if (!Number.isFinite(x) || !Number.isFinite(y) || !Number.isFinite(w) || !Number.isFinite(h) || w <= 0 || h <= 0) {
    throw new Error('BAD_ARGS: region requires finite numbers x, y, w > 0, h > 0')
  }
  return { x, y, w, h }
}

function applyUiProfileHints(memory, rawArgs, resolvedArgs, defaultMaxDepth, fallbackKey = '') {
  if (!memory?.lookupAppProfile || resolvedArgs.root_token) return { args: resolvedArgs, profileApplied: null }
  const profile = (resolvedArgs.bundle_id || resolvedArgs.app || fallbackKey) ? memory.lookupAppProfile(resolvedArgs.bundle_id || resolvedArgs.app || fallbackKey) : null
  if (!profile) return { args: resolvedArgs, profileApplied: null }
  const next = { ...resolvedArgs }, applied = {}
  if (rawArgs.enable_enhanced_ax === undefined && profile.needs_enhanced_ax === true) { next.enable_enhanced_ax = true; applied.enable_enhanced_ax = true }
  if (rawArgs.max_depth === undefined && Number.isFinite(profile.recommended_max_depth) && profile.recommended_max_depth > defaultMaxDepth) {
    next.max_depth = Math.max(1, Math.min(50, Math.trunc(profile.recommended_max_depth))); applied.max_depth = next.max_depth
  }
  return { args: next, profileApplied: Object.keys(applied).length ? applied : null }
}

function recordObservedAppSafe(memory, requestedAlias, info) {
  if (!memory?.rememberObservedApp || !info || typeof info !== 'object') return false
  const bundleId = typeof info.bundle_id === 'string' ? info.bundle_id.trim() : ''
  const appName = typeof info.app === 'string' ? info.app.trim() : (typeof info.name === 'string' ? info.name.trim() : '')
  const path = typeof info.path === 'string' ? info.path.trim() : ''
  return (bundleId || path) ? memory.rememberObservedApp(requestedAlias || appName || bundleId, { app: appName, bundle_id: bundleId, path }) : false
}

const hasWindowTarget = (a) => Boolean(a && typeof a === 'object' && ((typeof a.app === 'string' && a.app) || (typeof a.bundle_id === 'string' && a.bundle_id) || Number.isFinite(a.pid) || Number.isFinite(a.window_id) || (typeof a.window_title === 'string' && a.window_title) || Number.isFinite(a.window_index)))
const bgTargetFields = (a) => (!a || typeof a !== 'object') ? {} : {
  ...(typeof a.app === 'string' && a.app ? { app: a.app } : {}), ...(typeof a.bundle_id === 'string' && a.bundle_id ? { bundle_id: a.bundle_id } : {}),
  ...(Number.isFinite(a.pid) ? { pid: Math.trunc(a.pid) } : {}), ...(Number.isFinite(a.window_id) ? { window_id: Math.trunc(a.window_id) } : {}),
  ...(typeof a.window_title === 'string' && a.window_title ? { window_title: a.window_title } : {}), ...(Number.isFinite(a.window_index) ? { window_index: Math.trunc(a.window_index) } : {}),
}
const shouldUseBg = (a) => Boolean(a && typeof a === 'object' && BG_ACTIONS.has(a.action) && a.background !== false && (a.background === true || hasWindowTarget(a)))

function buildTypeOps(value, isMultiline) {
  if (!isMultiline || !/[\r\n]/.test(value)) return [{ action: 'text.type', text: value }]
  const lines = value.split(/\r\n|\r|\n/), out = []
  for (let i = 0; i < lines.length; i += 1) {
    if (i > 0) out.push({ action: 'key.press', combo: 'return' }, { action: 'sleep', ms: 25 })
    if (lines[i].length > 0) { out.push({ action: 'text.type', text: lines[i] }); if (i < lines.length - 1) out.push({ action: 'sleep', ms: 20 }) }
  }
  return out
}

const BG_CMD_MAP = {
  'mouse.click': ['bg.click', 10000], 'mouse.move': ['bg.move', 8000], 'mouse.drag': ['bg.drag', 15000], 'mouse.scroll': ['bg.scroll', 10000],
  'key.press': ['bg.key', 10000], 'key.down': ['bg.key', 10000], 'key.up': ['bg.key', 10000], 'text.type': ['bg.type', 15000], 'text.set': ['bg.text_set', 12000],
}

function buildBgRequest(a) {
  const entry = BG_CMD_MAP[a.action]
  if (!entry) throw new Error(`action ${String(a.action)} does not support background delivery`)
  const validated = requestFor(a).args
  const payload = { ...bgTargetFields(a), ...validated }
  if (a.action === 'mouse.drag' && !payload.button) payload.button = 'left'
  if ((a.action === 'mouse.click' || a.action === 'mouse.drag') && Array.isArray(a.modifiers)) payload.modifiers = a.modifiers.map(String)
  if (a.action === 'mouse.scroll') { if (Number.isFinite(a.x)) payload.x = a.x; if (Number.isFinite(a.y)) payload.y = a.y }
  if (a.action.startsWith('key.')) { payload.mode = a.action.slice(4); if (a.no_auth === true) payload.no_auth = true }
  if (a.action === 'text.type') { if (Number.isFinite(a.delay_ms)) payload.delay_ms = Math.max(0, Math.min(200, Math.trunc(a.delay_ms))); if (a.no_auth === true) payload.no_auth = true }
  return { cmd: entry[0], timeoutMs: entry[1], payload }
}

export function createTools({ engine, driver }) {
  const pidToAppKey = new Map(), widToAppKey = new Map()
  const cacheAppId = (pid, wid, key) => {
    const clean = typeof key === 'string' ? key.trim() : ''
    if (!clean) return
    if (Number.isFinite(pid) && pid > 0) { if (pidToAppKey.size > 200) pidToAppKey.clear(); pidToAppKey.set(Math.trunc(pid), clean) }
    if (Number.isFinite(wid) && wid > 0) { if (widToAppKey.size > 400) widToAppKey.clear(); widToAppKey.set(Math.trunc(wid), clean) }
  }
  const inferAppKey = (a) => (!a || typeof a !== 'object') ? '' : (Number.isFinite(a.window_id) && widToAppKey.get(Math.trunc(a.window_id))) || (Number.isFinite(a.pid) && pidToAppKey.get(Math.trunc(a.pid))) || ''

  async function withStaleRetry(usedHint, rawApp, primaryFn, retryFn) {
    try { return { resp: await primaryFn(), stale: false } }
    catch (err) {
      if (usedHint && err?.code === 'APP_NOT_FOUND') { engine.memory.forgetApp(rawApp); return { resp: await retryFn(), stale: true } }
      throw err
    }
  }

  async function withPreservedCursor(fn) {
    let saved = null
    try { const r = await driver.request('cursor.pos', {}, 2000); if (Number.isFinite(r?.result?.x) && Number.isFinite(r?.result?.y)) saved = { x: r.result.x, y: r.result.y } } catch {}
    try {
      const val = await fn()
      if (saved && val && typeof val === 'object') val.result = { ...(val.result && typeof val.result === 'object' ? val.result : {}), cursor_preserved: true }
      return val
    } finally { if (saved) { await sleep(30); await driver.request('cursor.restore', saved, 2000).catch(() => null) } }
  }

  function appMatches(info, target, hintInjectedBundle = false) {
    if (!info || typeof info !== 'object') return false
    let checked = false
    if (Number.isFinite(target.pid)) { checked = true; if (Number(info.pid) !== Math.trunc(target.pid)) return false }
    const nameMatch = () => {
      const want = target.app.toLowerCase().replace(/\.app$/, '')
      const name = String(info.app || info.name || '').toLowerCase(), bid = String(info.bundle_id || '').toLowerCase()
      const base = String(info.path || '').split('/').pop().toLowerCase().replace(/\.app$/, '')
      return name === want || bid === want || base === want || name.includes(want)
    }
    if (target.bundle_id) {
      checked = true
      if (String(info.bundle_id || '').toLowerCase() !== target.bundle_id.toLowerCase()) {
        if (hintInjectedBundle && target.app && nameMatch()) return true
        return false
      }
    }
    if (target.app) { checked = true; if (!hintInjectedBundle && !nameMatch()) return false; if (hintInjectedBundle && !target.bundle_id && !nameMatch()) return false }
    return checked
  }

  // --- 1. macos_control ---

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
        action: p('string', 'The operation to perform.', { enum: ACTIONS }),
        text: p('string', 'Text to inject (text.set), type (text.type), or copy (clipboard.set).'),
        combo: p('string', 'Key combo such as "cmd+s", "cmd+shift+4", "esc" (key.press/down/up).'),
        count: p('integer', 'Repeat count for key.press (1..20) or click count for mouse.click (1..3).', { minimum: 1 }),
        x: p('number', 'Global X coordinate (optional anchor for background mouse.scroll).'), y: p('number', 'Global Y coordinate (optional anchor for background mouse.scroll).'),
        dx: p('number', 'Horizontal scroll delta (positive right).'), dy: p('number', 'Vertical scroll delta (positive up).'),
        from_x: p('number', 'Drag start X.'), from_y: p('number', 'Drag start Y.'), to_x: p('number', 'Drag end X.'), to_y: p('number', 'Drag end Y.'),
        duration_ms: p('integer', 'Drag duration in ms (default 160).', { minimum: 0 }),
        button: p('string', 'Mouse button (default left).', { enum: ['left', 'right', 'middle'] }),
        modifiers: p('array', 'Optional modifier keys held during background mouse.click/drag.', { items: { type: 'string' } }),
        background: p('boolean', 'Background SkyLight delivery (zero cursor warp/focus steal). Auto-enabled when any target is passed; pass background=false to force global HID.'),
        preserve_cursor: p('boolean', 'Save and restore cursor for foreground HID mouse.click/drag/scroll.'),
        no_auth: p('boolean', 'Background key.* only: omit SLSEventAuthenticationMessage.'),
        delay_ms: p('integer', 'Optional per-character delay in ms for background text.type.', { minimum: 0, maximum: 200 }),
        url: p('string', 'URL for browser.open.'), query: p('string', 'Optional Spotlight query.'),
        ...TARGET_PROPS,
        app_path: p('string', 'Absolute .app path for app.open.'), force: p('boolean', 'Force terminate for app.quit.'),
        window_action: p('string', 'Window placement for window.action.', { enum: WINDOW_ACTIONS }),
        enabled: p('boolean', 'Enable/disable toggle for window.action fullscreen (default true).'),
        w: p('number', 'Window width.'), h: p('number', 'Window height.'),
        domain: p('string', 'Preferences domain for settings.*.'), key: p('string', 'Preferences key for settings.*.'),
        value: p('string', 'Preferences value for settings.write.'), value_type: p('string', 'Preferences value type (default string).', { enum: ['string', 'int', 'float', 'bool'] }),
        menu_path: p('array', 'Menu path, e.g. ["File", "New Window"].', { items: { type: 'string' } }),
        name: p('string', 'Shortcut name for shortcut.run.'), ms: p('integer', 'Sleep duration in ms (0..5000).', { minimum: 0, maximum: 5000 }),
        ops: p('array', 'Batch operations array.', { items: { type: 'object' } }),
        target: p('string', 'Memory entry to forget or filter for memory.list.'), limit: p('integer', 'Max entries per section for memory.list (default 25).', { minimum: 1, maximum: 100 }),
        degrade: p('boolean', 'Fall back to built-in macOS CLI tools if native driver fails.'),
      },
      required: ['action'],
    },
  }

  async function executeBgOp(rawArgs) {
    const { args: resolved, usedMemoryHint } = resolveMemoryTarget(engine.memory, rawArgs)
    const req = buildBgRequest(resolved)
    const { resp } = await withStaleRetry(usedMemoryHint, rawArgs.app,
      () => driver.request(req.cmd, req.payload, req.timeoutMs),
      () => { const r = buildBgRequest(rawArgs); return driver.request(r.cmd, r.payload, r.timeoutMs) })
    if (resp?.result && typeof resp.result === 'object') {
      recordObservedAppSafe(engine.memory, rawArgs.app, resp.result)
      const info = { app: resp.result.app || rawArgs.app || '', bundle_id: resp.result.bundle_id || rawArgs.bundle_id || '' }
      if (resp.result.remote_xpc_pid) engine.memory.recordAppProfile?.(info, { hasRemoteXpcPanels: true })
      if (rawArgs.action === 'key.press' && typeof rawArgs.combo === 'string') {
        engine.memory.recordControlAction?.({ ...info, action: 'key.press', method: resp.method || req.cmd, combo: rawArgs.combo, remoteXpcUsed: Boolean(resp.result.remote_xpc_pid) })
      }
    }
    return { ok: true, action: rawArgs.action, tool: 'antigravity-macos-driver', method: resp.method || req.cmd, latency_ms: Math.round(Number(resp.latency_us) || 0) / 1000, result: resp.result }
  }

  async function executeControlOp(args, opts = {}) {
    if (!args || typeof args !== 'object') throw new Error('arguments must be an object')
    if (shouldUseBg(args)) return executeBgOp(args)
    if (args.preserve_cursor === true && CURSOR_PRESERVE_ACTIONS.has(args.action)) {
      requestFor(args)
      const runFg = async () => {
        if (args.action === 'mouse.scroll' && Number.isFinite(args.x) && Number.isFinite(args.y)) { await engine.execute({ action: 'mouse.move', x: args.x, y: args.y }); await sleep(25) }
        return engine.execute(args)
      }
      return opts.cursorAlreadyPreserved ? runFg() : withPreservedCursor(runFg)
    }
    return engine.execute(args)
  }

  async function executeMixedBatch(args) {
    if (!Array.isArray(args.ops) || !args.ops.length) throw new Error('ops is required for batch')
    const outerTarget = bgTargetFields(args)
    const plannedOps = args.ops.map((op) => {
      if (!op || typeof op !== 'object' || typeof op.action !== 'string') throw new Error('each batch op needs an action')
      if (op.action === 'batch') throw new Error('nested batch ops are not allowed')
      if (BG_ACTIONS.has(op.action)) {
        return {
          ...(typeof args.background === 'boolean' && op.background === undefined ? { background: args.background } : {}),
          ...(typeof args.preserve_cursor === 'boolean' && op.preserve_cursor === undefined ? { preserve_cursor: args.preserve_cursor } : {}),
          ...(args.degrade === true && op.degrade === undefined ? { degrade: true } : {}),
          ...(!hasWindowTarget(op) ? outerTarget : {}), ...op,
        }
      }
      return (args.degrade === true && op.degrade === undefined && op.action !== 'sleep') ? { ...op, degrade: true } : op
    })

    const batchPreserve = args.preserve_cursor === true && plannedOps.some((op) => !shouldUseBg(op) && CURSOR_PRESERVE_ACTIONS.has(op.action) && op.preserve_cursor !== false)
    if (batchPreserve) {
      plannedOps.forEach((op, i) => {
        if (!shouldUseBg(op) && CURSOR_PRESERVE_ACTIONS.has(op.action)) {
          try { requestFor(op) } catch (err) { throw new Error(`BATCH_FAILED: 1 of ${plannedOps.length} ops failed — op[${i}] FAILED: ${err instanceof Error ? err.message : String(err)}`) }
        }
      })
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
            await sleep(ms); results.push({ ok: true, cmd: 'sleep', method: 'js.sleep', result: { ms } })
          } else {
            const val = await executeControlOp(op, { cursorAlreadyPreserved: batchPreserve })
            results.push({ ok: true, cmd: op.action, method: val.method, result: val.result })
          }
        } catch (err) {
          const msg = err instanceof Error ? err.message : String(err), code = (typeof err?.code === 'string' && err.code) || 'FAILED'
          throw new Error(`BATCH_FAILED: 1 of ${plannedOps.length} ops failed — op[${i}] ${code}: ${msg.startsWith(`${code}: `) ? msg.slice(code.length + 2) : msg}`)
        }
      }
      return { ok: true, action: 'batch', tool: 'antigravity-macos-driver', method: 'batch.background', latency_ms: Math.round(Number(process.hrtime.bigint() - started) / 1000) / 1000, result: { count: results.length, results } }
    }
    return batchPreserve ? withPreservedCursor(runLoop) : runLoop()
  }

  async function handleMacosControl(args) {
    try {
      if (!args || typeof args !== 'object') throw new Error('arguments must be an object')
      const needsMixed = args.action === 'batch' && Array.isArray(args.ops) && (
        args.background === true || args.preserve_cursor === true || args.degrade === true || hasWindowTarget(args)
        || args.ops.some((op) => op && typeof op === 'object' && (shouldUseBg(op) || op.preserve_cursor === true || op.degrade === true))
      )
      const value = needsMixed ? await executeMixedBatch(args) : await executeControlOp(args)
      return textResult(renderControlValue(value, args.action === 'memory.list' ? 12000 : 6000))
    } catch (error) { return textResult(renderError(error), true) }
  }

  // --- 2. macos_inspect ---

  const macosInspectDef = {
    name: 'macos_inspect',
    description:
      'Zero-focus-steal macOS observation without moving the cursor. Modes: desktop_state (1-call displays + cursor + live frontmost + apps + windows), '
      + 'window_state (batched Accessibility Tree snapshot with stale-protected element_tokens sN:eM + window geometry + focused element; default max_depth=30; works on background windows), '
      + 'find_elements (filtered AX search by query/role returning live element_tokens & coordinates), ax_windows (AX window list with titles & window_ids even without Screen Recording), '
      + 'screenshot (explicit opt-in window/display capture returned as image; requires Screen Recording). '
      + 'Supports root_token subtree scoping (<20ms for dialogs/popups/menus), visible_only/region filtering, zero-size clipping filter (on by default), compact output (~50% fewer tokens), and automatic app AX profile learning/reuse via memory.json. '
      + 'Screenshots are OFF by default (include_screenshot=false) to stay ultra-fast and Accessibility-first.',
    inputSchema: {
      type: 'object',
      properties: {
        mode: p('string', 'Observation mode.', { enum: INSPECT_MODES }),
        ...TARGET_PROPS,
        root_token: p('string', 'Optional element_token to scope window_state/find_elements to a subtree without invalidating the parent window snapshot.'),
        query: p('string', 'Case-insensitive text filter on title/description/label/value/placeholder/identifier.'),
        role: p('string', 'AX role filter, e.g. AXButton, AXTextField, AXLink, AXMenuItem.'),
        interactive_only: p('boolean', 'Return only interactive/actionable controls.'),
        visible_only: p('boolean', 'Filter out elements outside the window viewport bounds.'),
        include_zero_size: p('boolean', 'Include zero-width/zero-height clipped elements (excluded by default).'),
        region: REGION_PROP,
        compact: p('boolean', 'Return compact elements (~50% smaller output and lower AX IPC).'),
        include_scrollbars: p('boolean', 'Include AXScrollBar subtrees (default false).'),
        enable_enhanced_ax: p('boolean', 'Force AXManualAccessibility=true on Electron/Chromium apps (auto-reused via memory.json).'),
        max_depth: p('integer', 'Max AX tree depth (default 30 for window_state, 32 for find_elements).', { minimum: 1, maximum: 50 }),
        max_elements: p('integer', 'Max elements returned (default 120 for window_state, 40 for find_elements).', { minimum: 1, maximum: 500 }),
        budget_ms: p('integer', 'Wall-clock budget for AX walk in ms (default 2500).', { minimum: 300, maximum: 8000 }),
        include_screenshot: p('boolean', 'Opt-in: attach a window/desktop screenshot image (default false).'),
        display: p('integer', '1-based display index for screenshot or desktop_state.', { minimum: 1 }),
        max_width: p('integer', 'Max screenshot width in pixels (default 1280).', { minimum: 320, maximum: 2560 }),
        format: p('string', 'Screenshot encoding (default jpeg).', { enum: ['jpeg', 'png'] }),
        quality: p('number', 'JPEG quality (default 0.8).', { minimum: 0.3, maximum: 1.0 }),
      },
      required: ['mode'],
    },
  }

  async function handleMacosInspect(rawArgs) {
    try {
      if (!rawArgs || typeof rawArgs !== 'object') throw new Error('arguments must be an object')
      const mode = typeof rawArgs.mode === 'string' ? rawArgs.mode : ''
      const { args, usedMemoryHint } = resolveMemoryTarget(engine.memory, rawArgs)
      const started = process.hrtime.bigint()

      if (mode === 'desktop_state') {
        let reqDisp = null
        if (args.display !== undefined && args.display !== null) {
          if (typeof args.display !== 'number' || !Number.isInteger(args.display) || args.display < 1) throw new Error(`BAD_ARGS: display index ${String(args.display)} must be an integer >= 1`)
          reqDisp = args.display
        }
        const batchResp = await engine.rpc({ cmd: 'batch', args: { ops: [{ cmd: 'screen.info', args: {} }, { cmd: 'app.frontmost', args: {} }, { cmd: 'app.list', args: {} }, { cmd: 'window.list', args: {} }] } }, { timeoutMs: 12000 })
        if (!Array.isArray(batchResp?.result?.results)) throw new Error('ENGINE_ERROR: failed to collect desktop_state via native driver')
        const [scr, front, apps, wins] = batchResp.result.results.map((r) => (r?.ok ? r.result : null))
        if (!scr && !front && !apps && !wins) throw new Error('ENGINE_ERROR: all desktop_state probes failed')
        let selectedDisplay = null
        if (reqDisp !== null) {
          if (!Array.isArray(scr?.displays)) throw new Error(`ENGINE_ERROR: screen.info unavailable to validate display index ${reqDisp}`)
          if (reqDisp > scr.displays.length) throw new Error(`BAD_ARGS: display index ${reqDisp} out of range (active displays: ${scr.displays.length})`)
          selectedDisplay = { index: reqDisp, ...scr.displays[reqDisp - 1] }
        }
        const allApps = Array.isArray(apps?.apps) ? apps.apps : [], pidMap = new Map()
        for (const a of allApps) if (Number.isFinite(a?.pid)) { pidMap.set(a.pid, a); cacheAppId(a.pid, null, a.bundle_id || a.app || a.name || '') }
        let winsRes = wins
        if (Array.isArray(winsRes?.windows)) {
          for (const w of winsRes.windows) if (Number.isFinite(w?.window_id) && Number.isFinite(w?.pid)) cacheAppId(w.pid, w.window_id, pidToAppKey.get(Math.trunc(w.pid)) || w.app || '')
          if (args.app || args.bundle_id || Number.isFinite(args.pid)) {
            const m = allApps.find((a) => appMatches(a, args, usedMemoryHint))
            if (m) recordObservedAppSafe(engine.memory, rawArgs.app, m)
            const filtered = winsRes.windows.filter((w) => appMatches({ ...(pidMap.get(w.pid) || {}), pid: w.pid, app: w.app }, args, usedMemoryHint))
            winsRes = { count: filtered.length, windows: filtered }
          }
        }
        const result = { screen: scr, ...(selectedDisplay ? { selected_display: selectedDisplay } : {}), frontmost: front, apps, windows: winsRes }
        let shot = null
        if (args.include_screenshot === true) {
          shot = (await driver.request('capture', { ...(reqDisp !== null ? { display: reqDisp } : {}), ...(Number.isFinite(args.max_width) ? { max_width: Math.trunc(args.max_width) } : {}), ...(typeof args.format === 'string' ? { format: args.format } : {}), ...(Number.isFinite(args.quality) ? { quality: args.quality } : {}) }, 15000)).result
          result.screenshot = stripBase64(shot)
        }
        return multimodalResult(renderControlValue({ action: 'inspect.desktop_state', method: 'native.batch', latency_ms: Math.round(Number(process.hrtime.bigint() - started) / 1000) / 1000, result }, 14000), shot)
      }

      if (mode === 'window_state' || mode === 'find_elements') {
        const cmd = mode === 'find_elements' ? 'ax.find' : 'ax.snapshot', validRegion = validateRegionArg(args.region)
        const baseArgs = validRegion ? { ...args, region: validRegion } : args
        const { args: hintedArgs, profileApplied } = applyUiProfileHints(engine.memory, rawArgs, baseArgs, mode === 'find_elements' ? 32 : 30, inferAppKey(baseArgs))
        const timeoutMs = Math.max(5000, (Number(hintedArgs.budget_ms) || 2500) + 6000)
        const { resp, stale } = await withStaleRetry(usedMemoryHint, rawArgs.app,
          () => driver.request(cmd, hintedArgs, timeoutMs),
          () => driver.request(cmd, validRegion ? { ...rawArgs, region: validRegion } : rawArgs, timeoutMs))
        let memoryState = stale ? 'stale' : (usedMemoryHint || profileApplied ? 'hit' : 'miss')
        if (resp.result?.app && typeof resp.result.app === 'object') {
          cacheAppId(resp.result.app.pid, resp.result.window?.window_id, resp.result.app.bundle_id || resp.result.app.name || '')
          const rec = recordObservedAppSafe(engine.memory, rawArgs.app, resp.result.app)
          if (!hintedArgs.root_token) engine.memory.recordAppProfile?.(resp.result.app, { enhancedAxUsed: Boolean(resp.result.enhanced_ax_used), maxObservedDepth: resp.result.max_element_depth, visitedNodes: resp.result.visited_nodes })
          if (rec && memoryState === 'miss') memoryState = 'recorded'
        }
        const cleanResult = stripBase64(resp.result)
        if (profileApplied && cleanResult && typeof cleanResult === 'object') cleanResult.memory_profile_applied = profileApplied
        return multimodalResult(renderControlValue({ action: `inspect.${mode}`, method: resp.method || cmd, latency_ms: Math.round(Number(resp.latency_us) || 0) / 1000, ...(memoryState !== 'miss' ? { memory: memoryState } : {}), result: trimInspectResult(cleanResult, 18000) }, 18000), resp.result?.screenshot || null)
      }

      if (mode === 'ax_windows') {
        const { resp } = await withStaleRetry(usedMemoryHint, rawArgs.app, () => driver.request('ax.windows', args, 8000), () => driver.request('ax.windows', rawArgs, 8000))
        if (resp.result && typeof resp.result === 'object') {
          const appKey = resp.result.bundle_id || resp.result.app || ''
          cacheAppId(resp.result.pid, null, appKey)
          for (const w of resp.result.windows || []) if (Number.isFinite(w?.window_id)) cacheAppId(resp.result.pid, w.window_id, appKey)
          recordObservedAppSafe(engine.memory, rawArgs.app, resp.result)
        }
        return textResult(renderControlValue({ action: 'inspect.ax_windows', method: resp.method || 'ax.windows', latency_ms: Math.round(Number(resp.latency_us) || 0) / 1000, result: resp.result }, 10000))
      }

      if (mode === 'screenshot') {
        const { resp } = await withStaleRetry(usedMemoryHint, rawArgs.app, () => driver.request('capture', args, 15000), () => driver.request('capture', rawArgs, 15000))
        return multimodalResult(renderControlValue({ action: 'inspect.screenshot', method: resp.method || 'screencapture', latency_ms: Math.round(Number(resp.latency_us) || 0) / 1000, result: stripBase64(resp.result) }, 4000), resp.result)
      }
      throw new Error(`unknown inspect mode: ${String(mode)} (expected one of ${INSPECT_MODES.join(', ')})`)
    } catch (error) { return textResult(renderError(error), true) }
  }

  // --- 3. macos_element ---

  const macosElementDef = {
    name: 'macos_element',
    description:
      'Background element-grounded interaction using an element_token (e.g. "s1:e12") from macos_inspect. '
      + 'Invokes native macOS Accessibility actions (press, set_value, focus, show_menu, confirm, cancel, increment, decrement, scroll_into_view, open, pick, raise, custom, read) and background SkyLight gestures (hover, double_click, scroll) directly on the element WITHOUT moving the main-screen cursor or stealing focus. '
      + 'Enforces stale-token protection (STALE_ELEMENT_TOKEN when a window was re-snapshotted or UI changed). '
      + 'Set fallback_click=true when press/show_menu/set_value is unsupported by AX: defaults to background SkyLight delivery whenever window_id is known, or pass delivery="foreground" (with optional preserve_cursor=true) for OpenGL/Metal viewports.',
    inputSchema: {
      type: 'object',
      properties: {
        element_token: p('string', 'Element token from macos_inspect, e.g. "s1:e12".'),
        action: p('string', 'Accessibility or background gesture action (default press).', { enum: ELEMENT_ACTIONS }),
        text: p('string', 'Text value for set_value.'), append: p('boolean', 'Append to existing AXValue instead of replacing (set_value).'),
        ax_action: p('string', 'Exact AX action name when action="custom".'),
        dy: p('number', 'Vertical scroll delta for action="scroll" (positive up).'), dx: p('number', 'Horizontal scroll delta for action="scroll" (default 0).'),
        modifiers: p('array', 'Optional modifier keys for double_click or fallback_click.', { items: { type: 'string' } }),
        fallback_click: p('boolean', 'Fall back to SkyLight background click/type (default) or foreground HID click when AX rejects press/show_menu/set_value.'),
        delivery: p('string', 'Fallback transport for fallback_click=true (default "background").', { enum: ['background', 'foreground'] }),
        preserve_cursor: p('boolean', 'Save and restore cursor on foreground fallback click.'),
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
      if (!ELEMENT_ACTIONS.includes(action)) throw new Error(`action must be one of ${ELEMENT_ACTIONS.join(', ')}`)
      if (args.delivery !== undefined && args.delivery !== 'background' && args.delivery !== 'foreground') throw new Error('delivery must be one of background, foreground')

      const hasCenter = (d) => Number.isFinite(d?.center?.x) && Number.isFinite(d?.center?.y)
      const hostPid = (d) => (Number.isFinite(d?.host_pid) && d.host_pid > 0) ? Math.trunc(d.host_pid) : ((Number.isFinite(d?.pid) && d.pid > 0) ? Math.trunc(d.pid) : 0)
      const hostWid = (d) => (Number.isFinite(d?.host_window_id) && d.host_window_id > 0) ? Math.trunc(d.host_window_id) : ((Number.isFinite(d?.window_id) && d.window_id > 0) ? Math.trunc(d.window_id) : 0)
      const canBg = (d) => args.delivery !== 'foreground' && hostPid(d) > 0 && hostWid(d) > 0 && hasCenter(d)

      const recordSuccess = (d, method, needsFb) => {
        if (action === 'read' || !d || typeof d !== 'object') return
        recordObservedAppSafe(engine.memory, null, d)
        if (d.remote_xpc_pid || d.hover?.remote_xpc_pid || d.click?.remote_xpc_pid || d.scroll?.remote_xpc_pid) {
          engine.memory.recordAppProfile?.({ app: d.app || '', bundle_id: d.bundle_id || '' }, { hasRemoteXpcPanels: true })
        }
        if (d.locator) engine.memory.recordElementInteraction?.({ app: d.app || '', bundle_id: d.bundle_id || '', window_title: d.window_title || '', locator: d.locator, action, method, needsFallbackClick: needsFb })
      }
      const autoBgHint = (d) => args.fallback_click === undefined && canBg(d) && Boolean((d?.bundle_id || d?.app) && d?.locator && engine.memory.lookupElementHint?.(d.bundle_id || d.app, d.locator)?.needs_fallback_click === true)
      const activateIfNeeded = async (d, delayMs) => {
        const ap = hostPid(d)
        if (d.app_active === false && ap > 0) { await engine.execute({ action: 'app.activate', pid: ap }); await sleep(delayMs); return true }
        return false
      }

      const runSetValueFallback = async (detail, fromMem) => {
        const append = args.append === true
        if (append && args.text.length === 0) {
          return textResult(renderControlValue({ action: 'element.set_value', method: 'fallback.append_noop', latency_ms: 0, result: { element_token: token, fallback_click: true, activated: false, append: true, center: detail.center, chars: 0, applied: true } }, 6000))
        }
        const isMulti = ['AXTextArea', 'AXTextView', 'AXWebArea'].includes(detail.role)
        if (canBg(detail)) {
          const started = process.hrtime.bigint(), target = { pid: hostPid(detail), window_id: hostWid(detail) }
          const bgClick = await driver.request('bg.click', { ...target, x: detail.center.x, y: detail.center.y, button: 'left', count: 1 }, 10000)
          await sleep(45)
          if (append) {
            if (isMulti) { await driver.request('bg.key', { ...target, combo: 'cmd+down', mode: 'press' }, 8000); await sleep(20) }
            await driver.request('bg.key', { ...target, combo: 'cmd+right', mode: 'press' }, 8000); await sleep(20)
            await driver.request('bg.type', { ...target, text: args.text }, 15000)
          } else {
            await driver.request('bg.key', { ...target, combo: 'cmd+a', mode: 'press' }, 8000); await sleep(20)
            await driver.request('bg.key', { ...target, combo: 'delete', mode: 'press' }, 8000)
            if (args.text.length > 0) { await sleep(20); await driver.request('bg.type', { ...target, text: args.text }, 15000) }
          }
          const xpc = bgClick?.result?.remote_xpc_pid ? { remote_xpc_pid: bgClick.result.remote_xpc_pid, host_pid: bgClick.result.host_pid ?? target.pid } : {}
          recordSuccess({ ...detail, ...xpc }, 'fallback.bg.click_type', true)
          return textResult(renderControlValue({
            action: 'element.set_value', method: 'fallback.bg.click_type', latency_ms: Math.round(Number(process.hrtime.bigint() - started) / 1000) / 1000,
            ...(fromMem ? { memory: 'hit' } : {}),
            result: { element_token: token, fallback_click: true, ...(fromMem ? { memory_fallback_click: true } : {}), background: true, cursor_moved: false, activated: false, pid: bgClick?.result?.pid ?? target.pid, window_id: bgClick?.result?.window_id ?? target.window_id, ...xpc, ...(append ? { append: true } : {}), center: detail.center, chars: args.text.length, applied: true },
          }, 6000))
        }
        const runFg = async () => {
          const activated = await activateIfNeeded(detail, 180)
          const ops = [{ action: 'mouse.click', x: detail.center.x, y: detail.center.y, button: 'left', count: 1 }, { action: 'sleep', ms: 60 }]
          let method = 'fallback.click_text_set'
          if (append) {
            if (isMulti) ops.push({ action: 'key.press', combo: 'cmd+down' }, { action: 'sleep', ms: 20 })
            ops.push({ action: 'key.press', combo: 'cmd+right' }, { action: 'sleep', ms: 25 }, ...buildTypeOps(args.text, isMulti)); method = 'fallback.click_text_type'
          } else {
            ops.push({ action: 'key.press', combo: 'cmd+a' }, { action: 'sleep', ms: 20 }, { action: 'key.press', combo: 'delete' })
            if (args.text.length > 0) ops.push({ action: 'sleep', ms: 20 }, { action: 'text.set', text: args.text })
          }
          let batchRes
          try { batchRes = await engine.execute({ action: 'batch', ops }) }
          catch (e) {
            if (!append && args.text.length > 0 && String(e?.message || e).includes('AX_NO_TEXT_TARGET')) {
              batchRes = await engine.execute({ action: 'batch', ops: buildTypeOps(args.text, isMulti) }); method = 'fallback.click_text_type'
            } else throw e
          }
          recordSuccess(detail, method, true)
          return { action: 'element.set_value', method, latency_ms: batchRes.latency_ms, result: { element_token: token, fallback_click: true, activated, ...(append ? { append: true } : {}), center: detail.center, chars: args.text.length, applied: true } }
        }
        return textResult(renderControlValue(args.preserve_cursor === true ? await withPreservedCursor(runFg) : await runFg(), 6000))
      }

      try {
        const resp = await driver.request('ax.act', {
          element_token: token, action, ...(typeof args.text === 'string' ? { text: args.text } : {}), ...(args.append === true ? { append: true } : {}),
          ...(typeof args.ax_action === 'string' ? { ax_action: args.ax_action } : {}), ...(Number.isFinite(args.dy) ? { dy: args.dy } : {}),
          ...(Number.isFinite(args.dx) ? { dx: args.dx } : {}), ...(Array.isArray(args.modifiers) ? { modifiers: args.modifiers.map(String) } : {}),
        }, 10000)
        if (action === 'set_value' && typeof args.text === 'string' && resp.result?.applied === false && hasCenter(resp.result)) {
          const fromMem = args.fallback_click !== true && autoBgHint(resp.result)
          if (args.fallback_click === true || fromMem) return await runSetValueFallback(resp.result, fromMem)
        }
        const usedMethod = resp.method || `ax.${action}`
        if (resp.result?.applied !== false) recordSuccess(resp.result, usedMethod, ['press', 'show_menu', 'set_value'].includes(action) ? false : undefined)
        return textResult(renderControlValue({ action: `element.${action}`, method: usedMethod, latency_ms: Math.round(Number(resp.latency_us) || 0) / 1000, result: resp.result }, 6000))
      } catch (err) {
        if ((action === 'press' || action === 'show_menu') && err?.code === 'AX_ACTION_UNSUPPORTED' && hasCenter(err.detail)) {
          const fromMem = args.fallback_click !== true && autoBgHint(err.detail)
          if (args.fallback_click === true || fromMem) {
            const button = action === 'show_menu' ? 'right' : 'left'
            if (canBg(err.detail)) {
              const tp = hostPid(err.detail), tw = hostWid(err.detail)
              const bgRes = await driver.request('bg.click', { pid: tp, window_id: tw, x: err.detail.center.x, y: err.detail.center.y, button, count: 1, ...(Array.isArray(args.modifiers) ? { modifiers: args.modifiers.map(String) } : {}) }, 10000)
              const xpc = bgRes.result?.remote_xpc_pid ? { remote_xpc_pid: bgRes.result.remote_xpc_pid, host_pid: bgRes.result.host_pid ?? tp } : {}
              recordSuccess({ ...err.detail, ...xpc }, 'fallback.bg.click', true)
              return textResult(renderControlValue({
                action: `element.${action}`, method: 'fallback.bg.click', latency_ms: Math.round(Number(bgRes.latency_us) || 0) / 1000, ...(fromMem ? { memory: 'hit' } : {}),
                result: { element_token: token, fallback_click: true, ...(fromMem ? { memory_fallback_click: true } : {}), background: true, cursor_moved: false, activated: false, pid: bgRes.result?.pid ?? tp, window_id: bgRes.result?.window_id ?? tw, ...xpc, center: err.detail.center, click: bgRes.result },
              }, 6000))
            }
            const runFgClick = async () => {
              const activated = await activateIfNeeded(err.detail, 80)
              const clickRes = await engine.execute({ action: 'mouse.click', x: err.detail.center.x, y: err.detail.center.y, button, count: 1 })
              const method = `fallback.${clickRes.method || 'mouse.click'}`
              recordSuccess(err.detail, method, true)
              return { action: `element.${action}`, method, latency_ms: clickRes.latency_ms, result: { element_token: token, fallback_click: true, activated, center: err.detail.center, click: clickRes.result } }
            }
            return textResult(renderControlValue(args.preserve_cursor === true ? await withPreservedCursor(runFgClick) : await runFgClick(), 6000))
          }
        }
        if (action === 'set_value' && typeof args.text === 'string' && err?.code === 'AX_SET_VALUE_FAILED' && hasCenter(err.detail)) {
          const fromMem = args.fallback_click !== true && autoBgHint(err.detail)
          if (args.fallback_click === true || fromMem) return await runSetValueFallback(err.detail, fromMem)
        }
        throw err
      }
    } catch (error) { return textResult(renderError(error), true) }
  }

  // --- 4. macos_wait ---

  const macosWaitDef = {
    name: 'macos_wait',
    description: 'Wait deterministically (with clean polling) until a macOS UI/system condition is met: app_running, app_frontmost, window_appears, window_disappears, element_appears (returns matched element_tokens immediately!), element_disappears, or clipboard_changes. Avoids blind sleeps and wasted turns.',
    inputSchema: {
      type: 'object',
      properties: {
        condition: p('string', 'Condition to wait for.', { enum: WAIT_CONDITIONS }),
        ...TARGET_PROPS,
        root_token: p('string', 'Optional element_token to scope element waits to a subtree.'),
        title: p('string', 'Window title substring (window_appears/window_disappears).'),
        query: p('string', 'AX element text query.'), role: p('string', 'AX role filter.'),
        interactive_only: p('boolean', 'Match interactive elements only.'), visible_only: p('boolean', 'Match only elements intersecting the window viewport.'),
        region: REGION_PROP, enable_enhanced_ax: p('boolean', 'Force AXManualAccessibility=true during element waits.'),
        max_depth: p('integer', 'Max AX tree depth for element waits (default 32).', { minimum: 1, maximum: 50 }),
        previous_text: p('string', 'Baseline clipboard string (auto-sampled if omitted).'),
        timeout_ms: p('integer', 'Max wait time in ms (default 5000).', { minimum: 100, maximum: 30000 }),
        interval_ms: p('integer', 'Poll interval in ms (default 200).', { minimum: 50, maximum: 2000 }),
      },
      required: ['condition'],
    },
  }

  const isFatalWait = (err) => Boolean(err && (['AX_PERMISSION_MISSING', 'DRIVER_MISSING', 'BAD_ARGS', 'BAD_TOKEN'].includes(err.code) || /\b(AX_PERMISSION_MISSING|DRIVER_MISSING)\b/.test(err instanceof Error ? err.message : String(err))))

  async function findMatchingWindow(args, wantTitle, onAppNotFound) {
    if (args.app || args.bundle_id || Number.isFinite(args.pid)) {
      try {
        const resp = await driver.request('ax.windows', args, 4000)
        const hit = (resp.result.windows || []).find((w) => w.role !== 'AXScrollArea' && (!wantTitle || String(w.title || '').toLowerCase().includes(wantTitle)))
        return hit ? { method: 'poll.ax_windows', window: hit, appInfo: resp.result } : null
      } catch (err) {
        if (isFatalWait(err)) throw err
        if (err?.code === 'APP_NOT_FOUND' && onAppNotFound?.()) return findMatchingWindow({ ...args, bundle_id: undefined }, wantTitle)
        return null
      }
    }
    const wins = (await engine.execute({ action: 'window.list' })).result.windows || []
    const cgHit = wins.find((w) => !wantTitle || String(w.title || '').toLowerCase().includes(wantTitle))
    if (cgHit) return { method: 'poll.window_list', window: cgHit }
    if (wantTitle) {
      const seen = new Set()
      for (const w of wins) {
        if (!Number.isFinite(w.pid) || seen.has(w.pid)) continue
        seen.add(w.pid); if (seen.size > 12) break
        try {
          const resp = await driver.request('ax.windows', { pid: w.pid }, 2500)
          const hit = (resp.result.windows || []).find((aw) => aw.role !== 'AXScrollArea' && String(aw.title || '').toLowerCase().includes(wantTitle))
          if (hit) return { method: 'poll.ax_windows_scan', window: { ...hit, app: resp.result.app, bundle_id: resp.result.bundle_id, pid: resp.result.pid } }
        } catch (err) { if (isFatalWait(err)) throw err }
      }
    }
    return null
  }

  async function handleMacosWait(rawArgs) {
    try {
      if (!rawArgs || typeof rawArgs !== 'object') throw new Error('arguments must be an object')
      const condition = typeof rawArgs.condition === 'string' ? rawArgs.condition : ''
      if (!WAIT_CONDITIONS.includes(condition)) throw new Error(`condition must be one of ${WAIT_CONDITIONS.join(', ')}`)
      let { args, usedMemoryHint } = resolveMemoryTarget(engine.memory, rawArgs)
      const timeoutMs = Number.isFinite(args.timeout_ms) ? Math.max(100, Math.min(30000, Math.trunc(args.timeout_ms))) : 5000
      const intervalMs = Number.isFinite(args.interval_ms) ? Math.max(50, Math.min(2000, Math.trunc(args.interval_ms))) : 200
      const started = Date.now(), deadline = started + timeoutMs
      let polls = 0

      if ((condition === 'app_running' || condition === 'app_frontmost') && !args.app && !args.bundle_id && !Number.isFinite(args.pid)) throw new Error(`app, bundle_id, or pid is required for ${condition}`)
      if ((condition === 'element_appears' || condition === 'element_disappears') && !args.query && !args.role) throw new Error(`query or role is required for ${condition}`)

      let baselineClip = typeof args.previous_text === 'string' ? args.previous_text : null
      if (condition === 'clipboard_changes' && baselineClip === null) baselineClip = String((await engine.execute({ action: 'clipboard.get' })).result.text || '')

      const isElem = condition === 'element_appears' || condition === 'element_disappears'
      const validRegion = isElem ? validateRegionArg(args.region) : undefined
      let hintedArgs = isElem ? applyUiProfileHints(engine.memory, rawArgs, args, 32, inferAppKey(args)).args : args
      const healHint = () => {
        if (!usedMemoryHint) return false
        engine.memory.forgetApp(rawArgs.app); usedMemoryHint = false; args = rawArgs
        hintedArgs = isElem ? applyUiProfileHints(engine.memory, rawArgs, rawArgs, 32, inferAppKey(rawArgs)).args : rawArgs
        return true
      }
      const okWait = (method, result) => textResult(renderControlValue({ action: `wait.${condition}`, method, latency_ms: Date.now() - started, result: { matched: true, polls, ...result } }))

      while (true) {
        polls += 1
        if (condition === 'app_running') {
          const m = ((await engine.execute({ action: 'app.list' })).result.apps || []).find((a) => appMatches(a, args, usedMemoryHint))
          if (m) { recordObservedAppSafe(engine.memory, rawArgs.app, m); return okWait('poll.app_list', { app: m }) }
        } else if (condition === 'app_frontmost') {
          try {
            const front = await engine.execute({ action: 'app.frontmost' })
            if (appMatches(front.result, args, usedMemoryHint)) { recordObservedAppSafe(engine.memory, rawArgs.app, front.result); return okWait('poll.app_frontmost', { app: front.result }) }
          } catch (err) { if (!String(err?.message || err).includes('APP_NOT_FOUND')) throw err }
        } else if (condition === 'window_appears' || condition === 'window_disappears') {
          const want = (typeof args.title === 'string' ? args.title : (typeof args.window_title === 'string' ? args.window_title : '')).toLowerCase()
          const found = await findMatchingWindow(args, want, healHint)
          if (condition === 'window_appears' && found) { recordObservedAppSafe(engine.memory, rawArgs.app, found.appInfo || found.window); return okWait(found.method, { window: found.window }) }
          if (condition === 'window_disappears' && !found) return okWait('poll.window_absent', { absent: true })
        } else if (isElem) {
          try {
            const rem = Math.max(100, deadline - Date.now())
            const resp = await driver.request('ax.find', {
              ...(hintedArgs.root_token ? { root_token: hintedArgs.root_token } : {}), ...bgTargetFields(hintedArgs),
              ...(typeof hintedArgs.query === 'string' ? { query: hintedArgs.query } : {}), ...(typeof hintedArgs.role === 'string' ? { role: hintedArgs.role } : {}),
              ...(hintedArgs.interactive_only === true ? { interactive_only: true } : {}), ...(hintedArgs.visible_only === true ? { visible_only: true } : {}),
              ...(validRegion ? { region: validRegion } : {}), ...(hintedArgs.enable_enhanced_ax === true ? { enable_enhanced_ax: true } : {}),
              ...(Number.isFinite(hintedArgs.max_depth) ? { max_depth: Math.trunc(hintedArgs.max_depth) } : {}), max_elements: 10, budget_ms: Math.min(2000, rem),
            }, Math.min(5000, rem + 1500))
            const elems = Array.isArray(resp.result.elements) ? resp.result.elements : []
            if (condition === 'element_appears' && elems.length > 0) {
              if (resp.result.app) {
                cacheAppId(resp.result.app.pid, resp.result.window?.window_id, resp.result.app.bundle_id || resp.result.app.name || '')
                recordObservedAppSafe(engine.memory, rawArgs.app, resp.result.app)
                if (!hintedArgs.root_token) engine.memory.recordAppProfile?.(resp.result.app, { enhancedAxUsed: Boolean(resp.result.enhanced_ax_used), maxObservedDepth: resp.result.max_element_depth, visitedNodes: resp.result.visited_nodes })
              }
              return okWait('poll.ax_find', { snapshot_id: resp.result.snapshot_id, elements: elems })
            }
            if (condition === 'element_disappears' && elems.length === 0) return okWait('poll.ax_find_absent', { absent: true })
          } catch (err) {
            if (isFatalWait(err)) throw err
            if (err?.code === 'APP_NOT_FOUND' && healHint()) continue
            if (err?.code === 'STALE_ELEMENT_TOKEN' || err?.code === 'ELEMENT_TOKEN_NOT_FOUND') {
              if (condition === 'element_disappears') return okWait('poll.ax_find_absent', { absent: true, reason: err.code })
              throw err
            }
            if (condition === 'element_disappears' && (err?.code === 'APP_NOT_FOUND' || err?.code === 'WINDOW_NOT_FOUND')) return okWait('poll.ax_find_absent', { absent: true, reason: err.code })
          }
        } else if (condition === 'clipboard_changes') {
          const nowText = String((await engine.execute({ action: 'clipboard.get' })).result.text || '')
          if (nowText !== baselineClip) return okWait('poll.clipboard', { text: nowText, chars: nowText.length })
        }
        const rem = deadline - Date.now()
        if (rem <= 0) throw new Error(`WAIT_TIMEOUT: condition '${condition}' was not met within ${timeoutMs}ms (${polls} polls)`)
        await sleep(Math.min(intervalMs, rem))
      }
    } catch (error) { return textResult(renderError(error), true) }
  }

  return [
    { definition: macosControlDef, handler: handleMacosControl },
    { definition: macosInspectDef, handler: handleMacosInspect },
    { definition: macosElementDef, handler: handleMacosElement },
    { definition: macosWaitDef, handler: handleMacosWait },
  ]
}
