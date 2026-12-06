/**
 * Token-efficient rendering, O(N) single-pass JSON-preserving snapshot trimming, and error formatting.
 */

export const normalizeHint = (text) => String(text).replace(/--bundle <bundle-id>/g, 'bundle_id').replace(/--pid/g, 'pid')
export const renderError = (error) => `ERROR ${error instanceof Error ? error.message : String(error)}`
const trunc = (s, maxLen) => (typeof s === 'string' && s.length > maxLen ? `${s.slice(0, maxLen)}…` : s)

function jsonEscapedPrefix(text, budget) {
  let used = 0, i = 0
  const n = text.length
  while (i < n) {
    const c = text.charCodeAt(i)
    if (c >= 0xd800 && c <= 0xdbff && i + 1 < n) {
      const lo = text.charCodeAt(i + 1)
      if (lo >= 0xdc00 && lo <= 0xdfff) {
        if (used + 2 > budget) break
        used += 2; i += 2; continue
      }
    }
    const cost = (c === 0x22 || c === 0x5c || c === 0x08 || c === 0x0c || c === 0x0a || c === 0x0d || c === 0x09) ? 2
      : (c < 0x20 || (c >= 0xd800 && c <= 0xdfff)) ? 6 : 1
    if (used + cost > budget) break
    used += cost; i += 1
  }
  return text.slice(0, i)
}

function fitTextPayload(payload, maxChars) {
  if (!payload || typeof payload !== 'object' || typeof payload.text !== 'string') return null
  const { text: fullText, ...rest } = payload
  const baseLen = JSON.stringify({ ...rest, text: '', truncated: true }).length
  if (baseLen > maxChars) return null
  const candidate = JSON.stringify({ ...rest, text: jsonEscapedPrefix(fullText, maxChars - baseLen), truncated: true })
  return candidate.length <= maxChars ? candidate : null
}

export function renderControlValue(value, maxChars = 6000) {
  const head = `OK ${value.action} ${(Number.isFinite(value.latency_ms) ? value.latency_ms : 0).toFixed(2)}ms`
    + (value.method ? ` method=${value.method}` : '')
    + (value.memory && value.memory !== 'miss' ? ` memory=${value.memory}` : '')
    + (value.degraded ? ` degraded_from=${value.degraded_from || 'native'}` : '')
  const payload = value.result ?? {}
  if (typeof payload?.text === 'string' && payload.text.length > maxChars) {
    const fitted = fitTextPayload(payload, maxChars)
    if (fitted) return `${head}\n${fitted}`
  }
  const body = JSON.stringify(payload)
  if (body.length <= maxChars) return `${head}\n${body}`
  const fitted = fitTextPayload(payload, maxChars)
  return fitted ? `${head}\n${fitted}` : `${head}\n${body.slice(0, maxChars)}… [truncated ${body.length - maxChars} chars]`
}

function compactElementRow(el) {
  if (!el || typeof el !== 'object') return el
  const out = {}
  if (el.token !== undefined) out.token = el.token
  if (el.role !== undefined) out.role = el.role
  if (el.title !== undefined) out.title = trunc(el.title, 60)
  if (el.description !== undefined) out.description = trunc(el.description, 60)
  if (el.label !== undefined) out.label = trunc(el.label, 60)
  if (el.placeholder !== undefined) out.placeholder = trunc(el.placeholder, 60)
  if (el.identifier !== undefined) out.identifier = trunc(el.identifier, 80)
  if (el.value !== undefined) out.value = trunc(el.value, 60)
  if (el.enabled === false) out.enabled = false
  if (el.focused === true) out.focused = true
  if (el.editable === true) out.editable = true
  if (el.center && typeof el.center === 'object') out.center = el.center
  return out
}

export function trimInspectResult(result, maxChars = 18000) {
  if (!result || typeof result !== 'object' || JSON.stringify(result).length <= maxChars) return result
  const elems = Array.isArray(result.elements) ? result.elements : null
  if (!elems) return result

  const build = (list, extra, focusedVal, trimMeta = false) => {
    const env = {}
    for (const [k, v] of Object.entries(result)) {
      if (k === 'elements' || k === 'focused') continue
      env[k] = (trimMeta && (k === 'window' || k === 'root') && typeof v?.title === 'string' && v.title.length > 80)
        ? { ...v, title: trunc(v.title, 80) } : v
    }
    if (focusedVal !== undefined) env.focused = focusedVal
    return Object.assign(env, extra, { elements: list })
  }

  const compactFocused = result.focused && typeof result.focused === 'object' ? compactElementRow(result.focused) : result.focused
  const base1 = JSON.stringify(build([], { output_compacted: true }, result.focused)).length
  const base1Cf = JSON.stringify(build([], { output_compacted: true }, compactFocused)).length
  const compacted = [], lens = []
  let totalElemChars = 0, fitsStage1 = true
  for (let i = 0; i < elems.length; i += 1) {
    const c = compactElementRow(elems[i])
    const len = JSON.stringify(c).length
    compacted.push(c); lens.push(len)
    totalElemChars += len + (i > 0 ? 1 : 0)
    if (base1Cf + totalElemChars > maxChars) { fitsStage1 = false; break }
  }
  if (fitsStage1) {
    return build(compacted, { output_compacted: true }, base1 + totalElemChars <= maxChars ? result.focused : compactFocused)
  }

  const meta = (count) => ({ output_compacted: true, truncated: true, element_count: count, omitted_elements: elems.length - count })
  const firstCost = lens[0] || 0
  const keepRawFocus = result.focused
    && JSON.stringify(result.focused).length <= Math.floor(maxChars * 0.15)
    && JSON.stringify(build([], meta(Math.min(1, elems.length)), result.focused)).length + firstCost <= maxChars
  const focus = keepRawFocus ? result.focused : compactFocused
  const rawShell = JSON.stringify(build([], meta(elems.length), focus)).length
  const trimMeta = rawShell + firstCost > maxChars
  let used = trimMeta ? JSON.stringify(build([], meta(elems.length), focus, true)).length : rawShell
  let keep = 0
  for (let i = 0; i < elems.length; i += 1) {
    if (i >= compacted.length) { const c = compactElementRow(elems[i]); compacted.push(c); lens.push(JSON.stringify(c).length) }
    const add = lens[i] + (i > 0 ? 1 : 0)
    if (used + add > maxChars) break
    used += add; keep = i + 1
  }
  let best = build(compacted.slice(0, keep), meta(keep), focus, trimMeta)
  while (keep > 0 && JSON.stringify(best).length > maxChars) best = build(compacted.slice(0, --keep), meta(keep), focus, trimMeta)
  if (JSON.stringify(best).length > maxChars && best.focused && typeof best.focused === 'object') best = { ...best, focused: compactFocused }
  return best
}
