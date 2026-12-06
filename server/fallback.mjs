/**
 * Self-contained built-in macOS fallback layer for `degrade: true`.
 * Uses stock macOS system binaries via `execFile`/`spawn` with explicit argv
 * and strict leading-dash flag-injection guards (never shell interpolation).
 */

import { execFile, spawn } from 'node:child_process'

const safeArg = (v) => typeof v === 'string' && v.length > 0 && !v.startsWith('-')
const TYPE_FLAGS = { string: '-string', int: '-int', float: '-float', bool: '-bool' }

const osaTell = (verb, byId, arg) => ({
  tool: 'osascript',
  method: `osascript.${verb}`,
  bin: '/usr/bin/osascript',
  argv: ['-e', 'on run argv', '-e', `tell application${byId ? ' id' : ''} (item 1 of argv) to ${verb}`, '-e', 'end run', '--', arg],
})

function runFile(bin, argv, timeoutMs = 12000) {
  return new Promise((resolve, reject) => {
    execFile(bin, argv, { timeout: timeoutMs, maxBuffer: 2 * 1024 * 1024 }, (err, stdout, stderr) => {
      if (err) reject(new Error(stderr?.trim() || err.message))
      else resolve({ stdout: String(stdout || ''), stderr: String(stderr || '') })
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

export function buildBuiltinFallbackPlan(args) {
  if (!args || typeof args !== 'object') return null
  switch (args.action) {
    case 'app.open': {
      const argv = safeArg(args.app_path) ? [args.app_path]
        : safeArg(args.bundle_id) ? ['-b', args.bundle_id]
        : safeArg(args.app) ? ['-a', args.app] : null
      return argv ? { tool: 'open', method: 'open.app', bin: '/usr/bin/open', argv } : null
    }
    case 'app.activate':
      return typeof args.bundle_id === 'string' && args.bundle_id ? osaTell('activate', true, args.bundle_id)
        : (typeof args.app === 'string' && args.app ? osaTell('activate', false, args.app) : null)
    case 'app.quit':
      if (args.force === true) return null
      return typeof args.bundle_id === 'string' && args.bundle_id ? osaTell('quit', true, args.bundle_id)
        : (typeof args.app === 'string' && args.app ? osaTell('quit', false, args.app) : null)
    case 'app.list':
      return { tool: 'osascript', method: 'osascript.appList', bin: '/usr/bin/osascript', argv: ['-e', 'tell application "System Events" to get name of every application process whose background only is false'] }
    case 'app.frontmost':
      return {
        tool: 'osascript', method: 'osascript.frontmost', bin: '/usr/bin/osascript',
        argv: ['-e', 'tell application "System Events" to tell (first application process whose frontmost is true)', '-e', 'set bid to bundle identifier', '-e', 'if bid is missing value then set bid to ""', '-e', 'return (name as text) & tab & (bid as text) & tab & (unix id as text)', '-e', 'end tell'],
      }
    case 'browser.open':
      return safeArg(args.url) ? { tool: 'open', method: 'open.url', bin: '/usr/bin/open', argv: [args.url] } : null
    case 'clipboard.get':
      return { tool: 'pbpaste', method: 'pbpaste.get', bin: '/usr/bin/pbpaste', argv: [] }
    case 'clipboard.set':
      return { tool: 'pbcopy', method: 'pbcopy.set', bin: '/usr/bin/pbcopy', argv: [], stdin: typeof args.text === 'string' ? args.text : '' }
    case 'settings.read':
      return safeArg(args.domain) && safeArg(args.key) ? { tool: 'defaults', method: 'defaults.read', bin: '/usr/bin/defaults', argv: ['read', args.domain, args.key] } : null
    case 'settings.write': {
      const flag = TYPE_FLAGS[args.value_type || 'string']
      if (!flag || !safeArg(args.domain) || !safeArg(args.key) || args.value === undefined || args.value === null) return null
      let encoded = String(args.value)
      if ((args.value_type || 'string') === 'bool') {
        const lower = encoded.trim().toLowerCase()
        if (['1', 'true', 'yes'].includes(lower)) encoded = 'true'
        else if (['0', 'false', 'no'].includes(lower)) encoded = 'false'
        else return null
      }
      return { tool: 'defaults', method: 'defaults.write', bin: '/usr/bin/defaults', argv: ['write', args.domain, args.key, flag, encoded] }
    }
    case 'settings.delete':
      return safeArg(args.domain) && safeArg(args.key) ? { tool: 'defaults', method: 'defaults.delete', bin: '/usr/bin/defaults', argv: ['delete', args.domain, args.key] } : null
    case 'shortcut.list':
      return { tool: 'shortcuts', method: 'shortcuts.list', bin: '/usr/bin/shortcuts', argv: ['list'] }
    case 'shortcut.run':
      return safeArg(args.name) ? { tool: 'shortcuts', method: 'shortcuts.run', bin: '/usr/bin/shortcuts', argv: ['run', args.name] } : null
    case 'screen.info':
      return { tool: 'osascript', method: 'osascript.screenBounds', bin: '/usr/bin/osascript', argv: ['-e', 'tell application "Finder" to get bounds of window of desktop'] }
    case 'text.type':
      return typeof args.text === 'string'
        ? { tool: 'osascript', method: 'osascript.keystroke', bin: '/usr/bin/osascript', argv: ['-e', 'on run argv', '-e', 'tell application "System Events" to keystroke (item 1 of argv)', '-e', 'end run', '--', args.text] }
        : null
    default:
      return null
  }
}

export async function runBuiltinFallback(args, timeoutMs = 12000) {
  const plan = buildBuiltinFallbackPlan(args)
  if (!plan) return null
  const started = process.hrtime.bigint()
  const elapsedMs = () => Math.round(Number(process.hrtime.bigint() - started) / 1000) / 1000
  const wrap = (result) => ({ ok: true, tool: plan.tool, method: plan.method, latency_ms: elapsedMs(), degraded: true, result })

  try {
    let stdout = ''
    if (plan.stdin !== undefined) await runStdin(plan.bin, plan.argv, plan.stdin, Math.max(timeoutMs, 10000))
    else stdout = (await runFile(plan.bin, plan.argv, Math.max(timeoutMs, 12000))).stdout
    const trimmed = stdout.trim()
    switch (args.action) {
      case 'app.open': return wrap({ launched: true, ...(args.app ? { app: args.app } : {}), ...(args.bundle_id ? { bundle_id: args.bundle_id } : {}), ...(args.app_path ? { path: args.app_path } : {}) })
      case 'app.activate': return wrap({ activated: true, ...(args.app ? { app: args.app } : {}), ...(args.bundle_id ? { bundle_id: args.bundle_id } : {}) })
      case 'app.quit': return wrap({ quit: true, ...(args.app ? { app: args.app } : {}), ...(args.bundle_id ? { bundle_id: args.bundle_id } : {}) })
      case 'app.list': {
        const names = trimmed ? trimmed.split(/,\s*/).filter(Boolean) : []
        return wrap({ count: names.length, apps: names.map((app) => ({ app })) })
      }
      case 'app.frontmost': {
        const [app = '', rawBid = '', rawPid = ''] = trimmed ? trimmed.split('\t') : []
        return wrap({ app, bundle_id: rawBid && rawBid !== 'missing value' ? rawBid : '', pid: Number.isFinite(Number(rawPid)) ? Number(rawPid) : 0 })
      }
      case 'browser.open': return wrap({ url: args.url, opened: true })
      case 'clipboard.get': return wrap({ text: stdout, chars: stdout.length })
      case 'clipboard.set': return wrap({ chars: (args.text || '').length })
      case 'settings.read': return wrap({ domain: args.domain, key: args.key, found: true, value: trimmed })
      case 'settings.write': return wrap({ domain: args.domain, key: args.key, type: args.value_type || 'string', synced: true })
      case 'settings.delete': return wrap({ domain: args.domain, key: args.key, synced: true })
      case 'shortcut.list': {
        const shortcuts = trimmed ? trimmed.split(/\r?\n/).filter(Boolean) : []
        return wrap({ count: shortcuts.length, shortcuts })
      }
      case 'shortcut.run': return wrap({ name: args.name, stdout: trimmed })
      case 'screen.info': {
        const n = trimmed.split(/,\s*/).map(Number)
        return wrap({ stdout: trimmed, ...(n.length === 4 && n.every(Number.isFinite) ? { main: { x: n[0], y: n[1], w: n[2] - n[0], h: n[3] - n[1] } } : {}) })
      }
      case 'text.type': return wrap({ chars: args.text.length })
      default: return wrap({ stdout: trimmed })
    }
  } catch (err) {
    const msg = err instanceof Error ? err.message : String(err)
    if (args.action === 'settings.read' && /does not exist/i.test(msg)) return wrap({ domain: args.domain, key: args.key, found: false, value: null })
    if (args.action === 'settings.delete' && /(?:does not exist|not found)/i.test(msg)) return wrap({ domain: args.domain, key: args.key, synced: true })
    return null
  }
}
