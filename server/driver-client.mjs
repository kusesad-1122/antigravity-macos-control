/**
 * Persistent on-demand stdio NDJSON client to the native Swift `antigravity-macos-driver`
 * with O(N) Buffer framing, automatic timeout/crash recovery, and broken-pipe teardown.
 */

import { spawn } from 'node:child_process'
import { existsSync } from 'node:fs'
import { dirname, join, resolve } from 'node:path'
import { fileURLToPath } from 'node:url'
import { normalizeHint } from './format.mjs'

const PLUGIN_ROOT = resolve(dirname(fileURLToPath(import.meta.url)), '..')
const MAX_LINE_BYTES = 32 * 1024 * 1024

export const defaultDriverPath = () => process.env.ANTIGRAVITY_MACOS_DRIVER || join(PLUGIN_ROOT, 'bin', 'antigravity-macos-driver')

export function createDriverClient(options = {}) {
  const getBinary = typeof options.getBinary === 'function' ? options.getBinary : () => options.binaryPath || defaultDriverPath()
  let child = null, active = null, shuttingDown = false
  const queue = []

  function rejectAll(error) {
    if (active) { const c = active; active = null; clearTimeout(c.timer); c.reject(error) }
    while (queue.length) { const it = queue.shift(); clearTimeout(it.timer); it.reject(error) }
  }

  function killChild(proc) { if (child === proc) child = null; try { proc?.kill('SIGKILL') } catch {} }

  function handleLine(line) {
    if (!line.trim() || !active) return
    const cur = active; active = null; clearTimeout(cur.timer)
    try { cur.resolve(JSON.parse(line)) }
    catch { cur.reject(Object.assign(new Error(`invalid antigravity-macos-driver response: ${line.slice(0, 200)}`), { code: 'BAD_RESPONSE' })) }
    flushNext()
  }

  function ensureProcess() {
    if (child && !child.killed && child.exitCode === null) return child
    const binary = getBinary()
    if (!binary || !existsSync(binary)) throw Object.assign(new Error(`antigravity-macos-driver binary not found at ${binary}; run scripts/build.sh`), { code: 'DRIVER_MISSING' })
    const proc = spawn(binary, [], { stdio: ['pipe', 'pipe', 'pipe'] })
    child = proc
    let chunks = [], bufferedBytes = 0, stderrTail = ''
    proc.stdin.on('error', () => {})
    proc.stderr.setEncoding('utf8')
    proc.stderr.on('data', (d) => { stderrTail = (stderrTail + d).slice(-2048) })
    proc.stdout.on('data', (chunk) => {
      if (child !== proc) return
      const buf = Buffer.isBuffer(chunk) ? chunk : Buffer.from(chunk)
      if (bufferedBytes + buf.length > MAX_LINE_BYTES) {
        chunks = []; bufferedBytes = 0; killChild(proc)
        rejectAll(Object.assign(new Error('antigravity-macos-driver response exceeded 32 MiB'), { code: 'BAD_RESPONSE' }))
        return
      }
      let start = 0, nl = buf.indexOf(0x0a, start)
      while (nl >= 0) {
        const piece = buf.subarray(start, nl)
        const line = chunks.length ? Buffer.concat([...chunks, piece], bufferedBytes + piece.length).toString('utf8') : piece.toString('utf8')
        chunks = []; bufferedBytes = 0
        if (child !== proc) return
        handleLine(line)
        start = nl + 1; nl = buf.indexOf(0x0a, start)
      }
      if (start < buf.length) { const tail = buf.subarray(start); chunks.push(tail); bufferedBytes += tail.length }
    })
    proc.on('error', (err) => { if (child === proc) { child = null; rejectAll(err) } })
    proc.on('exit', (code, signal) => {
      if (child !== proc) return
      child = null
      if (!shuttingDown) {
        const suffix = stderrTail.trim() ? `: ${stderrTail.trim().slice(-300)}` : ''
        rejectAll(Object.assign(new Error(`antigravity-macos-driver exited unexpectedly (code=${code}, signal=${signal || 'none'})${suffix}`), { code: 'DRIVER_EXITED' }))
      }
    })
    return proc
  }

  function flushNext() {
    if (active || !queue.length || shuttingDown) return
    if (!child || child.killed || child.exitCode !== null) {
      try { ensureProcess() } catch (err) { rejectAll(err); return }
    }
    const next = queue.shift(), proc = child
    active = next
    next.timer = setTimeout(() => {
      if (active === next) {
        active = null; killChild(proc)
        next.reject(Object.assign(new Error(`antigravity-macos-driver timed out after ${next.timeoutMs}ms`), { code: 'TIMEOUT' }))
        flushNext()
      }
    }, next.timeoutMs)
    next.timer.unref?.()
    try { proc.stdin.write(`${JSON.stringify(next.request)}\n`) }
    catch (err) { clearTimeout(next.timer); active = null; killChild(proc); next.reject(err); flushNext() }
  }

  function call(cmd, args = {}, timeoutMs = 10000) {
    if (shuttingDown) return Promise.reject(new Error('antigravity-macos-driver is shutting down'))
    return new Promise((resolvePromise, rejectPromise) => {
      queue.push({ request: { cmd, args }, timeoutMs, timer: null, resolve: resolvePromise, reject: rejectPromise })
      flushNext()
    })
  }

  async function request(cmd, args = {}, timeoutMs = 10000) {
    const resp = await call(cmd, args, timeoutMs)
    if (!resp || resp.ok !== true) {
      const error = resp?.error || {}
      const hint = error.remediation ? ` — ${normalizeHint(error.remediation)}` : ''
      const detail = error.detail ? ` (${JSON.stringify(error.detail).slice(0, 300)})` : ''
      const err = new Error(`${error.code || 'DRIVER_ERROR'}: ${error.message || 'antigravity-macos-driver request failed'}${hint}${detail}`)
      err.code = error.code || 'DRIVER_ERROR'; err.detail = error.detail
      throw err
    }
    return resp
  }

  async function health() {
    const binary = getBinary()
    if (!binary || !existsSync(binary)) return { available: false, binary }
    try {
      const resp = await call('ping', {}, 3000)
      return { available: resp?.ok === true, binary, ...(resp?.result || {}) }
    } catch (err) { return { available: false, binary, error: err instanceof Error ? err.message : String(err) } }
  }

  function close() {
    shuttingDown = true
    const proc = child; child = null
    rejectAll(new Error('antigravity-macos-driver closed'))
    if (!proc || proc.killed || proc.exitCode !== null) return
    try { proc.stdin.write('{"cmd":"shutdown"}\n'); proc.stdin.end() } catch {}
    setTimeout(() => { try { proc.kill('SIGKILL') } catch {} }, 300).unref?.()
  }

  return { binaryPath: getBinary, call, request, health, close }
}
