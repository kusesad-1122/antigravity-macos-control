/**
 * Core macOS control engine client speaking directly to the unified native
 * Swift `antigravity-macos-driver` over persistent stdio NDJSON, with unified
 * target/UI memory and optional built-in macOS fallback (`degrade: true`).
 */

import { createDriverClient } from './driver-client.mjs'
import { runBuiltinFallback } from './fallback.mjs'
import { normalizeHint } from './format.mjs'
import { createMemoryStore } from './memory-store.mjs'

export const ACTIONS = [
  'text.set', 'text.type', 'key.press', 'key.down', 'key.up',
  'mouse.click', 'mouse.move', 'mouse.drag', 'mouse.scroll',
  'app.open', 'app.activate', 'app.quit', 'app.list', 'app.frontmost',
  'window.list', 'window.list.ax', 'window.action', 'window.move', 'window.resize',
  'browser.open', 'spotlight', 'clipboard.get', 'clipboard.set',
  'settings.read', 'settings.write', 'settings.delete',
  'menu.click', 'shortcut.list', 'shortcut.run',
  'screen.info', 'ax.info', 'ax.prompt', 'sleep', 'batch', 'quick', 'engine.doctor',
  'memory.list', 'memory.forget', 'memory.clear',
  'workflow.list', 'workflow.save', 'workflow.replay',
]

export const WINDOW_ACTIONS = ['left-half', 'right-half', 'top-half', 'bottom-half', 'maximize', 'center', 'fullscreen']

const ACTION_TIMEOUTS = {
  'app.open': 20000, 'shortcut.run': 20000, batch: 30000,
  'key.press': 15000, 'mouse.drag': 15000, 'window.action': 15000,
  'menu.click': 15000, spotlight: 15000, 'clipboard.set': 15000,
}

const MEMORY_REPORT_ACTIONS = new Set(['app.open', 'app.activate', 'app.quit', 'browser.open'])
const OBSERVED_CONTROL_ACTIONS = new Set(['menu.click', 'window.action', 'window.move', 'window.resize', 'window.list.ax', 'ax.info'])

export const timeoutFor = (action) => ACTION_TIMEOUTS[action] ?? 8000

const isFin = (v) => typeof v === 'number' && Number.isFinite(v)
const reqStr = (args, key) => {
  if (typeof args[key] !== 'string' || args[key].length === 0) throw new Error(`${key} is required for ${args.action}`)
  return args[key]
}
const validButton = (raw) => {
  const b = typeof raw === 'string' ? raw : 'left'
  if (!['left', 'right', 'middle'].includes(b)) throw new Error('button must be one of left, right, middle')
  return b
}

export function optionalTarget(args) {
  const t = {}
  if (isFin(args.pid)) t.pid = Math.trunc(args.pid)
  if (typeof args.bundle_id === 'string' && args.bundle_id) t.bundle_id = args.bundle_id
  if (typeof args.app === 'string' && args.app) t.name = args.app
  if (isFin(args.window_id)) t.window_id = Math.trunc(args.window_id)
  if (typeof args.window_title === 'string' && args.window_title) t.window_title = args.window_title
  if (isFin(args.window_index)) t.window_index = Math.trunc(args.window_index)
  return t
}

