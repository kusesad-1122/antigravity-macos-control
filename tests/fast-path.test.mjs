import assert from 'node:assert/strict'
import { mkdtempSync, rmSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import { describe, it } from 'node:test'
import { createEngineClient } from '../server/engine-client.mjs'
import {
  computeAxDiff,
  isDangerousSessionChord,
  normalizeSettleMs,
  parseQuickCommand,
  validateReturnState,
} from '../server/fast-path.mjs'
import { createMcpServer } from '../server/mcp-server.mjs'

describe('fast-path quick grammar, AX diff, return_state, composite batch, and indicator', () => {
  it('parses bilingual quick commands, repeats recent scroll, and blocks dangerous chords', () => {
    assert.deepEqual(parseQuickCommand('scroll down'), {
      kind: 'scroll_down', op: { action: 'mouse.scroll', dy: -5, dx: 0 }, scroll: { dy: -5, dx: 0 },
    })
    assert.deepEqual(parseQuickCommand('向上滚动 8'), {
      kind: 'scroll_up', op: { action: 'mouse.scroll', dy: 8, dx: 0 }, scroll: { dy: 8, dx: 0 },
    })
    assert.deepEqual(parseQuickCommand('scroll down a little'), {
      kind: 'scroll_down', op: { action: 'mouse.scroll', dy: -2, dx: 0 }, scroll: { dy: -2, dx: 0 },
    })
    assert.deepEqual(parseQuickCommand('again', { lastScroll: { at: 1000, dy: -6, dx: 0 }, now: 5000 }), {
      kind: 'scroll_repeat', op: { action: 'mouse.scroll', dy: -6, dx: 0 }, scroll: { dy: -6, dx: 0 },
    })
    assert.deepEqual(parseQuickCommand('再滑一点', { lastScroll: { at: 1000, dy: -6, dx: 0 }, now: 5000 }), {
      kind: 'scroll_repeat_small', op: { action: 'mouse.scroll', dy: -3, dx: 0 }, scroll: { dy: -3, dx: 0 },
    })
    assert.throws(() => parseQuickCommand('again', { lastScroll: { at: 1000, dy: -6, dx: 0 }, now: 20000 }), /no recent scroll/)

    assert.equal(parseQuickCommand('切换标签').op.combo, 'control+tab')
    assert.equal(parseQuickCommand('previous tab').op.combo, 'control+shift+tab')
    assert.equal(parseQuickCommand('find').op.combo, 'cmd+f')
    assert.equal(parseQuickCommand('放大').op.combo, 'cmd+=')
    assert.deepEqual(parseQuickCommand('open Safari').op, { action: 'app.open', app: 'Safari' })
    assert.deepEqual(parseQuickCommand('open example.com').op, { action: 'browser.open', url: 'https://example.com' })
    assert.deepEqual(parseQuickCommand('type "hello world"').op, { action: 'text.type', text: 'hello world' })
    assert.equal(parseQuickCommand('right click').op.button, 'right')
    assert.equal(parseQuickCommand('双击').op.count, 2)

    assert.equal(isDangerousSessionChord('ctrl+cmd+q'), true)
    assert.equal(isDangerousSessionChord('cmd+option+esc'), true)
    assert.equal(isDangerousSessionChord('cmd+shift+s'), false)
    assert.throws(() => parseQuickCommand('press ctrl+cmd+q'), /BLOCKED_CHORD/)
    assert.throws(() => parseQuickCommand('write me a poem about cats'), /UNRECOGNIZED_QUICK/)
  })

  it('validates return_state and settle_ms cleanly', () => {
    assert.equal(validateReturnState(undefined), 'none')
    assert.equal(validateReturnState('diff'), 'diff')
    assert.throws(() => validateReturnState('invalid'), /return_state must be one of/)
    assert.equal(normalizeSettleMs(undefined, 'none'), 0)
    assert.equal(normalizeSettleMs(undefined, 'diff'), 35)
    assert.equal(normalizeSettleMs(0, 'diff'), 0)
    assert.equal(normalizeSettleMs(9999, 'compact'), 500)
  })

  it('computes multiset-safe AX diffs keeping live tokens only on added/changed items', () => {
    const before = {
      window: { window_id: 10, title: 'Main' },
      focused: { role: 'AXTextField', title: 'Search', value: '' },
      elements: [
        { role: 'AXTextField', title: 'Search', value: '', center: { x: 100, y: 50 } },
        { role: 'AXButton', title: 'OK', enabled: true, center: { x: 200, y: 100 } },
        { role: 'AXButton', title: 'Old', enabled: true, center: { x: 300, y: 100 } },
      ],
    }
    const after = {
      snapshot_id: 's9',
      window: { window_id: 10, title: 'Main' },
      focused: { token: 's9:e1', role: 'AXTextField', title: 'Search', value: 'hi' },
      elements: [
        { token: 's9:e1', role: 'AXTextField', title: 'Search', value: 'hi', center: { x: 101, y: 50 } },
        { token: 's9:e2', role: 'AXButton', title: 'OK', enabled: true, center: { x: 200, y: 100 } },
        { token: 's9:e3', role: 'AXButton', title: 'Save', enabled: true, center: { x: 400, y: 100 } },
      ],
    }
    const diff = computeAxDiff(before, after)
    assert.equal(diff.mode, 'diff')
    assert.equal(diff.snapshot_id, 's9')
    assert.equal(diff.window_changed, false)
    assert.equal(diff.focused_changed, true)
    assert.equal(diff.unchanged_count, 1) // 1px center jitter ignored
    assert.equal(diff.added_count, 1)
    assert.equal(diff.added[0].token, 's9:e3')
    assert.equal(diff.changed_count, 1)
    assert.equal(diff.changed[0].token, 's9:e1')
    assert.deepEqual(diff.changed[0].changes, { value: ['', 'hi'] })
    assert.equal(diff.removed_count, 1)
    assert.equal(diff.removed[0].title, 'Old')
    assert.equal(diff.removed[0].token, undefined)
  })

  it('chains quick, wait, element($last), indicator, and no_commit return_state diff through MCP tools', async () => {
    const calls = []
    let snapCount = 0
    const mockEngine = createEngineClient({
      async rpcOnce(req) {
        calls.push({ via: 'engine', cmd: req.cmd, args: req.args })
        return { ok: true, method: 'mock', latency_us: 200, result: req.args }
      },
    })
    const mockDriver = {
      async request(cmd, args) {
        calls.push({ via: 'driver', cmd, args })
        if (cmd === 'overlay.pulse') return { ok: true, method: 'overlay.pulse', latency_us: 100, result: { shown: true } }
        if (cmd === 'bg.scroll') return { ok: true, method: 'skylight.bg.scroll', latency_us: 300, result: { pid: 42, window_id: 77, dy: args.dy } }
        if (cmd === 'bg.key') return { ok: true, method: 'skylight.bg.key', latency_us: 200, result: { pid: 42, window_id: 77, combo: args.combo } }
        if (cmd === 'ax.find') {
          return {
            ok: true, method: 'ax.find', latency_us: 500,
            result: { snapshot_id: 's5', app: { name: 'Notes', bundle_id: 'com.apple.Notes', pid: 42 }, window: { window_id: 77, title: 'Notes' }, elements: [{ token: 's5:e1', role: 'AXTextField', title: 'Find' }] },
          }
        }
        if (cmd === 'ax.act') {
          return {
            ok: true, method: 'ax.setValue', latency_us: 400,
            result: { element_token: args.element_token, pid: 42, window_id: 77, applied: true, chars: (args.text || '').length, center: { x: 120, y: 80 } },
          }
        }
        if (cmd === 'ax.focused') {
          return { ok: true, method: 'ax.focused', latency_us: 300, result: { window: { window_id: 77, title: 'Notes' }, focused: { role: 'AXTextField', title: 'Find', value: 'hello' } } }
        }
        if (cmd === 'ax.snapshot') {
          snapCount += 1
          if (args.no_commit) {
            return { ok: true, method: 'ax.snapshot', latency_us: 400, result: { window: { window_id: 77, title: 'Notes' }, elements: [{ role: 'AXTextField', title: 'Find', value: '' }] } }
          }
          return {
            ok: true, method: 'ax.snapshot', latency_us: 500,
            result: {
              snapshot_id: `s${10 + snapCount}`, window: { window_id: 77, title: 'Notes' },
              focused: { token: `s${10 + snapCount}:e1`, role: 'AXTextField', title: 'Find', value: 'hello' },
              elements: [
                { token: `s${10 + snapCount}:e1`, role: 'AXTextField', title: 'Find', value: 'hello' },
                { token: `s${10 + snapCount}:e2`, role: 'AXButton', title: 'Done' },
              ],
            },
          }
        }
        return { ok: true, method: 'mock', latency_us: 100, result: {} }
      },
      async health() { return { available: true } },
      close() {},
    }

    const server = createMcpServer({ engine: mockEngine, driver: mockDriver })
    try {
      // 1. quick scroll + repeat via session memory + return_state=focused
      const q1 = await server.handleMessage({
        jsonrpc: '2.0', id: 1, method: 'tools/call',
        params: { name: 'macos_control', arguments: { action: 'quick', command: 'scroll down 4', pid: 42, window_id: 77, return_state: 'focused', settle_ms: 0 } },
      })
      assert.equal(q1.result.isError, undefined)
      assert.match(q1.result.content[0].text, /"matched":"scroll_down"/)
      assert.match(q1.result.content[0].text, /"post_state":\{"mode":"focused"/)

      const q2 = await server.handleMessage({
        jsonrpc: '2.0', id: 2, method: 'tools/call',
        params: { name: 'macos_control', arguments: { action: 'quick', command: 'a little more', pid: 42, window_id: 77 } },
      })
      assert.equal(q2.result.isError, undefined)
      const repeatScroll = calls.filter((c) => c.cmd === 'bg.scroll')[1]
      assert.equal(repeatScroll.args.dy, -2)

      // 2. composite batch: key.press -> wait.element_appears -> element.set_value($last) -> return_state=diff
      calls.length = 0
      const batchResp = await server.handleMessage({
        jsonrpc: '2.0', id: 3, method: 'tools/call',
        params: {
          name: 'macos_control',
          arguments: {
            action: 'batch', pid: 42, window_id: 77, return_state: 'diff', settle_ms: 0,
            ops: [
              { action: 'key.press', combo: 'cmd+f' },
              { action: 'wait', condition: 'element_appears', role: 'AXTextField', timeout_ms: 500 },
              { action: 'element', element_token: '$last', element_action: 'set_value', text: 'hello' },
            ],
          },
        },
      })
      assert.equal(batchResp.result.isError, undefined)
      const batchText = batchResp.result.content[0].text
      assert.match(batchText, /"post_state":\{"mode":"diff"/)
      assert.match(batchText, /"added_count":1/)
      assert.match(batchText, /"changed_count":1/)
      const baseline = calls.find((c) => c.cmd === 'ax.snapshot' && c.args.no_commit === true)
      assert.ok(baseline, 'diff baseline must use no_commit: true')
      const actCall = calls.find((c) => c.cmd === 'ax.act')
      assert.equal(actCall.args.element_token, 's5:e1')

      // 3. macos_element return_state=diff + indicator=true uses same_window_as_token + no_commit + overlay.pulse
      calls.length = 0
      const elemResp = await server.handleMessage({
        jsonrpc: '2.0', id: 4, method: 'tools/call',
        params: {
          name: 'macos_element',
          arguments: { element_token: 's5:e1', action: 'set_value', text: 'hello', return_state: 'diff', settle_ms: 0, indicator: true, indicator_label: 'Type' },
        },
      })
      assert.equal(elemResp.result.isError, undefined)
      const elBase = calls.find((c) => c.cmd === 'ax.snapshot' && c.args.no_commit === true)
      assert.equal(elBase.args.same_window_as_token, 's5:e1')
      const pulse = calls.find((c) => c.cmd === 'overlay.pulse')
      assert.ok(pulse, 'indicator=true should emit overlay.pulse')
      assert.equal(pulse.args.label, 'Type')
    } finally {
      server.close()
    }
  })

  it('supports direct locator addressing, workflow.save/list/replay with transient retry, hits tracking, and chord guards', async () => {
    const dir = mkdtempSync(join(tmpdir(), 'ag-macos-wf-'))
    const calls = []
    let sendAttempts = 0
    const mockEngine = createEngineClient({
      memoryPath: join(dir, 'memory.json'),
      async rpcOnce(req) {
        calls.push({ via: 'engine', cmd: req.cmd, args: req.args })
        return { ok: true, method: 'mock', latency_us: 150, result: req.args }
      },
    })
    const mockDriver = {
      async request(cmd, args) {
        calls.push({ via: 'driver', cmd, args })
        if (cmd === 'ax.act_locator') {
          if (args.locator?.title === '发送' && sendAttempts === 0) {
            sendAttempts += 1
            const err = new Error('ELEMENT_NOT_FOUND: animating')
            err.code = 'ELEMENT_NOT_FOUND'
            throw err
          }
          if (args.locator?.title === '发送') sendAttempts += 1
          return {
            ok: true,
            method: `locator+ax.${args.action}`,
            latency_us: 600,
            result: {
              app: 'ChatGPT', bundle_id: 'com.openai.codex', pid: 55, window_id: 99,
              applied: true, matched_by: 'locator', matched_score: 78, visited_nodes: 1,
              locator: args.locator, center: { x: 400, y: 500 },
            },
          }
        }
        if (cmd === 'bg.key') {
          return { ok: true, method: 'skylight.bg.key', latency_us: 200, result: { pid: 55, window_id: 99, combo: args.combo } }
        }
        if (cmd === 'ax.focused') {
          return { ok: true, method: 'ax.focused', latency_us: 200, result: { window: { window_id: 99, title: 'ChatGPT' } } }
        }
        return { ok: true, method: 'mock', latency_us: 100, result: {} }
      },
      async health() { return { available: true } },
      close() {},
    }

    const server = createMcpServer({ engine: mockEngine, driver: mockDriver })
    try {
      // Seed profile so locator inherits enable_enhanced_ax + recommended_max_depth
      mockEngine.memory.recordAppProfile({ app: 'ChatGPT', bundle_id: 'com.openai.codex' }, { enhancedAxUsed: true, maxObservedDepth: 34, visitedNodes: 200 })

      // 1. Direct locator addressing (no element_token needed)
      const locResp = await server.handleMessage({
        jsonrpc: '2.0', id: 10, method: 'tools/call',
        params: { name: 'macos_element', arguments: { app: 'ChatGPT', locator: { role: 'AXTextArea', title: '和 Codex 一起工作' }, action: 'set_value', text: 'hi' } },
      })
      assert.equal(locResp.result.isError, undefined)
      const locCall = calls.find((c) => c.cmd === 'ax.act_locator')
      assert.equal(locCall.args.enable_enhanced_ax, true)
      assert.equal(locCall.args.max_depth, 38)
      assert.match(locResp.result.content[0].text, /method=locator\+ax\.set_value/)

      // 2. workflow.save + workflow.list
      const saveResp = await server.handleMessage({
        jsonrpc: '2.0', id: 11, method: 'tools/call',
        params: {
          name: 'macos_control',
          arguments: {
            action: 'workflow.save', name: 'codex-send', app: 'ChatGPT', bundle_id: 'com.openai.codex',
            steps: [
              { tool: 'macos_element', action: 'set_value', locator: { role: 'AXTextArea', title: '和 Codex 一起工作' } },
              { tool: 'macos_element', action: 'press', locator: { role: 'AXButton', title: '发送' } },
            ],
          },
        },
      })
      assert.equal(saveResp.result.isError, undefined)

      const listResp = await server.handleMessage({
        jsonrpc: '2.0', id: 12, method: 'tools/call',
        params: { name: 'macos_control', arguments: { action: 'workflow.list', app: 'ChatGPT' } },
      })
      assert.equal(listResp.result.isError, undefined)
      assert.match(listResp.result.content[0].text, /"name":"codex-send"/)

      // 3. workflow.replay with positional inputs, transient ELEMENT_NOT_FOUND retry, and return_state=focused
      calls.length = 0
      const wfCountBefore = mockEngine.memory.load().workflows.length
      const replayResp = await server.handleMessage({
        jsonrpc: '2.0', id: 13, method: 'tools/call',
        params: { name: 'macos_control', arguments: { action: 'workflow.replay', workflow: 'codex-send', inputs: ['二'], step_delay_ms: 0, return_state: 'focused', settle_ms: 0 } },
      })
      assert.equal(replayResp.result.isError, undefined, replayResp.result.content[0].text)
      assert.equal(sendAttempts, 2, 'should retry once on transient ELEMENT_NOT_FOUND')
      assert.equal(mockEngine.memory.load().workflows.length, wfCountBefore, 'replay must not pollute workflow list with duplicate episodes')
      assert.equal(mockEngine.memory.lookupWorkflow('codex-send')?.hits, 2)
      assert.match(replayResp.result.content[0].text, /"steps_executed":2/)
      assert.match(replayResp.result.content[0].text, /"post_state":\{"mode":"focused"/)

      // 4. Restricted session chord blocked during replay
      await server.handleMessage({
        jsonrpc: '2.0', id: 14, method: 'tools/call',
        params: { name: 'macos_control', arguments: { action: 'workflow.save', name: 'bad-wf', app: 'ChatGPT', steps: [{ tool: 'macos_control', action: 'key.press', combo: 'ctrl+cmd+q' }] } },
      })
      const badReplay = await server.handleMessage({
        jsonrpc: '2.0', id: 15, method: 'tools/call',
        params: { name: 'macos_control', arguments: { action: 'workflow.replay', workflow: 'bad-wf' } },
      })
      assert.equal(badReplay.result.isError, true)
      assert.match(badReplay.result.content[0].text, /BLOCKED_CHORD/)

      // 5. Batch accepts element op addressed by locator (no token needed)
      calls.length = 0
      const batchLoc = await server.handleMessage({
        jsonrpc: '2.0', id: 16, method: 'tools/call',
        params: {
          name: 'macos_control',
          arguments: {
            action: 'batch', bundle_id: 'com.openai.codex',
            ops: [{ action: 'element.press', locator: { role: 'AXButton', title: '发送' } }],
          },
        },
      })
      assert.equal(batchLoc.result.isError, undefined)
      assert.ok(calls.some((c) => c.cmd === 'ax.act_locator'))
    } finally {
      server.close()
      rmSync(dir, { recursive: true, force: true })
    }
  })
})
