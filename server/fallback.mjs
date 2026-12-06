/**
 * Self-contained built-in macOS fallback layer for `degrade: true`.
 * Uses only stock macOS system binaries (`/usr/bin/osascript`, `/usr/bin/open`,
 * `/usr/bin/pbcopy`, `/usr/bin/pbpaste`, `/usr/bin/defaults`, `/usr/bin/shortcuts`)
 * via `execFile` with explicit argv passing (never shell interpolation).
 */

import { execFile, spawn } from 'node:child_process'

function runFile(bin, argv, timeoutMs = 12000) {
  return new Promise((resolve, reject) => {
    execFile(bin, argv, { timeout: timeoutMs, maxBuffer: 2 * 1024 * 1024 }, (err, stdout, stderr) => {
      if (err) {
        reject(new Error(stderr?.trim() || err.message))
        return
      }
      resolve({ stdout: String(stdout || ''), stderr: String(stderr || '') })
    })
  })
}

function runStdin(bin, argv, stdinText, timeoutMs = 10000) {
  return new Promise((resolve, reject) => {
    const child = spawn(bin, argv, { stdio: ['pipe', 'pipe', 'pipe'] })
    let stderr = ''
    const timer = setTimeout(() => {
      try { child.kill('SIGKILL') } catch {}
      reject(new Error(`${bin} timed out after ${timeoutMs}ms`))
    }, timeoutMs)
    timer.unref?.()

    child.stderr.on('data', (d) => { stderr += d.toString('utf8') })
    child.on('error', (err) => { clearTimeout(timer); reject(err) })
    child.on('close', (code) => {
      clearTimeout(timer)
      if (code === 0) resolve()
      else reject(new Error(stderr.trim() || `${bin} exited ${code}`))
    })
    child.stdin.end(stdinText, 'utf8')
  })
}

