/**
 * Unified, plugin-owned persistent target & UI memory store
 * (`~/Library/Application Support/antigravity-macos-control/memory.json`, mode 0600).
 *
 * Stores apps, sanitized URLs, learned per-app AX profiles, non-sensitive UI element
 * locators, multi-step workflow episodes, and recent history in a single atomic file.
 * Syncs transparently across concurrent server instances via mtime/size/inode checks.
 * Never persists typed text, AXValue contents, clipboard payloads, or URL query params.
 */

import { mkdirSync, readFileSync, renameSync, statSync, unlinkSync, writeFileSync } from 'node:fs'
import { homedir } from 'node:os'
import { dirname, join } from 'node:path'

export const MEMORY_VERSION = 1
export const MEMORY_APPS_LIMIT = 80
export const MEMORY_URLS_LIMIT = 80
export const MEMORY_RECENT_LIMIT = 40
export const MEMORY_PROFILES_LIMIT = 60
export const MEMORY_ELEMENTS_PER_APP_LIMIT = 40
export const MEMORY_WORKFLOWS_LIMIT = 24
export const MEMORY_WORKFLOW_STEPS_LIMIT = 25
export const MEMORY_RECENT_ACTIONS_LIMIT = 60
export const WORKFLOW_EPISODE_GAP_MS = 120_000

export function memoryKey(value) {
  return typeof value === 'string' ? value.trim().toLowerCase() : ''
}

export function urlKey(value) {
  try {
    return new URL(String(value)).host.toLowerCase()
  } catch {
    return memoryKey(value)
  }
}

/** Keep origin and path only; query strings and fragments may carry tokens. */
export function sanitizeUrl(value) {
  try {
    const url = new URL(String(value))
    return `${url.origin}${url.pathname}`
  } catch {
    return String(value).split('?')[0].split('#')[0]
  }
}

function isRemoteXpcIdentity(bundleId, appName = '') {
  const b = memoryKey(bundleId)
  if (b.includes('.xpc.') || b.endsWith('viewservice') || b.includes('openandsavepanelservice')) {
    return true
  }
  const n = memoryKey(appName)
  return n.includes('open and save panel service') || n.includes('view service')
}

function truncateText(value, maxLen = 80) {
  if (typeof value !== 'string') return ''
  const trimmed = value.trim()
  if (!trimmed) return ''
  return trimmed.length <= maxLen ? trimmed : `${trimmed.slice(0, maxLen)}…`
}

/**
 * Strip element locators down to non-sensitive structural metadata only.
 * Never persists AXValue, typed text, clipboard contents, or secure field data.
 */
export function sanitizeLocator(raw) {
  if (!raw || typeof raw !== 'object' || Array.isArray(raw)) return null
  const loc = {}
  const role = truncateText(raw.role, 48)
  const subrole = truncateText(raw.subrole, 48)
  const title = truncateText(raw.title, 80)
  const label = truncateText(raw.label, 80)
  const description = truncateText(raw.description, 80)
  const identifier = truncateText(raw.identifier, 80)
  if (role) loc.role = role
  if (subrole) loc.subrole = subrole
  if (title) loc.title = title
  if (label && label !== title) loc.label = label
  if (description && description !== title && description !== label) loc.description = description
  if (identifier) loc.identifier = identifier
  if (Number.isFinite(raw.depth) && raw.depth >= 0) loc.depth = Math.trunc(raw.depth)
  if (!loc.role && !loc.title && !loc.label && !loc.description && !loc.identifier) {
    return null
  }
  return loc
}

export function locatorKey(locator) {
  const loc = sanitizeLocator(locator)
  if (!loc) return ''
  const role = memoryKey(loc.role || '')
  const id = memoryKey(loc.identifier || '')
  if (id) return `${role}|id:${id}`
  const title = memoryKey(loc.title || '')
  const label = memoryKey(loc.label || '')
  const desc = memoryKey(loc.description || '')
  if (!title && !label && !desc) return ''
  return `${role}|t:${title}|l:${label}|d:${desc}`
}

function stepLabel(step) {
  if (!step || typeof step !== 'object') return ''
  if (step.locator && typeof step.locator === 'object') {
    const label = step.locator.title || step.locator.label || step.locator.identifier || step.locator.description || step.locator.role || ''
    return label ? `${step.action}(${truncateText(label, 24)})` : String(step.action || '')
  }
  if (Array.isArray(step.menu_path) && step.menu_path.length > 0) {
    return `menu(${step.menu_path.join('>')})`
  }
  if (typeof step.combo === 'string' && step.combo) {
    return `key(${step.combo})`
  }
  return String(step.action || '')
}

function buildAutoWorkflowName(appName, steps) {
  const labels = steps.map(stepLabel).filter(Boolean)
  const preview = labels.slice(0, 3).join(' -> ')
  const suffix = labels.length > 3 ? ` (+${labels.length - 3})` : ''
  return `${appName || 'App'}: ${preview}${suffix}`
}

function stepSignature(step) {
  if (!step || typeof step !== 'object') return ''
  const loc = step.locator ? locatorKey(step.locator) : ''
  const combo = memoryKey(step.combo || '')
  const menu = Array.isArray(step.menu_path) ? step.menu_path.map(memoryKey).join('>') : ''
  return `${step.tool || ''}:${step.action || ''}:${loc}:${combo}:${menu}`
}