export function requestFor(args, depth = 0) {
  switch (args.action) {
    case 'text.set':
    case 'text.type':
      if (typeof args.text !== 'string') throw new Error(`text is required for ${args.action}`)
      return { cmd: args.action, args: { text: args.text } }
    case 'key.press':
      return { cmd: 'key.press', args: { combo: reqStr(args, 'combo'), ...(isFin(args.count) ? { count: Math.max(1, Math.min(20, Math.trunc(args.count))) } : {}) } }
    case 'key.down':
    case 'key.up':
      return { cmd: args.action, args: { combo: reqStr(args, 'combo') } }
    case 'mouse.click':
      if (!isFin(args.x) || !isFin(args.y)) throw new Error('x and y are required for mouse.click')
      return { cmd: 'mouse.click', args: { x: args.x, y: args.y, button: validButton(args.button), count: isFin(args.count) ? Math.max(1, Math.min(3, Math.trunc(args.count))) : 1 } }
    case 'mouse.move':
      if (!isFin(args.x) || !isFin(args.y)) throw new Error('x and y are required for mouse.move')
      return { cmd: 'mouse.move', args: { x: args.x, y: args.y } }
    case 'mouse.drag': {
      for (const k of ['from_x', 'from_y', 'to_x', 'to_y']) if (!isFin(args[k])) throw new Error(`${k} is required for mouse.drag`)
      const button = validButton(args.button)
      return { cmd: 'mouse.drag', args: { from_x: args.from_x, from_y: args.from_y, to_x: args.to_x, to_y: args.to_y, ...(button !== 'left' ? { button } : {}), duration_ms: isFin(args.duration_ms) ? Math.max(0, Math.min(2000, Math.trunc(args.duration_ms))) : 160 } }
    }
    case 'mouse.scroll':
      if (!isFin(args.dy)) throw new Error('dy (scroll delta) is required for mouse.scroll')
      return { cmd: 'mouse.scroll', args: { dy: args.dy, dx: isFin(args.dx) ? args.dx : 0 } }
    case 'app.open': {
      const a = { ...(typeof args.app_path === 'string' && args.app_path ? { path: args.app_path } : {}), ...(typeof args.bundle_id === 'string' && args.bundle_id ? { bundle_id: args.bundle_id } : {}), ...(typeof args.app === 'string' && args.app ? { name: args.app } : {}) }
      if (!a.path && !a.bundle_id && !a.name) throw new Error('app, bundle_id or app_path is required for app.open')
      return { cmd: 'app.open', args: a }
    }
    case 'app.activate': return { cmd: 'app.activate', args: optionalTarget(args) }
    case 'app.quit': {
      const target = optionalTarget(args)
      if (target.pid === undefined && target.bundle_id === undefined && target.name === undefined) {
        throw new Error('app.quit needs pid, bundle_id or app; it will not close the frontmost app implicitly')
      }
      return { cmd: 'app.quit', args: { ...target, ...(args.force === true ? { force: true } : {}) } }
    }
    case 'app.list':
    case 'app.frontmost':
    case 'clipboard.get':
    case 'shortcut.list':
    case 'screen.info':
    case 'ax.prompt':
      return { cmd: args.action, args: {} }
    case 'window.list':
      return { cmd: 'window.list', args: { ...(typeof args.app === 'string' && args.app ? { app: args.app } : {}), ...(typeof args.bundle_id === 'string' && args.bundle_id ? { bundle_id: args.bundle_id } : {}), ...(isFin(args.pid) ? { pid: Math.trunc(args.pid) } : {}) } }
    case 'window.list.ax':
    case 'ax.info':
      return { cmd: args.action, args: optionalTarget(args) }
    case 'window.action': {
      const wa = reqStr(args, 'window_action')
      if (!WINDOW_ACTIONS.includes(wa)) throw new Error(`window_action must be one of ${WINDOW_ACTIONS.join(', ')}`)
      return { cmd: 'window.action', args: { action: wa, ...optionalTarget(args), ...(isFin(args.w) ? { w: args.w } : {}), ...(isFin(args.h) ? { h: args.h } : {}), ...(typeof args.enabled === 'boolean' ? { enabled: args.enabled } : {}) } }
    }
    case 'window.move':
      if (!isFin(args.x) || !isFin(args.y)) throw new Error('x and y are required for window.move')
      return { cmd: 'window.action', args: { action: 'move', x: args.x, y: args.y, ...optionalTarget(args) } }
    case 'window.resize':
      if (!isFin(args.w) || !isFin(args.h)) throw new Error('w and h are required for window.resize')
      return { cmd: 'window.action', args: { action: 'resize', w: args.w, h: args.h, ...optionalTarget(args) } }
    case 'browser.open': return { cmd: 'browser.open', args: { url: reqStr(args, 'url') } }
    case 'spotlight': return { cmd: 'spotlight.open', args: { query: typeof args.query === 'string' ? args.query : '' } }
    case 'clipboard.set': return { cmd: 'clipboard.set', args: { text: typeof args.text === 'string' ? args.text : '' } }
    case 'settings.read':
    case 'settings.delete':
      return { cmd: args.action, args: { domain: reqStr(args, 'domain'), key: reqStr(args, 'key') } }
    case 'settings.write': {
      if (args.value === undefined || args.value === null || typeof args.value === 'object') throw new Error('value is required for settings.write (string, number or boolean)')
      const type = typeof args.value_type === 'string' ? args.value_type : 'string'
      if (!['string', 'int', 'float', 'bool'].includes(type)) throw new Error('value_type must be one of string, int, float, bool')
      return { cmd: 'settings.write', args: { domain: reqStr(args, 'domain'), key: reqStr(args, 'key'), value: String(args.value), type } }
    }
    case 'menu.click': {
      if (!Array.isArray(args.menu_path) || args.menu_path.length === 0) throw new Error('menu_path is required for menu.click')
      const target = optionalTarget(args)
      if (target.pid === undefined && target.bundle_id === undefined && target.name === undefined) throw new Error('app (or bundle_id / pid) is required for menu.click')
      return { cmd: 'menu.click', args: { ...target, path: args.menu_path.map(String) } }
    }
    case 'shortcut.run': return { cmd: 'shortcut.run', args: { name: reqStr(args, 'name') } }
    case 'sleep':
      if (!isFin(args.ms)) throw new Error('ms is required for sleep')
      return { cmd: 'sleep', args: { ms: Math.max(0, Math.min(5000, Math.trunc(args.ms))) } }
    case 'batch':
      if (depth > 0) throw new Error('nested batch ops are not allowed')
      if (!Array.isArray(args.ops) || args.ops.length === 0) throw new Error('ops is required for batch')
      return { cmd: 'batch', args: { ops: args.ops.map((op) => { if (!op || typeof op !== 'object' || typeof op.action !== 'string') throw new Error('each batch op needs an action'); return requestFor(op, depth + 1) }) } }
    case 'engine.doctor': return { cmd: 'doctor', args: {} }
    default: throw new Error(`unknown action: ${String(args.action)}`)
  }
}

