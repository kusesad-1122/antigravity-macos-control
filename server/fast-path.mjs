/**
 * Fast-path deterministic command grammar, post-action AX state diffing,
 * and dangerous session-chord checks for `antigravity-macos-control`.
 */

export const RETURN_STATES = ['none', 'focused', 'compact', 'diff']
export const REPEAT_SCROLL_WINDOW_MS = 15_000
const DEFAULT_SCROLL_LINES = 5
const MAX_SCROLL_LINES = 60

const DANGEROUS_CHORDS = [
  ['control', 'cmd', 'q'],
  ['cmd', 'shift', 'q'],
  ['cmd', 'option', 'shift', 'q'],
  ['cmd', 'option', 'escape'],
  ['cmd', 'option', 'shift', 'escape'],
]

const KEY_ALIASES = {
  ctrl: 'control',
  ctl: 'control',
  command: 'cmd',
  meta: 'cmd',
  super: 'cmd',
  opt: 'option',
  alt: 'option',
  esc: 'escape',
  enter: 'return',
  del: 'delete',
  bs: 'delete',
}

function normalizeComboSet(combo) {
  if (typeof combo !== 'string' || !combo.trim()) return null
  const parts = combo.toLowerCase().trim().split('+').map((p) => p.trim()).filter(Boolean)
  if (!parts.length) return null
  return new Set(parts.map((p) => KEY_ALIASES[p] || p))
}

export function isDangerousSessionChord(combo) {
  const set = normalizeComboSet(combo)
  if (!set) return false
  return DANGEROUS_CHORDS.some((chord) => chord.length === set.size && chord.every((k) => set.has(k)))
}

export function validateReturnState(raw) {
  if (raw === undefined || raw === null || raw === '') return 'none'
  if (typeof raw !== 'string' || !RETURN_STATES.includes(raw)) {
    throw new Error(`BAD_ARGS: return_state must be one of ${RETURN_STATES.join(', ')}`)
  }
  return raw
}

export function normalizeSettleMs(raw, returnState) {
  if (raw !== undefined && raw !== null) {
    if (typeof raw !== 'number' || !Number.isFinite(raw)) throw new Error('BAD_ARGS: settle_ms must be a finite number')
    return Math.max(0, Math.min(500, Math.trunc(raw)))
  }
  return returnState !== 'none' ? 35 : 0
}

const SHORTCUT_TABLE = [
  [/^(?:next\s+tab|switch\s+tab|下一个标签|下个标签|切换标签)$/i, 'next_tab', 'control+tab'],
  [/^(?:prev(?:ious)?\s+tab|上一个标签|上个标签)$/i, 'prev_tab', 'control+shift+tab'],
  [/^(?:new\s+tab|open\s+(?:a\s+)?new\s+tab|新建标签|新标签)$/i, 'new_tab', 'cmd+t'],
  [/^(?:close\s+tab|关闭标签)$/i, 'close_tab', 'cmd+w'],
  [/^(?:reopen\s+tab|restore\s+tab|恢复标签)$/i, 'reopen_tab', 'cmd+shift+t'],
  [/^(?:zoom\s+in|放大)$/i, 'zoom_in', 'cmd+='],
  [/^(?:zoom\s+out|缩小)$/i, 'zoom_out', 'cmd+-'],
  [/^(?:zoom\s+reset|actual\s+size|重置缩放)$/i, 'zoom_reset', 'cmd+0'],
  [/^(?:find|open\s+find(?:\s+bar)?|search\s+(?:on|in)\s+page|查找|搜索)$/i, 'find', 'cmd+f'],
  [/^(?:back|go\s+back|后退)$/i, 'back', 'cmd+['],
  [/^(?:forward|go\s+forward|前进)$/i, 'forward', 'cmd+]'],
  [/^(?:reload|refresh|reload\s+page|refresh\s+page|刷新)$/i, 'reload', 'cmd+r'],
  [/^(?:undo|撤销)$/i, 'undo', 'cmd+z'],
  [/^(?:redo|重做)$/i, 'redo', 'cmd+shift+z'],
  [/^(?:select\s+all|全选)$/i, 'select_all', 'cmd+a'],
  [/^(?:copy|复制)$/i, 'copy', 'cmd+c'],
  [/^(?:paste|粘贴)$/i, 'paste', 'cmd+v'],
  [/^(?:cut|剪切)$/i, 'cut', 'cmd+x'],
  [/^(?:save|保存)$/i, 'save', 'cmd+s'],
  [/^(?:esc|escape|取消)$/i, 'escape', 'escape'],
  [/^(?:enter|return|回车)$/i, 'return', 'return'],
]

