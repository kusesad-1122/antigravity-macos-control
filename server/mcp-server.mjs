#!/usr/bin/env node
/**
 * Zero-dependency MCP Stdio JSON-RPC 2.0 server for `antigravity-macos-control`.
 *
 * Supports both newline-delimited JSON-RPC (MCP stdio spec) and
 * `Content-Length:` / `Content-Type:` LSP framing, JSON-RPC batch arrays,
 * and native multimodal `text` + `image` tool results. Spawns the unified
 * native Swift driver (`bin/antigravity-macos-driver`) on demand and shuts
 * it down cleanly on exit.
 */

import { realpathSync } from 'node:fs'
import { resolve } from 'node:path'
import { fileURLToPath } from 'node:url'
import { createDriverClient } from './driver-client.mjs'
import { createEngineClient } from './engine-client.mjs'
import { createTools } from './tools.mjs'

export const SERVER_NAME = 'antigravity-macos-control'
export const SERVER_VERSION = '1.0.0'

const SUPPORTED_PROTOCOL_VERSIONS = new Set([
  '2025-11-25',
  '2025-06-18',
  '2025-03-26',
  '2024-11-05',
])
const DEFAULT_PROTOCOL_VERSION = '2025-03-26'
const MAX_FRAME_BYTES = 16 * 1024 * 1024

