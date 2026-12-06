/**
 * Core macOS control engine client speaking directly to the unified native
 * Swift `antigravity-macos-driver` over persistent stdio NDJSON, with unified
 * target/UI memory and optional built-in macOS (`osascript`/`open`/`pbcopy`/
 * `defaults`/`shortcuts`) degradation when `degrade: true`.
 */

import { createDriverClient } from './driver-client.mjs'
import { runBuiltinFallback } from './fallback.mjs'
import { normalizeHint } from './format.mjs'
import { createMemoryStore } from './memory-store.mjs'

export const ACTIONS = [
  'text.set',
  'text.type',
  'key.press',
  'key.down',
  'key.up',
  'mouse.click',
  'mouse.move',
  'mouse.drag',
  'mouse.scroll',
  'app.open',
  'app.activate',
  'app.quit',
  'app.list',
  'app.frontmost',
  'window.list',
  'window.list.ax',
  'window.action',
  'window.move',
  'window.resize',
  'browser.open',
  'spotlight',
  'clipboard.get',
  'clipboard.set',
  'settings.read',
  'settings.write',
  'settings.delete',
  'menu.click',
  'shortcut.list',
  'shortcut.run',
  'screen.info',
  'ax.info',
  'ax.prompt',
  'sleep',
  'batch',
  'engine.doctor',
  'memory.list',
  'memory.forget',
  'memory.clear',
]

export const WINDOW_ACTIONS = [
  'left-half',
  'right-half',
  'top-half',
  'bottom-half',
  'maximize',
  'center',
  'fullscreen',
]

export function timeoutFor(action) {
  switch (action) {
    case 'app.open':
    case 'shortcut.run':
      return 20000
    case 'batch':
      return 30000
    case 'key.press':
    case 'mouse.drag':
    case 'window.action':
    case 'menu.click':
    case 'spotlight':
    case 'clipboard.set':
      return 15000
    default:
      return 8000
  }
}

function requiredString(args, key) {
  const value = args[key]
  if (typeof value !== 'string' || value.length === 0) {
    throw new Error(`${key} is required for ${args.action}`)
  }
  return value
}

function isFiniteNumber(value) {
  return typeof value === 'number' && Number.isFinite(value)
}

export function optionalTarget(args) {
  const target = {}
  if (isFiniteNumber(args.pid)) target.pid = Math.trunc(args.pid)
  if (typeof args.bundle_id === 'string' && args.bundle_id.length > 0) target.bundle_id = args.bundle_id
  if (typeof args.app === 'string' && args.app.length > 0) target.name = args.app
  if (isFiniteNumber(args.window_id)) target.window_id = Math.trunc(args.window_id)
  if (typeof args.window_title === 'string' && args.window_title.length > 0) target.window_title = args.window_title
  if (isFiniteNumber(args.window_index)) target.window_index = Math.trunc(args.window_index)
  return target
}

