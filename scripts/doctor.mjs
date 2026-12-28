#!/usr/bin/env node
/**
 * Health check, MCP stdio smoke test, and tool-loading mode switcher for `antigravity-macos-control`.
 */

import { spawn } from 'node:child_process'
import { existsSync, readFileSync, writeFileSync } from 'node:fs'
import { dirname, join, resolve } from 'node:path'
import { fileURLToPath } from 'node:url'
import { createDriverClient } from '../server/driver-client.mjs'
import { createMemoryStore } from '../server/memory-store.mjs'

const PLUGIN_ROOT = resolve(dirname(fileURLToPath(import.meta.url)), '..')
const INVOKED_ROOT = process.argv[1] ? resolve(dirname(resolve(process.argv[1])), '..') : PLUGIN_ROOT
const ALL_TOOLS = ['macos_control', 'macos_inspect', 'macos_element', 'macos_wait']
const CORE_EAGER_TOOLS = ['macos_control', 'macos_inspect', 'macos_element']

function smokeTestMcp(scriptPath) {
  return new Promise((resolveP, rejectP) => {
    const child = spawn(process.execPath, [scriptPath], { stdio: ['pipe', 'pipe', 'pipe'] })
    let stdout = '', stderr = ''
    const timer = setTimeout(() => { child.kill('SIGKILL'); rejectP(new Error('MCP smoke test timed out')) }, 6000)
    timer.unref?.()
    child.stdout.on('data', (d) => { stdout += d.toString('utf8') })
    child.stderr.on('data', (d) => { stderr += d.toString('utf8') })
    child.on('error', (err) => { clearTimeout(timer); rejectP(err) })
    child.on('close', (code) => {
      clearTimeout(timer)
      const msgs = stdout.split(/\r?\n/).map((l) => l.trim()).filter(Boolean).map((l) => { try { return JSON.parse(l) } catch { return null } }).filter(Boolean)
      const init = msgs.find((m) => m.id === 1), tools = msgs.find((m) => m.id === 2)?.result?.tools
      if (!init?.result?.serverInfo || !Array.isArray(tools)) rejectP(new Error(`Invalid MCP response (exit=${code}): ${stderr || stdout}`))
      else resolveP({ serverInfo: init.result.serverInfo, protocolVersion: init.result.protocolVersion, tools: tools.map((t) => t.name) })
    })
    child.stdin.write(`${JSON.stringify({ jsonrpc: '2.0', id: 1, method: 'initialize', params: { protocolVersion: '2025-03-26', capabilities: {}, clientInfo: { name: 'doctor', version: '1.0' } } })}\n`)
    child.stdin.write(`${JSON.stringify({ jsonrpc: '2.0', method: 'notifications/initialized' })}\n`)
    child.stdin.write(`${JSON.stringify({ jsonrpc: '2.0', id: 2, method: 'tools/list' })}\n`)
    child.stdin.end()
  })
}

function setToolLoading(mode) {
  const m = String(mode || '').trim().toLowerCase()
  if (!['core-eager', 'eager', 'lazy'].includes(m)) throw new Error('tool-loading mode must be one of: core-eager, eager, lazy')
  const mcpPath = join(PLUGIN_ROOT, 'mcp_config.json')
  const entry = { command: 'node', args: ['${PLUGIN_ROOT}/server/mcp-server.mjs'], timeoutSeconds: 60 }
  if (m !== 'lazy') entry.tools = Object.fromEntries((m === 'eager' ? ALL_TOOLS : CORE_EAGER_TOOLS).map((t) => [t, { eager: true }]))
  writeFileSync(mcpPath, `${JSON.stringify({ mcpServers: { control: entry } }, null, 2)}\n`, 'utf8')
  console.log(`Updated ${mcpPath} -> tool-loading=${m}. Restart Antigravity to apply.`)
}