export function createMcpServer(options = {}) {
  const driver = options.driver || createDriverClient(options.driverOptions || {})
  const engine = options.engine || createEngineClient({
    ...(options.engineOptions || {}),
    driver,
  })

  const toolList = createTools({ engine, driver })
  const toolMap = new Map(toolList.map((t) => [t.definition.name, t]))

  async function handleMessage(raw) {
    if (!raw || typeof raw !== 'object' || Array.isArray(raw)) {
      return {
        jsonrpc: '2.0',
        id: null,
        error: { code: -32600, message: 'Invalid Request' },
      }
    }
    const hasId = Object.prototype.hasOwnProperty.call(raw, 'id') && raw.id !== undefined
    const id = hasId ? (raw.id ?? null) : null
    const method = typeof raw.method === 'string' ? raw.method : ''

    // Notifications (no id) require no response.
    if (!hasId) {
      return null
    }
    if (!method) {
      return {
        jsonrpc: '2.0',
        id,
        error: { code: -32600, message: 'Invalid Request: missing method' },
      }
    }

    if (method === 'initialize') {
      const requested = typeof raw.params?.protocolVersion === 'string' ? raw.params.protocolVersion.trim() : ''
      const protocolVersion = SUPPORTED_PROTOCOL_VERSIONS.has(requested) ? requested : DEFAULT_PROTOCOL_VERSION
      return {
        jsonrpc: '2.0',
        id,
        result: {
          protocolVersion,
          capabilities: { tools: {} },
          serverInfo: {
            name: SERVER_NAME,
            version: SERVER_VERSION,
          },
        },
      }
    }

    if (method === 'ping') {
      return { jsonrpc: '2.0', id, result: {} }
    }

    if (method === 'tools/list') {
      return {
        jsonrpc: '2.0',
        id,
        result: {
          tools: toolList.map((t) => t.definition),
        },
      }
    }

    if (method === 'resources/list') {
      return { jsonrpc: '2.0', id, result: { resources: [] } }
    }

    if (method === 'resources/templates/list') {
      return { jsonrpc: '2.0', id, result: { resourceTemplates: [] } }
    }

    if (method === 'prompts/list') {
      return { jsonrpc: '2.0', id, result: { prompts: [] } }
    }

    if (method === 'tools/call') {
      const name = typeof raw.params?.name === 'string' ? raw.params.name : ''
      const entry = toolMap.get(name)
      if (!entry) {
        return {
          jsonrpc: '2.0',
          id,
          error: { code: -32602, message: `Unknown tool: ${name}` },
        }
      }
      const rawArgs = raw.params?.arguments
      let args = {}
      if (rawArgs !== undefined && rawArgs !== null) {
        if (typeof rawArgs === 'string') {
          try {
            const parsed = JSON.parse(rawArgs)
            if (!parsed || typeof parsed !== 'object' || Array.isArray(parsed)) {
              return {
                jsonrpc: '2.0',
                id,
                error: { code: -32602, message: "Invalid params: 'arguments' must decode to a JSON object" },
              }
            }
            args = parsed
          } catch {
            return {
              jsonrpc: '2.0',
              id,
              error: { code: -32602, message: "Invalid params: 'arguments' string is not valid JSON" },
            }
          }
        } else if (typeof rawArgs === 'object' && !Array.isArray(rawArgs)) {
          args = rawArgs
        } else {
          return {
            jsonrpc: '2.0',
            id,
            error: { code: -32602, message: "Invalid params: 'arguments' must be a JSON object" },
          }
        }
      }

      try {
        const result = await entry.handler(args)
        return { jsonrpc: '2.0', id, result }
      } catch (err) {
        const message = err instanceof Error ? err.message : String(err)
        return {
          jsonrpc: '2.0',
          id,
          result: {
            content: [{ type: 'text', text: `ERROR ${message}` }],
            isError: true,
          },
        }
      }
    }

    return {
      jsonrpc: '2.0',
      id,
      error: { code: -32601, message: `Method not found: ${method}` },
    }
  }

  function close() {
    driver.close()
  }

  function listen(input = process.stdin, output = process.stdout, onExit = () => process.exit(0)) {
    let buffer = Buffer.alloc(0)
    let inFlight = 0
    let stdinEnded = false

    const maybeFinish = () => {
      if (stdinEnded && inFlight === 0) {
        close()
        onExit()
      }
    }

    const writeResponse = (payload, useContentLength) => {
      const serialized = JSON.stringify(payload)
      try {
        if (useContentLength) {
          const len = Buffer.byteLength(serialized, 'utf8')
          output.write(`Content-Length: ${len}\r\n\r\n${serialized}`)
        } else {
          output.write(`${serialized}\n`)
        }
      } catch {}
    }

    const dispatchJson = (jsonText, useContentLength) => {
      let parsed
      try {
        parsed = JSON.parse(jsonText)
      } catch {
        writeResponse({
          jsonrpc: '2.0',
          id: null,
          error: { code: -32700, message: 'Parse error' },
        }, useContentLength)
        return
      }

      inFlight += 1
      const done = () => {
        inFlight -= 1
        maybeFinish()
      }

      if (Array.isArray(parsed)) {
        if (parsed.length === 0) {
          writeResponse({
            jsonrpc: '2.0',
            id: null,
            error: { code: -32600, message: 'Invalid Request: empty batch' },
          }, useContentLength)
          done()
          return
        }
        Promise.all(parsed.map((item) => handleMessage(item)))
          .then((responses) => {
            const nonNull = responses.filter((r) => r !== null)
            if (nonNull.length > 0) writeResponse(nonNull, useContentLength)
          })
          .finally(done)
        return
      }

      handleMessage(parsed)
        .then((response) => {
          if (response !== null) writeResponse(response, useContentLength)
        })
        .finally(done)
    }

    const drainBuffer = () => {
      while (buffer.length > 0) {
        let offset = 0
        while (offset < buffer.length && (buffer[offset] === 0x0a || buffer[offset] === 0x0d)) {
          offset += 1
        }
        if (offset > 0) {
          buffer = buffer.subarray(offset)
          if (buffer.length === 0) break
        }

        const preview = buffer.subarray(0, Math.min(buffer.length, 64)).toString('utf8')
        if (/^(Content-Length|Content-Type):/i.test(preview)) {
          const crlf = buffer.indexOf('\r\n\r\n')
          const lf = crlf < 0 ? buffer.indexOf('\n\n') : -1
          const headerEnd = crlf >= 0 ? crlf : lf
          const sepLen = crlf >= 0 ? 4 : 2
          if (headerEnd < 0) {
            if (buffer.length > 8192) buffer = Buffer.alloc(0)
            return
          }
          const headerStr = buffer.subarray(0, headerEnd).toString('utf8')
          const match = headerStr.match(/Content-Length:\s*(\d+)/i)
          if (!match) {
            buffer = buffer.subarray(headerEnd + sepLen)
            continue
          }
          const contentLen = Number(match[1])
          if (!Number.isSafeInteger(contentLen) || contentLen < 0 || contentLen > MAX_FRAME_BYTES) {
            buffer = Buffer.alloc(0)
            return
          }
          const totalLen = headerEnd + sepLen + contentLen
          if (buffer.length < totalLen) return
          const body = buffer.subarray(headerEnd + sepLen, totalLen).toString('utf8')
          buffer = buffer.subarray(totalLen)
          dispatchJson(body, true)
          continue
        }

        const nlIdx = buffer.indexOf(0x0a)
        if (nlIdx < 0) {
          if (buffer.length > MAX_FRAME_BYTES) buffer = Buffer.alloc(0)
          return
        }
        const line = buffer.subarray(0, nlIdx).toString('utf8').trim()
        buffer = buffer.subarray(nlIdx + 1)
        if (!line) continue
        dispatchJson(line, false)
      }
    }

    input.on('data', (chunk) => {
      const buf = Buffer.isBuffer(chunk) ? chunk : Buffer.from(String(chunk), 'utf8')
      buffer = buffer.length === 0 ? buf : Buffer.concat([buffer, buf])
      drainBuffer()
    })
    input.on('end', () => {
      const trailing = buffer.toString('utf8').trim()
      if (trailing && !/^(Content-Length|Content-Type):/i.test(trailing)) {
        buffer = Buffer.alloc(0)
        dispatchJson(trailing, false)
      }
      stdinEnded = true
      maybeFinish()
    })
    input.on('close', () => {
      stdinEnded = true
      maybeFinish()
    })
    input.resume?.()
  }

  return {
    engine,
    driver,
    tools: toolList,
    handleMessage,
    listen,
    close,
  }
}

function main() {
  process.stdout.on('error', (err) => {
    if (err && (err.code === 'EPIPE' || err.code === 'ERR_STREAM_DESTROYED')) return
  })
  const server = createMcpServer()
  let exiting = false
  const shutdown = () => {
    if (exiting) return
    exiting = true
    server.close()
    const timer = setTimeout(() => process.exit(0), 500)
    timer.unref?.()
    try {
      process.stdout.end(() => {
        clearTimeout(timer)
        process.exit(0)
      })
    } catch {
      process.exit(0)
    }
  }
  process.on('SIGINT', shutdown)
  process.on('SIGTERM', shutdown)
  server.listen(process.stdin, process.stdout, shutdown)
}

function canonicalPath(p) {
  try {
    return realpathSync(p)
  } catch {
    return resolve(p)
  }
}

const selfPath = fileURLToPath(import.meta.url)
if (process.argv[1] && canonicalPath(process.argv[1]) === canonicalPath(selfPath)) {
  main()
}