export function requestFor(args, depth = 0) {
  switch (args.action) {
    case 'text.set':
      if (typeof args.text !== 'string') throw new Error('text is required for text.set')
      return { cmd: 'text.set', args: { text: args.text } }
    case 'text.type':
      if (typeof args.text !== 'string') throw new Error('text is required for text.type')
      return { cmd: 'text.type', args: { text: args.text } }
    case 'key.press': {
      const request = { cmd: 'key.press', args: { combo: requiredString(args, 'combo') } }
      if (isFiniteNumber(args.count)) request.args.count = Math.max(1, Math.min(20, Math.trunc(args.count)))
      return request
    }
    case 'key.down':
      return { cmd: 'key.down', args: { combo: requiredString(args, 'combo') } }
    case 'key.up':
      return { cmd: 'key.up', args: { combo: requiredString(args, 'combo') } }
    case 'mouse.click': {
      if (!isFiniteNumber(args.x) || !isFiniteNumber(args.y)) {
        throw new Error('x and y are required for mouse.click')
      }
      const button = typeof args.button === 'string' ? args.button : 'left'
      if (!['left', 'right', 'middle'].includes(button)) {
        throw new Error('button must be one of left, right, middle')
      }
      return {
        cmd: 'mouse.click',
        args: {
          x: args.x,
          y: args.y,
          button,
          count: isFiniteNumber(args.count) ? Math.max(1, Math.min(3, Math.trunc(args.count))) : 1,
        },
      }
    }
    case 'mouse.move':
      if (!isFiniteNumber(args.x) || !isFiniteNumber(args.y)) {
        throw new Error('x and y are required for mouse.move')
      }
      return { cmd: 'mouse.move', args: { x: args.x, y: args.y } }
    case 'mouse.drag': {
      for (const key of ['from_x', 'from_y', 'to_x', 'to_y']) {
        if (!isFiniteNumber(args[key])) throw new Error(`${key} is required for mouse.drag`)
      }
      const button = typeof args.button === 'string' ? args.button : 'left'
      if (!['left', 'right', 'middle'].includes(button)) {
        throw new Error('button must be one of left, right, middle')
      }
      return {
        cmd: 'mouse.drag',
        args: {
          from_x: args.from_x,
          from_y: args.from_y,
          to_x: args.to_x,
          to_y: args.to_y,
          ...(button !== 'left' ? { button } : {}),
          duration_ms: isFiniteNumber(args.duration_ms) ? Math.max(0, Math.min(2000, Math.trunc(args.duration_ms))) : 160,
        },
      }
    }
    case 'mouse.scroll':
      if (!isFiniteNumber(args.dy)) throw new Error('dy (scroll delta) is required for mouse.scroll')
      return { cmd: 'mouse.scroll', args: { dy: args.dy, dx: isFiniteNumber(args.dx) ? args.dx : 0 } }
    case 'app.open': {
      const request = { cmd: 'app.open', args: {} }
      if (typeof args.app_path === 'string' && args.app_path.length > 0) request.args.path = args.app_path
      if (typeof args.bundle_id === 'string' && args.bundle_id.length > 0) request.args.bundle_id = args.bundle_id
      if (typeof args.app === 'string' && args.app.length > 0) request.args.name = args.app
      if (request.args.path === undefined && request.args.bundle_id === undefined && request.args.name === undefined) {
        throw new Error('app, bundle_id or app_path is required for app.open')
      }
      return request
    }
    case 'app.activate':
      return { cmd: 'app.activate', args: optionalTarget(args) }
    case 'app.quit': {
      const target = optionalTarget(args)
      if (target.pid === undefined && target.bundle_id === undefined && target.name === undefined) {
        throw new Error('app.quit needs pid, bundle_id or app; it will not close the frontmost app implicitly')
      }
      const request = { cmd: 'app.quit', args: target }
      if (args.force === true) request.args.force = true
      return request
    }
    case 'app.list':
      return { cmd: 'app.list', args: {} }
    case 'app.frontmost':
      return { cmd: 'app.frontmost', args: {} }
    case 'window.list': {
      const request = { cmd: 'window.list', args: {} }
      if (typeof args.app === 'string' && args.app.length > 0) request.args.app = args.app
      if (typeof args.bundle_id === 'string' && args.bundle_id.length > 0) request.args.bundle_id = args.bundle_id
      if (isFiniteNumber(args.pid)) request.args.pid = Math.trunc(args.pid)
      return request
    }
    case 'window.list.ax':
      return { cmd: 'window.list.ax', args: optionalTarget(args) }
    case 'window.action': {
      const windowAction = requiredString(args, 'window_action')
      if (!WINDOW_ACTIONS.includes(windowAction)) {
        throw new Error(`window_action must be one of ${WINDOW_ACTIONS.join(', ')}`)
      }
      const request = { cmd: 'window.action', args: { action: windowAction, ...optionalTarget(args) } }
      if (isFiniteNumber(args.w)) request.args.w = args.w
      if (isFiniteNumber(args.h)) request.args.h = args.h
      if (typeof args.enabled === 'boolean') request.args.enabled = args.enabled
      return request
    }
    case 'window.move': {
      if (!isFiniteNumber(args.x) || !isFiniteNumber(args.y)) {
        throw new Error('x and y are required for window.move')
      }
      return { cmd: 'window.action', args: { action: 'move', x: args.x, y: args.y, ...optionalTarget(args) } }
    }
    case 'window.resize': {
      if (!isFiniteNumber(args.w) || !isFiniteNumber(args.h)) {
        throw new Error('w and h are required for window.resize')
      }
      return { cmd: 'window.action', args: { action: 'resize', w: args.w, h: args.h, ...optionalTarget(args) } }
    }
    case 'browser.open':
      return { cmd: 'browser.open', args: { url: requiredString(args, 'url') } }
    case 'spotlight':
      return { cmd: 'spotlight.open', args: { query: typeof args.query === 'string' ? args.query : '' } }
    case 'clipboard.get':
      return { cmd: 'clipboard.get', args: {} }
    case 'clipboard.set':
      return { cmd: 'clipboard.set', args: { text: typeof args.text === 'string' ? args.text : '' } }
    case 'settings.read':
      return { cmd: 'settings.read', args: { domain: requiredString(args, 'domain'), key: requiredString(args, 'key') } }
    case 'settings.write': {
      const rawValue = args.value
      if (rawValue === undefined || rawValue === null || typeof rawValue === 'object') {
        throw new Error('value is required for settings.write (string, number or boolean)')
      }
      const type = typeof args.value_type === 'string' ? args.value_type : 'string'
      if (!['string', 'int', 'float', 'bool'].includes(type)) {
        throw new Error('value_type must be one of string, int, float, bool')
      }
      return {
        cmd: 'settings.write',
        args: {
          domain: requiredString(args, 'domain'),
          key: requiredString(args, 'key'),
          value: String(rawValue),
          type,
        },
      }
    }
    case 'settings.delete':
      return { cmd: 'settings.delete', args: { domain: requiredString(args, 'domain'), key: requiredString(args, 'key') } }
    case 'menu.click': {
      if (!Array.isArray(args.menu_path) || args.menu_path.length === 0) {
        throw new Error('menu_path is required for menu.click')
      }
      const target = optionalTarget(args)
      if (target.pid === undefined && target.bundle_id === undefined && target.name === undefined) {
        throw new Error('app (or bundle_id / pid) is required for menu.click')
      }
      return {
        cmd: 'menu.click',
        args: { ...target, path: args.menu_path.map(String) },
      }
    }
    case 'shortcut.list':
      return { cmd: 'shortcut.list', args: {} }
    case 'shortcut.run':
      return { cmd: 'shortcut.run', args: { name: requiredString(args, 'name') } }
    case 'screen.info':
      return { cmd: 'screen.info', args: {} }
    case 'ax.info':
      return { cmd: 'ax.info', args: optionalTarget(args) }
    case 'ax.prompt':
      return { cmd: 'ax.prompt', args: {} }
    case 'sleep': {
      if (!isFiniteNumber(args.ms)) throw new Error('ms is required for sleep')
      return { cmd: 'sleep', args: { ms: Math.max(0, Math.min(5000, Math.trunc(args.ms))) } }
    }
    case 'batch': {
      if (depth > 0) throw new Error('nested batch ops are not allowed')
      if (!Array.isArray(args.ops) || args.ops.length === 0) throw new Error('ops is required for batch')
      const ops = args.ops.map((op) => {
        if (!op || typeof op !== 'object' || typeof op.action !== 'string') {
          throw new Error('each batch op needs an action')
        }
        return requestFor(op, depth + 1)
      })
      return { cmd: 'batch', args: { ops } }
    }
    case 'engine.doctor':
      return { cmd: 'doctor', args: {} }
    default:
      throw new Error(`unknown action: ${String(args.action)}`)
  }
}

