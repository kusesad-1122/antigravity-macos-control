import assert from 'node:assert/strict'
import { execFileSync, spawn } from 'node:child_process'
import { chmodSync, existsSync, mkdtempSync, readFileSync, rmSync, symlinkSync, writeFileSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { dirname, join, resolve } from 'node:path'
import { describe, it } from 'node:test'
import { fileURLToPath } from 'node:url'
import { createDriverClient, defaultDriverPath } from '../server/driver-client.mjs'
import { createEngineClient } from '../server/engine-client.mjs'
import { renderControlValue, trimInspectResult } from '../server/format.mjs'
import { createMcpServer } from '../server/mcp-server.mjs'

const TESTS_DIR = dirname(fileURLToPath(import.meta.url))
const PLUGIN_ROOT = resolve(TESTS_DIR, '..')
const SERVER_PATH = resolve(PLUGIN_ROOT, 'server', 'mcp-server.mjs')

function runStdioSession(writes, extraEnv = {}) {
  return new Promise((resolvePromise, rejectPromise) => {
    const child = spawn(process.execPath, [SERVER_PATH], {
      stdio: ['pipe', 'pipe', 'pipe'],
      env: { ...process.env, ...extraEnv },
    })
    let stdout = Buffer.alloc(0)
    let stderr = ''
    const timer = setTimeout(() => {
      child.kill('SIGKILL')
      rejectPromise(new Error('MCP stdio test timed out'))
    }, 8000)
    timer.unref?.()

    child.stdout.on('data', (d) => { stdout = Buffer.concat([stdout, d]) })
    child.stderr.on('data', (d) => { stderr += d.toString('utf8') })
    child.on('error', (err) => { clearTimeout(timer); rejectPromise(err) })
    child.on('close', (code) => {
      clearTimeout(timer)
      resolvePromise({ code, stdout: stdout.toString('utf8'), stderr })
    })

    for (const chunk of writes) {
      child.stdin.write(chunk)
    }
    child.stdin.end()
  })
}

function lspFrame(obj) {
  const body = JSON.stringify(obj)
  return `Content-Length: ${Buffer.byteLength(body, 'utf8')}\r\n\r\n${body}`
}

function parseLspFrames(raw) {
  const msgs = []
  let rest = Buffer.from(raw, 'utf8')
  while (rest.length > 0) {
    const sep = rest.indexOf('\r\n\r\n')
    if (sep < 0) break
    const header = rest.subarray(0, sep).toString('utf8')
    const len = Number(header.match(/Content-Length:\s*(\d+)/i)[1])
    const body = rest.subarray(sep + 4, sep + 4 + len).toString('utf8')
    msgs.push(JSON.parse(body))
    rest = rest.subarray(sep + 4 + len)
  }
  return msgs
}

describe('MCP stdio server & tool orchestration', () => {
  it('handles newline-delimited JSON-RPC lifecycle, errors, stringified args, and EOF flush', async () => {
    const dir = mkdtempSync(join(tmpdir(), 'ag-macos-mcp-'))
    try {
      const memFile = join(dir, 'memory.json')
      const { code, stdout, stderr } = await runStdioSession([
        `${JSON.stringify({ jsonrpc: '2.0', id: 1, method: 'initialize', params: { protocolVersion: '2025-03-26' } })}\n`,
        `${JSON.stringify({ jsonrpc: '2.0', method: 'notifications/initialized' })}\n`,
        `${JSON.stringify({ jsonrpc: '2.0', id: 2, method: 'tools/list' })}\n`,
        `${JSON.stringify({ jsonrpc: '2.0', id: 3, method: 'tools/call', params: { name: 'macos_control', arguments: JSON.stringify({ action: 'memory.list' }) } })}\n`,
        `${JSON.stringify({ jsonrpc: '2.0', id: 4, method: 'tools/call', params: { name: 'macos_control', arguments: { action: 'app.quit' } } })}\n`,
        `${JSON.stringify({ jsonrpc: '2.0', id: 5, method: 'unknown/method' })}\n`,
        JSON.stringify({ jsonrpc: '2.0', id: 6, method: 'ping' }),
      ], { ANTIGRAVITY_MACOS_MEMORY: memFile })

      assert.equal(code, 0, `stderr=${stderr}`)
      const msgs = stdout.split('\n').filter(Boolean).map((l) => JSON.parse(l))
      const byId = new Map(msgs.map((m) => [m.id, m]))

      assert.equal(byId.get(1).result.protocolVersion, '2025-03-26')
      assert.equal(byId.get(1).result.serverInfo.name, 'antigravity-macos-control')

      const toolNames = byId.get(2).result.tools.map((t) => t.name)
      assert.deepEqual(toolNames, ['macos_control', 'macos_inspect', 'macos_element', 'macos_wait'])

      assert.equal(byId.get(3).result.isError, undefined)
      assert.match(byId.get(3).result.content[0].text, /^OK memory\.list /)

      assert.equal(byId.get(4).result.isError, true)
      assert.match(byId.get(4).result.content[0].text, /will not close the frontmost app implicitly/)

      assert.equal(byId.get(5).error.code, -32601)
      assert.deepEqual(byId.get(6).result, {})
    } finally {
      rmSync(dir, { recursive: true, force: true })
    }
  })

  it('starts and serves JSON-RPC cleanly when invoked through a symlinked plugin directory', async () => {
    const dir = mkdtempSync(join(tmpdir(), 'ag-macos-sym-'))
    try {
      const linkRoot = join(dir, 'antigravity-macos-control')
      symlinkSync(PLUGIN_ROOT, linkRoot)
      const symlinkServerPath = join(linkRoot, 'server', 'mcp-server.mjs')
      const { code, stdout, stderr } = await new Promise((resolvePromise, rejectPromise) => {
        const child = spawn(process.execPath, [symlinkServerPath], {
          stdio: ['pipe', 'pipe', 'pipe'],
          env: { ...process.env, ANTIGRAVITY_MACOS_MEMORY: join(dir, 'memory.json') },
        })
        let out = ''
        let err = ''
        const timer = setTimeout(() => {
          child.kill('SIGKILL')
          rejectPromise(new Error('symlink MCP test timed out'))
        }, 6000)
        timer.unref?.()
        child.stdout.on('data', (d) => { out += d.toString('utf8') })
        child.stderr.on('data', (d) => { err += d.toString('utf8') })
        child.on('error', (e) => { clearTimeout(timer); rejectPromise(e) })
        child.on('close', (c) => { clearTimeout(timer); resolvePromise({ code: c, stdout: out, stderr: err }) })
        child.stdin.write(`${JSON.stringify({ jsonrpc: '2.0', id: 1, method: 'initialize', params: { protocolVersion: '2025-03-26' } })}\n`)
        child.stdin.write(`${JSON.stringify({ jsonrpc: '2.0', id: 2, method: 'tools/list' })}\n`)
        child.stdin.end()
      })
      assert.equal(code, 0, `stderr=${stderr}`)
      const msgs = stdout.split('\n').filter(Boolean).map((l) => JSON.parse(l))
      assert.equal(msgs.length, 2, `expected 2 JSON-RPC responses via symlink, got stdout=${stdout}`)
      assert.equal(msgs[0].result.serverInfo.name, 'antigravity-macos-control')
      assert.equal(msgs[1].result.tools.length, 4)
    } finally {
      rmSync(dir, { recursive: true, force: true })
    }
  })

  it('supports Content-Length and Content-Type LSP framing and JSON-RPC batch arrays', async () => {
    const withContentType = (() => {
      const body = JSON.stringify({ jsonrpc: '2.0', id: 13, method: 'ping' })
      return `Content-Type: application/vscode-jsonrpc; charset=utf-8\r\nContent-Length: ${Buffer.byteLength(body, 'utf8')}\r\n\r\n${body}`
    })()
    const { code, stdout } = await runStdioSession([
      lspFrame({ jsonrpc: '2.0', id: 10, method: 'initialize', params: { protocolVersion: '2024-11-05' } }),
      lspFrame([
        { jsonrpc: '2.0', id: 11, method: 'resources/list' },
        { jsonrpc: '2.0', id: 12, method: 'prompts/list' },
      ]),
      withContentType,
    ])
    assert.equal(code, 0)
    const frames = parseLspFrames(stdout)
    assert.equal(frames.length, 3)
    const initFrame = frames.find((f) => !Array.isArray(f) && f.id === 10)
    const batchFrame = frames.find((f) => Array.isArray(f))
    const pingFrame = frames.find((f) => !Array.isArray(f) && f.id === 13)
    assert.equal(initFrame.result.protocolVersion, '2024-11-05')
    assert.equal(batchFrame.length, 2)
    assert.deepEqual(pingFrame.result, {})
  })

  it('returns multimodal text+image content for screenshots and falls back to click when fallback_click=true', async () => {
    const clicks = []
    const mockEngine = createEngineClient({
      async rpcOnce(req) {
        clicks.push(req)
        return { ok: true, method: 'cgevent.mouseClick', latency_us: 800, result: req.args }
      },
    })
    const mockDriver = {
      async request(cmd) {
        if (cmd === 'capture') {
          return {
            ok: true,
            method: 'screencapture.window',
            latency_us: 15000,
            result: {
              mime_type: 'image/jpeg',
              data_base64: 'ZmFrZWltYWdl',
              bytes: 9,
              width: 800,
              height: 600,
            },
          }
        }
        if (cmd === 'ax.act') {
          const err = new Error('AX_ACTION_UNSUPPORTED: AXPress failed')
          err.code = 'AX_ACTION_UNSUPPORTED'
          err.detail = { center: { x: 250, y: 340 } }
          throw err
        }
        return { ok: true, result: {} }
      },
      async health() { return { available: true } },
      close() {},
    }

    const server = createMcpServer({ engine: mockEngine, driver: mockDriver })
    const shotResp = await server.handleMessage({
      jsonrpc: '2.0',
      id: 1,
      method: 'tools/call',
      params: { name: 'macos_inspect', arguments: { mode: 'screenshot', window_id: 123 } },
    })
    assert.equal(shotResp.result.content.length, 2)
    assert.equal(shotResp.result.content[0].type, 'text')
    assert.equal(shotResp.result.content[0].text.includes('ZmFrZWltYWdl'), false)
    assert.deepEqual(shotResp.result.content[1], {
      type: 'image',
      data: 'ZmFrZWltYWdl',
      mimeType: 'image/jpeg',
    })

    const elemResp = await server.handleMessage({
      jsonrpc: '2.0',
      id: 2,
      method: 'tools/call',
      params: {
        name: 'macos_element',
        arguments: { element_token: 's1:e5', action: 'press', fallback_click: true },
      },
    })
    assert.equal(elemResp.result.isError, undefined)
    assert.equal(clicks.length, 1)
    assert.deepEqual(clicks[0], { cmd: 'mouse.click', args: { x: 250, y: 340, button: 'left', count: 1 } })
    server.close()
  })

  it('activates background app on foreground fallback_click, supports set_value fallback_click, and fails fast on fatal macos_wait errors', async () => {
    const seen = []
    const mockEngine = createEngineClient({
      async rpcOnce(req) {
        seen.push(structuredClone(req))
        if (req.cmd === 'batch') {
          return {
            ok: true,
            method: 'batch',
            latency_us: 1500,
            result: { count: req.args.ops.length, results: req.args.ops.map((o) => ({ ok: true, cmd: o.cmd, result: {} })) },
          }
        }
        return { ok: true, method: 'mock', latency_us: 500, result: req.args }
      },
    })
    const mockDriver = {
      async request(cmd, args) {
        if (cmd === 'ax.act' && args.action === 'press') {
          const err = new Error('AX_ACTION_UNSUPPORTED: AXPress failed')
          err.code = 'AX_ACTION_UNSUPPORTED'
          err.detail = { pid: 777, app_active: false, center: { x: 100, y: 200 } }
          throw err
        }
        if (cmd === 'ax.act' && args.action === 'set_value') {
          const err = new Error('AX_SET_VALUE_FAILED: rejected')
          err.code = 'AX_SET_VALUE_FAILED'
          err.detail = { pid: 777, app_active: true, center: { x: 300, y: 400 } }
          throw err
        }
        if (cmd === 'ax.windows' || cmd === 'ax.find') {
          const err = new Error('AX_PERMISSION_MISSING: denied')
          err.code = 'AX_PERMISSION_MISSING'
          throw err
        }
        return { ok: true, result: {} }
      },
      async health() { return { available: true } },
      close() {},
    }

    const server = createMcpServer({ engine: mockEngine, driver: mockDriver })
    const pressResp = await server.handleMessage({
      jsonrpc: '2.0',
      id: 1,
      method: 'tools/call',
      params: { name: 'macos_element', arguments: { element_token: 's1:e1', action: 'press', fallback_click: true } },
    })
    assert.equal(pressResp.result.isError, undefined)
    assert.equal(seen[0].cmd, 'app.activate')
    assert.equal(seen[0].args.pid, 777)
    assert.equal(seen[1].cmd, 'mouse.click')
    assert.deepEqual(seen[1].args, { x: 100, y: 200, button: 'left', count: 1 })

    seen.length = 0
    const setResp = await server.handleMessage({
      jsonrpc: '2.0',
      id: 2,
      method: 'tools/call',
      params: { name: 'macos_element', arguments: { element_token: 's1:e2', action: 'set_value', text: 'hello', fallback_click: true } },
    })
    assert.equal(setResp.result.isError, undefined)
    assert.equal(seen[0].cmd, 'batch')
    assert.deepEqual(
      seen[0].args.ops.map((o) => (o.cmd === 'key.press' ? `${o.cmd}:${o.args.combo}` : o.cmd)),
      ['mouse.click', 'sleep', 'key.press:cmd+a', 'sleep', 'key.press:delete', 'sleep', 'text.set'],
    )

    const t0 = Date.now()
    const waitResp = await server.handleMessage({
      jsonrpc: '2.0',
      id: 3,
      method: 'tools/call',
      params: { name: 'macos_wait', arguments: { condition: 'element_appears', bundle_id: 'com.apple.finder', query: 'foo', timeout_ms: 4000 } },
    })
    const elapsed = Date.now() - t0
    assert.equal(waitResp.result.isError, true)
    assert.match(waitResp.result.content[0].text, /AX_PERMISSION_MISSING/)
    assert.ok(elapsed < 1000, `expected fail-fast <1000ms, got ${elapsed}ms`)
    server.close()
  })

  it('recovers cleanly from driver-client timeout while a second request is queued, and returns rejected promise when binary is missing', async () => {
    const dir = mkdtempSync(join(tmpdir(), 'ag-macos-dmock-'))
    try {
      const missingClient = createDriverClient({ binaryPath: join(dir, 'does-not-exist') })
      const p = missingClient.call('ping')
      assert.ok(p && typeof p.then === 'function')
      await assert.rejects(() => p, /DRIVER_MISSING|not found/)
      missingClient.close()

      const mockBin = join(dir, 'mock-driver.sh')
      writeFileSync(mockBin, `#!/bin/sh
exec "${process.execPath}" -e '
const rl = require("readline").createInterface({ input: process.stdin });
rl.on("line", (line) => {
  const req = JSON.parse(line);
  if (req.cmd === "shutdown") {
    console.log(JSON.stringify({ ok: true, cmd: "shutdown", result: { bye: true } }));
    process.exit(0);
  }
  if (req.cmd === "hang") {
    setTimeout(() => console.log(JSON.stringify({ ok: true, cmd: "hang", result: { late: true } })), 5000);
    return;
  }
  console.log(JSON.stringify({ ok: true, cmd: req.cmd, result: { echo: req.args.tag, pid: process.pid } }));
});
'
`, 'utf8')
      chmodSync(mockBin, 0o755)

      const client = createDriverClient({ binaryPath: mockBin })
      try {
        const p1 = client.call('hang', { tag: 'first' }, 150)
        const p2 = client.call('fast', { tag: 'second' }, 3000)
        await assert.rejects(() => p1, /timed out/)
        const r2 = await p2
        assert.equal(r2.ok, true)
        assert.equal(r2.result.echo, 'second')
      } finally {
        client.close()
      }
    } finally {
      rmSync(dir, { recursive: true, force: true })
    }
  })

  it('keeps plugin.json compliant with supported Antigravity fields and exactly 3 suggestedPrompts', () => {
    const manifest = JSON.parse(readFileSync(join(PLUGIN_ROOT, 'plugin.json'), 'utf8'))
    const supportedKeys = new Set([
      'name',
      'description',
      'logo',
      'suggestedPrompts',
      'displayName',
      'version',
      'author',
      'homepage',
      'repository',
      'disabled',
    ])
    for (const key of Object.keys(manifest)) {
      assert.ok(supportedKeys.has(key), `unexpected plugin.json top-level field: ${key}`)
    }
    assert.equal(manifest.name, 'antigravity-macos-control')
    assert.ok(Array.isArray(manifest.suggestedPrompts))
    assert.equal(manifest.suggestedPrompts.length, 3)
    for (const prompt of manifest.suggestedPrompts) {
      assert.equal(typeof prompt, 'string')
      assert.ok(prompt.trim().length > 0)
    }
    assert.ok(typeof manifest.logo === 'string' && !manifest.logo.startsWith('/') && !manifest.logo.includes('://'))
    assert.equal(existsSync(join(PLUGIN_ROOT, manifest.logo)), true)
  })

  it('handles set_value fallback_click for applied=false, append=true (single/multi-line & empty no-op), and desktop_state display selection/validation', async () => {
    const seen = []
    let axActMode = 'applied_false_replace'
    let failScreenInfo = false
    let failTextSetNoTarget = false
    const captureCalls = []
    const mockEngine = createEngineClient({
      async rpcOnce(req) {
        seen.push(structuredClone(req))
        if (req.cmd === 'batch' && req.args.ops.some((o) => o.cmd === 'screen.info')) {
          return {
            ok: true,
            method: 'batch',
            latency_us: 1000,
            result: {
              count: 4,
              results: [
                failScreenInfo
                  ? { ok: false, cmd: 'screen.info', error: { code: 'SCREEN_ERR', message: 'unavailable' } }
                  : {
                      ok: true,
                      cmd: 'screen.info',
                      result: {
                        count: 2,
                        displays: [
                          { id: 1, bounds: { x: 0, y: 0, w: 1440, h: 900 }, primary: true },
                          { id: 2, bounds: { x: 1440, y: 0, w: 1920, h: 1080 }, primary: false },
                        ],
                        main: { x: 0, y: 0, w: 1440, h: 900 },
                      },
                    },
                { ok: true, cmd: 'app.frontmost', result: { app: 'Finder', pid: 10 } },
                { ok: true, cmd: 'app.list', result: { count: 1, apps: [{ app: 'Finder', pid: 10 }] } },
                { ok: true, cmd: 'window.list', result: { count: 0, windows: [] } },
              ],
            },
          }
        }
        if (req.cmd === 'batch') {
          if (failTextSetNoTarget && req.args.ops.some((o) => o.cmd === 'text.set')) {
            return {
              ok: false,
              method: 'batch',
              latency_us: 1200,
              result: {
                count: req.args.ops.length,
                results: req.args.ops.map((o) => (
                  o.cmd === 'text.set'
                    ? { ok: false, cmd: 'text.set', error: { code: 'AX_NO_TEXT_TARGET', message: 'not a text role' } }
                    : { ok: true, cmd: o.cmd, result: {} }
                )),
              },
            }
          }
          return {
            ok: true,
            method: 'batch',
            latency_us: 1200,
            result: { count: req.args.ops.length, results: req.args.ops.map((o) => ({ ok: true, cmd: o.cmd, result: {} })) },
          }
        }
        return { ok: true, method: 'mock', latency_us: 400, result: req.args }
      },
    })
    const mockDriver = {
      async request(cmd, args) {
        if (cmd === 'capture') {
          captureCalls.push(structuredClone(args))
          return {
            ok: true,
            method: 'screencapture.display',
            latency_us: 10000,
            result: { mime_type: 'image/jpeg', data_base64: 'ZmFrZQ==', bytes: 4, width: 640, height: 360 },
          }
        }
        if (cmd === 'ax.act') {
          if (axActMode === 'applied_false_replace') {
            return {
              ok: true,
              method: 'ax.setValue',
              latency_us: 900,
              result: {
                element_token: args.element_token,
                pid: 888,
                app_active: false,
                role: 'AXTextField',
                center: { x: 150, y: 260 },
                value_preview: 'hello world',
                applied: false,
              },
            }
          }
          if (axActMode === 'applied_false_no_center') {
            return {
              ok: true,
              method: 'ax.setValue',
              latency_us: 900,
              result: {
                element_token: args.element_token,
                pid: 888,
                app_active: true,
                applied: false,
              },
            }
          }
          if (axActMode === 'applied_false_multiline') {
            return {
              ok: true,
              method: 'ax.setValue',
              latency_us: 900,
              result: {
                element_token: args.element_token,
                pid: 888,
                app_active: true,
                role: 'AXTextArea',
                center: { x: 200, y: 300 },
                applied: false,
              },
            }
          }
          if (axActMode === 'failed_singleline') {
            const err = new Error('AX_SET_VALUE_FAILED: rejected')
            err.code = 'AX_SET_VALUE_FAILED'
            err.detail = { pid: 888, app_active: true, role: 'AXTextField', center: { x: 200, y: 300 } }
            throw err
          }
        }
        return { ok: true, result: {} }
      },
      async health() { return { available: true } },
      close() {},
    }

    const server = createMcpServer({ engine: mockEngine, driver: mockDriver })
    const fmtOp = (o) => (o.cmd === 'key.press' || o.cmd === 'key.up' ? `${o.cmd}:${o.args.combo}` : o.cmd)

    seen.length = 0
    axActMode = 'applied_false_replace'
    const fbAppliedFalse = await server.handleMessage({
      jsonrpc: '2.0',
      id: 1,
      method: 'tools/call',
      params: { name: 'macos_element', arguments: { element_token: 's1:e3', action: 'set_value', text: 'hello', fallback_click: true } },
    })
    assert.equal(fbAppliedFalse.result.isError, undefined)
    assert.equal(seen[0].cmd, 'app.activate')
    assert.equal(seen[0].args.pid, 888)
    assert.equal(seen[1].cmd, 'batch')
    assert.deepEqual(
      seen[1].args.ops.map(fmtOp),
      ['mouse.click', 'sleep', 'key.press:cmd+a', 'sleep', 'key.press:delete', 'sleep', 'text.set'],
    )

    seen.length = 0
    failTextSetNoTarget = true
    const fbNoTextTarget = await server.handleMessage({
      jsonrpc: '2.0',
      id: 101,
      method: 'tools/call',
      params: { name: 'macos_element', arguments: { element_token: 's1:e3', action: 'set_value', text: 'custom', fallback_click: true } },
    })
    failTextSetNoTarget = false
    assert.equal(fbNoTextTarget.result.isError, undefined)
    assert.match(fbNoTextTarget.result.content[0].text, /method=fallback\.click_text_type/)
    assert.deepEqual(seen[2].args.ops, [{ cmd: 'text.type', args: { text: 'custom' } }])

    seen.length = 0
    const noFb = await server.handleMessage({
      jsonrpc: '2.0',
      id: 2,
      method: 'tools/call',
      params: { name: 'macos_element', arguments: { element_token: 's1:e3', action: 'set_value', text: 'hello' } },
    })
    assert.equal(noFb.result.isError, undefined)
    assert.equal(seen.length, 0)
    assert.match(noFb.result.content[0].text, /"applied":false/)

    seen.length = 0
    axActMode = 'applied_false_no_center'
    const noCenter = await server.handleMessage({
      jsonrpc: '2.0',
      id: 3,
      method: 'tools/call',
      params: { name: 'macos_element', arguments: { element_token: 's1:e3', action: 'set_value', text: 'hello', fallback_click: true } },
    })
    assert.equal(noCenter.result.isError, undefined)
    assert.equal(seen.length, 0)
    assert.match(noCenter.result.content[0].text, /"applied":false/)

    seen.length = 0
    axActMode = 'failed_singleline'
    const appendSingle = await server.handleMessage({
      jsonrpc: '2.0',
      id: 4,
      method: 'tools/call',
      params: { name: 'macos_element', arguments: { element_token: 's1:e4', action: 'set_value', text: ' world', append: true, fallback_click: true } },
    })
    assert.equal(appendSingle.result.isError, undefined)
    assert.match(appendSingle.result.content[0].text, /method=fallback\.click_text_type/)
    assert.deepEqual(
      seen[0].args.ops.map(fmtOp),
      ['mouse.click', 'sleep', 'key.press:cmd+right', 'sleep', 'text.type'],
    )

    seen.length = 0
    axActMode = 'applied_false_multiline'
    const appendMulti = await server.handleMessage({
      jsonrpc: '2.0',
      id: 5,
      method: 'tools/call',
      params: { name: 'macos_element', arguments: { element_token: 's1:e5', action: 'set_value', text: '\nmore\nend', append: true, fallback_click: true } },
    })
    assert.equal(appendMulti.result.isError, undefined)
    assert.deepEqual(
      seen[0].args.ops.map(fmtOp),
      [
        'mouse.click',
        'sleep',
        'key.press:cmd+down',
        'sleep',
        'key.press:cmd+right',
        'sleep',
        'key.press:return',
        'sleep',
        'text.type',
        'sleep',
        'key.press:return',
        'sleep',
        'text.type',
      ],
    )

    seen.length = 0
    axActMode = 'failed_singleline'
    const appendEmpty = await server.handleMessage({
      jsonrpc: '2.0',
      id: 6,
      method: 'tools/call',
      params: { name: 'macos_element', arguments: { element_token: 's1:e6', action: 'set_value', text: '', append: true, fallback_click: true } },
    })
    assert.equal(appendEmpty.result.isError, undefined)
    assert.equal(seen.length, 0)
    assert.match(appendEmpty.result.content[0].text, /method=fallback\.append_noop/)

    seen.length = 0
    axActMode = 'applied_false_replace'
    const clearResp = await server.handleMessage({
      jsonrpc: '2.0',
      id: 7,
      method: 'tools/call',
      params: { name: 'macos_element', arguments: { element_token: 's1:e7', action: 'set_value', text: '', append: false, fallback_click: true } },
    })
    assert.equal(clearResp.result.isError, undefined)
    assert.equal(seen[0].cmd, 'app.activate')
    assert.deepEqual(
      seen[1].args.ops.map(fmtOp),
      ['mouse.click', 'sleep', 'key.press:cmd+a', 'sleep', 'key.press:delete'],
    )

    // desktop_state display selection & validation
    const desk2 = await server.handleMessage({
      jsonrpc: '2.0',
      id: 8,
      method: 'tools/call',
      params: { name: 'macos_inspect', arguments: { mode: 'desktop_state', display: 2 } },
    })
    assert.equal(desk2.result.isError, undefined)
    const desk2Json = JSON.parse(desk2.result.content[0].text.split('\n')[1])
    assert.equal(desk2Json.selected_display.index, 2)
    assert.equal(captureCalls.length, 0)

    for (const [id, disp] of [[9, 3], [10, 0], [102, 1.5]]) {
      const bad = await server.handleMessage({
        jsonrpc: '2.0',
        id,
        method: 'tools/call',
        params: { name: 'macos_inspect', arguments: { mode: 'desktop_state', display: disp } },
      })
      assert.equal(bad.result.isError, true)
      assert.match(bad.result.content[0].text, /BAD_ARGS/)
    }

    failScreenInfo = true
    const deskNoScreen = await server.handleMessage({
      jsonrpc: '2.0',
      id: 103,
      method: 'tools/call',
      params: { name: 'macos_inspect', arguments: { mode: 'desktop_state', display: 2 } },
    })
    failScreenInfo = false
    assert.equal(deskNoScreen.result.isError, true)
    assert.match(deskNoScreen.result.content[0].text, /ENGINE_ERROR: screen\.info unavailable/)

    const deskShot2 = await server.handleMessage({
      jsonrpc: '2.0',
      id: 11,
      method: 'tools/call',
      params: { name: 'macos_inspect', arguments: { mode: 'desktop_state', display: 2, include_screenshot: true } },
    })
    assert.equal(deskShot2.result.isError, undefined)
    assert.equal(deskShot2.result.content.length, 2)
    assert.equal(captureCalls[0].display, 2)
    server.close()
  })

  it('passes unified native antigravity-macos-driver --self-test (>= 115 checks)', () => {
    const out = execFileSync(defaultDriverPath(), ['--self-test'], { encoding: 'utf8' }).trim()
    const parsed = JSON.parse(out)
    assert.equal(parsed.ok, true, out)
    assert.equal(parsed.self_test, 'passed')
    assert.ok(parsed.checks >= 115, `expected >= 115 checks, got ${parsed.checks}`)
  })

  it('routes targeted/background macos_control ops via SkyLight bg.*, honors background=false, memory hints, preserve_cursor, and mixed batches', async () => {
    const dir = mkdtempSync(join(tmpdir(), 'ag-macos-bg-'))
    try {
      const memPath = join(dir, 'memory.json')
      const engineCalls = []
      const driverCalls = []
      let failEngineNext = false
      let staleBgAppOnce = true

      const mockEngine = createEngineClient({
        memoryPath: memPath,
        async rpcOnce(req) {
          engineCalls.push(structuredClone(req))
          if (failEngineNext) {
            failEngineNext = false
            return { ok: false, error: { code: 'MOCK_FAIL', message: 'boom' } }
          }
          return { ok: true, method: 'native.mock', latency_us: 300, result: req.args || {} }
        },
      })
      mockEngine.memory.rememberApp('NoteApp', { bundle_id: 'com.stale.NoteApp', app: 'NoteApp' })

      const mockDriver = {
        async request(cmd, args) {
          driverCalls.push({ cmd, args: structuredClone(args) })
          if (cmd === 'cursor.pos') {
            return { ok: true, method: 'cgEvent.cursor', latency_us: 100, result: { x: 420.5, y: 310.25 } }
          }
          if (cmd === 'cursor.restore') {
            return { ok: true, method: 'cgDisplay.warpRestore', latency_us: 100, result: { ...args, restored: true } }
          }
          if (cmd === 'bg.click' && args.bundle_id === 'com.stale.NoteApp' && staleBgAppOnce) {
            staleBgAppOnce = false
            const err = new Error('APP_NOT_FOUND: stale bundle id')
            err.code = 'APP_NOT_FOUND'
            throw err
          }
          return {
            ok: true,
            method: `skylight.${cmd}`,
            latency_us: 500,
            result: { ...args, background: true, cursor_moved: false },
          }
        },
        async health() { return { available: true, skylight_post_spi: true } },
        close() {},
      }

      const server = createMcpServer({ engine: mockEngine, driver: mockDriver })

      const r1 = await server.handleMessage({
        jsonrpc: '2.0',
        id: 1,
        method: 'tools/call',
        params: { name: 'macos_control', arguments: { action: 'mouse.click', app: 'NoteApp', x: 100, y: 200, button: 'right', modifiers: ['cmd'] } },
      })
      assert.equal(r1.result.isError, undefined, r1.result.content[0].text)
      assert.equal(engineCalls.length, 0)
      assert.equal(driverCalls.length, 2)
      assert.equal(driverCalls[0].args.bundle_id, 'com.stale.NoteApp')
      assert.equal(driverCalls[1].args.bundle_id, undefined)
      assert.equal(driverCalls[1].args.app, 'NoteApp')

      driverCalls.length = 0
      const r2 = await server.handleMessage({
        jsonrpc: '2.0',
        id: 2,
        method: 'tools/call',
        params: { name: 'macos_control', arguments: { action: 'mouse.click', x: 300, y: 400, background: true } },
      })
      assert.equal(r2.result.isError, undefined)
      assert.equal(driverCalls[0].cmd, 'bg.click')

      driverCalls.length = 0
      engineCalls.length = 0
      const r3 = await server.handleMessage({
        jsonrpc: '2.0',
        id: 3,
        method: 'tools/call',
        params: { name: 'macos_control', arguments: { action: 'mouse.click', pid: 55, x: 10, y: 20, background: false } },
      })
      assert.equal(r3.result.isError, undefined)
      assert.equal(driverCalls.length, 0)
      assert.equal(engineCalls[0].cmd, 'mouse.click')

      driverCalls.length = 0
      engineCalls.length = 0
      for (const [id, argumentsObj, expectedCmd] of [
        [4, { action: 'mouse.move', pid: 55, window_id: 99, x: 50, y: 60 }, 'bg.move'],
        [5, { action: 'mouse.drag', pid: 55, window_id: 99, from_x: 1, from_y: 2, to_x: 3, to_y: 4, button: 'right', duration_ms: 90 }, 'bg.drag'],
        [6, { action: 'mouse.scroll', window_id: 99, dy: -5, dx: 1, x: 70, y: 80 }, 'bg.scroll'],
        [7, { action: 'key.press', pid: 55, combo: 'cmd+s', count: 2, no_auth: true }, 'bg.key'],
        [8, { action: 'key.down', pid: 55, combo: 'shift' }, 'bg.key'],
        [9, { action: 'key.up', pid: 55, combo: 'shift' }, 'bg.key'],
        [10, { action: 'text.type', pid: 55, text: 'hello', delay_ms: 5 }, 'bg.type'],
        [11, { action: 'text.set', pid: 55, text: 'world' }, 'bg.text_set'],
      ]) {
        const resp = await server.handleMessage({
          jsonrpc: '2.0',
          id,
          method: 'tools/call',
          params: { name: 'macos_control', arguments: argumentsObj },
        })
        assert.equal(resp.result.isError, undefined, resp.result.content[0].text)
        assert.equal(driverCalls.at(-1).cmd, expectedCmd)
      }
      assert.equal(engineCalls.length, 0)

      // preserve_cursor saves and restores on success & failure, but validates first
      driverCalls.length = 0
      engineCalls.length = 0
      const rPres = await server.handleMessage({
        jsonrpc: '2.0',
        id: 12,
        method: 'tools/call',
        params: { name: 'macos_control', arguments: { action: 'mouse.click', x: 800, y: 500, preserve_cursor: true } },
      })
      assert.equal(rPres.result.isError, undefined)
      assert.match(rPres.result.content[0].text, /"cursor_preserved":true/)
      assert.deepEqual(driverCalls.map((c) => c.cmd), ['cursor.pos', 'cursor.restore'])

      driverCalls.length = 0
      failEngineNext = true
      const rPresErr = await server.handleMessage({
        jsonrpc: '2.0',
        id: 13,
        method: 'tools/call',
        params: { name: 'macos_control', arguments: { action: 'mouse.click', x: 800, y: 500, preserve_cursor: true } },
      })
      assert.equal(rPresErr.result.isError, true)
      assert.deepEqual(driverCalls.map((c) => c.cmd), ['cursor.pos', 'cursor.restore'])

      driverCalls.length = 0
      engineCalls.length = 0
      const rBad = await server.handleMessage({
        jsonrpc: '2.0',
        id: 14,
        method: 'tools/call',
        params: { name: 'macos_control', arguments: { action: 'mouse.scroll', x: 100, y: 100, preserve_cursor: true } },
      })
      assert.equal(rBad.result.isError, true)
      assert.equal(driverCalls.length, 0)

      driverCalls.length = 0
      engineCalls.length = 0
      const rBatchPres = await server.handleMessage({
        jsonrpc: '2.0',
        id: 143,
        method: 'tools/call',
        params: {
          name: 'macos_control',
          arguments: {
            action: 'batch',
            preserve_cursor: true,
            ops: [{ action: 'mouse.click', x: 10, y: 20 }, { action: 'mouse.click', x: 30, y: 40 }],
          },
        },
      })
      assert.equal(rBatchPres.result.isError, undefined)
      assert.deepEqual(driverCalls.map((c) => c.cmd), ['cursor.pos', 'cursor.restore'])

      driverCalls.length = 0
      engineCalls.length = 0
      const rBatch = await server.handleMessage({
        jsonrpc: '2.0',
        id: 15,
        method: 'tools/call',
        params: {
          name: 'macos_control',
          arguments: {
            action: 'batch',
            background: true,
            pid: 55,
            window_id: 99,
            ops: [
              { action: 'mouse.click', x: 10, y: 20 },
              { action: 'sleep', ms: 5 },
              { action: 'text.type', text: 'abc' },
              { action: 'mouse.click', x: 30, y: 40, background: false },
              { action: 'clipboard.get' },
            ],
          },
        },
      })
      assert.equal(rBatch.result.isError, undefined)
      assert.deepEqual(driverCalls.map((c) => c.cmd), ['bg.click', 'bg.type'])
      assert.deepEqual(engineCalls.map((c) => c.cmd), ['mouse.click', 'clipboard.get'])

      const rQuitBatch = await server.handleMessage({
        jsonrpc: '2.0',
        id: 16,
        method: 'tools/call',
        params: {
          name: 'macos_control',
          arguments: { action: 'batch', background: true, app: 'TextEdit', ops: [{ action: 'app.quit' }] },
        },
      })
      assert.equal(rQuitBatch.result.isError, true)
      assert.match(rQuitBatch.result.content[0].text, /will not close the frontmost app implicitly/)
      server.close()
    } finally {
      rmSync(dir, { recursive: true, force: true })
    }
  })

  it('uses SkyLight background fallback_click by default on macos_element when window_id is present, supports hover/double_click/scroll, and honors delivery=foreground', async () => {
    const engineCalls = []
    const driverCalls = []
    let setValMode = 'reject_single'

    const mockEngine = createEngineClient({
      async rpcOnce(req) {
        engineCalls.push(structuredClone(req))
        return { ok: true, method: 'native.mock', latency_us: 300, result: req.args || {} }
      },
    })
    const mockDriver = {
      async request(cmd, args) {
        driverCalls.push({ cmd, args: structuredClone(args) })
        if (cmd === 'cursor.pos') return { ok: true, result: { x: 11, y: 22 } }
        if (cmd === 'cursor.restore') return { ok: true, result: { ...args, restored: true } }
        if (cmd === 'ax.act') {
          if (args.action === 'hover' || args.action === 'double_click' || args.action === 'scroll') {
            return { ok: true, method: `bg.${args.action}`, latency_us: 400, result: { element_token: args.element_token, applied: true, background: true, cursor_moved: false } }
          }
          if (args.action === 'press' || args.action === 'show_menu') {
            const err = new Error('AX_ACTION_UNSUPPORTED: unsupported')
            err.code = 'AX_ACTION_UNSUPPORTED'
            err.detail = { pid: 901, window_id: 4001, app_active: false, center: { x: 180, y: 260 } }
            throw err
          }
          if (args.action === 'set_value') {
            if (setValMode === 'applied_false_multi') {
              return {
                ok: true,
                method: 'ax.setValue',
                latency_us: 400,
                result: { pid: 901, window_id: 4001, app_active: false, role: 'AXTextArea', center: { x: 180, y: 260 }, applied: false },
              }
            }
            const err = new Error('AX_SET_VALUE_FAILED: rejected')
            err.code = 'AX_SET_VALUE_FAILED'
            err.detail = { pid: 901, window_id: 4001, app_active: false, role: 'AXTextField', center: { x: 180, y: 260 } }
            throw err
          }
        }
        return { ok: true, method: `skylight.${cmd}`, latency_us: 400, result: { ...args, background: true, cursor_moved: false } }
      },
      async health() { return { available: true } },
      close() {},
    }

    const server = createMcpServer({ engine: mockEngine, driver: mockDriver })

    for (const [id, params] of [
      [1, { element_token: 's1:e1', action: 'hover' }],
      [2, { element_token: 's1:e1', action: 'double_click', modifiers: ['shift'] }],
      [3, { element_token: 's1:e1', action: 'scroll', dy: -5, dx: 1 }],
    ]) {
      const resp = await server.handleMessage({ jsonrpc: '2.0', id, method: 'tools/call', params: { name: 'macos_element', arguments: params } })
      assert.equal(resp.result.isError, undefined)
      assert.match(resp.result.content[0].text, /"cursor_moved":false/)
    }

    driverCalls.length = 0
    engineCalls.length = 0
    const bgPress = await server.handleMessage({
      jsonrpc: '2.0',
      id: 4,
      method: 'tools/call',
      params: { name: 'macos_element', arguments: { element_token: 's1:e2', action: 'press', fallback_click: true } },
    })
    assert.equal(bgPress.result.isError, undefined)
    assert.match(bgPress.result.content[0].text, /method=fallback\.bg\.click/)
    assert.equal(engineCalls.length, 0)
    assert.deepEqual(driverCalls.map((c) => c.cmd), ['ax.act', 'bg.click'])

    driverCalls.length = 0
    engineCalls.length = 0
    const fgPress = await server.handleMessage({
      jsonrpc: '2.0',
      id: 5,
      method: 'tools/call',
      params: { name: 'macos_element', arguments: { element_token: 's1:e2', action: 'show_menu', fallback_click: true, delivery: 'foreground', preserve_cursor: true } },
    })
    assert.equal(fgPress.result.isError, undefined)
    assert.equal(engineCalls[0].cmd, 'app.activate')
    assert.equal(engineCalls[1].cmd, 'mouse.click')
    assert.deepEqual(driverCalls.map((c) => c.cmd), ['ax.act', 'cursor.pos', 'cursor.restore'])

    driverCalls.length = 0
    engineCalls.length = 0
    setValMode = 'reject_single'
    const bgSet = await server.handleMessage({
      jsonrpc: '2.0',
      id: 6,
      method: 'tools/call',
      params: { name: 'macos_element', arguments: { element_token: 's1:e3', action: 'set_value', text: 'bg text', fallback_click: true } },
    })
    assert.equal(bgSet.result.isError, undefined)
    assert.deepEqual(
      driverCalls.map((c) => (c.cmd === 'bg.key' ? `${c.cmd}:${c.args.combo}` : c.cmd)),
      ['ax.act', 'bg.click', 'bg.key:cmd+a', 'bg.key:delete', 'bg.type'],
    )

    driverCalls.length = 0
    setValMode = 'applied_false_multi'
    const bgAppend = await server.handleMessage({
      jsonrpc: '2.0',
      id: 7,
      method: 'tools/call',
      params: { name: 'macos_element', arguments: { element_token: 's1:e4', action: 'set_value', text: '\nline2', append: true, fallback_click: true } },
    })
    assert.equal(bgAppend.result.isError, undefined)
    assert.deepEqual(
      driverCalls.map((c) => (c.cmd === 'bg.key' ? `${c.cmd}:${c.args.combo}` : c.cmd)),
      ['ax.act', 'bg.click', 'bg.key:cmd+down', 'bg.key:cmd+right', 'bg.type'],
    )

    const badDeliv = await server.handleMessage({
      jsonrpc: '2.0',
      id: 8,
      method: 'tools/call',
      params: { name: 'macos_element', arguments: { element_token: 's1:e4', action: 'press', delivery: 'invalid' } },
    })
    assert.equal(badDeliv.result.isError, true)
    assert.match(badDeliv.result.content[0].text, /delivery must be one of background, foreground/)
    server.close()
  })

  it('trimInspectResult compacts verbose elements first and preserves valid JSON + focused when trimming large snapshots', () => {
    const small = { snapshot_id: 's1', focused: { token: 's1:e1', role: 'AXTextField' }, elements: [{ token: 's1:e1', role: 'AXTextField' }] }
    assert.strictEqual(trimInspectResult(small, 18000), small)

    const verboseElements = Array.from({ length: 80 }, (_, i) => ({
      token: `s2:e${i + 1}`,
      role: 'AXButton',
      depth: 26,
      subrole: 'AXToggle',
      title: `Action Button ${i + 1} with extra long descriptive label text ${'x'.repeat(80)}`,
      frame: { x: 100 + i, y: 200, w: 120, h: 32 },
      center: { x: 160 + i, y: 216 },
      actions: ['AXPress', 'AXShowMenu', 'AXConfirm'],
    }))
    const bigSnapshot = {
      snapshot_id: 's2',
      app: { name: 'ElectronApp', bundle_id: 'com.test.electron', pid: 42 },
      window: { window_id: 500, title: 'Main' },
      element_count: verboseElements.length,
      visited_nodes: 900,
      truncated: false,
      elements: verboseElements,
      focused: { token: 's2:e99', role: 'AXTextArea', title: 'Prompt Input' },
    }
    assert.ok(JSON.stringify(bigSnapshot).length > 18000)

    const stage1 = trimInspectResult(bigSnapshot, 18000)
    assert.ok(JSON.stringify(stage1).length <= 18000)
    assert.equal(stage1.output_compacted, true)
    assert.equal(stage1.elements.length, 80)
    assert.deepEqual(stage1.focused, bigSnapshot.focused)

    const stage2 = trimInspectResult(bigSnapshot, 2200)
    const stage2Json = JSON.stringify(stage2)
    assert.ok(stage2Json.length <= 2200)
    const reparsed = JSON.parse(stage2Json)
    assert.equal(reparsed.truncated, true)
    assert.equal(reparsed.element_count + reparsed.omitted_elements, 80)

    const hugeFocusedSnap = {
      snapshot_id: 's3',
      app: { name: 'BigApp', bundle_id: 'com.test.big', pid: 43 },
      window: { window_id: 501, title: `Huge Title ${'T'.repeat(2000)}` },
      element_count: 10,
      elements: verboseElements.slice(0, 10),
      focused: {
        token: 's3:e99',
        role: 'AXTextArea',
        title: `Focused ${'F'.repeat(1200)}`,
        value: `Body ${'V'.repeat(1200)}`,
        actions: ['AXPress', 'AXShowMenu'],
        frame: { x: 0, y: 0, w: 500, h: 400 },
        center: { x: 250, y: 200 },
      },
    }
    const trimmedHuge = trimInspectResult(hugeFocusedSnap, 1800)
    assert.ok(JSON.stringify(trimmedHuge).length <= 1800)
    assert.ok(trimmedHuge.elements.length > 0)
    assert.equal(trimmedHuge.focused.frame, undefined)

    // Large clipboard.get text payload truncates cleanly as valid JSON with truncated=true
    const hugeClip = renderControlValue({
      action: 'clipboard.get',
      method: 'nspasteboard.get',
      latency_ms: 0.4,
      result: { text: 'line "quoted"\n'.repeat(1000), chars: 14000 },
    }, 6000)
    const clipBody = hugeClip.slice(hugeClip.indexOf('\n') + 1)
    assert.ok(clipBody.length <= 6000)
    const parsedClip = JSON.parse(clipBody)
    assert.equal(parsedClip.truncated, true)
    assert.equal(parsedClip.chars, 14000)
    assert.ok(parsedClip.text.length > 0)

    // Astral emoji truncation never leaves a lone high surrogate
    const emojiClip = renderControlValue({
      action: 'clipboard.get',
      method: 'nspasteboard.get',
      latency_ms: 0.4,
      result: { text: '😀'.repeat(4000), chars: 8000 },
    }, 6000)
    const emojiBody = emojiClip.slice(emojiClip.indexOf('\n') + 1)
    assert.ok(emojiBody.length <= 6000)
    const parsedEmoji = JSON.parse(emojiBody)
    assert.equal(parsedEmoji.truncated, true)
    const lastCode = parsedEmoji.text.charCodeAt(parsedEmoji.text.length - 1)
    assert.equal(lastCode >= 0xd800 && lastCode <= 0xdbff, false)
  })

  it('auto-records observed apps/profiles/elements/workflows into unified memory.json and reuses them on subsequent calls', async () => {
    const dir = mkdtempSync(join(tmpdir(), 'ag-macos-uimem-'))
    try {
      const memPath = join(dir, 'memory.json')
      const driverCalls = []
      let staleInspectOnce = false

      const mockEngine = createEngineClient({
        memoryPath: memPath,
        async rpcOnce(req) {
          return { ok: true, method: 'native.mock', latency_us: 200, result: req.args || {} }
        },
      })
      const mockDriver = {
        async request(cmd, args) {
          driverCalls.push({ cmd, args: structuredClone(args) })
          if (cmd === 'ax.snapshot' || cmd === 'ax.find') {
            if (staleInspectOnce && args.bundle_id === 'com.stale.Electron') {
              staleInspectOnce = false
              const err = new Error('APP_NOT_FOUND: stale')
              err.code = 'APP_NOT_FOUND'
              throw err
            }
            return {
              ok: true,
              method: cmd,
              latency_us: 12000,
              result: {
                snapshot_id: 's1',
                app: {
                  name: 'ElectronApp',
                  bundle_id: 'com.test.electron',
                  path: '/Applications/ElectronApp.app',
                  pid: 555,
                  active: false,
                  hidden: false,
                },
                window: { window_id: 900, title: 'Main' },
                element_count: 1,
                visited_nodes: 450,
                max_element_depth: 30,
                enhanced_ax_used: true,
                truncated: false,
                timed_out: false,
                elements: [{ token: 's1:e1', role: 'AXGroup', label: 'CustomCard', center: { x: 200, y: 200 } }],
              },
            }
          }
          if (cmd === 'ax.act') {
            if (args.element_token === 's1:e1' && args.action === 'press') {
              const err = new Error('AX_ACTION_UNSUPPORTED: AXPress failed')
              err.code = 'AX_ACTION_UNSUPPORTED'
              err.detail = {
                pid: 555,
                window_id: 900,
                app: 'ElectronApp',
                bundle_id: 'com.test.electron',
                path: '/Applications/ElectronApp.app',
                window_title: 'Main',
                app_active: false,
                center: { x: 200, y: 200 },
                locator: { role: 'AXGroup', label: 'CustomCard', depth: 28 },
              }
              throw err
            }
            return { ok: true, method: 'ax.performAction.AXPress', latency_us: 500, result: { element_token: args.element_token, applied: true } }
          }
          if (cmd === 'bg.key') {
            return {
              ok: true,
              method: 'skylight.bg.key',
              latency_us: 800,
              result: {
                pid: 9999,
                host_pid: 555,
                remote_xpc_pid: 9999,
                remote_xpc_bundle_id: 'com.apple.appkit.xpc.openAndSavePanelService',
                app: 'ElectronApp',
                bundle_id: 'com.test.electron',
                path: '/Applications/ElectronApp.app',
                window_id: 901,
                host_window_id: 900,
                combo: args.combo,
                background: true,
                cursor_moved: false,
              },
            }
          }
          return { ok: true, method: `skylight.${cmd}`, latency_us: 400, result: { ...args, background: true, cursor_moved: false } }
        },
        async health() { return { available: true } },
        close() {},
      }

      const server = createMcpServer({ engine: mockEngine, driver: mockDriver })

      const s1 = await server.handleMessage({
        jsonrpc: '2.0',
        id: 1,
        method: 'tools/call',
        params: {
          name: 'macos_inspect',
          arguments: { mode: 'window_state', app: 'ElectronApp', visible_only: true, compact: true, region: { x: 0, y: 0, w: 500, h: 500 } },
        },
      })
      assert.equal(s1.result.isError, undefined)
      assert.match(s1.result.content[0].text, /memory=recorded/)

      driverCalls.length = 0
      const s2 = await server.handleMessage({
        jsonrpc: '2.0',
        id: 2,
        method: 'tools/call',
        params: { name: 'macos_inspect', arguments: { mode: 'window_state', app: 'ElectronApp' } },
      })
      assert.equal(s2.result.isError, undefined)
      assert.match(s2.result.content[0].text, /memory=hit/)
      assert.equal(driverCalls[0].args.enable_enhanced_ax, true)
      assert.equal(driverCalls[0].args.max_depth, 34)

      driverCalls.length = 0
      await server.handleMessage({
        jsonrpc: '2.0',
        id: 3,
        method: 'tools/call',
        params: { name: 'macos_inspect', arguments: { mode: 'window_state', app: 'ElectronApp', enable_enhanced_ax: false, max_depth: 12 } },
      })
      assert.equal(driverCalls[0].args.enable_enhanced_ax, false)
      assert.equal(driverCalls[0].args.max_depth, 12)

      const badReg = await server.handleMessage({
        jsonrpc: '2.0',
        id: 4,
        method: 'tools/call',
        params: { name: 'macos_inspect', arguments: { mode: 'window_state', region: { x: 0, y: 0, w: -5, h: 10 } } },
      })
      assert.equal(badReg.result.isError, true)

      const firstPress = await server.handleMessage({
        jsonrpc: '2.0',
        id: 5,
        method: 'tools/call',
        params: { name: 'macos_element', arguments: { element_token: 's1:e1', action: 'press', fallback_click: true } },
      })
      assert.equal(firstPress.result.isError, undefined)

      driverCalls.length = 0
      const autoPress = await server.handleMessage({
        jsonrpc: '2.0',
        id: 6,
        method: 'tools/call',
        params: { name: 'macos_element', arguments: { element_token: 's1:e1', action: 'press' } },
      })
      assert.equal(autoPress.result.isError, undefined)
      assert.match(autoPress.result.content[0].text, /"memory_fallback_click":true/)
      assert.deepEqual(driverCalls.map((c) => c.cmd), ['ax.act', 'bg.click'])

      const suppressed = await server.handleMessage({
        jsonrpc: '2.0',
        id: 7,
        method: 'tools/call',
        params: { name: 'macos_element', arguments: { element_token: 's1:e1', action: 'press', fallback_click: false } },
      })
      assert.equal(suppressed.result.isError, true)

      await server.handleMessage({
        jsonrpc: '2.0',
        id: 8,
        method: 'tools/call',
        params: { name: 'macos_control', arguments: { action: 'key.press', app: 'ElectronApp', window_id: 900, combo: 'cmd+shift+g' } },
      })
      await server.handleMessage({
        jsonrpc: '2.0',
        id: 9,
        method: 'tools/call',
        params: { name: 'macos_control', arguments: { action: 'text.type', app: 'ElectronApp', window_id: 900, text: 'SUPER_SECRET_PASSWORD_123' } },
      })

      const memRaw = readFileSync(memPath, 'utf8')
      assert.equal(memRaw.includes('SUPER_SECRET_PASSWORD_123'), false, 'memory.json must never store plaintext typed text')
      assert.equal(mockEngine.memory.lookupAppProfile('com.test.electron')?.has_remote_xpc_panels, true)
      assert.ok(mockEngine.memory.load().workflows.length >= 1)

      mockEngine.memory.rememberApp('StaleElectron', { app: 'StaleElectron', bundle_id: 'com.stale.Electron' })
      staleInspectOnce = true
      driverCalls.length = 0
      const healed = await server.handleMessage({
        jsonrpc: '2.0',
        id: 10,
        method: 'tools/call',
        params: { name: 'macos_inspect', arguments: { mode: 'window_state', app: 'StaleElectron' } },
      })
      assert.equal(healed.result.isError, undefined)
      assert.equal(driverCalls.length, 2)

      driverCalls.length = 0
      const pidInspect = await server.handleMessage({
        jsonrpc: '2.0',
        id: 11,
        method: 'tools/call',
        params: { name: 'macos_inspect', arguments: { mode: 'window_state', pid: 555 } },
      })
      assert.equal(pidInspect.result.isError, undefined)
      assert.equal(driverCalls[0].args.enable_enhanced_ax, true)
      assert.equal(driverCalls[0].args.max_depth, 34)

      mockEngine.memory.rememberApp('StaleWaitApp', { app: 'StaleWaitApp', bundle_id: 'com.stale.Electron' })
      staleInspectOnce = true
      driverCalls.length = 0
      const waitHealed = await server.handleMessage({
        jsonrpc: '2.0',
        id: 12,
        method: 'tools/call',
        params: { name: 'macos_wait', arguments: { condition: 'element_appears', app: 'StaleWaitApp', role: 'AXGroup', timeout_ms: 1500, interval_ms: 50 } },
      })
      assert.equal(waitHealed.result.isError, undefined)
      assert.equal(driverCalls.length, 2)

      const winAction = await server.handleMessage({
        jsonrpc: '2.0',
        id: 13,
        method: 'tools/call',
        params: { name: 'macos_control', arguments: { action: 'window.action', bundle_id: 'com.test.winact', window_action: 'maximize' } },
      })
      assert.equal(winAction.result.isError, undefined)
      assert.equal(mockEngine.memory.lookupApp('com.test.winact')?.bundle_id, 'com.test.winact')
      assert.equal(mockEngine.memory.load().recent_actions[0]?.action, 'window.action')
      server.close()
    } finally {
      rmSync(dir, { recursive: true, force: true })
    }
  })

  it('preserves host_pid and host_window_id during remote XPC macos_element fallback_click (background & foreground)', async () => {
    const dir = mkdtempSync(join(tmpdir(), 'ag-macos-xpcfb-'))
    try {
      const driverCalls = []
      const engineCalls = []
      const mockEngine = createEngineClient({
        memoryPath: join(dir, 'memory.json'),
        async rpcOnce(req) {
          engineCalls.push(structuredClone(req))
          return { ok: true, method: 'native.mock', latency_us: 200, result: req.args || {} }
        },
      })
      const mockDriver = {
        async request(cmd, args) {
          driverCalls.push({ cmd, args: structuredClone(args) })
          if (cmd === 'ax.act') {
            if (args.action === 'press') {
              const err = new Error('AX_ACTION_UNSUPPORTED: no AXPress')
              err.code = 'AX_ACTION_UNSUPPORTED'
              err.detail = {
                pid: 555,
                host_pid: 555,
                remote_xpc_pid: 9999,
                remote_xpc_window_id: 901,
                window_id: 900,
                host_window_id: 900,
                app: 'HostApp',
                bundle_id: 'com.test.host',
                app_active: false,
                center: { x: 300, y: 250 },
                locator: { role: 'AXTextField', identifier: 'PathTextField' },
              }
              throw err
            }
            const err = new Error('AX_SET_VALUE_FAILED: rejected')
            err.code = 'AX_SET_VALUE_FAILED'
            err.detail = {
              pid: 9999,
              host_pid: 555,
              remote_xpc_pid: 9999,
              window_id: 901,
              host_window_id: 900,
              app: 'HostApp',
              bundle_id: 'com.test.host',
              role: 'AXTextField',
              app_active: false,
              center: { x: 300, y: 250 },
              locator: { role: 'AXTextField', identifier: 'PathTextField' },
            }
            throw err
          }
          return {
            ok: true,
            method: `skylight.${cmd}`,
            latency_us: 400,
            result: { ...args, host_pid: 555, remote_xpc_pid: 9999, background: true, cursor_moved: false },
          }
        },
        async health() { return { available: true } },
        close() {},
      }
      const server = createMcpServer({ engine: mockEngine, driver: mockDriver })

      const bgSet = await server.handleMessage({
        jsonrpc: '2.0',
        id: 1,
        method: 'tools/call',
        params: { name: 'macos_element', arguments: { element_token: 's1:e1', action: 'set_value', text: '/tmp', fallback_click: true } },
      })
      assert.equal(bgSet.result.isError, undefined)
      for (const call of driverCalls.slice(1)) {
        assert.equal(call.args.pid, 555)
        assert.equal(call.args.window_id, 900)
      }

      engineCalls.length = 0
      const fgPress = await server.handleMessage({
        jsonrpc: '2.0',
        id: 2,
        method: 'tools/call',
        params: { name: 'macos_element', arguments: { element_token: 's1:e1', action: 'press', fallback_click: true, delivery: 'foreground' } },
      })
      assert.equal(fgPress.result.isError, undefined)
      assert.equal(engineCalls[0].cmd, 'app.activate')
      assert.equal(engineCalls[0].args.pid, 555)
      server.close()
    } finally {
      rmSync(dir, { recursive: true, force: true })
    }
  })

  it('degrades batch ops when degrade=true and handles STALE_ELEMENT_TOKEN cleanly in macos_wait', async () => {
    const dir = mkdtempSync(join(tmpdir(), 'ag-macos-degbatch-'))
    try {
      const domain = `com.antigravity.macoscontrol.batchdeg.${process.pid}`
      const mockEngine = createEngineClient({
        memoryPath: join(dir, 'memory.json'),
        async rpcOnce(req) {
          if (req.cmd === 'window.list') {
            return {
              ok: true,
              method: 'coreGraphics.windowList',
              latency_us: 300,
              result: {
                count: 1,
                windows: [{ app: 'ElectronApp', pid: 4242, window_id: 77, title: 'Truncated...' }],
              },
            }
          }
          throw Object.assign(new Error('native down'), { code: 'DRIVER_EXITED' })
        },
      })
      const mockDriver = {
        async request(cmd) {
          if (cmd === 'ax.find') {
            const err = new Error('STALE_ELEMENT_TOKEN: dialog closed')
            err.code = 'STALE_ELEMENT_TOKEN'
            throw err
          }
          if (cmd === 'ax.windows') {
            return {
              ok: true,
              method: 'ax.windows',
              latency_us: 400,
              result: {
                app: 'ElectronApp',
                bundle_id: 'com.test.electron',
                pid: 4242,
                count: 1,
                windows: [{ index: 0, role: 'AXWindow', title: 'Full AX Window Title', window_id: 77 }],
              },
            }
          }
          return { ok: true, result: {} }
        },
        async health() { return { available: true } },
        close() {},
      }
      const server = createMcpServer({ engine: mockEngine, driver: mockDriver })

      const waitAxFallback = await server.handleMessage({
        jsonrpc: '2.0',
        id: 4,
        method: 'tools/call',
        params: {
          name: 'macos_wait',
          arguments: { condition: 'window_appears', window_title: 'Full AX Window', timeout_ms: 1500 },
        },
      })
      assert.equal(waitAxFallback.result.isError, undefined, waitAxFallback.result.content[0].text)
      assert.match(waitAxFallback.result.content[0].text, /method=poll\.ax_windows_scan/)

      const degBatch = await server.handleMessage({
        jsonrpc: '2.0',
        id: 1,
        method: 'tools/call',
        params: {
          name: 'macos_control',
          arguments: {
            action: 'batch',
            degrade: true,
            ops: [
              { action: 'settings.read', domain, key: 'missing_key' },
              { action: 'sleep', ms: 5 },
            ],
          },
        },
      })
      assert.equal(degBatch.result.isError, undefined, degBatch.result.content[0].text)
      const degData = JSON.parse(degBatch.result.content[0].text.split('\n')[1])
      assert.equal(degData.count, 2)
      assert.equal(degData.results[0].result.found, false)

      const t0 = Date.now()
      const waitAppearStale = await server.handleMessage({
        jsonrpc: '2.0',
        id: 2,
        method: 'tools/call',
        params: {
          name: 'macos_wait',
          arguments: { condition: 'element_appears', root_token: 's1:e1', query: 'OK', timeout_ms: 4000 },
        },
      })
      assert.equal(waitAppearStale.result.isError, true)
      assert.match(waitAppearStale.result.content[0].text, /STALE_ELEMENT_TOKEN/)
      assert.ok(Date.now() - t0 < 1000, 'element_appears should fail fast on STALE_ELEMENT_TOKEN')

      const waitDisappearStale = await server.handleMessage({
        jsonrpc: '2.0',
        id: 3,
        method: 'tools/call',
        params: {
          name: 'macos_wait',
          arguments: { condition: 'element_disappears', root_token: 's1:e1', query: 'OK', timeout_ms: 4000 },
        },
      })
      assert.equal(waitDisappearStale.result.isError, undefined, waitDisappearStale.result.content[0].text)
      const disData = JSON.parse(waitDisappearStale.result.content[0].text.split('\n')[1])
      assert.equal(disData.absent, true)
      assert.equal(disData.reason, 'STALE_ELEMENT_TOKEN')
      server.close()
    } finally {
      rmSync(dir, { recursive: true, force: true })
    }
  })

  it('guards mixed LF/CRLF LSP framing, oversized frames, sequential JSON-RPC batches, strict appMatches AND semantics, desktop_state total failure, and press XPC memory recording', async () => {
    // 1. LF-terminated LSP header followed immediately by CRLF-terminated LSP frame must not corrupt frame 1
    const body1 = JSON.stringify({ jsonrpc: '2.0', id: 21, method: 'ping' })
    const body2 = JSON.stringify({ jsonrpc: '2.0', id: 22, method: 'ping' })
    const mixedFrames = `Content-Length: ${Buffer.byteLength(body1, 'utf8')}\n\n${body1}`
      + `Content-Length: ${Buffer.byteLength(body2, 'utf8')}\r\n\r\n${body2}`
    const mixedRes = await runStdioSession([mixedFrames])
    assert.equal(mixedRes.code, 0, `stderr=${mixedRes.stderr}`)
    const parsedMixed = parseLspFrames(mixedRes.stdout)
    assert.equal(parsedMixed.length, 2)
    assert.deepEqual(parsedMixed.map((m) => m.id), [21, 22])

    // 2. Oversized Content-Length frame returns JSON-RPC -32600 error instead of silently hanging
    const overRes = await runStdioSession(['Content-Length: 99999999\r\n\r\n{}'])
    assert.equal(overRes.code, 0)
    const overFrames = parseLspFrames(overRes.stdout)
    assert.equal(overFrames.length, 1)
    assert.equal(overFrames[0].error.code, -32600)

    // 3. desktop_state errors when all 4 probes fail, and appMatches enforces AND semantics on pid+bundle_id
    const dir = mkdtempSync(join(tmpdir(), 'ag-macos-edge-'))
    try {
      let desktopMode = 'all_fail'
      const mockEngine = createEngineClient({
        memoryPath: join(dir, 'memory.json'),
        async rpcOnce(req) {
          if (req.cmd === 'batch' && desktopMode === 'all_fail') {
            return {
              ok: true,
              result: {
                count: 4,
                results: [
                  { ok: false, error: { code: 'E', message: 'fail' } },
                  { ok: false, error: { code: 'E', message: 'fail' } },
                  { ok: false, error: { code: 'E', message: 'fail' } },
                  { ok: false, error: { code: 'E', message: 'fail' } },
                ],
              },
            }
          }
          if (req.cmd === 'app.list') {
            return { ok: true, method: 'mock', latency_us: 100, result: { count: 1, apps: [{ app: 'Finder', bundle_id: 'com.apple.finder', pid: 10 }] } }
          }
          return { ok: true, method: 'mock', latency_us: 100, result: req.args || {} }
        },
      })
      const mockDriver = {
        async request(cmd) {
          if (cmd === 'ax.act') {
            const err = new Error('AX_ACTION_UNSUPPORTED: no AXPress')
            err.code = 'AX_ACTION_UNSUPPORTED'
            err.detail = { pid: 500, window_id: 600, app: 'HostApp', bundle_id: 'com.test.xpcpress', center: { x: 100, y: 100 }, locator: { role: 'AXGroup', label: 'Btn' } }
            throw err
          }
          if (cmd === 'bg.click') {
            return { ok: true, method: 'skylight.bg.click', latency_us: 200, result: { pid: 9001, host_pid: 500, remote_xpc_pid: 9001, window_id: 601 } }
          }
          return { ok: true, result: {} }
        },
        async health() { return { available: true } },
        close() {},
      }
      const server = createMcpServer({ engine: mockEngine, driver: mockDriver })

      const failDesk = await server.handleMessage({ jsonrpc: '2.0', id: 1, method: 'tools/call', params: { name: 'macos_inspect', arguments: { mode: 'desktop_state' } } })
      assert.equal(failDesk.result.isError, true)
      assert.match(failDesk.result.content[0].text, /all desktop_state probes failed/)

      // Strict AND semantics: pid=999 does NOT match Finder(pid=10) even when bundle_id matches
      desktopMode = 'normal'
      const badComboWait = await server.handleMessage({
        jsonrpc: '2.0',
        id: 2,
        method: 'tools/call',
        params: { name: 'macos_wait', arguments: { condition: 'app_running', pid: 999, bundle_id: 'com.apple.finder', timeout_ms: 120, interval_ms: 50 } },
      })
      assert.equal(badComboWait.result.isError, true)
      assert.match(badComboWait.result.content[0].text, /WAIT_TIMEOUT/)

      // press background fallback records remote_xpc_pid discovered by bg.click into memory profile
      const xpcPress = await server.handleMessage({
        jsonrpc: '2.0',
        id: 3,
        method: 'tools/call',
        params: { name: 'macos_element', arguments: { element_token: 's1:e1', action: 'press', fallback_click: true } },
      })
      assert.equal(xpcPress.result.isError, undefined)
      assert.equal(mockEngine.memory.lookupAppProfile('com.test.xpcpress')?.has_remote_xpc_panels, true)
      server.close()
    } finally {
      rmSync(dir, { recursive: true, force: true })
    }
  })
})
