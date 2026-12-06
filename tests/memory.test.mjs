import assert from 'node:assert/strict'
import { mkdtempSync, readFileSync, rmSync, statSync, writeFileSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import { describe, it } from 'node:test'
import {
  createMemoryStore,
  locatorKey,
  MEMORY_APPS_LIMIT,
  MEMORY_RECENT_LIMIT,
  sanitizeLocator,
  sanitizeUrl,
} from '../server/memory-store.mjs'

function withTempDir(fn) {
  const dir = mkdtempSync(join(tmpdir(), 'ag-macos-mem-'))
  try {
    return fn(dir)
  } finally {
    rmSync(dir, { recursive: true, force: true })
  }
}

describe('unified memory-store', () => {
  it('sanitizes URLs by removing query strings and fragments', () => {
    assert.equal(sanitizeUrl('https://example.com/auth/cb?token=secret#frag'), 'https://example.com/auth/cb')
    assert.equal(sanitizeUrl('https://Example.COM:8443/path/to/page?a=1'), 'https://example.com:8443/path/to/page')
    assert.equal(sanitizeUrl('not-a-url?x=1#y'), 'not-a-url')
  })

  it('records app aliases, looks up case-insensitively, applies hint, and writes a single 0600 file', () => {
    withTempDir((dir) => {
      const filePath = join(dir, 'memory.json')
      const store = createMemoryStore({ filePath })

      assert.equal(store.rememberApp('TextEdit', {
        app: '文本编辑',
        bundle_id: 'com.apple.TextEdit',
        path: '/System/Applications/TextEdit.app',
      }), true)

      const mode = statSync(filePath).mode & 0o777
      assert.equal(mode, 0o600)

      assert.equal(store.lookupApp('textedit')?.bundle_id, 'com.apple.TextEdit')
      assert.equal(store.lookupApp('文本编辑')?.bundle_id, 'com.apple.TextEdit')
      assert.equal(store.lookupApp('com.apple.textedit')?.path, '/System/Applications/TextEdit.app')

      // applyMemoryHint replaces bare app name with bundle_id
      const req = { cmd: 'app.open', args: { name: 'TextEdit' } }
      assert.equal(store.applyMemoryHint('app.open', { app: 'TextEdit' }, req), true)
      assert.equal(req.args.bundle_id, 'com.apple.TextEdit')
      assert.equal(req.args.name, undefined)

      // Does not override explicit bundle_id / pid / app_path
      const explicitReq = { cmd: 'app.open', args: { bundle_id: 'com.custom.App', name: 'TextEdit' } }
      assert.equal(
        store.applyMemoryHint('app.open', { app: 'TextEdit', bundle_id: 'com.custom.App' }, explicitReq),
        false,
      )

      // memory.list deduplicates alias keys into 1 app
      const listed = store.executeAction('memory.list', { limit: 10 })
      assert.equal(listed.ok, true)
      assert.equal(listed.result.apps.length, 1)
      assert.equal(listed.result.stats.apps, 1)
      assert.equal(listed.result.recent.length, 1)
    })
  })

  it('forgets apps, URLs, and matching recent rows cleanly, and supports memory.clear', () => {
    withTempDir((dir) => {
      const filePath = join(dir, 'memory.json')
      const store = createMemoryStore({ filePath })

      store.rememberApp('Safari', { app: 'Safari', bundle_id: 'com.apple.Safari', path: '/Applications/Safari.app' })
      store.rememberUrl('https://github.com/org/repo?token=xyz#top', { default_app: '/Applications/Safari.app' })

      const listed = store.executeAction('memory.list', {})
      assert.equal(listed.result.urls[0].url, 'https://github.com/org/repo')

      const forgotApp = store.executeAction('memory.forget', { target: 'com.apple.Safari' })
      assert.ok(forgotApp.result.removed >= 2)
      assert.equal(forgotApp.result.recent_removed, 1)
      assert.equal(store.lookupApp('Safari'), undefined)

      const forgotUrl = store.executeAction('memory.forget', { target: 'github.com' })
      assert.equal(forgotUrl.result.removed, 1)
      assert.equal(forgotUrl.result.recent_removed, 1)

      assert.throws(() => store.executeAction('memory.forget', { target: '   ' }), /target is required/)

      store.rememberApp('Finder', { app: 'Finder', bundle_id: 'com.apple.finder', path: '/System/Library/CoreServices/Finder.app' })
      const cleared = store.executeAction('memory.clear', {})
      assert.equal(cleared.result.cleared, true)
      assert.equal(store.listApps().length, 0)
    })
  })

  it('enforces unique-app and recent caps while preserving all alias keys of kept apps', () => {
    withTempDir((dir) => {
      const filePath = join(dir, 'memory.json')
      const store = createMemoryStore({ filePath })

      for (let i = 0; i < MEMORY_APPS_LIMIT + 5; i += 1) {
        store.rememberApp(`Alias${i}`, {
          app: `Localized${i}`,
          bundle_id: `com.test.app${i}`,
          path: `/Applications/App${i}.app`,
        })
      }

      assert.equal(store.listApps().length, MEMORY_APPS_LIMIT)
      assert.equal(store.load().recent.length, MEMORY_RECENT_LIMIT)
      const last = MEMORY_APPS_LIMIT + 4
      assert.equal(store.lookupApp(`Alias${last}`)?.bundle_id, `com.test.app${last}`)
      assert.equal(store.lookupApp(`Localized${last}`)?.bundle_id, `com.test.app${last}`)
      assert.equal(store.lookupApp(`com.test.app${last}`)?.bundle_id, `com.test.app${last}`)
    })
  })

  it('reloads automatically when another instance modifies memory.json', () => {
    withTempDir((dir) => {
      const filePath = join(dir, 'memory.json')
      const store = createMemoryStore({ filePath })
      assert.equal(store.listApps().length, 0)

      writeFileSync(filePath, JSON.stringify({
        version: 1,
        apps: {
          notes: { name: 'Notes', bundle_id: 'com.apple.Notes', path: '/System/Applications/Notes.app', hits: 1, opened_at: '2026-12-06T00:00:00.000Z' },
        },
        urls: {
          'example.com': { url: 'https://example.com/a?secret=1', default_app: '', hits: 1, opened_at: '2026-12-06T00:00:00.000Z' },
        },
        profiles: {},
        elements: {},
        workflows: [],
        recent: [{ action: 'url', target: 'https://example.com/a?secret=1', at: '2026-12-06T00:00:00.000Z' }],
        recent_actions: [],
      }), 'utf8')

      assert.equal(store.lookupApp('notes')?.bundle_id, 'com.apple.Notes')
      assert.equal(store.listUrls()[0].url, 'https://example.com/a')
      assert.equal(store.load().recent[0].target, 'https://example.com/a')
    })
  })

  it('handles corrupted JSON files gracefully (including array payloads)', () => {
    withTempDir((dir) => {
      const filePath = join(dir, 'memory.json')
      writeFileSync(filePath, '{corrupted json', 'utf8')
      const store = createMemoryStore({ filePath })
      assert.equal(store.listApps().length, 0)
      assert.equal(store.executeAction('memory.list', { limit: 999 }).result.stats.apps, 0)

      writeFileSync(filePath, JSON.stringify({ apps: [], urls: [], profiles: [], elements: [], workflows: 'bad', recent: 'bad', recent_actions: 'bad' }), 'utf8')
      store.resetCache()
      assert.equal(store.listApps().length, 0)
      assert.equal(store.listUrls().length, 0)
      assert.deepEqual(store.load().recent, [])
      assert.deepEqual(store.load().workflows, [])
      assert.equal(store.rememberApp('Test', { app: 'Test', bundle_id: 'com.test.App', path: '/Applications/Test.app' }), true)
      assert.equal(store.listApps().length, 1)
    })
  })

  it('honors ANTIGRAVITY_MACOS_HOME when ANTIGRAVITY_MACOS_MEMORY is unset', () => {
    withTempDir((dir) => {
      const prevHome = process.env.ANTIGRAVITY_MACOS_HOME
      const prevMem = process.env.ANTIGRAVITY_MACOS_MEMORY
      try {
        process.env.ANTIGRAVITY_MACOS_HOME = dir
        delete process.env.ANTIGRAVITY_MACOS_MEMORY
        const store = createMemoryStore()
        assert.equal(store.path(), join(dir, 'memory.json'))
      } finally {
        if (prevHome === undefined) delete process.env.ANTIGRAVITY_MACOS_HOME
        else process.env.ANTIGRAVITY_MACOS_HOME = prevHome
        if (prevMem === undefined) delete process.env.ANTIGRAVITY_MACOS_MEMORY
        else process.env.ANTIGRAVITY_MACOS_MEMORY = prevMem
      }
    })
  })

  it('stores apps, URLs, profiles, sanitized element locators, and auto/manual workflows in one unified 0600 memory.json', () => {
    withTempDir((dir) => {
      const filePath = join(dir, 'memory.json')
      const store = createMemoryStore({ filePath })

      assert.equal(store.rememberObservedApp('Antigravity', {
        app: 'Antigravity',
        bundle_id: 'com.google.antigravity',
        path: '/Applications/Antigravity.app',
      }), true)
      assert.equal(store.rememberObservedApp('Antigravity', {
        app: 'Antigravity',
        bundle_id: 'com.google.antigravity',
        path: '/Applications/Antigravity.app',
      }), true)
      // Remote XPC service must never pollute memory.json
      assert.equal(store.rememberObservedApp('OpenPanel', {
        app: 'Open and Save Panel Service (Antigravity)',
        bundle_id: 'com.apple.appkit.xpc.openAndSavePanelService',
      }), false)

      const rawMem = JSON.parse(readFileSync(filePath, 'utf8'))
      assert.deepEqual(
        Object.keys(rawMem).sort(),
        ['apps', 'elements', 'profiles', 'recent', 'recent_actions', 'urls', 'version', 'workflows'],
      )
      assert.equal(rawMem.version, 1)
      assert.equal(rawMem.recent.length, 1)
      assert.equal(store.lookupApp('antigravity')?.hits, 2)

      assert.equal(store.recordAppProfile(
        { name: 'Antigravity', bundle_id: 'com.google.antigravity' },
        { enhancedAxUsed: true, maxObservedDepth: 29, visitedNodes: 420, hasRemoteXpcPanels: true },
      ), true)

      const prof = store.lookupAppProfile('Antigravity')
      assert.equal(prof?.bundle_id, 'com.google.antigravity')
      assert.equal(prof?.needs_enhanced_ax, true)
      assert.equal(prof?.max_observed_depth, 29)
      assert.equal(prof?.recommended_max_depth, 33)
      assert.equal(prof?.has_remote_xpc_panels, true)

      // Strip sensitive fields from locators (never persist value/text)
      const cleanLoc = sanitizeLocator({ role: 'AXTextField', identifier: 'PathTextField', value: '/secret/token', text: 'nope' })
      assert.equal('value' in cleanLoc, false)
      assert.equal('text' in cleanLoc, false)
      assert.equal(locatorKey(cleanLoc), 'axtextfield|id:pathtextfield')

      // Step 1: isolated click stays in elements + recent_actions, not yet a multi-step workflow
      store.recordElementInteraction({
        app: 'Antigravity',
        bundle_id: 'com.google.antigravity',
        window_title: 'Workspace',
        locator: { role: 'AXButton', title: 'New Project', depth: 26 },
        action: 'press',
        method: 'ax.performAction.AXPress',
        needsFallbackClick: false,
      })
      assert.equal(store.load().workflows.length, 0)

      // Step 2: second action within episode window auto-creates a 2-step workflow
      store.recordElementInteraction({
        app: 'Antigravity',
        bundle_id: 'com.google.antigravity',
        window_title: 'Workspace',
        locator: { role: 'AXGroup', label: 'CustomCard', depth: 27 },
        action: 'press',
        method: 'fallback.bg.click',
        needsFallbackClick: true,
      })
      // Step 3: key.press combo appends to the active episode
      store.recordControlAction({
        app: 'Antigravity',
        bundle_id: 'com.google.antigravity',
        action: 'key.press',
        method: 'skylight.bg.key',
        combo: 'cmd+shift+g',
        remoteXpcUsed: true,
      })

      assert.equal(statSync(filePath).mode & 0o777, 0o600)

      const hint = store.lookupElementHint('Antigravity', { role: 'AXGroup', label: 'CustomCard' })
      assert.equal(hint?.needs_fallback_click, true)
      assert.equal(hint?.hits, 1)

      // Non-fallback action preserves needs_fallback_click=true
      store.recordElementInteraction({
        app: 'Antigravity',
        bundle_id: 'com.google.antigravity',
        locator: { role: 'AXGroup', label: 'CustomCard', depth: 27 },
        action: 'hover',
        method: 'bg.move',
      })
      assert.equal(store.lookupElementHint('com.google.antigravity', { role: 'AXGroup', label: 'CustomCard' })?.needs_fallback_click, true)

      const data = store.load()
      assert.equal(data.workflows.length, 1)
      assert.equal(data.workflows[0].steps.length, 4)
      assert.equal(data.workflows[0].steps[2].combo, 'cmd+shift+g')

      // Manual named workflow
      const savedWf = store.saveWorkflow({
        name: 'create-workspace',
        description: 'Open workspace wizard',
        app: 'Antigravity',
        bundle_id: 'com.google.antigravity',
        steps: [
          { tool: 'macos_element', action: 'press', locator: { role: 'AXButton', title: 'New Project' } },
          { tool: 'macos_control', action: 'key.press', combo: 'cmd+shift+g' },
        ],
      })
      assert.equal(savedWf.auto, false)

      // memory.list surfaces unified sections & supports filtering by app
      const listed = store.executeAction('memory.list', { app: 'Antigravity', limit: 10 })
      assert.equal(listed.result.apps.length, 1)
      assert.equal(listed.result.profiles.length, 1)
      assert.equal(listed.result.elements.length, 2)
      assert.equal(listed.result.workflows.length, 2)
      assert.equal(listed.result.stats.profiles, 1)
      assert.equal(listed.result.stats.elements, 2)
      assert.equal(listed.result.stats.workflows, 2)

      // memory.forget by workflow name removes just that workflow
      const forgotWf = store.executeAction('memory.forget', { target: 'create-workspace' })
      assert.equal(forgotWf.result.ui_removed, 1)
      assert.equal(store.load().workflows.length, 1)

      // memory.forget by app alias cleans up all sections in the unified file
      const forgotAg = store.executeAction('memory.forget', { target: 'Antigravity' })
      assert.ok(forgotAg.result.removed >= 1)
      assert.ok(forgotAg.result.ui_removed >= 3)
      assert.equal(store.lookupApp('Antigravity'), undefined)
      assert.equal(store.lookupAppProfile('Antigravity'), undefined)
      assert.equal(store.load().workflows.length, 0)
    })
  })

  it('deduplicates repeated 3+ step auto-workflows, separates cross-app episodes, and extends memory hints to targeted control actions', () => {
    withTempDir((dir) => {
      const filePath = join(dir, 'memory.json')
      const store = createMemoryStore({ filePath })

      const press = (app, bundleId, title) => store.recordElementInteraction({
        app,
        bundle_id: bundleId,
        locator: { role: 'AXButton', title },
        action: 'press',
        method: 'ax.performAction.AXPress',
      })

      press('AppA', 'com.test.appa', 'StepA')
      press('AppA', 'com.test.appa', 'StepB')
      press('AppA', 'com.test.appa', 'StepC')
      assert.equal(store.load().workflows.length, 1)
      assert.equal(store.load().workflows[0].hits, 1)
      assert.equal(store.load().workflows[0].steps.length, 3)

      // Simulate >120s gap before repeating exact same 3-step workflow
      const aged = store.load()
      const pastIso = new Date(Date.now() - 300_000).toISOString()
      aged.workflows[0].updated_at = pastIso
      for (const a of aged.recent_actions) a.at = pastIso
      store.save(aged)

      press('AppA', 'com.test.appa', 'StepA')
      press('AppA', 'com.test.appa', 'StepB')
      press('AppA', 'com.test.appa', 'StepC')
      const wfs = store.load().workflows
      assert.equal(wfs.length, 1, `expected deduplicated 3-step workflow, got ${JSON.stringify(wfs)}`)
      assert.equal(wfs[0].hits, 2)
      assert.equal(wfs[0].steps.length, 3)

      // Switching to AppB cleanly breaks AppA's active episode
      press('AppB', 'com.test.appb', 'OtherBtn')
      press('AppA', 'com.test.appa', 'IsolatedStepD')
      const wfsAfterSwitch = store.load().workflows
      assert.equal(wfsAfterSwitch.length, 1)
      assert.equal(wfsAfterSwitch[0].steps.length, 3)

      // applyMemoryHint resolves localized app aliases for menu.click, window.action, window.list.ax, and ax.info
      store.rememberObservedApp('Finder', {
        app: '访达',
        bundle_id: 'com.apple.finder',
        path: '/System/Library/CoreServices/Finder.app',
      })
      for (const action of ['menu.click', 'window.action', 'window.move', 'window.resize', 'window.list.ax', 'ax.info']) {
        const req = { cmd: action, args: { name: 'Finder' } }
        assert.equal(store.applyMemoryHint(action, { app: 'Finder' }, req), true, `expected hint for ${action}`)
        assert.equal(req.args.bundle_id, 'com.apple.finder')
        assert.equal(req.args.name, undefined)
      }

      // memory.forget resolves aliases from profiles to scrub matching recent entries too
      store.recordAppProfile({ app: 'OnlyInProfile', bundle_id: 'com.test.onlyprofile' }, { maxObservedDepth: 10 })
      const mem = store.load()
      mem.recent.unshift({ action: 'app', target: 'OnlyInProfile', bundle_id: 'com.test.onlyprofile', at: new Date().toISOString() })
      store.save(mem)
      const forgot = store.executeAction('memory.forget', { target: 'OnlyInProfile' })
      assert.equal(forgot.result.recent_removed, 1)
      assert.equal(forgot.result.ui_removed, 1)

      // Batched memory recording commits multiple ops in one atomic save
      store.recordBatchMemory(
        {
          ops: [
            { action: 'app.open', app: 'BatchApp' },
            { action: 'browser.open', url: 'https://docs.example.com/guide?token=drop#sec' },
            { action: 'window.action', app: 'BatchApp', window_action: 'left-half' },
          ],
        },
        {
          results: [
            { ok: true, result: { app: 'BatchApp', bundle_id: 'com.test.batchapp', path: '/Applications/BatchApp.app' } },
            { ok: true, result: { default_app: '/Applications/Safari.app' } },
            { ok: true, method: 'ax.window', result: { app: 'BatchApp', bundle_id: 'com.test.batchapp', path: '/Applications/BatchApp.app' } },
          ],
        },
      )
      assert.equal(store.lookupApp('BatchApp')?.bundle_id, 'com.test.batchapp')
      assert.equal(store.listUrls().find((u) => u.url === 'https://docs.example.com/guide')?.default_app, '/Applications/Safari.app')
      assert.equal(store.load().recent_actions[0]?.action, 'window.action')
    })
  })
})