/** Build a built-in macOS fallback plan for an action, or `null` if unsupported. */
export function buildBuiltinFallbackPlan(args) {
  if (!args || typeof args !== 'object') return null
  switch (args.action) {
    case 'app.open': {
      const argv = []
      if (typeof args.app_path === 'string' && args.app_path.length > 0) argv.push(args.app_path)
      else if (typeof args.bundle_id === 'string' && args.bundle_id.length > 0) argv.push('-b', args.bundle_id)
      else if (typeof args.app === 'string' && args.app.length > 0) argv.push('-a', args.app)
      else return null
      return { tool: 'open', method: 'open.app', bin: '/usr/bin/open', argv }
    }
    case 'app.activate': {
      if (typeof args.bundle_id === 'string' && args.bundle_id.length > 0) {
        return {
          tool: 'osascript',
          method: 'osascript.activate',
          bin: '/usr/bin/osascript',
          argv: ['-e', 'on run argv', '-e', 'tell application id (item 1 of argv) to activate', '-e', 'end run', '--', args.bundle_id],
        }
      }
      if (typeof args.app === 'string' && args.app.length > 0) {
        return {
          tool: 'osascript',
          method: 'osascript.activate',
          bin: '/usr/bin/osascript',
          argv: ['-e', 'on run argv', '-e', 'tell application (item 1 of argv) to activate', '-e', 'end run', '--', args.app],
        }
      }
      return null
    }
    case 'app.quit': {
      if (args.force === true) return null
      if (typeof args.bundle_id === 'string' && args.bundle_id.length > 0) {
        return {
          tool: 'osascript',
          method: 'osascript.quit',
          bin: '/usr/bin/osascript',
          argv: ['-e', 'on run argv', '-e', 'tell application id (item 1 of argv) to quit', '-e', 'end run', '--', args.bundle_id],
        }
      }
      if (typeof args.app === 'string' && args.app.length > 0) {
        return {
          tool: 'osascript',
          method: 'osascript.quit',
          bin: '/usr/bin/osascript',
          argv: ['-e', 'on run argv', '-e', 'tell application (item 1 of argv) to quit', '-e', 'end run', '--', args.app],
        }
      }
      return null
    }
    case 'app.list':
      return {
        tool: 'osascript',
        method: 'osascript.appList',
        bin: '/usr/bin/osascript',
        argv: ['-e', 'tell application "System Events" to get name of every application process whose background only is false'],
      }
    case 'app.frontmost':
      return {
        tool: 'osascript',
        method: 'osascript.frontmost',
        bin: '/usr/bin/osascript',
        argv: [
          '-e',
          'tell application "System Events" to tell (first application process whose frontmost is true)',
          '-e',
          'set bid to bundle identifier',
          '-e',
          'if bid is missing value then set bid to ""',
          '-e',
          'return (name as text) & tab & (bid as text) & tab & (unix id as text)',
          '-e',
          'end tell',
        ],
      }
    case 'browser.open': {
      if (typeof args.url !== 'string' || args.url.length === 0 || args.url.startsWith('-')) return null
      return { tool: 'open', method: 'open.url', bin: '/usr/bin/open', argv: [args.url] }
    }
    case 'clipboard.get':
      return { tool: 'pbpaste', method: 'pbpaste.get', bin: '/usr/bin/pbpaste', argv: [] }
    case 'clipboard.set':
      return { tool: 'pbcopy', method: 'pbcopy.set', bin: '/usr/bin/pbcopy', argv: [], stdin: typeof args.text === 'string' ? args.text : '' }
    case 'settings.read':
      if (typeof args.domain !== 'string' || typeof args.key !== 'string') return null
      return { tool: 'defaults', method: 'defaults.read', bin: '/usr/bin/defaults', argv: ['read', args.domain, args.key] }
    case 'settings.write': {
      if (typeof args.domain !== 'string' || typeof args.key !== 'string' || args.value === undefined || args.value === null) return null
      const valueType = args.value_type || 'string'
      const typeFlagMap = { string: '-string', int: '-int', float: '-float', bool: '-bool' }
      const flag = typeFlagMap[valueType]
      if (!flag) return null
      let encoded = String(args.value)
      if (valueType === 'bool') {
        const lower = encoded.trim().toLowerCase()
        if (['1', 'true', 'yes'].includes(lower)) encoded = 'true'
        else if (['0', 'false', 'no'].includes(lower)) encoded = 'false'
        else return null
      }
      return { tool: 'defaults', method: 'defaults.write', bin: '/usr/bin/defaults', argv: ['write', args.domain, args.key, flag, encoded] }
    }
    case 'settings.delete':
      if (typeof args.domain !== 'string' || typeof args.key !== 'string') return null
      return { tool: 'defaults', method: 'defaults.delete', bin: '/usr/bin/defaults', argv: ['delete', args.domain, args.key] }
    case 'shortcut.list':
      return { tool: 'shortcuts', method: 'shortcuts.list', bin: '/usr/bin/shortcuts', argv: ['list'] }
    case 'shortcut.run':
      if (typeof args.name !== 'string' || !args.name) return null
      return { tool: 'shortcuts', method: 'shortcuts.run', bin: '/usr/bin/shortcuts', argv: ['run', args.name] }
    case 'screen.info':
      return {
        tool: 'osascript',
        method: 'osascript.screenBounds',
        bin: '/usr/bin/osascript',
        argv: ['-e', 'tell application "Finder" to get bounds of window of desktop'],
      }
    case 'text.type':
      if (typeof args.text !== 'string') return null
      return {
        tool: 'osascript',
        method: 'osascript.keystroke',
        bin: '/usr/bin/osascript',
        argv: ['-e', 'on run argv', '-e', 'tell application "System Events" to keystroke (item 1 of argv)', '-e', 'end run', '--', args.text],
      }
    default:
      return null
  }
}