export function createEngineClient(options = {}) {
  const ownsDriver = !options.driver
  const driver = options.driver || createDriverClient(options.driverOptions || {})
  const memory = options.memory || createMemoryStore(options.memoryPath ? { filePath: options.memoryPath } : {})
  const customRpcOnce = typeof options.rpcOnce === 'function' ? options.rpcOnce : null
  const customFallback = typeof options.fallback === 'function' ? options.fallback : runBuiltinFallback

  function rpc(request, opts = {}) {
    const timeoutMs = opts.timeoutMs ?? 8000
    if (customRpcOnce) {
      return customRpcOnce(request, timeoutMs, opts.signal)
    }
    return driver.call(request.cmd, request.args || {}, timeoutMs)
  }

  async function execute(args, exec = {}) {
    if (!args || typeof args !== 'object') throw new Error('arguments must be an object')
    const action = typeof args.action === 'string' ? args.action : ''
    if (action === 'memory.list' || action === 'memory.forget' || action === 'memory.clear') {
      return memory.executeAction(action, args)
    }

    const request = requestFor(args)
    const originalRequest = { cmd: request.cmd, args: { ...request.args } }
    const usedMemory = memory.applyMemoryHint(action, args, request)
    const timeoutMs = timeoutFor(action)
    const signal = exec && exec.signal
    let memoryState = usedMemory ? 'hit' : 'miss'

    let response = null
    let rpcError = null
    try {
      response = await rpc(request, { timeoutMs, signal })
      const failureCode = response && response.error && response.error.code
      if (usedMemory && failureCode === 'APP_NOT_FOUND') {
        memory.forgetApp(args.app)
        response = await rpc(originalRequest, { timeoutMs, signal })
        memoryState = 'stale'
      }
    } catch (err) {
      if (args.degrade !== true || (err && err.name === 'AbortError')) throw err
      rpcError = err
    }

    const failureCode = (response && response.error && response.error.code) || (rpcError && rpcError.code) || 'DRIVER_UNAVAILABLE'
    if (!response || response.ok !== true) {
      if (args.degrade === true) {
        const degraded = await customFallback(args, timeoutMs)
        if (degraded && degraded.ok === true) {
          const degradedResult = degraded.result && typeof degraded.result === 'object' ? { ...degraded.result } : {}
          let degradedMemory = memoryState
          if (action === 'browser.open' && memory.rememberUrl(args.url, degradedResult)) {
            degradedMemory = 'recorded'
          } else if (action === 'app.open' || action === 'app.activate') {
            const explicit = typeof args.app === 'string' || args.bundle_id !== undefined || args.app_path !== undefined
            const target = typeof args.app === 'string' ? args.app : (args.bundle_id || args.app_path || '')
            if (explicit && memory.rememberApp(target, degradedResult) && !usedMemory) degradedMemory = 'recorded'
          }
          const value = {
            ok: true,
            action,
            tool: degraded.tool || 'osascript',
            method: degraded.method || 'fallback',
            latency_ms: Number(degraded.latency_ms) || 0,
            degraded: true,
            degraded_from: failureCode || 'native',
            result: degradedResult,
          }
          if (['app.open', 'app.activate', 'app.quit', 'browser.open'].includes(action)) {
            value.memory = degradedMemory
          }
          return value
        }
      }

      if (rpcError) throw rpcError

      if (action === 'batch' && response && response.result) {
        const results = Array.isArray(response.result.results) ? response.result.results : []
        const failed = results
          .map((entry, index) => ({ entry, index }))
          .filter(({ entry }) => !entry || entry.ok !== true)
        if (failed.length > 0) {
          const detail = failed.slice(0, 5).map(({ entry, index: position }) => {
            const info = (entry && entry.error) || {}
            return `op[${position}] ${info.code || 'FAILED'}: ${info.message || 'failed'}`
          }).join('; ')
          throw new Error(`BATCH_FAILED: ${failed.length} of ${results.length} ops failed — ${detail}`)
        }
      }
      const error = (response && response.error) || {}
      const hint = error.remediation ? ` — ${normalizeHint(error.remediation)}` : ''
      const detail = error.detail ? ` (${JSON.stringify(error.detail).slice(0, 300)})` : ''
      throw new Error(`${error.code || 'ENGINE_ERROR'}: ${error.message || 'native driver request failed'}${hint}${detail}`)
    }

    const result = response.result && typeof response.result === 'object' ? { ...response.result } : {}
    if (action === 'app.open' || action === 'app.activate') {
      const explicit = typeof args.app === 'string' || args.bundle_id !== undefined || args.app_path !== undefined
      const target = typeof args.app === 'string' ? args.app : (args.bundle_id || args.app_path || '')
      if (explicit && memory.rememberApp(target, result) && !usedMemory) memoryState = 'recorded'
    } else if (action === 'browser.open') {
      if (memory.rememberUrl(args.url, result)) memoryState = 'recorded'
    } else if (action === 'engine.doctor') {
      result.memory = memory.stats()
    } else if (action === 'batch') {
      memory.recordBatchMemory(args, result)
    } else if (['menu.click', 'window.action', 'window.move', 'window.resize', 'window.list.ax', 'ax.info'].includes(action)) {
      const resolvedBundleId = result.bundle_id || request.args.bundle_id || args.bundle_id || ''
      const target = typeof args.app === 'string' ? args.app : (resolvedBundleId || result.app || '')
      const merged = {
        ...result,
        app: result.app || args.app || '',
        bundle_id: resolvedBundleId,
      }
      if ((target || merged.bundle_id) && (merged.bundle_id || merged.path)) {
        memory.rememberObservedApp(target, merged)
      }
      if (action === 'menu.click' && Array.isArray(args.menu_path)) {
        memory.recordControlAction({
          app: merged.app,
          bundle_id: merged.bundle_id,
          action: 'menu.click',
          method: typeof response.method === 'string' ? response.method : '',
          menu_path: args.menu_path,
        })
      } else if (action === 'window.action' && typeof args.window_action === 'string') {
        memory.recordControlAction({
          app: merged.app,
          bundle_id: merged.bundle_id,
          action: 'window.action',
          method: typeof response.method === 'string' ? response.method : '',
          window_action: args.window_action,
        })
      }
    }

    const value = {
      ok: true,
      action,
      tool: 'antigravity-macos-driver',
      method: typeof response.method === 'string' ? response.method : '',
      latency_ms: Math.round(Number(response.latency_us) || 0) / 1000,
      result,
    }
    if (['app.open', 'app.activate', 'app.quit', 'browser.open'].includes(action)) {
      value.memory = memoryState
    }
    return value
  }

  function close() {
    if (ownsDriver) driver.close()
  }

  return {
    driver,
    memory,
    rpc,
    execute,
    close,
  }
}
