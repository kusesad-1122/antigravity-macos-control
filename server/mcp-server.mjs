#!/usr/bin/env node
/**
 * Zero-dependency MCP Stdio JSON-RPC 2.0 server for `antigravity-macos-control`.
 * Supports NDJSON + Content-Length/Content-Type LSP framing, sequential JSON-RPC batches,
 * and native multimodal text + image tool results.
 */

import { realpathSync } from 'node:fs'
import { resolve } from 'node:path'
import { fileURLToPath } from 'node:url'
import { createDriverClient } from './driver-client.mjs'
import { createEngineClient } from './engine-client.mjs'
import { createTools } from './tools.mjs'

export const SERVER_NAME = 'antigravity-macos-control'
export const SERVER_VERSION = '1.0.0'

const SUPPORTED_VERSIONS = new Set(['2025-11-25', '2025-06-18', '2025-03-26', '2024-11-05'])
const MAX_FRAME_BYTES = 16 * 1024 * 1024
const rpcErr = (id, code, message) => ({ jsonrpc: '2.0', id, error: { code, message } })
const rpcOk = (id, result) => ({ jsonrpc: '2.0', id, result })

export function createMcpServer(options = {}) {
  const driver = options.driver || createDriverClient(options.driverOptions || {})
  const engine = options.engine || createEngineClient({ ...(options.engineOptions || {}), driver })
  const toolList = createTools({ engine, driver })
  const toolMap = new Map(toolList.map((t) => [t.definition.name, t]))

  async function handleMessage(raw) {
    if (!raw || typeof raw !== 'object' || Array.isArray(raw)) return rpcErr(null, -32600, 'Invalid Request')
    if (!Object.prototype.hasOwnProperty.call(raw, 'id') || raw.id === undefined) return null
    const id = raw.id ?? null, method = typeof raw.method === 'string' ? raw.method : ''
    if (!method) return rpcErr(id, -32600, 'Invalid Request: missing method')

    if (method === 'initialize') {
      const reqVer = typeof raw.params?.protocolVersion === 'string' ? raw.params.protocolVersion.trim() : ''
      return rpcOk(id, { protocolVersion: SUPPORTED_VERSIONS.has(reqVer) ? reqVer : '2025-03-26', capabilities: { tools: {} }, serverInfo: { name: SERVER_NAME, version: SERVER_VERSION } })
    }
    if (method === 'ping') return rpcOk(id, {})
    if (method === 'tools/list') return rpcOk(id, { tools: toolList.map((t) => t.definition) })
    if (method === 'resources/list') return rpcOk(id, { resources: [] })
    if (method === 'resources/templates/list') return rpcOk(id, { resourceTemplates: [] })
    if (method === 'prompts/list') return rpcOk(id, { prompts: [] })
    if (method !== 'tools/call') return rpcErr(id, -32601, `Method not found: ${method}`)

    const name = typeof raw.params?.name === 'string' ? raw.params.name : '', entry = toolMap.get(name)
    if (!entry) return rpcErr(id, -32602, `Unknown tool: ${name}`)
    const rawArgs = raw.params?.arguments
    let args = {}
    if (rawArgs !== undefined && rawArgs !== null) {
      if (typeof rawArgs === 'string') {
        try {
          const parsed = JSON.parse(rawArgs)
          if (!parsed || typeof parsed !== 'object' || Array.isArray(parsed)) return rpcErr(id, -32602, "Invalid params: 'arguments' must decode to a JSON object")
          args = parsed
        } catch { return rpcErr(id, -32602, "Invalid params: 'arguments' string is not valid JSON") }
      } else if (typeof rawArgs === 'object' && !Array.isArray(rawArgs)) args = rawArgs
      else return rpcErr(id, -32602, "Invalid params: 'arguments' must be a JSON object")
    }
    try { return rpcOk(id, await entry.handler(args)) }
    catch (err) { return rpcOk(id, { content: [{ type: 'text', text: `ERROR ${err instanceof Error ? err.message : String(err)}` }], isError: true }) }
  }

  const close = () => { driver.close() }

  function listen(input = process.stdin, output = process.stdout, onExit = () => process.exit(0)) {
    let buffer = Buffer.alloc(0), inFlight = 0, stdinEnded = false
    const maybeFinish = () => { if (stdinEnded && inFlight === 0) { close(); onExit() } }
    const writeResp = (payload, lsp) => {
      const s = JSON.stringify(payload)
      try { output.write(lsp ? `Content-Length: ${Buffer.byteLength(s, 'utf8')}\r\n\r\n${s}` : `${s}\n`) } catch {}
    }

    const dispatch = (jsonText, lsp) => {
      let parsed
      try { parsed = JSON.parse(jsonText) } catch { writeResp(rpcErr(null, -32700, 'Parse error'), lsp); return }
      inFlight += 1
      const done = () => { inFlight -= 1; maybeFinish() }
      if (Array.isArray(parsed)) {
        if (!parsed.length) { writeResp(rpcErr(null, -32600, 'Invalid Request: empty batch'), lsp); done(); return }
        ;(async () => {
          const out = []
          for (const item of parsed) { const r = await handleMessage(item); if (r !== null) out.push(r) }
          if (out.length) writeResp(out, lsp)
        })().finally(done)
        return
      }
      handleMessage(parsed).then((r) => { if (r !== null) writeResp(r, lsp) }).finally(done)
    }

    const drain = () => {
      while (buffer.length > 0) {
        let off = 0
        while (off < buffer.length && (buffer[off] === 0x0a || buffer[off] === 0x0d)) off += 1
        if (off > 0) { buffer = buffer.subarray(off); if (!buffer.length) break }
        if (/^(Content-Length|Content-Type):/i.test(buffer.subarray(0, Math.min(buffer.length, 64)).toString('utf8'))) {
          const crlf = buffer.indexOf('\r\n\r\n'), lf = buffer.indexOf('\n\n')
          const [headerEnd, sepLen] = (crlf >= 0 && (lf < 0 || crlf < lf)) ? [crlf, 4] : (lf >= 0 ? [lf, 2] : [-1, 0])
          if (headerEnd < 0) {
            if (buffer.length > 8192) { buffer = Buffer.alloc(0); writeResp(rpcErr(null, -32600, 'Invalid Request: header too large'), true) }
            return
          }
          const m = buffer.subarray(0, headerEnd).toString('utf8').match(/Content-Length:\s*(\d+)/i)
          if (!m) { buffer = buffer.subarray(headerEnd + sepLen); continue }
          const len = Number(m[1])
          if (!Number.isSafeInteger(len) || len < 0 || len > MAX_FRAME_BYTES) {
            buffer = Buffer.alloc(0); writeResp(rpcErr(null, -32600, 'Invalid Request: frame exceeds maximum allowed size'), true); return
          }
          const total = headerEnd + sepLen + len
          if (buffer.length < total) return
          const body = buffer.subarray(headerEnd + sepLen, total).toString('utf8')
          buffer = buffer.subarray(total)
          dispatch(body, true)
          continue
        }
        const nl = buffer.indexOf(0x0a)
        if (nl < 0) {
          if (buffer.length > MAX_FRAME_BYTES) { buffer = Buffer.alloc(0); writeResp(rpcErr(null, -32600, 'Invalid Request: line exceeds maximum allowed size'), false) }
          return
        }
        const line = buffer.subarray(0, nl).toString('utf8').trim()
        buffer = buffer.subarray(nl + 1)
        if (line) dispatch(line, false)
      }
    }

    input.on('data', (c) => { const b = Buffer.isBuffer(c) ? c : Buffer.from(String(c), 'utf8'); buffer = buffer.length ? Buffer.concat([buffer, b]) : b; drain() })
    input.on('end', () => {
      const trailing = buffer.toString('utf8').trim()
      if (trailing && !/^(Content-Length|Content-Type):/i.test(trailing)) { buffer = Buffer.alloc(0); dispatch(trailing, false) }
      stdinEnded = true; maybeFinish()
    })
    input.on('close', () => { stdinEnded = true; maybeFinish() })
    input.resume?.()
  }

  return { engine, driver, tools: toolList, handleMessage, listen, close }
}

function main() {
  process.stdout.on('error', (err) => { if (err?.code === 'EPIPE' || err?.code === 'ERR_STREAM_DESTROYED') return })
  const server = createMcpServer()
  let exiting = false
  const shutdown = () => {
    if (exiting) return
    exiting = true; server.close()
    const t = setTimeout(() => process.exit(0), 500); t.unref?.()
    try { process.stdout.end(() => { clearTimeout(t); process.exit(0) }) } catch { process.exit(0) }
  }
  process.on('SIGINT', shutdown); process.on('SIGTERM', shutdown)
  server.listen(process.stdin, process.stdout, shutdown)
}

const canonical = (p) => { try { return realpathSync(p) } catch { return resolve(p) } }
if (process.argv[1] && canonical(process.argv[1]) === canonical(fileURLToPath(import.meta.url))) main()