function workflowSignature(appKey, steps) {
  return `${appKey}||${steps.map(stepSignature).join(';')}`
}

function trimMemory(record, limit) {
  const entries = Object.entries(record)
  if (entries.length <= limit) return record
  entries.sort((a, b) =>
    String((b[1] && b[1].opened_at) || '').localeCompare(String((a[1] && a[1].opened_at) || '')),
  )
  return Object.fromEntries(entries.slice(0, limit))
}

function trimByUpdatedAt(record, limit) {
  const entries = Object.entries(record)
  if (entries.length <= limit) return record
  entries.sort((a, b) =>
    String((b[1] && b[1].updated_at) || '').localeCompare(String((a[1] && a[1].updated_at) || '')),
  )
  return Object.fromEntries(entries.slice(0, limit))
}

/** Cap by unique app (bundle id), keeping every alias key of the kept apps. */
function trimApps(record, limit) {
  const groups = new Map()
  for (const [key, entry] of Object.entries(record)) {
    const identity = (entry && (entry.bundle_id || entry.name)) || key
    const group = groups.get(identity) || []
    group.push([key, entry])
    groups.set(identity, group)
  }
  if (groups.size <= limit) return record
  const newest = (group) =>
    group.reduce((latest, [, entry]) => {
      const at = String((entry && entry.opened_at) || '')
      return at > latest ? at : latest
    }, '')
  const kept = [...groups.values()]
    .sort((a, b) => newest(b).localeCompare(newest(a)))
    .slice(0, limit)
  return Object.fromEntries(kept.flat())
}

export function defaultHomeDir() {
  return process.env.ANTIGRAVITY_MACOS_HOME
    || join(homedir(), 'Library', 'Application Support', 'antigravity-macos-control')
}

export function defaultMemoryPath() {
  return process.env.ANTIGRAVITY_MACOS_MEMORY || join(defaultHomeDir(), 'memory.json')
}

function emptyMemory() {
  return {
    version: MEMORY_VERSION,
    apps: {},
    urls: {},
    profiles: {},
    elements: {},
    workflows: [],
    recent: [],
    recent_actions: [],
  }
}

