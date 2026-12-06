/**
 * Token-efficient rendering, JSON-preserving snapshot trimming, and error formatting.
 */

export function normalizeHint(text) {
  return String(text)
    .replace(/--bundle <bundle-id>/g, 'bundle_id')
    .replace(/--pid/g, 'pid')
}

export function renderControlValue(value, maxChars = 6000) {
  const method = value.method ? ` method=${value.method}` : ''
  const memory = value.memory && value.memory !== 'miss' ? ` memory=${value.memory}` : ''
  const degraded = value.degraded ? ` degraded_from=${value.degraded_from || 'native'}` : ''
  const latency = Number.isFinite(value.latency_ms) ? value.latency_ms.toFixed(2) : '0.00'
  const head = `OK ${value.action} ${latency}ms${method}${memory}${degraded}`
  const payload = value.result ?? {}
  let body = JSON.stringify(payload)
  if (body.length > maxChars && payload && typeof payload === 'object' && typeof payload.text === 'string') {
    const { text: fullText, ...rest } = payload
    const safeSlice = (n) => {
      if (n <= 0) return ''
      const code = fullText.charCodeAt(n - 1)
      return (code >= 0xd800 && code <= 0xdbff) ? fullText.slice(0, n - 1) : fullText.slice(0, n)
    }
    let lo = 0
    let hi = Math.min(fullText.length, maxChars)
    let best = ''
    while (lo <= hi) {
      const mid = (lo + hi) >> 1
      const candidate = JSON.stringify({ ...rest, text: safeSlice(mid), truncated: true })
      if (candidate.length <= maxChars) {
        best = candidate
        lo = mid + 1
      } else {
        hi = mid - 1
      }
    }
    if (best) {
      return `${head}\n${best}`
    }
  }
  const text = body.length > maxChars
    ? `${body.slice(0, maxChars)}… [truncated ${body.length - maxChars} chars]`
    : body
  return `${head}\n${text}`
}

function truncateStr(s, maxLen) {
  if (typeof s !== 'string' || s.length <= maxLen) return s
  return `${s.slice(0, maxLen)}…`
}

function compactElementRow(el) {
  if (!el || typeof el !== 'object') return el
  const out = {}
  if (el.token !== undefined) out.token = el.token
  if (el.role !== undefined) out.role = el.role
  if (el.title !== undefined) out.title = truncateStr(el.title, 60)
  if (el.description !== undefined) out.description = truncateStr(el.description, 60)
  if (el.label !== undefined) out.label = truncateStr(el.label, 60)
  if (el.placeholder !== undefined) out.placeholder = truncateStr(el.placeholder, 60)
  if (el.identifier !== undefined) out.identifier = truncateStr(el.identifier, 80)
  if (el.value !== undefined) out.value = truncateStr(el.value, 60)
  if (el.enabled === false) out.enabled = false
  if (el.focused === true) out.focused = true
  if (el.editable === true) out.editable = true
  if (el.center && typeof el.center === 'object') out.center = el.center
  return out
}

/**
 * JSON-preserving budget trimmer for `macos_inspect` snapshots (`window_state` / `find_elements`).
 * Stage 1 compacts verbose per-element fields (`frame`, `actions`, `depth`, `subrole`, long text)
 * without dropping any rows. Stage 2 compacts `focused` if needed and trims tail elements via
 * binary search while keeping `snapshot_id`, `app`, `window`, and `focused` intact as valid JSON.
 */
export function trimInspectResult(result, maxChars = 18000) {
  if (!result || typeof result !== 'object') return result
  if (JSON.stringify(result).length <= maxChars) return result

  const elems = Array.isArray(result.elements) ? result.elements : null
  if (!elems) return result

  const buildEnvelope = (list, extra = {}, focusedVal = result.focused, trimMeta = false) => {
    const env = {}
    for (const [k, v] of Object.entries(result)) {
      if (k === 'elements' || k === 'focused') continue
      if (trimMeta && k === 'window' && v && typeof v === 'object' && typeof v.title === 'string' && v.title.length > 80) {
        env[k] = { ...v, title: truncateStr(v.title, 80) }
      } else if (trimMeta && k === 'root' && v && typeof v === 'object' && typeof v.title === 'string' && v.title.length > 80) {
        env[k] = { ...v, title: truncateStr(v.title, 80) }
      } else {
        env[k] = v
      }
    }
    if (focusedVal !== undefined) env.focused = focusedVal
    Object.assign(env, extra)
    env.elements = list
    return env
  }

  const compacted = elems.map(compactElementRow)
  const stage1 = buildEnvelope(compacted, { output_compacted: true })
  if (JSON.stringify(stage1).length <= maxChars) {
    return stage1
  }

  const compactFocused = result.focused && typeof result.focused === 'object'
    ? compactElementRow(result.focused)
    : result.focused
  const stage1Focused = buildEnvelope(compacted, { output_compacted: true }, compactFocused)
  if (JSON.stringify(stage1Focused).length <= maxChars) {
    return stage1Focused
  }

  const focusedForStage2 = (
    result.focused
    && (
      JSON.stringify(result.focused).length > Math.floor(maxChars * 0.15)
      || JSON.stringify(buildEnvelope(compacted.slice(0, 1), {
        output_compacted: true,
        truncated: true,
        element_count: Math.min(1, compacted.length),
        omitted_elements: Math.max(0, compacted.length - 1),
      }, result.focused)).length > maxChars
    )
  ) ? compactFocused : result.focused

  const probeOne = buildEnvelope(compacted.slice(0, 1), {
    output_compacted: true,
    truncated: true,
    element_count: Math.min(1, compacted.length),
    omitted_elements: Math.max(0, compacted.length - 1),
  }, focusedForStage2, false)
  const trimMeta = JSON.stringify(probeOne).length > maxChars

  let lo = 0
  let hi = compacted.length
  let best = buildEnvelope([], {
    output_compacted: true,
    truncated: true,
    element_count: 0,
    omitted_elements: compacted.length,
  }, focusedForStage2, trimMeta)
  while (lo <= hi) {
    const mid = (lo + hi) >> 1
    const cand = buildEnvelope(compacted.slice(0, mid), {
      output_compacted: true,
      truncated: true,
      element_count: mid,
      omitted_elements: compacted.length - mid,
    }, focusedForStage2, trimMeta)
    if (JSON.stringify(cand).length <= maxChars) {
      best = cand
      lo = mid + 1
    } else {
      hi = mid - 1
    }
  }
  if (JSON.stringify(best).length > maxChars && best.focused && typeof best.focused === 'object') {
    best = { ...best, focused: compactFocused }
  }
  return best
}

export function renderError(error) {
  if (error instanceof Error) {
    return `ERROR ${error.message}`
  }
  return `ERROR ${String(error)}`
}