export async function runBuiltinFallback(args, timeoutMs = 12000) {
  const plan = buildBuiltinFallbackPlan(args)
  if (!plan) return null
  const started = process.hrtime.bigint()
  try {
    let stdout = ''
    if (plan.stdin !== undefined) {
      await runStdin(plan.bin, plan.argv, plan.stdin, Math.max(timeoutMs, 10000))
    } else {
      const res = await runFile(plan.bin, plan.argv, Math.max(timeoutMs, 12000))
      stdout = res.stdout
    }
    const latencyMs = Math.round(Number(process.hrtime.bigint() - started) / 1000) / 1000
    const trimmed = stdout.trim()
    let result = {}
    switch (args.action) {
      case 'app.open':
        result = { launched: true, ...(args.app ? { app: args.app } : {}), ...(args.bundle_id ? { bundle_id: args.bundle_id } : {}), ...(args.app_path ? { path: args.app_path } : {}) }
        break
      case 'app.activate':
        result = { activated: true, ...(args.app ? { app: args.app } : {}), ...(args.bundle_id ? { bundle_id: args.bundle_id } : {}) }
        break
      case 'app.quit':
        result = { quit: true, ...(args.app ? { app: args.app } : {}), ...(args.bundle_id ? { bundle_id: args.bundle_id } : {}) }
        break
      case 'app.list': {
        const names = trimmed ? trimmed.split(/,\s*/).filter(Boolean) : []
        result = { count: names.length, apps: names.map((app) => ({ app })) }
        break
      }
      case 'app.frontmost': {
        const parts = trimmed ? trimmed.split('\t') : []
        result = {
          app: parts[0] || '',
          bundle_id: parts[1] && parts[1] !== 'missing value' ? parts[1] : '',
          pid: Number.isFinite(Number(parts[2])) ? Number(parts[2]) : 0,
        }
        break
      }
      case 'browser.open':
        result = { url: args.url, opened: true }
        break
      case 'clipboard.get':
        result = { text: stdout, chars: stdout.length }
        break
      case 'clipboard.set':
        result = { chars: (args.text || '').length }
        break
      case 'settings.read':
        result = { domain: args.domain, key: args.key, found: true, value: trimmed }
        break
      case 'settings.write':
        result = { domain: args.domain, key: args.key, type: args.value_type || 'string', synced: true }
        break
      case 'settings.delete':
        result = { domain: args.domain, key: args.key, synced: true }
        break
      case 'shortcut.list': {
        const shortcuts = trimmed ? trimmed.split(/\r?\n/).filter(Boolean) : []
        result = { count: shortcuts.length, shortcuts }
        break
      }
      case 'shortcut.run':
        result = { name: args.name, stdout: trimmed }
        break
      case 'screen.info': {
        const nums = trimmed.split(/,\s*/).map((n) => Number(n))
        result = {
          stdout: trimmed,
          ...(nums.length === 4 && nums.every(Number.isFinite)
            ? { main: { x: nums[0], y: nums[1], w: nums[2] - nums[0], h: nums[3] - nums[1] } }
            : {}),
        }
        break
      }
      case 'text.type':
        result = { chars: args.text.length }
        break
      default:
        result = { stdout: trimmed }
    }
    return {
      ok: true,
      tool: plan.tool,
      method: plan.method,
      latency_ms: latencyMs,
      degraded: true,
      result,
    }
  } catch (err) {
    const msg = err instanceof Error ? err.message : String(err)
    const latencyMs = Math.round(Number(process.hrtime.bigint() - started) / 1000) / 1000
    if (args.action === 'settings.read' && /does not exist/i.test(msg)) {
      return {
        ok: true,
        tool: plan.tool,
        method: plan.method,
        latency_ms: latencyMs,
        degraded: true,
        result: { domain: args.domain, key: args.key, found: false, value: null },
      }
    }
    if (args.action === 'settings.delete' && /(?:does not exist|not found)/i.test(msg)) {
      return {
        ok: true,
        tool: plan.tool,
        method: plan.method,
        latency_ms: latencyMs,
        degraded: true,
        result: { domain: args.domain, key: args.key, synced: true },
      }
    }
    return null
  }
}