export function createEngineClient(options = {}) {
  const ownsDriver = !options.driver
  const driver = options.driver || createDriverClient(options.driverOptions || {})
  const memory = options.memory || createMemoryStore(options.memoryPath ? { filePath: options.memoryPath } : {})
  const customRpcOnce = typeof options.rpcOnce === 'function' ? options.rpcOnce : null
  const customFallback = typeof options.fallback === 'function' ? options.fallback : runBuiltinFallback

  const rpc = (request, opts = {}) => {
    const timeoutMs = opts.timeoutMs ?? 8000
    return customRpcOnce ? customRpcOnce(request, timeoutMs, opts.signal) : driver.call(request.cmd, request.args || {}, timeoutMs)
  }

  function recordExplicitAppOrUrl(action, args, res, usedMemory, memoryState) {
    if (action === 'browser.open' && memory.rememberUrl(args.url, res)) return 'recorded'
    if (action === 'app.open' || action === 'app.activate') {
      const explicit = typeof args.app === 'string' || args.bundle_id !== undefined || args.app_path !== undefined
      const target = typeof args.app === 'string' ? args.app : (args.bundle_id || args.app_path || '')
      if (explicit && memory.rememberApp(target, res) && !usedMemory) return 'recorded'
    }
    return memoryState
  }

  async function execute(args, exec = {}) {
    if (!args || typeof args !== 'object') throw new Error('arguments must be an object')
    const action = typeof args.action === 'string' ? args.action : ''
    if (action === 'memory.list' || action === 'memory.forget' || action === 'memory.clear') return memory.executeAction(action, args)

    const request = requestFor(args)
    const originalRequest = { cmd: request.cmd, args: { ...request.args } }
    const usedMemory = memory.applyMemoryHint(action, args, request)
    const timeoutMs = timeoutFor(action), signal = exec?.signal
    let memoryState = usedMemory ? 'hit' : 'miss', response = null, rpcError = null

    try {
      response = await rpc(request, { timeoutMs, signal })
      if (usedMemory && response?.error?.code === 'APP_NOT_FOUND') {
        memory.forgetApp(args.app)
        response = await rpc(originalRequest, { timeoutMs, signal })
        memoryState = 'stale'
      }
    } catch (err) {
      if (args.degrade !== true || err?.name === 'AbortError') throw err
      rpcError = err
    }

    const failureCode = response?.error?.code || rpcError?.code || 'DRIVER_UNAVAILABLE'
    if (!response || response.ok !== true) {
      if (args.degrade === true) {
        const degraded = await customFallback(args, timeoutMs)
        if (degraded?.ok === true) {
          const degRes = degraded.result && typeof degraded.result === 'object' ? { ...degraded.result } : {}
          const degMem = recordExplicitAppOrUrl(action, args, degRes, usedMemory, memoryState)
          return {
            ok: true, action, tool: degraded.tool || 'osascript', method: degraded.method || 'fallback',
            latency_ms: Number(degraded.latency_ms) || 0, degraded: true, degraded_from: failureCode || 'native', result: degRes,
            ...(MEMORY_REPORT_ACTIONS.has(action) ? { memory: degMem } : {}),
          }
        }
      }
      if (rpcError) throw rpcError
      if (action === 'batch' && Array.isArray(response?.result?.results)) {
        const results = response.result.results
        const failed = results.map((entry, index) => ({ entry, index })).filter(({ entry }) => entry?.ok !== true)
        if (failed.length > 0) {
          const detail = failed.slice(0, 5).map(({ entry, index }) => `op[${index}] ${entry?.error?.code || 'FAILED'}: ${entry?.error?.message || 'failed'}`).join('; ')
          throw new Error(`BATCH_FAILED: ${failed.length} of ${results.length} ops failed — ${detail}`)
        }
      }
      const error = response?.error || {}
      const hint = error.remediation ? ` — ${normalizeHint(error.remediation)}` : ''
      const detail = error.detail ? ` (${JSON.stringify(error.detail).slice(0, 300)})` : ''
      throw new Error(`${error.code || 'ENGINE_ERROR'}: ${error.message || 'native driver request failed'}${hint}${detail}`)
    }

    const result = response.result && typeof response.result === 'object' ? { ...response.result } : {}
    memoryState = recordExplicitAppOrUrl(action, args, result, usedMemory, memoryState)
    if (action === 'engine.doctor') result.memory = memory.stats()
    else if (action === 'batch') memory.recordBatchMemory(args, result)
    else if (OBSERVED_CONTROL_ACTIONS.has(action)) {
      const resolvedBid = result.bundle_id || request.args.bundle_id || args.bundle_id || ''
      const target = typeof args.app === 'string' ? args.app : (resolvedBid || result.app || '')
      const merged = { ...result, app: result.app || args.app || '', bundle_id: resolvedBid }
      if ((target || merged.bundle_id) && (merged.bundle_id || merged.path)) memory.rememberObservedApp(target, merged)
      if (action === 'menu.click' && Array.isArray(args.menu_path)) {
        memory.recordControlAction({ app: merged.app, bundle_id: merged.bundle_id, action, method: response.method || '', menu_path: args.menu_path })
      } else if (action === 'window.action' && typeof args.window_action === 'string') {
        memory.recordControlAction({ app: merged.app, bundle_id: merged.bundle_id, action, method: response.method || '', window_action: args.window_action })
      }
    }

    return {
      ok: true, action, tool: 'antigravity-macos-driver',
      method: typeof response.method === 'string' ? response.method : '',
      latency_ms: Math.round(Number(response.latency_us) || 0) / 1000,
      result,
      ...(MEMORY_REPORT_ACTIONS.has(action) ? { memory: memoryState } : {}),
    }
  }

  return { driver, memory, rpc, execute, close: () => { if (ownsDriver) driver.close() } }
}