export function createMemoryStore(options = {}) {
  const resolvePath = typeof options.getPath === 'function'
    ? options.getPath
    : () => options.filePath || defaultMemoryPath()

  let cache = null
  let cachedPath = ''
  let cachedStamp = ''

  function fileStamp(file) {
    try {
      const st = statSync(file)
      return `${st.mtimeMs}:${st.size}:${st.ino}`
    } catch {
      return ''
    }
  }

  function atomicWriteJson(file, payload) {
    let temp = ''
    try {
      mkdirSync(dirname(file), { recursive: true, mode: 0o700 })
      temp = `${file}.${process.pid}.${Date.now()}.${Math.random().toString(16).slice(2, 8)}.tmp`
      writeFileSync(temp, JSON.stringify(payload), { encoding: 'utf8', mode: 0o600 })
      renameSync(temp, file)
      return true
    } catch {
      if (temp) {
        try { unlinkSync(temp) } catch {}
      }
      return false
    }
  }

  function load() {
    const file = resolvePath()
    const stamp = fileStamp(file)
    if (cache && cachedPath === file && cachedStamp === stamp) {
      return cache
    }
    const fresh = emptyMemory()
    try {
      const parsed = JSON.parse(readFileSync(file, 'utf8'))
      if (parsed && typeof parsed === 'object' && !Array.isArray(parsed)) {
        if (parsed.apps && typeof parsed.apps === 'object' && !Array.isArray(parsed.apps)) {
          fresh.apps = parsed.apps
        }
        if (parsed.urls && typeof parsed.urls === 'object' && !Array.isArray(parsed.urls)) {
          fresh.urls = parsed.urls
        }
        if (parsed.profiles && typeof parsed.profiles === 'object' && !Array.isArray(parsed.profiles)) {
          fresh.profiles = parsed.profiles
        }
        if (parsed.elements && typeof parsed.elements === 'object' && !Array.isArray(parsed.elements)) {
          for (const [k, list] of Object.entries(parsed.elements)) {
            if (Array.isArray(list)) {
              fresh.elements[k] = list.slice(0, MEMORY_ELEMENTS_PER_APP_LIMIT)
            }
          }
        }
        if (Array.isArray(parsed.workflows)) {
          fresh.workflows = parsed.workflows.slice(0, MEMORY_WORKFLOWS_LIMIT)
        }
        if (Array.isArray(parsed.recent)) {
          fresh.recent = parsed.recent.slice(0, MEMORY_RECENT_LIMIT)
        }
        if (Array.isArray(parsed.recent_actions)) {
          fresh.recent_actions = parsed.recent_actions.slice(0, MEMORY_RECENT_ACTIONS_LIMIT)
        }
        for (const entry of Object.values(fresh.urls)) {
          if (entry && typeof entry.url === 'string') entry.url = sanitizeUrl(entry.url)
        }
        for (const entry of fresh.recent) {
          if (entry && entry.action === 'url' && typeof entry.target === 'string') {
            entry.target = sanitizeUrl(entry.target)
          }
        }
      }
    } catch {
      // First run or unreadable/corrupted file: start clean.
    }
    cache = fresh
    cachedPath = file
    cachedStamp = stamp
    return cache
  }

  function save(data = load()) {
    const file = resolvePath()
    const normalized = {
      version: MEMORY_VERSION,
      apps: data && typeof data.apps === 'object' && !Array.isArray(data.apps) ? data.apps : {},
      urls: data && typeof data.urls === 'object' && !Array.isArray(data.urls) ? data.urls : {},
      profiles: data && typeof data.profiles === 'object' && !Array.isArray(data.profiles) ? data.profiles : {},
      elements: data && typeof data.elements === 'object' && !Array.isArray(data.elements) ? data.elements : {},
      workflows: Array.isArray(data?.workflows) ? data.workflows : [],
      recent: Array.isArray(data?.recent) ? data.recent : [],
      recent_actions: Array.isArray(data?.recent_actions) ? data.recent_actions : [],
    }
    if (!atomicWriteJson(file, normalized)) return false
    cache = normalized
    cachedPath = file
    cachedStamp = fileStamp(file)
    return true
  }

  function lookupApp(value) {
    const key = memoryKey(value)
    return key ? load().apps[key] : undefined
  }

  function writeAppMemory(requested, result, { deduplicateTopRecent = false } = {}) {
    if (!result || typeof result !== 'object') return false
    const bundleId = typeof result.bundle_id === 'string' ? result.bundle_id.trim() : ''
    const appName = typeof result.app === 'string'
      ? result.app.trim()
      : (typeof result.name === 'string' ? result.name.trim() : '')
    const path = typeof result.path === 'string' ? result.path.trim() : ''
    if (!bundleId && !path) return false
    if (isRemoteXpcIdentity(bundleId, appName)) return false

    const data = load()
    const now = new Date().toISOString()
    const keys = new Set([memoryKey(requested), memoryKey(appName), memoryKey(bundleId)].filter(Boolean))
    if (keys.size === 0) return false

    for (const key of keys) {
      const previous = data.apps[key] || {}
      data.apps[key] = {
        name: appName || previous.name || (typeof requested === 'string' ? requested : '') || bundleId,
        bundle_id: bundleId || previous.bundle_id || '',
        path: path || previous.path || '',
        hits: (Number(previous.hits) || 0) + 1,
        opened_at: now,
      }
    }
    data.apps = trimApps(data.apps, MEMORY_APPS_LIMIT)

    const targetLabel = appName || (typeof requested === 'string' ? requested : '') || bundleId
    const top = data.recent[0]
    const sameTop = deduplicateTopRecent
      && top
      && top.action === 'app'
      && (
        (bundleId && memoryKey(top.bundle_id) === memoryKey(bundleId))
        || (!bundleId && memoryKey(top.target) === memoryKey(targetLabel))
      )
    if (sameTop) {
      top.at = now
      if (targetLabel) top.target = targetLabel
      if (bundleId) top.bundle_id = bundleId
    } else {
      data.recent.unshift({ action: 'app', target: targetLabel, bundle_id: bundleId, at: now })
      data.recent = data.recent.slice(0, MEMORY_RECENT_LIMIT)
    }
    return save(data)
  }

  function rememberApp(requested, result) {
    return writeAppMemory(requested, result, { deduplicateTopRecent: false })
  }

  function rememberObservedApp(requested, result) {
    return writeAppMemory(requested, result, { deduplicateTopRecent: true })
  }

  function forgetApp(value) {
    const key = memoryKey(value)
    if (!key) return 0
    const data = load()
    let removed = 0
    for (const existing of Object.keys(data.apps)) {
      const entry = data.apps[existing]
      if (existing === key || memoryKey(entry && entry.name) === key || memoryKey(entry && entry.bundle_id) === key) {
        delete data.apps[existing]
        removed += 1
      }
    }
    if (removed > 0) save(data)
    return removed
  }

  function rememberUrl(url, result) {
    const key = urlKey(url)
    if (!key) return false
    const data = load()
    const now = new Date().toISOString()
    const previous = data.urls[key] || {}
    const stored = sanitizeUrl(url)
    data.urls[key] = {
      url: stored,
      default_app: (result && result.default_app) || previous.default_app || '',
      hits: (Number(previous.hits) || 0) + 1,
      opened_at: now,
    }
    data.urls = trimMemory(data.urls, MEMORY_URLS_LIMIT)
    data.recent.unshift({ action: 'url', target: stored, at: now })
    data.recent = data.recent.slice(0, MEMORY_RECENT_LIMIT)
    return save(data)
  }

  function resolveUiAppKey(appOrInfo) {
    if (!appOrInfo) return ''
    if (typeof appOrInfo === 'string') {
      const hit = lookupApp(appOrInfo)
      if (hit && hit.bundle_id) return memoryKey(hit.bundle_id)
      return memoryKey(appOrInfo)
    }
    if (typeof appOrInfo === 'object') {
      const bid = typeof appOrInfo.bundle_id === 'string' ? appOrInfo.bundle_id.trim() : ''
      const name = typeof appOrInfo.app === 'string'
        ? appOrInfo.app.trim()
        : (typeof appOrInfo.name === 'string' ? appOrInfo.name.trim() : '')
      if (isRemoteXpcIdentity(bid, name)) return ''
      if (bid) return memoryKey(bid)
      if (name) {
        const hit = lookupApp(name)
        if (hit && hit.bundle_id) return memoryKey(hit.bundle_id)
        return memoryKey(name)
      }
    }
    return ''
  }

  function lookupAppProfile(appOrBundleId) {
    const data = load()
    const key = resolveUiAppKey(appOrBundleId)
    if (key && data.profiles[key]) return data.profiles[key]
    const rawKey = typeof appOrBundleId === 'string' ? memoryKey(appOrBundleId) : ''
    if (!rawKey) return undefined
    if (data.profiles[rawKey]) return data.profiles[rawKey]
    return Object.values(data.profiles).find((p) => (
      p && (memoryKey(p.app) === rawKey || memoryKey(p.bundle_id) === rawKey)
    ))
  }

  function recordAppProfile(appInfo, metrics = {}) {
    if (!appInfo || typeof appInfo !== 'object') return false
    const bundleId = typeof appInfo.bundle_id === 'string' ? appInfo.bundle_id.trim() : ''
    const appName = typeof appInfo.app === 'string'
      ? appInfo.app.trim()
      : (typeof appInfo.name === 'string' ? appInfo.name.trim() : '')
    if (!bundleId && !appName) return false
    if (isRemoteXpcIdentity(bundleId, appName)) return false

    const key = memoryKey(bundleId || appName)
    if (!key) return false

    const data = load()
    const now = new Date().toISOString()
    const prev = data.profiles[key] || {}
    const prevCount = Number(prev.inspect_count) || 0
    const hasInspectSample = Number.isFinite(metrics.visitedNodes) && metrics.visitedNodes > 0
    const nextCount = hasInspectSample ? prevCount + 1 : prevCount

    let avgVisited = Number(prev.avg_visited_nodes) || 0
    if (hasInspectSample) {
      avgVisited = prevCount > 0
        ? Math.round(((avgVisited * prevCount) + metrics.visitedNodes) / nextCount)
        : Math.round(metrics.visitedNodes)
    }

    const obsDepth = Number.isFinite(metrics.maxObservedDepth)
      ? Math.max(0, Math.min(50, Math.trunc(metrics.maxObservedDepth)))
      : 0
    const maxObservedDepth = Math.max(Number(prev.max_observed_depth) || 0, obsDepth)
    let recommendedMaxDepth = Number(prev.recommended_max_depth) || undefined
    if (maxObservedDepth >= 28) {
      recommendedMaxDepth = Math.min(45, Math.max(30, maxObservedDepth + 4))
    }

    data.profiles[key] = {
      app: appName || prev.app || bundleId,
      bundle_id: bundleId || prev.bundle_id || '',
      needs_enhanced_ax: Boolean(prev.needs_enhanced_ax || metrics.enhancedAxUsed),
      max_observed_depth: maxObservedDepth,
      ...(recommendedMaxDepth ? { recommended_max_depth: recommendedMaxDepth } : {}),
      ...(avgVisited > 0 ? { avg_visited_nodes: avgVisited } : {}),
      ...(prev.has_remote_xpc_panels || metrics.hasRemoteXpcPanels ? { has_remote_xpc_panels: true } : {}),
      inspect_count: nextCount,
      updated_at: now,
    }
    data.profiles = trimByUpdatedAt(data.profiles, MEMORY_PROFILES_LIMIT)
    return save(data)
  }

  function lookupElementHint(appOrBundleId, rawLocator) {
    const key = resolveUiAppKey(appOrBundleId)
    const locKey = locatorKey(rawLocator)
    if (!key || !locKey) return undefined
    const data = load()
    const list = Array.isArray(data.elements[key]) ? data.elements[key] : []
    const exact = list.find((e) => e && e.key === locKey)
    if (exact) return exact
    const clean = sanitizeLocator(rawLocator)
    if (!clean) return undefined
    const wantRole = memoryKey(clean.role || '')
    const wantId = memoryKey(clean.identifier || '')
    if (wantId) {
      return list.find((e) => e && memoryKey(e.role) === wantRole && memoryKey(e.identifier) === wantId)
    }
    const wantTitle = memoryKey(clean.title || clean.label || '')
    if (wantTitle) {
      return list.find((e) => (
        e
        && memoryKey(e.role) === wantRole
        && (memoryKey(e.title) === wantTitle || memoryKey(e.label) === wantTitle)
      ))
    }
    return undefined
  }

  function recordWorkflowEpisodeStep(data, appKey, appName, bundleId, step, now) {
    const prevAction = data.recent_actions[0]
    data.recent_actions.unshift({
      at: now,
      app: appName,
      ...(bundleId ? { bundle_id: bundleId } : {}),
      ...step,
    })
    data.recent_actions = data.recent_actions.slice(0, MEMORY_RECENT_ACTIONS_LIMIT)

    const nowMs = Date.parse(now)
    const prevKey = prevAction ? memoryKey(prevAction.bundle_id || prevAction.app) : ''
    const prevAge = prevAction ? (nowMs - Date.parse(prevAction.at || '')) : Number.POSITIVE_INFINITY
    const prevSameEpisode = Boolean(prevAction && prevKey === appKey && prevAge >= 0 && prevAge <= WORKFLOW_EPISODE_GAP_MS)

    const topWf = data.workflows[0]
    const topWfKey = topWf ? memoryKey(topWf.bundle_id || topWf.app) : ''
    const topWfAge = topWf ? (nowMs - Date.parse(topWf.updated_at || '')) : Number.POSITIVE_INFINITY

    if (
      prevSameEpisode
      && topWf
      && topWf.auto === true
      && topWfKey === appKey
      && Array.isArray(topWf.steps)
      && topWf.steps.length < MEMORY_WORKFLOW_STEPS_LIMIT
      && topWfAge >= 0
      && topWfAge <= WORKFLOW_EPISODE_GAP_MS
    ) {
      topWf.steps.push(step)
      topWf.name = buildAutoWorkflowName(appName, topWf.steps)
      topWf.updated_at = now
      const sig = workflowSignature(appKey, topWf.steps)
      for (let i = data.workflows.length - 1; i >= 1; i -= 1) {
        const w = data.workflows[i]
        if (w && w.auto === true && workflowSignature(memoryKey(w.bundle_id || w.app), w.steps || []) === sig) {
          topWf.hits = (Number(topWf.hits) || 1) + (Number(w.hits) || 1)
          if (w.created_at && (!topWf.created_at || String(w.created_at) < String(topWf.created_at))) {
            topWf.created_at = w.created_at
          }
          data.workflows.splice(i, 1)
        }
      }
      return
    }

    if (prevSameEpisode) {
      const { at: _at, app: _a, bundle_id: _b, ...prevStep } = prevAction
      const newSteps = [prevStep, step]
      const sig = workflowSignature(appKey, newSteps)
      const existingIdx = data.workflows.findIndex((w) => (
        w && w.auto === true && workflowSignature(memoryKey(w.bundle_id || w.app), w.steps || []) === sig
      ))
      if (existingIdx >= 0) {
        const existing = data.workflows.splice(existingIdx, 1)[0]
        existing.hits = (Number(existing.hits) || 1) + 1
        existing.updated_at = now
        data.workflows.unshift(existing)
        return
      }
      data.workflows.unshift({
        id: `wf-${Date.now().toString(36)}-${Math.random().toString(16).slice(2, 6)}`,
        name: buildAutoWorkflowName(appName, newSteps),
        app: appName,
        ...(bundleId ? { bundle_id: bundleId } : {}),
        auto: true,
        steps: newSteps,
        hits: 1,
        created_at: prevAction.at || now,
        updated_at: now,
      })
      data.workflows = data.workflows.slice(0, MEMORY_WORKFLOWS_LIMIT)
    }
  }

  function recordElementInteraction(entry) {
    if (!entry || typeof entry !== 'object') return false
    const bundleId = typeof entry.bundle_id === 'string' ? entry.bundle_id.trim() : ''
    const appName = typeof entry.app === 'string' ? entry.app.trim() : ''
    if (!bundleId && !appName) return false
    if (isRemoteXpcIdentity(bundleId, appName)) return false

    const cleanLoc = sanitizeLocator(entry.locator)
    const locKey = locatorKey(cleanLoc)
    if (!cleanLoc || !locKey) return false

    const appKey = memoryKey(bundleId || appName)
    const data = load()
    const now = new Date().toISOString()
    const list = Array.isArray(data.elements[appKey]) ? data.elements[appKey] : []
    const idx = list.findIndex((e) => e && e.key === locKey)
    const prev = idx >= 0 ? list[idx] : {}
    if (idx >= 0) list.splice(idx, 1)

    const updatedElem = {
      key: locKey,
      ...cleanLoc,
      ...(typeof entry.window_title === 'string' && entry.window_title.trim()
        ? { window_title: truncateText(entry.window_title, 80) }
        : (prev.window_title ? { window_title: prev.window_title } : {})),
      last_action: String(entry.action || 'press'),
      last_method: String(entry.method || ''),
      needs_fallback_click: entry.needsFallbackClick === true
        ? true
        : (entry.needsFallbackClick === false ? false : Boolean(prev.needs_fallback_click)),
      hits: (Number(prev.hits) || 0) + 1,
      last_used_at: now,
    }
    list.unshift(updatedElem)
    data.elements[appKey] = list.slice(0, MEMORY_ELEMENTS_PER_APP_LIMIT)

    const appKeys = Object.keys(data.elements)
    if (appKeys.length > MEMORY_PROFILES_LIMIT) {
      appKeys.sort((a, b) => {
        const atA = String(data.elements[a]?.[0]?.last_used_at || '')
        const atB = String(data.elements[b]?.[0]?.last_used_at || '')
        return atB.localeCompare(atA)
      })
      for (const drop of appKeys.slice(MEMORY_PROFILES_LIMIT)) {
        delete data.elements[drop]
      }
    }

    const step = {
      tool: 'macos_element',
      action: String(entry.action || 'press'),
      method: String(entry.method || ''),
      locator: cleanLoc,
      ...(updatedElem.needs_fallback_click ? { needs_fallback_click: true } : {}),
    }
    recordWorkflowEpisodeStep(data, appKey, appName || bundleId, bundleId, step, now)
    return save(data)
  }

  /**
   * Record a non-sensitive targeted control step (`menu.click`, `key.press`, `window.action`).
   * Never records plaintext `text.type` or `text.set` payloads.
   */
  function recordControlAction(entry) {
    if (!entry || typeof entry !== 'object') return false
    const bundleId = typeof entry.bundle_id === 'string' ? entry.bundle_id.trim() : ''
    const appName = typeof entry.app === 'string' ? entry.app.trim() : ''
    if (!bundleId && !appName) return false
    if (isRemoteXpcIdentity(bundleId, appName)) return false

    const action = typeof entry.action === 'string' ? entry.action : ''
    if (!['menu.click', 'key.press', 'window.action'].includes(action)) return false

    const step = {
      tool: 'macos_control',
      action,
      ...(typeof entry.method === 'string' && entry.method ? { method: entry.method } : {}),
      ...(typeof entry.combo === 'string' && entry.combo ? { combo: truncateText(entry.combo, 40) } : {}),
      ...(Array.isArray(entry.menu_path) && entry.menu_path.length > 0
        ? { menu_path: entry.menu_path.slice(0, 6).map((s) => truncateText(String(s), 48)) }
        : {}),
      ...(typeof entry.window_action === 'string' && entry.window_action ? { window_action: entry.window_action } : {}),
      ...(entry.remoteXpcUsed ? { remote_xpc: true } : {}),
    }

    const appKey = memoryKey(bundleId || appName)
    const data = load()
    const now = new Date().toISOString()
    recordWorkflowEpisodeStep(data, appKey, appName || bundleId, bundleId, step, now)
    return save(data)
  }

  function saveWorkflow(spec) {
    if (!spec || typeof spec !== 'object') throw new Error('workflow specification object is required')
    const name = truncateText(spec.name, 80)
    if (!name) throw new Error('workflow name is required')
    if (!Array.isArray(spec.steps) || spec.steps.length === 0) {
      throw new Error('workflow steps must be a non-empty array')
    }
    const bundleId = typeof spec.bundle_id === 'string' ? spec.bundle_id.trim() : ''
    const appName = typeof spec.app === 'string' ? spec.app.trim() : ''
    const cleanSteps = spec.steps.slice(0, MEMORY_WORKFLOW_STEPS_LIMIT).map((s) => {
      const out = {
        tool: typeof s?.tool === 'string' ? s.tool : 'macos_element',
        action: typeof s?.action === 'string' ? s.action : 'press',
      }
      const loc = sanitizeLocator(s?.locator)
      if (loc) out.locator = loc
      if (typeof s?.combo === 'string' && s.combo) out.combo = truncateText(s.combo, 40)
      if (Array.isArray(s?.menu_path) && s.menu_path.length > 0) {
        out.menu_path = s.menu_path.slice(0, 6).map((m) => truncateText(String(m), 48))
      }
      if (typeof s?.method === 'string' && s.method) out.method = s.method
      if (s?.needs_fallback_click === true) out.needs_fallback_click = true
      return out
    })

    const data = load()
    const now = new Date().toISOString()
    const nameKey = memoryKey(name)
    const idx = data.workflows.findIndex((w) => w && memoryKey(w.name) === nameKey)
    const prev = idx >= 0 ? data.workflows[idx] : null
    if (idx >= 0) data.workflows.splice(idx, 1)

    const record = {
      id: prev?.id || `wf-${Date.now().toString(36)}-${Math.random().toString(16).slice(2, 6)}`,
      name,
      ...(typeof spec.description === 'string' && spec.description.trim()
        ? { description: truncateText(spec.description, 160) }
        : {}),
      ...(appName ? { app: appName } : {}),
      ...(bundleId ? { bundle_id: bundleId } : {}),
      auto: false,
      steps: cleanSteps,
      hits: (Number(prev?.hits) || 0) + 1,
      created_at: prev?.created_at || now,
      updated_at: now,
    }
    data.workflows.unshift(record)
    data.workflows = data.workflows.slice(0, MEMORY_WORKFLOWS_LIMIT)
    save(data)
    return record
  }

  function listApps() {
    const unique = new Map()
    for (const entry of Object.values(load().apps)) {
      if (!entry || typeof entry !== 'object') continue
      const key = entry.bundle_id || entry.name || ''
      if (!key) continue
      const previous = unique.get(key)
      if (!previous || String(entry.opened_at) > String(previous.opened_at)) unique.set(key, entry)
    }
    return [...unique.values()].sort((a, b) => String(b.opened_at).localeCompare(String(a.opened_at)))
  }

  function listUrls() {
    return Object.values(load().urls).sort((a, b) => String(b.opened_at).localeCompare(String(a.opened_at)))
  }

  function listUi(filterRaw = '', limit = 25) {
    const data = load()
    const filterKey = memoryKey(filterRaw)
    const resolvedFilterKey = filterKey ? resolveUiAppKey(filterRaw) : ''
    const matchesAppFilter = (appName, bundleId, key = '') => {
      if (!filterKey) return true
      const a = memoryKey(appName || '')
      const b = memoryKey(bundleId || '')
      const k = memoryKey(key || '')
      return a === filterKey
        || b === filterKey
        || k === filterKey
        || (resolvedFilterKey && (b === resolvedFilterKey || k === resolvedFilterKey))
        || (a && a.includes(filterKey))
    }

    const profiles = Object.entries(data.profiles)
      .filter(([k, p]) => p && matchesAppFilter(p.app, p.bundle_id, k))
      .map(([, p]) => p)
      .sort((a, b) => String(b.updated_at || '').localeCompare(String(a.updated_at || '')))

    const flatElements = []
    for (const [appKey, list] of Object.entries(data.elements)) {
      if (!Array.isArray(list)) continue
      const prof = data.profiles[appKey]
      if (!matchesAppFilter(prof?.app || '', prof?.bundle_id || appKey, appKey)) continue
      for (const el of list) {
        if (!el || typeof el !== 'object') continue
        flatElements.push({
          app: prof?.app || appKey,
          ...(prof?.bundle_id ? { bundle_id: prof.bundle_id } : (appKey.includes('.') ? { bundle_id: appKey } : {})),
          ...el,
        })
      }
    }
    flatElements.sort((a, b) => String(b.last_used_at || '').localeCompare(String(a.last_used_at || '')))

    const workflows = data.workflows.filter((w) => (
      w && (matchesAppFilter(w.app, w.bundle_id) || (filterKey && memoryKey(w.name).includes(filterKey)))
    ))

    const recentActions = data.recent_actions.filter((a) => (
      a && matchesAppFilter(a.app, a.bundle_id)
    ))

    const totalElements = Object.values(data.elements).reduce((sum, l) => sum + (Array.isArray(l) ? l.length : 0), 0)

    return {
      profiles: profiles.slice(0, limit),
      elements: flatElements.slice(0, limit),
      workflows: workflows.slice(0, limit),
      recent_actions: recentActions.slice(0, limit),
      counts: {
        profiles: Object.keys(data.profiles).length,
        elements: totalElements,
        workflows: data.workflows.length,
        recent_actions: data.recent_actions.length,
      },
    }
  }

  const HINTABLE_ACTIONS = new Set([
    'app.open',
    'app.activate',
    'app.quit',
    'menu.click',
    'window.action',
    'window.move',
    'window.resize',
    'window.list.ax',
    'ax.info',
  ])

  function applyMemoryHint(action, args, request) {
    if (!HINTABLE_ACTIONS.has(action)) return false
    if (
      typeof args.app !== 'string'
      || args.bundle_id !== undefined
      || args.app_path !== undefined
      || args.pid !== undefined
    ) {
      return false
    }
    const hit = lookupApp(args.app)
    if (!hit) return false
    if (typeof hit.bundle_id === 'string' && hit.bundle_id.length > 0) {
      request.args.bundle_id = hit.bundle_id
      delete request.args.name
      return true
    }
    if (action === 'app.open' && typeof hit.path === 'string' && hit.path.length > 0) {
      request.args.path = hit.path
      delete request.args.name
      return true
    }
    return false
  }

  function executeAction(action, args = {}) {
    const started = process.hrtime.bigint()
    let result
    if (action === 'memory.list') {
      const rawLimit = Number(args.limit)
      const limit = Number.isFinite(rawLimit) ? Math.max(1, Math.min(100, Math.trunc(rawLimit))) : 25
      const filterRaw = typeof args.app === 'string' && args.app.trim()
        ? args.app.trim()
        : (typeof args.bundle_id === 'string' && args.bundle_id.trim()
            ? args.bundle_id.trim()
            : (typeof args.target === 'string' ? args.target.trim() : ''))
      const filterKey = memoryKey(filterRaw)
      const resolvedKey = filterKey ? resolveUiAppKey(filterRaw) : ''

      const allApps = listApps()
      const allUrls = listUrls()
      const allRecent = load().recent
      const apps = filterKey
        ? allApps.filter((a) => (
            memoryKey(a.name) === filterKey
            || memoryKey(a.bundle_id) === filterKey
            || (resolvedKey && memoryKey(a.bundle_id) === resolvedKey)
            || memoryKey(a.name).includes(filterKey)
          ))
        : allApps
      const urls = filterKey
        ? allUrls.filter((u) => urlKey(u.url) === urlKey(filterRaw) || memoryKey(u.url).includes(filterKey))
        : allUrls
      const recent = filterKey
        ? allRecent.filter((r) => (
            memoryKey(r.target).includes(filterKey)
            || memoryKey(r.bundle_id) === filterKey
            || (resolvedKey && memoryKey(r.bundle_id) === resolvedKey)
          ))
        : allRecent
      const uiSummary = listUi(filterRaw, limit)
      result = {
        apps: apps.slice(0, limit),
        urls: urls.slice(0, limit),
        profiles: uiSummary.profiles,
        elements: uiSummary.elements,
        workflows: uiSummary.workflows,
        recent: recent.slice(0, limit),
        recent_actions: uiSummary.recent_actions,
        stats: {
          apps: allApps.length,
          urls: allUrls.length,
          profiles: uiSummary.counts.profiles,
          elements: uiSummary.counts.elements,
          workflows: uiSummary.counts.workflows,
          recent: allRecent.length,
          recent_actions: uiSummary.counts.recent_actions,
          file: resolvePath(),
        },
      }
    } else if (action === 'memory.forget') {
      const raw = typeof args.target === 'string' ? args.target : ''
      const key = memoryKey(raw)
      if (!key) throw new Error('target is required for memory.forget (app name, bundle id, URL host, or workflow name)')
      const host = urlKey(raw)
      const data = load()
      const matchedKeys = new Set([key])
      let removed = 0
      for (const existing of Object.keys(data.apps)) {
        const entry = data.apps[existing]
        if (existing === key || memoryKey(entry && entry.name) === key || memoryKey(entry && entry.bundle_id) === key) {
          if (entry && entry.bundle_id) matchedKeys.add(memoryKey(entry.bundle_id))
          if (entry && entry.name) matchedKeys.add(memoryKey(entry.name))
          delete data.apps[existing]
          removed += 1
        }
      }
      let uiRemoved = 0
      for (const existing of Object.keys(data.profiles)) {
        const p = data.profiles[existing]
        if (
          matchedKeys.has(existing)
          || matchedKeys.has(memoryKey(p && p.app))
          || matchedKeys.has(memoryKey(p && p.bundle_id))
        ) {
          if (p && p.bundle_id) matchedKeys.add(memoryKey(p.bundle_id))
          if (p && p.app) matchedKeys.add(memoryKey(p.app))
          delete data.profiles[existing]
          uiRemoved += 1
        }
      }
      for (const existing of Object.keys(data.urls)) {
        const entry = data.urls[existing]
        if (existing === host || existing === key || urlKey(entry && entry.url) === host) {
          delete data.urls[existing]
          removed += 1
        }
      }
      const before = data.recent.length
      data.recent = data.recent.filter((entry) => {
        if (matchedKeys.has(memoryKey(entry && entry.target)) || matchedKeys.has(memoryKey(entry && entry.bundle_id))) return false
        if (entry && entry.action === 'url' && urlKey(entry.target) === host) return false
        return true
      })
      const recentRemoved = before - data.recent.length

      for (const existing of Object.keys(data.elements)) {
        if (matchedKeys.has(existing)) {
          uiRemoved += Array.isArray(data.elements[existing]) ? data.elements[existing].length : 1
          delete data.elements[existing]
        }
      }
      const wfBefore = data.workflows.length
      data.workflows = data.workflows.filter((w) => {
        if (!w) return false
        if (matchedKeys.has(memoryKey(w.bundle_id)) || matchedKeys.has(memoryKey(w.app))) return false
        if (memoryKey(w.name) === key || memoryKey(w.id) === key) return false
        return true
      })
      uiRemoved += wfBefore - data.workflows.length

      const raBefore = data.recent_actions.length
      data.recent_actions = data.recent_actions.filter((a) => (
        a && !matchedKeys.has(memoryKey(a.bundle_id)) && !matchedKeys.has(memoryKey(a.app))
      ))
      uiRemoved += raBefore - data.recent_actions.length

      if (removed > 0 || recentRemoved > 0 || uiRemoved > 0) save(data)
      result = { removed, recent_removed: recentRemoved, ui_removed: uiRemoved, target: raw }
    } else if (action === 'memory.clear') {
      save(emptyMemory())
      result = { cleared: true }
    } else {
      throw new Error(`unknown memory action: ${String(action)}`)
    }
    return {
      ok: true,
      action,
      tool: 'memory',
      method: 'json',
      latency_ms: Math.round(Number(process.hrtime.bigint() - started) / 1000) / 1000,
      result,
    }
  }

  function recordBatchMemory(args, result) {
    if (!Array.isArray(args.ops) || !result || !Array.isArray(result.results)) return
    for (let index = 0; index < args.ops.length && index < result.results.length; index += 1) {
      const op = args.ops[index]
      const entry = result.results[index]
      if (!op || typeof op !== 'object' || !entry || entry.ok !== true) continue
      const opResult = entry.result && typeof entry.result === 'object' ? entry.result : {}
      if (op.action === 'app.open' || op.action === 'app.activate') {
        const target = typeof op.app === 'string' ? op.app : (op.bundle_id || op.app_path || '')
        if (target) rememberApp(target, opResult)
      } else if (op.action === 'browser.open' && typeof op.url === 'string') {
        rememberUrl(op.url, opResult)
      } else if (['menu.click', 'window.action', 'window.move', 'window.resize', 'window.list.ax', 'ax.info'].includes(op.action)) {
        const target = typeof op.app === 'string' ? op.app : (op.bundle_id || opResult.app || '')
        const merged = {
          ...opResult,
          app: opResult.app || op.app || '',
          bundle_id: opResult.bundle_id || op.bundle_id || '',
        }
        if ((target || merged.bundle_id) && (merged.bundle_id || merged.path)) {
          rememberObservedApp(target, merged)
        }
        if (op.action === 'menu.click' && Array.isArray(op.menu_path)) {
          recordControlAction({
            app: merged.app,
            bundle_id: merged.bundle_id,
            action: 'menu.click',
            method: entry.method || '',
            menu_path: op.menu_path,
          })
        } else if (op.action === 'window.action' && typeof op.window_action === 'string') {
          recordControlAction({
            app: merged.app,
            bundle_id: merged.bundle_id,
            action: 'window.action',
            method: entry.method || '',
            window_action: op.window_action,
          })
        }
      }
    }
  }

  function stats() {
    const data = load()
    const totalElements = Object.values(data.elements).reduce((sum, l) => sum + (Array.isArray(l) ? l.length : 0), 0)
    return {
      apps: listApps().length,
      urls: listUrls().length,
      profiles: Object.keys(data.profiles).length,
      elements: totalElements,
      workflows: data.workflows.length,
      recent: data.recent.length,
      recent_actions: data.recent_actions.length,
      file: resolvePath(),
    }
  }

  function resetCache() {
    cache = null
    cachedPath = ''
    cachedStamp = ''
  }

  return {
    path: resolvePath,
    load,
    save,
    lookupApp,
    rememberApp,
    rememberObservedApp,
    forgetApp,
    rememberUrl,
    lookupAppProfile,
    recordAppProfile,
    lookupElementHint,
    recordElementInteraction,
    recordControlAction,
    saveWorkflow,
    listApps,
    listUrls,
    listUi,
    applyMemoryHint,
    executeAction,
    recordBatchMemory,
    stats,
    resetCache,
  }
}