async function runDoctor(asJson, ciMode) {
  const driver = createDriverClient(), memory = createMemoryStore()
  try {
    const manifestOk = existsSync(join(PLUGIN_ROOT, 'plugin.json')) && existsSync(join(PLUGIN_ROOT, 'mcp_config.json'))
    const skillOk = existsSync(join(PLUGIN_ROOT, 'skills', 'antigravity-macos-control', 'SKILL.md'))
    const driverHealth = await driver.health()
    const mcpScript = existsSync(join(INVOKED_ROOT, 'server', 'mcp-server.mjs')) ? join(INVOKED_ROOT, 'server', 'mcp-server.mjs') : join(PLUGIN_ROOT, 'server', 'mcp-server.mjs')
    const mcpSmoke = await smokeTestMcp(mcpScript)
    let toolLoading = 'lazy'
    try {
      const n = Object.values(JSON.parse(readFileSync(join(PLUGIN_ROOT, 'mcp_config.json'), 'utf8'))?.mcpServers?.control?.tools || {}).filter((v) => v?.eager).length
      toolLoading = n >= ALL_TOOLS.length ? 'eager' : n > 0 ? 'core-eager' : 'lazy'
    } catch {}
    const coreOk = Boolean(manifestOk && skillOk && driverHealth.available && mcpSmoke.tools.length === 4)
    const report = { ok: ciMode ? coreOk : Boolean(coreOk && driverHealth.ax_trusted), ciMode, pluginRoot: PLUGIN_ROOT, manifests: manifestOk, skill: skillOk, toolLoading, mcp: mcpSmoke, driver: driverHealth, memory: memory.stats() }
    if (asJson) console.log(JSON.stringify(report, null, 2))
    else {
      console.log(`antigravity-macos-control health check:\n  - Plugin root     : ${report.pluginRoot}\n  - Manifests/Skill : ${manifestOk && skillOk ? 'OK' : 'MISSING'}\n  - Tool loading    : ${toolLoading}\n  - MCP stdio       : OK (${mcpSmoke.tools.length} tools: ${mcpSmoke.tools.join(', ')})\n  - Native driver   : ${driverHealth.available ? 'OK' : 'MISSING'} (${driverHealth.binary})`)
      if (driverHealth.available) {
        console.log(`  - Permissions     : ax_trusted=${Boolean(driverHealth.ax_trusted)}, post_event=${Boolean(driverHealth.post_event_access)}, screen_capture=${Boolean(driverHealth.screen_capture_access)}`)
        console.log(`  - SkyLight SPI    : window_id=${Boolean(driverHealth.window_id_spi)}, post=${Boolean(driverHealth.skylight_post_spi)}, focus_no_raise=${Boolean(driverHealth.skylight_focus_spi)}, auth=${Boolean(driverHealth.skylight_auth_spi)}, ws_invalid=${Boolean(driverHealth.windowserver_connection_invalid)}`)
        console.log(`  - Virtual cursor  : enabled=${Boolean(driverHealth.virtual_cursor?.enabled)} (auto-hides on idle, ANTIGRAVITY_MACOS_VIRTUAL_CURSOR=0 to disable)`)
        if (!driverHealth.ax_trusted) console.log('      ! Accessibility permission is not granted in this shell.\n      ! Grant Accessibility in System Settings -> Privacy & Security -> Accessibility to Antigravity (or your terminal / native driver binary).')
      } else console.log('      ! Run: ./scripts/build.sh')
      console.log(`  - Memory file     : ${report.memory.file} (apps=${report.memory.apps}, urls=${report.memory.urls}, profiles=${report.memory.profiles}, elements=${report.memory.elements}, workflows=${report.memory.workflows})\n  - Overall         : ${report.ok ? 'PASS' : 'DEGRADED'}`)
    }
    process.exitCode = report.ok ? 0 : 1
  } finally { driver.close() }
}

const args = process.argv.slice(2), cmd = args[0] && !args[0].startsWith('-') ? args[0] : 'doctor'
if (cmd === 'tool-loading') setToolLoading(args[1])
else await runDoctor(args.includes('--json'), args.includes('--ci'))