function unquote(raw) {
  const s = raw.trim()
  if (s.length >= 2 && ((s[0] === '"' && s.at(-1) === '"') || (s[0] === "'" && s.at(-1) === "'") || (s[0] === '“' && s.at(-1) === '”'))) {
    return s.slice(1, -1)
  }
  return s
}

/**
 * Parse a short deterministic UI command into a direct `macos_control` op.
 * Inspired by Freefall's `instant.py`, adapted for macOS + bilingual commands.
 */
export function parseQuickCommand(rawCommand, ctx = {}) {
  if (typeof rawCommand !== 'string') throw new Error('BAD_ARGS: command string is required for quick')
  const trimmed = rawCommand.trim().replace(/^(?:please\s+|请\s*)/i, '').replace(/[.!。！]+$/, '').trim()
  if (!trimmed || trimmed.includes('\n')) throw new Error('BAD_ARGS: quick command must be a single non-empty line')

  const now = Number.isFinite(ctx.now) ? ctx.now : Date.now()
  const lastScroll = ctx.lastScroll || null

  // 1. Repeat last scroll within 15s
  if (/^(?:again|once\s+more|keep\s+going|keep\s+scrolling|more|再来一次|继续滚(?:动)?)$/i.test(trimmed)
    || /^(?:a\s+)?(?:little|tiny|bit)(?:\s+bit)?\s+more$|^再(?:滚|滑)一点$/i.test(trimmed)) {
    if (!lastScroll || now - lastScroll.at > REPEAT_SCROLL_WINDOW_MS) {
      throw new Error('BAD_ARGS: no recent scroll within 15s to repeat')
    }
    const isSmall = /little|tiny|bit|一点/i.test(trimmed)
    const scale = isSmall ? 0.5 : 1
    const dy = lastScroll.dy === 0 ? 0 : (Math.sign(lastScroll.dy) * Math.max(1, Math.round(Math.abs(lastScroll.dy) * scale)))
    const dx = lastScroll.dx === 0 ? 0 : (Math.sign(lastScroll.dx) * Math.max(1, Math.round(Math.abs(lastScroll.dx) * scale)))
    return { kind: isSmall ? 'scroll_repeat_small' : 'scroll_repeat', op: { action: 'mouse.scroll', dy, dx }, scroll: { dy, dx } }
  }

  // 2. Top / bottom jump
  if (/^(?:scroll\s+to\s+top|go\s+to\s+top|滚动到顶(?:部)?|回到顶部)$/i.test(trimmed)) {
    return { kind: 'scroll_top', op: { action: 'key.press', combo: 'cmd+up' } }
  }
  if (/^(?:scroll\s+to\s+bottom|go\s+to\s+bottom|滚动到底(?:部)?|直达底部)$/i.test(trimmed)) {
    return { kind: 'scroll_bottom', op: { action: 'key.press', combo: 'cmd+down' } }
  }

  // 3. Page up / down
  const pageMatch = trimmed.match(/^(?:page\s+(up|down)|翻到?(上|下)一?页|(上|下)翻页)$/i)
  if (pageMatch) {
    const isUp = /^(?:up|上)$/i.test(pageMatch[1] || pageMatch[2] || pageMatch[3] || '')
    return { kind: isUp ? 'page_up' : 'page_down', op: { action: 'key.press', combo: isUp ? 'pageup' : 'pagedown' } }
  }

  // 4. Directional scroll (English + Chinese)
  const enScroll = trimmed.match(/^scroll\s+(up|down)(?:\s+(?:by\s+)?(\d{1,2})|\s+(a\s+(?:little\s+)?bit|a\s+little|a\s+lot|more))?$/i)
  const zhScroll = trimmed.match(/^(向下|向上|往下|往上)滚(?:动)?(?:\s*(\d{1,2}))?(?:\s*(一点|一些|很多))?$/i)
  if (enScroll || zhScroll) {
    const isUp = enScroll ? enScroll[1].toLowerCase() === 'up' : /上/.test(zhScroll[1])
    const numRaw = enScroll ? enScroll[2] : zhScroll[2]
    const qual = (enScroll ? enScroll[3] : zhScroll[3]) || ''
    let amount = DEFAULT_SCROLL_LINES
    if (numRaw) amount = Math.max(1, Math.min(MAX_SCROLL_LINES, Number(numRaw)))
    else if (/little|bit|一点|一些/i.test(qual)) amount = 2
    else if (/lot|more|很多/i.test(qual)) amount = 12
    const dy = isUp ? amount : -amount // macOS CG scroll: positive dy = up
    return { kind: isUp ? 'scroll_up' : 'scroll_down', op: { action: 'mouse.scroll', dy, dx: 0 }, scroll: { dy, dx: 0 } }
  }

  // 5. Common shortcuts
  for (const [re, kind, combo] of SHORTCUT_TABLE) {
    if (re.test(trimmed)) return { kind, op: { action: 'key.press', combo } }
  }

  // 6. Clicks (coordinates resolved by caller or current cursor)
  const clickMatch = trimmed.match(/^(?:(double|right)[\s-]+)?click$|^((双击|右键))$/i)
  if (clickMatch) {
    const mod = (clickMatch[1] || clickMatch[3] || '').toLowerCase()
    const isRight = mod === 'right' || mod === '右键'
    const isDouble = mod === 'double' || mod === '双击'
    return {
      kind: isRight ? 'right_click' : (isDouble ? 'double_click' : 'click'),
      needsPoint: true,
      op: { action: 'mouse.click', button: isRight ? 'right' : 'left', count: isDouble ? 2 : 1 },
    }
  }

  // 7. Explicit key combo (`press cmd+k`) with dangerous session-chord guard
  const pressMatch = trimmed.match(/^press\s+(.+)$/i)
  if (pressMatch) {
    const combo = pressMatch[1].trim().toLowerCase()
    if (isDangerousSessionChord(combo)) {
      throw new Error(`BLOCKED_CHORD: quick refuses system-locking/quitting chord '${combo}'; use key.press explicitly if intended`)
    }
    return { kind: 'press', op: { action: 'key.press', combo } }
  }

  // 8. Open app or URL
  const openMatch = trimmed.match(/^(?:open|打开)\s+(.+)$/i)
  if (openMatch) {
    const target = unquote(openMatch[1])
    if (!target) throw new Error('BAD_ARGS: open target cannot be empty')
    if (/^https?:\/\/\S+$/i.test(target)) return { kind: 'open_url', op: { action: 'browser.open', url: target } }
    if (/^[a-z0-9-]+(?:\.[a-z0-9-]+)+\b(?:\/\S*)?$/i.test(target) && !/\s/.test(target) && !/\.app$/i.test(target)) {
      return { kind: 'open_url', op: { action: 'browser.open', url: `https://${target}` } }
    }
    return { kind: 'open_app', op: { action: 'app.open', app: target } }
  }

  // 9. Type text
  const typeMatch = trimmed.match(/^(?:type|输入)\s+(.+)$/i)
  if (typeMatch) {
    const text = unquote(typeMatch[1])
    return { kind: 'type', op: { action: 'text.type', text } }
  }

  throw new Error(`UNRECOGNIZED_QUICK: '${trimmed}' did not match a fast-path command; use macos_control/macos_element directly`)
}

