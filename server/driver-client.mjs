/**
 * Persistent on-demand stdio NDJSON client to the self-contained native Swift
 * `antigravity-macos-driver` binary (unified desktop control, SkyLight background
 * input, batched Accessibility tree snapshots, stale-protected element tokens,
 * and opt-in screenshot capture).
 */

import { spawn } from 'node:child_process'
import { existsSync } from 'node:fs'
import { dirname, join, resolve } from 'node:path'
import { fileURLToPath } from 'node:url'
import { normalizeHint } from './format.mjs'

const SELF_DIR = dirname(fileURLToPath(import.meta.url))
const PLUGIN_ROOT = resolve(SELF_DIR, '..')

export function defaultDriverPath() {
  if (process.env.ANTIGRAVITY_MACOS_DRIVER) return process.env.ANTIGRAVITY_MACOS_DRIVER
  return join(PLUGIN_ROOT, 'bin', 'antigravity-macos-driver')
}

export function createDriverClient(options = {}) {
  const getBinary = typeof options.getBinary === 'function'
    ? options.getBinary
    : () => options.binaryPath || defaultDriverPath()

  let child = null
  let queue = []
  let active = null
  let shuttingDown = false

  function rejectAll(error) {
    if (active) {
      const cur = active
      active = null
      clearTimeout(cur.timer)
      cur.reject(error)
    }
    while (queue.length > 0) {
      const item = queue.shift()
      clearTimeout(item.timer)
      item.reject(error)
    }
  }

  function flushNext() {
    if (active || queue.length === 0 || shuttingDown) return
    if (!child || child.killed || child.exitCode !== null) {
      try {
        ensureProcess()
      } catch (err) {
        rejectAll(err)
        return
      }
    }
    const next = queue.shift()
    active = next
    next.timer = setTimeout(() => {
      if (active === next) {
        active = null
        const stale = child
        child = null
        try { stale?.kill('SIGKILL') } catch {}
        next.reject(Object.assign(new Error(`antigravity-macos-driver timed out after ${next.timeoutMs}ms`), { code: 'TIMEOUT' }))
        flushNext()
      }
    }, next.timeoutMs)
    next.timer.unref?.()
    try {
      child.stdin.write(`${JSON.stringify(next.request)}\n`)
    } catch (err) {
      clearTimeout(next.timer)
      active = null
      next.reject(err)
      flushNext()
    }
  }

  function handleLine(line) {
    if (!line.trim()) return
    if (!active) return
    const cur = active
    active = null
    clearTimeout(cur.timer)
    try {
      cur.resolve(JSON.parse(line))
    } catch {
      cur.reject(Object.assign(new Error(`invalid antigravity-macos-driver response: ${line.slice(0, 200)}`), { code: 'BAD_RESPONSE' }))
    }
    flushNext()
  }

  function ensureProcess() {
    if (child && !child.killed && child.exitCode === null) return child
    const binary = getBinary()
    if (!binary || !existsSync(binary)) {
      throw Object.assign(
        new Error(`antigravity-macos-driver binary not found at ${binary}; run scripts/build.sh`),
        { code: 'DRIVER_MISSING' },
      )
    }
    const proc = spawn(binary, [], {
      stdio: ['pipe', 'pipe', 'pipe'],
    })
    child = proc
    let procBuffer = ''
    let stderrTail = ''
    proc.stdin.on('error', () => {
      // Absorb async EPIPE when child exits mid-write; exit handler rejects active/queued calls.
    })
    proc.stderr.setEncoding('utf8')
    proc.stderr.on('data', (chunk) => {
      stderrTail = (stderrTail + chunk).slice(-2048)
    })
    proc.stdout.setEncoding('utf8')
    proc.stdout.on('data', (chunk) => {
      if (child !== proc) return
      procBuffer += chunk
      if (procBuffer.length > 32 * 1024 * 1024) {
        procBuffer = ''
        child = null
        rejectAll(Object.assign(new Error('antigravity-macos-driver response exceeded 32 MiB'), { code: 'BAD_RESPONSE' }))
        try { proc.kill('SIGKILL') } catch {}
        return
      }
      let idx = procBuffer.indexOf('\n')
      while (idx >= 0) {
        const line = procBuffer.slice(0, idx)
        procBuffer = procBuffer.slice(idx + 1)
        if (child !== proc) return
        handleLine(line)
        idx = procBuffer.indexOf('\n')
      }
    })
    proc.on('error', (err) => {
      if (child !== proc) return
      child = null
      rejectAll(err)
    })
    proc.on('exit', (code, signal) => {
      if (child !== proc) return
      child = null
      if (!shuttingDown) {
        const suffix = stderrTail.trim() ? `: ${stderrTail.trim().slice(-300)}` : ''
        rejectAll(
          Object.assign(
            new Error(`antigravity-macos-driver exited unexpectedly (code=${code}, signal=${signal || 'none'})${suffix}`),
            { code: 'DRIVER_EXITED' },
          ),
        )
      }
    })
    return proc
  }

  function call(cmd, args = {}, timeoutMs = 10000) {
    if (shuttingDown) {
      return Promise.reject(new Error('antigravity-macos-driver is shutting down'))
    }
    return new Promise((resolvePromise, rejectPromise) => {
      queue.push({
        request: { cmd, args },
        timeoutMs,
        timer: null,
        resolve: resolvePromise,
        reject: rejectPromise,
      })
      flushNext()
    })
  }

  async function request(cmd, args = {}, timeoutMs = 10000) {
    const resp = await call(cmd, args, timeoutMs)
    if (!resp || resp.ok !== true) {
      const error = (resp && resp.error) || {}
      const hint = error.remediation ? ` — ${normalizeHint(error.remediation)}` : ''
      const detail = error.detail ? ` (${JSON.stringify(error.detail).slice(0, 300)})` : ''
      const err = new Error(`${error.code || 'DRIVER_ERROR'}: ${error.message || 'antigravity-macos-driver request failed'}${hint}${detail}`)
      err.code = error.code || 'DRIVER_ERROR'
      err.detail = error.detail
      throw err
    }
    return resp
  }

  async function health() {
    const binary = getBinary()
    if (!binary || !existsSync(binary)) {
      return { available: false, binary }
    }
    try {
      const resp = await call('ping', {}, 3000)
      return {
        available: Boolean(resp && resp.ok === true),
        binary,
        ...(resp && resp.result ? resp.result : {}),
      }
    } catch (err) {
      return {
        available: false,
        binary,
        error: err instanceof Error ? err.message : String(err),
      }
    }
  }

  function close() {
    shuttingDown = true
    const proc = child
    child = null
    rejectAll(new Error('antigravity-macos-driver closed'))
    if (!proc || proc.killed || proc.exitCode !== null) return
    try {
      proc.stdin.write(`${JSON.stringify({ cmd: 'shutdown' })}\n`)
      proc.stdin.end()
    } catch {}
    const killTimer = setTimeout(() => {
      try { proc.kill('SIGKILL') } catch {}
    }, 300)
    killTimer.unref?.()
  }

  return {
    binaryPath: getBinary,
    call,
    request,
    health,
    close,
  }
}
