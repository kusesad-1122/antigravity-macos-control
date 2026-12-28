import assert from 'node:assert/strict'
import { mkdtempSync, rmSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import { describe, it } from 'node:test'
import {
  ACTIONS,
  createEngineClient,
  requestFor,
} from '../server/engine-client.mjs'
import { buildBuiltinFallbackPlan } from '../server/fallback.mjs'
import { normalizeHint } from '../server/format.mjs'

describe('protocol, request mapping, and built-in fallback', () => {
  it('maps every supported native driver action cleanly', () => {
    const samples = [
      [{ action: 'text.set', text: 'hello' }, { cmd: 'text.set', args: { text: 'hello' } }],
      [{ action: 'text.set', text: '' }, { cmd: 'text.set', args: { text: '' } }],
      [{ action: 'text.type', text: 'abc' }, { cmd: 'text.type', args: { text: 'abc' } }],
      [{ action: 'text.type', text: '' }, { cmd: 'text.type', args: { text: '' } }],
      [{ action: 'key.press', combo: 'cmd+s', count: 2 }, { cmd: 'key.press', args: { combo: 'cmd+s', count: 2 } }],
      [{ action: 'key.down', combo: 'shift' }, { cmd: 'key.down', args: { combo: 'shift' } }],
      [{ action: 'key.up', combo: 'shift' }, { cmd: 'key.up', args: { combo: 'shift' } }],
      [{ action: 'mouse.click', x: 10, y: 20, button: 'right', count: 2 }, { cmd: 'mouse.click', args: { x: 10, y: 20, button: 'right', count: 2 } }],
      [{ action: 'mouse.move', x: 1, y: 2 }, { cmd: 'mouse.move', args: { x: 1, y: 2 } }],
      [{ action: 'mouse.drag', from_x: 1, from_y: 2, to_x: 3, to_y: 4, duration_ms: 200 }, { cmd: 'mouse.drag', args: { from_x: 1, from_y: 2, to_x: 3, to_y: 4, duration_ms: 200 } }],
      [{ action: 'mouse.drag', from_x: 1, from_y: 2, to_x: 3, to_y: 4, button: 'right', duration_ms: 100 }, { cmd: 'mouse.drag', args: { from_x: 1, from_y: 2, to_x: 3, to_y: 4, button: 'right', duration_ms: 100 } }],
      [{ action: 'mouse.scroll', dy: -5, dx: 2 }, { cmd: 'mouse.scroll', args: { dy: -5, dx: 2 } }],
      [{ action: 'app.open', app: 'Safari' }, { cmd: 'app.open', args: { name: 'Safari' } }],
      [{ action: 'app.activate', pid: 42 }, { cmd: 'app.activate', args: { pid: 42 } }],
      [{ action: 'app.quit', bundle_id: 'com.apple.TextEdit', force: true }, { cmd: 'app.quit', args: { bundle_id: 'com.apple.TextEdit', force: true } }],
      [{ action: 'app.list' }, { cmd: 'app.list', args: {} }],
      [{ action: 'app.frontmost' }, { cmd: 'app.frontmost', args: {} }],
      [{ action: 'window.list', app: 'Finder' }, { cmd: 'window.list', args: { app: 'Finder' } }],
      [{ action: 'window.list', bundle_id: 'com.apple.finder', pid: 100 }, { cmd: 'window.list', args: { bundle_id: 'com.apple.finder', pid: 100 } }],
      [{ action: 'window.list.ax', bundle_id: 'com.apple.finder' }, { cmd: 'window.list.ax', args: { bundle_id: 'com.apple.finder' } }],
      [{ action: 'window.action', window_action: 'fullscreen', enabled: false, pid: 7 }, { cmd: 'window.action', args: { action: 'fullscreen', enabled: false, pid: 7 } }],
      [{ action: 'window.move', x: 100, y: 200, app: 'Safari' }, { cmd: 'window.action', args: { action: 'move', x: 100, y: 200, name: 'Safari' } }],
      [{ action: 'window.resize', w: 800, h: 600, bundle_id: 'com.apple.Safari' }, { cmd: 'window.action', args: { action: 'resize', w: 800, h: 600, bundle_id: 'com.apple.Safari' } }],
      [{ action: 'browser.open', url: 'https://example.com' }, { cmd: 'browser.open', args: { url: 'https://example.com' } }],
      [{ action: 'spotlight', query: 'Calculator' }, { cmd: 'spotlight.open', args: { query: 'Calculator' } }],
      [{ action: 'clipboard.get' }, { cmd: 'clipboard.get', args: {} }],
      [{ action: 'clipboard.set', text: '' }, { cmd: 'clipboard.set', args: { text: '' } }],
      [{ action: 'settings.read', domain: 'com.test', key: 'k' }, { cmd: 'settings.read', args: { domain: 'com.test', key: 'k' } }],
      [{ action: 'settings.write', domain: 'com.test', key: 'k', value: 42, value_type: 'int' }, { cmd: 'settings.write', args: { domain: 'com.test', key: 'k', value: '42', type: 'int' } }],
      [{ action: 'settings.delete', domain: 'com.test', key: 'k' }, { cmd: 'settings.delete', args: { domain: 'com.test', key: 'k' } }],
      [{ action: 'menu.click', app: 'Safari', menu_path: ['File', 'New Window'] }, { cmd: 'menu.click', args: { name: 'Safari', path: ['File', 'New Window'] } }],
      [{ action: 'shortcut.list' }, { cmd: 'shortcut.list', args: {} }],
      [{ action: 'shortcut.run', name: 'Daily Brief' }, { cmd: 'shortcut.run', args: { name: 'Daily Brief' } }],
      [{ action: 'screen.info' }, { cmd: 'screen.info', args: {} }],
      [{ action: 'ax.info', pid: 99 }, { cmd: 'ax.info', args: { pid: 99 } }],
      [{ action: 'ax.prompt' }, { cmd: 'ax.prompt', args: {} }],
      [{ action: 'sleep', ms: 150 }, { cmd: 'sleep', args: { ms: 150 } }],
      [{ action: 'batch', ops: [{ action: 'screen.info' }, { action: 'sleep', ms: 10 }] }, { cmd: 'batch', args: { ops: [{ cmd: 'screen.info', args: {} }, { cmd: 'sleep', args: { ms: 10 } }] } }],
      [{ action: 'engine.doctor' }, { cmd: 'doctor', args: {} }],
    ]

    for (const [input, expected] of samples) {
      assert.deepEqual(requestFor(input), expected)
    }
    // All 42 actions accounted for (35 native driver + 1 quick fast-path + 3 memory + 3 workflow)
    assert.equal(ACTIONS.length, 42)
  })

  it('rejects invalid arguments, implicit app.quit, NaN coords, and nested batch', () => {
    assert.throws(() => requestFor({ action: 'text.set' }), /text is required/)
    assert.throws(() => requestFor({ action: 'text.type' }), /text is required/)
    assert.throws(() => requestFor({ action: 'mouse.drag', from_x: 0, from_y: 0, to_x: 1, to_y: 1, button: 'invalid' }), /button must be/)
    assert.throws(() => requestFor({ action: 'app.quit' }), /will not close the frontmost app implicitly/)
    assert.throws(() => requestFor({ action: 'mouse.click', x: Number.NaN, y: 10 }), /x and y are required/)
    assert.throws(() => requestFor({ action: 'mouse.click', x: 1, y: 2, button: 'invalid' }), /button must be/)
    assert.throws(() => requestFor({ action: 'window.action', window_action: 'bogus' }), /window_action must be/)
    assert.throws(() => requestFor({ action: 'settings.write', domain: 'd', key: 'k', value: null }), /value is required/)
    assert.throws(() => requestFor({ action: 'settings.write', domain: 'd', key: 'k', value: '1', value_type: 'array' }), /value_type must be/)
    assert.throws(() => requestFor({ action: 'menu.click', app: 'Safari', menu_path: [] }), /menu_path is required/)
    assert.throws(() => requestFor({ action: 'menu.click', menu_path: ['File'] }), /app .* is required/)
    assert.throws(() => requestFor({ action: 'batch', ops: [] }), /ops is required/)
    assert.throws(() => requestFor({ action: 'batch', ops: [{ action: 'batch', ops: [{ action: 'screen.info' }] }] }), /nested batch/)
    assert.throws(() => requestFor({ action: 'unknown.cmd' }), /unknown action/)
  })

  it('handles recorded -> hit -> stale retry -> refreshed memory lifecycle, batch errors, and built-in fallback plans', async () => {
    const dir = mkdtempSync(join(tmpdir(), 'ag-macos-eng-'))
    try {
      const seenRequests = []
      let mode = 'normal'
      const engine = createEngineClient({
        memoryPath: join(dir, 'memory.json'),
        async rpcOnce(req) {
          seenRequests.push(structuredClone(req))
          if (req.cmd === 'app.open') {
            if (mode === 'stale' && req.args.bundle_id === 'com.old.App') {
              return { ok: false, error: { code: 'APP_NOT_FOUND', message: 'gone', remediation: 'pass --bundle <bundle-id> or --pid' } }
            }
            if (mode === 'stale') {
              return { ok: true, method: 'nsWorkspace.openApplication', latency_us: 1200, result: { app: 'MyApp', bundle_id: 'com.new.App', path: '/Applications/MyApp.app' } }
            }
            return { ok: true, method: 'nsWorkspace.openApplication', latency_us: 1000, result: { app: 'MyApp', bundle_id: 'com.old.App', path: '/Applications/MyApp.app' } }
          }
          if (req.cmd === 'batch') {
            return {
              ok: false,
              latency_us: 500,
              result: {
                count: 2,
                results: [
                  { ok: true, cmd: 'screen.info', result: {} },
                  { ok: false, cmd: 'app.quit', error: { code: 'APP_NOT_FOUND', message: 'not running' } },
                ],
              },
            }
          }
          return { ok: false, error: { code: 'APP_NOT_FOUND', message: 'missing', remediation: 'pass --bundle <bundle-id> or --pid' } }
        },
      })

      // 1. First open -> recorded
      const r1 = await engine.execute({ action: 'app.open', app: 'MyApp' })
      assert.equal(r1.memory, 'recorded')
      assert.equal(seenRequests[0].args.name, 'MyApp')

      // 2. Second open -> hit (uses stored bundle_id)
      const r2 = await engine.execute({ action: 'app.open', app: 'MyApp' })
      assert.equal(r2.memory, 'hit')
      assert.equal(seenRequests[1].args.bundle_id, 'com.old.App')
      assert.equal(seenRequests[1].args.name, undefined)

      // 3. Stale entry -> fails with APP_NOT_FOUND, retries by original name, refreshes memory
      mode = 'stale'
      const r3 = await engine.execute({ action: 'app.open', app: 'MyApp' })
      assert.equal(r3.memory, 'stale')
      assert.equal(seenRequests[2].args.bundle_id, 'com.old.App')
      assert.equal(seenRequests[3].args.name, 'MyApp')
      assert.equal(engine.memory.lookupApp('MyApp')?.bundle_id, 'com.new.App')

      // 4. Batch failure surfaces op index + error code
      await assert.rejects(
        () => engine.execute({ action: 'batch', ops: [{ action: 'screen.info' }, { action: 'app.quit', app: 'Nope' }] }),
        /BATCH_FAILED: 1 of 2 ops failed — op\[1\] APP_NOT_FOUND: not running/,
      )

      // 5. Remediation hint normalization
      assert.equal(normalizeHint('pass --bundle <bundle-id> or --pid'), 'pass bundle_id or pid')

      // 6. Built-in macOS fallback plan generation (zero external dependencies)
      assert.deepEqual(buildBuiltinFallbackPlan({ action: 'app.open', app: 'Safari' }), {
        tool: 'open',
        method: 'open.app',
        bin: '/usr/bin/open',
        argv: ['-a', 'Safari'],
      })
      assert.deepEqual(buildBuiltinFallbackPlan({ action: 'browser.open', url: 'https://example.com' }), {
        tool: 'open',
        method: 'open.url',
        bin: '/usr/bin/open',
        argv: ['https://example.com'],
      })
      assert.equal(buildBuiltinFallbackPlan({ action: 'app.quit', app: 'Safari', force: true }), null)
      assert.equal(buildBuiltinFallbackPlan({ action: 'batch', ops: [] }), null)
      assert.equal(buildBuiltinFallbackPlan({ action: 'browser.open', url: '-a' }), null)
      // Leading-dash CLI flag-injection guards on all stock macOS binary fallbacks
      assert.equal(buildBuiltinFallbackPlan({ action: 'app.open', app: '-R' }), null)
      assert.equal(buildBuiltinFallbackPlan({ action: 'app.open', app_path: '-a' }), null)
      assert.equal(buildBuiltinFallbackPlan({ action: 'app.open', bundle_id: '--args' }), null)
      assert.equal(buildBuiltinFallbackPlan({ action: 'settings.read', domain: '-globalDomain', key: 'k' }), null)
      assert.equal(buildBuiltinFallbackPlan({ action: 'settings.write', domain: 'd', key: '-flag', value: '1' }), null)
      assert.equal(buildBuiltinFallbackPlan({ action: 'settings.delete', domain: '-d', key: 'k' }), null)
      assert.equal(buildBuiltinFallbackPlan({ action: 'shortcut.run', name: '--help' }), null)
      assert.equal(buildBuiltinFallbackPlan({ action: 'settings.write', domain: 'd', key: 'k', value: '1', value_type: 'int' }).bin, '/usr/bin/defaults')
      assert.deepEqual(
        buildBuiltinFallbackPlan({ action: 'settings.write', domain: 'd', key: 'k', value: '1', value_type: 'bool' }).argv,
        ['write', 'd', 'k', '-bool', 'true'],
      )
      assert.deepEqual(
        buildBuiltinFallbackPlan({ action: 'settings.write', domain: 'd', key: 'k', value: '0', value_type: 'bool' }).argv,
        ['write', 'd', 'k', '-bool', 'false'],
      )
      assert.equal(buildBuiltinFallbackPlan({ action: 'settings.write', domain: 'd', key: 'k', value: 'maybe', value_type: 'bool' }), null)
      assert.ok(buildBuiltinFallbackPlan({ action: 'app.frontmost' }).argv.join(' ').includes('tell (first application process whose frontmost is true)'))
      engine.close()
    } finally {
      rmSync(dir, { recursive: true, force: true })
    }
  })

  it('degrades cleanly via built-in macOS tools (defaults) when native driver fails and degrade=true', async () => {
    const dir = mkdtempSync(join(tmpdir(), 'ag-macos-deg-'))
    const domain = `com.antigravity.macoscontrol.test.${process.pid}`
    const key = 'fallback_probe'
    const engine = createEngineClient({
      memoryPath: join(dir, 'memory.json'),
      async rpcOnce() {
        throw Object.assign(new Error('simulated driver failure'), { code: 'DRIVER_EXITED' })
      },
    })
    try {
      const wr = await engine.execute({ action: 'settings.write', domain, key, value: '42', value_type: 'int', degrade: true })
      assert.equal(wr.ok, true)
      assert.equal(wr.degraded, true)
      assert.equal(wr.tool, 'defaults')
      assert.equal(wr.degraded_from, 'DRIVER_EXITED')

      const rd = await engine.execute({ action: 'settings.read', domain, key, degrade: true })
      assert.equal(rd.ok, true)
      assert.equal(rd.degraded, true)
      assert.equal(rd.result.value, '42')

      // Bool 1/0 normalization & missing key parity on defaults fallback
      const wrBool = await engine.execute({ action: 'settings.write', domain, key: 'bool_k', value: '1', value_type: 'bool', degrade: true })
      assert.equal(wrBool.ok, true)
      assert.equal(wrBool.degraded, true)

      const rdMissing = await engine.execute({ action: 'settings.read', domain, key: 'definitely_missing_key', degrade: true })
      assert.equal(rdMissing.ok, true)
      assert.equal(rdMissing.degraded, true)
      assert.equal(rdMissing.result.found, false)
      assert.equal(rdMissing.result.value, null)

      const delMissing = await engine.execute({ action: 'settings.delete', domain, key: 'definitely_missing_key', degrade: true })
      assert.equal(delMissing.ok, true)
      assert.equal(delMissing.result.synced, true)
    } finally {
      await engine.execute({ action: 'settings.delete', domain, key: 'bool_k', degrade: true }).catch(() => null)
      await engine.execute({ action: 'settings.delete', domain, key, degrade: true }).catch(() => null)
      engine.close()
      rmSync(dir, { recursive: true, force: true })
    }
  })
})