function elementSemanticBase(el) {
  return [el?.role || '', el?.identifier || '', el?.title || '', el?.label || '', el?.placeholder || ''].join('|')
}

function compactElementView(el, includeToken = true) {
  const out = {}
  if (includeToken && el.token !== undefined) out.token = el.token
  if (el.role !== undefined) out.role = el.role
  for (const k of ['title', 'label', 'placeholder', 'identifier', 'value']) {
    if (el[k] !== undefined && el[k] !== '') out[k] = typeof el[k] === 'string' && el[k].length > 60 ? `${el[k].slice(0, 60)}…` : el[k]
  }
  if (el.enabled === false) out.enabled = false
  if (el.focused === true) out.focused = true
  if (el.center && typeof el.center === 'object') out.center = el.center
  return out
}

function centerMoved(a, b, tol = 2) {
  if (!a && !b) return false
  if (!a || !b) return true
  return Math.abs((Number(a.x) || 0) - (Number(b.x) || 0)) > tol || Math.abs((Number(a.y) || 0) - (Number(b.y) || 0)) > tol
}

function indexElements(elements) {
  const map = new Map()
  const counts = new Map()
  for (const el of Array.isArray(elements) ? elements : []) {
    if (!el || typeof el !== 'object') continue
    const base = elementSemanticBase(el)
    const idx = counts.get(base) || 0
    counts.set(base, idx + 1)
    map.set(`${base}#${idx}`, el)
  }
  return map
}

function focusSignature(f) {
  if (!f || typeof f !== 'object') return ''
  return `${elementSemanticBase(f)}|${f.value ?? ''}|${f.enabled ?? ''}`
}

/**
 * Compute a compact, actionable AX diff between a non-committed baseline snapshot
 * and a committed post-action snapshot. Returned added/changed items keep live tokens.
 */
export function computeAxDiff(beforeSnap, afterSnap, opts = {}) {
  const maxAdded = Number.isFinite(opts.maxAdded) ? opts.maxAdded : 25
  const maxChanged = Number.isFinite(opts.maxChanged) ? opts.maxChanged : 25
  const maxRemoved = Number.isFinite(opts.maxRemoved) ? opts.maxRemoved : 15

  const afterWin = afterSnap?.window || {}
  const beforeWin = beforeSnap?.window || {}
  const windowChanged = Boolean(beforeSnap) && (
    (beforeWin.window_id && afterWin.window_id && beforeWin.window_id !== afterWin.window_id)
    || ((beforeWin.title || '') !== (afterWin.title || ''))
  )
  const focusedChanged = !beforeSnap || focusSignature(beforeSnap.focused) !== focusSignature(afterSnap?.focused)

  const beforeMap = indexElements(beforeSnap?.elements)
  const afterMap = indexElements(afterSnap?.elements)

  const added = [], changed = [], removed = []
  let unchanged = 0

  for (const [k, afterEl] of afterMap) {
    const beforeEl = beforeMap.get(k)
    if (!beforeEl) {
      added.push(compactElementView(afterEl, true))
      continue
    }
    const changes = {}
    if ((beforeEl.value ?? null) !== (afterEl.value ?? null)) changes.value = [beforeEl.value ?? null, afterEl.value ?? null]
    if ((beforeEl.enabled ?? true) !== (afterEl.enabled ?? true)) changes.enabled = [beforeEl.enabled ?? true, afterEl.enabled ?? true]
    if ((beforeEl.focused ?? false) !== (afterEl.focused ?? false)) changes.focused = [beforeEl.focused ?? false, afterEl.focused ?? false]
    if (centerMoved(beforeEl.center, afterEl.center)) changes.center = [beforeEl.center ?? null, afterEl.center ?? null]
    if (Object.keys(changes).length > 0) {
      changed.push({ ...compactElementView(afterEl, true), changes })
    } else {
      unchanged += 1
    }
  }

  for (const [k, beforeEl] of beforeMap) {
    if (!afterMap.has(k)) removed.push(compactElementView(beforeEl, false))
  }

  return {
    mode: 'diff',
    ...(afterSnap?.snapshot_id ? { snapshot_id: afterSnap.snapshot_id } : {}),
    ...(!beforeSnap ? { baseline_unavailable: true } : {}),
    window: afterWin,
    window_changed: windowChanged,
    focused_changed: focusedChanged,
    ...(afterSnap?.focused ? { focused: compactElementView(afterSnap.focused, true) } : {}),
    added_count: added.length,
    changed_count: changed.length,
    removed_count: removed.length,
    unchanged_count: unchanged,
    ...(added.length > 0 ? { added: added.slice(0, maxAdded) } : {}),
    ...(changed.length > 0 ? { changed: changed.slice(0, maxChanged) } : {}),
    ...(removed.length > 0 ? { removed: removed.slice(0, maxRemoved) } : {}),
    ...(added.length > maxAdded || changed.length > maxChanged || removed.length > maxRemoved ? { diff_truncated: true } : {}),
    ...(afterSnap?.truncated ? { snapshot_truncated: true } : {}),
  }
}
