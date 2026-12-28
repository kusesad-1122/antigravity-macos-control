/**
 * Unified, plugin-owned persistent target & UI memory store (`memory.json`, mode 0600).
 * Uses zero-exception stat checks, O_EXCL atomic writes, cached directory creation,
 * batched batch-memory writes, and never persists typed text, AXValue, or URL queries.
 */

import { closeSync, constants, fstatSync, mkdirSync, openSync, readFileSync, renameSync, statSync, unlinkSync, writeSync } from 'node:fs'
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

const HINTABLE_ACTIONS = new Set(['app.open', 'app.activate', 'app.quit', 'menu.click', 'window.action', 'window.move', 'window.resize', 'window.list.ax', 'ax.info'])
const OBSERVED_BATCH_ACTIONS = new Set(['menu.click', 'window.action', 'window.move', 'window.resize', 'window.list.ax', 'ax.info'])

export const memoryKey = (v) => (typeof v === 'string' ? v.trim().toLowerCase() : '')
export const urlKey = (v) => { try { return new URL(String(v)).host.toLowerCase() } catch { return memoryKey(v) } }
export const sanitizeUrl = (v) => { try { const u = new URL(String(v)); return `${u.origin}${u.pathname}` } catch { return String(v).split('?')[0].split('#')[0] } }
export const defaultHomeDir = () => process.env.ANTIGRAVITY_MACOS_HOME || join(homedir(), 'Library', 'Application Support', 'antigravity-macos-control')
export const defaultMemoryPath = () => process.env.ANTIGRAVITY_MACOS_MEMORY || join(defaultHomeDir(), 'memory.json')

const isObj = (v) => Boolean(v && typeof v === 'object' && !Array.isArray(v))
const trunc = (v, max = 80) => { if (typeof v !== 'string') return ''; const t = v.trim(); return t.length <= max ? t : `${t.slice(0, max)}…` }
const isRemoteXpc = (bid, name = '') => {
  const b = memoryKey(bid), n = memoryKey(name)
  return b.includes('.xpc.') || b.endsWith('viewservice') || b.includes('openandsavepanelservice') || n.includes('open and save panel service') || n.includes('view service')
}
const extractIdentity = (obj) => {
  const bundleId = typeof obj?.bundle_id === 'string' ? obj.bundle_id.trim() : ''
  const appName = typeof obj?.app === 'string' ? obj.app.trim() : (typeof obj?.name === 'string' ? obj.name.trim() : '')
  const path = typeof obj?.path === 'string' ? obj.path.trim() : ''
  return { bundleId, appName, path }
}

export function sanitizeLocator(raw) {
  if (!isObj(raw)) return null
  const loc = {}
  for (const [k, max] of [['role', 48], ['subrole', 48], ['title', 80], ['label', 80], ['description', 80], ['identifier', 80]]) {
    const val = trunc(raw[k], max)
    if (!val) continue
    if (k === 'label' && val === loc.title) continue
    if (k === 'description' && (val === loc.title || val === loc.label)) continue
    loc[k] = val
  }
  if (Number.isFinite(raw.depth) && raw.depth >= 0) loc.depth = Math.trunc(raw.depth)
  return (loc.role || loc.title || loc.label || loc.description || loc.identifier) ? loc : null
}

export function locatorKey(locator) {
  const loc = sanitizeLocator(locator)
  if (!loc) return ''
  const role = memoryKey(loc.role || ''), id = memoryKey(loc.identifier || '')
  if (id) return `${role}|id:${id}`
  const t = memoryKey(loc.title || ''), l = memoryKey(loc.label || ''), d = memoryKey(loc.description || '')
  return (t || l || d) ? `${role}|t:${t}|l:${l}|d:${d}` : ''
}

const stepLabel = (s) => {
  if (!s || typeof s !== 'object') return ''
  if (isObj(s.locator)) {
    const lbl = s.locator.title || s.locator.label || s.locator.identifier || s.locator.description || s.locator.role || ''
    return lbl ? `${s.action}(${trunc(lbl, 24)})` : String(s.action || '')
  }
  if (Array.isArray(s.menu_path) && s.menu_path.length) return `menu(${s.menu_path.join('>')})`
  if (typeof s.combo === 'string' && s.combo) return `key(${s.combo})`
  return String(s.action || '')
}
const autoWfName = (app, steps) => {
  const labels = steps.map(stepLabel).filter(Boolean)
  return `${app || 'App'}: ${labels.slice(0, 3).join(' -> ')}${labels.length > 3 ? ` (+${labels.length - 3})` : ''}`
}
const wfSig = (appKey, steps) => `${appKey}||${steps.map((s) => `${s?.tool || ''}:${s?.action || ''}:${s?.locator ? locatorKey(s.locator) : ''}:${memoryKey(s?.combo || '')}:${Array.isArray(s?.menu_path) ? s.menu_path.map(memoryKey).join('>') : ''}`).join(';')}`
const trimRecord = (rec, limit, field) => {
  const entries = Object.entries(rec)
  return entries.length <= limit ? rec : Object.fromEntries(entries.sort((a, b) => String(b[1]?.[field] || '').localeCompare(String(a[1]?.[field] || ''))).slice(0, limit))
}
const trimApps = (rec, limit) => {
  const groups = new Map()
  for (const [k, e] of Object.entries(rec)) { const id = e?.bundle_id || e?.name || k; const g = groups.get(id); if (g) g.push([k, e]); else groups.set(id, [[k, e]]) }
  if (groups.size <= limit) return rec
  const newest = (g) => g.reduce((lat, [, e]) => (String(e?.opened_at || '') > lat ? String(e.opened_at) : lat), '')
  return Object.fromEntries([...groups.values()].sort((a, b) => newest(b).localeCompare(newest(a))).slice(0, limit).flat())
}
const emptyMemory = () => ({ version: MEMORY_VERSION, apps: {}, urls: {}, profiles: {}, elements: {}, workflows: [], recent: [], recent_actions: [] })

export function createMemoryStore(options = {}) {
  const resolvePath = typeof options.getPath === 'function' ? options.getPath : () => options.filePath || defaultMemoryPath()
  let cache = null, cachedPath = '', cachedStamp = '', ensuredDir = ''

  const fileStamp = (file) => { const st = statSync(file, { throwIfNoEntry: false }); return st ? `${st.mtimeMs}:${st.size}:${st.ino}` : '' }

  function atomicWriteJson(file, payload) {
    let temp = '', fd = -1
    try {
      const dir = dirname(file)
      if (ensuredDir !== dir) { mkdirSync(dir, { recursive: true, mode: 0o700 }); ensuredDir = dir }
      temp = `${file}.${process.pid}.${Date.now()}.${Math.random().toString(16).slice(2, 8)}.tmp`
      fd = openSync(temp, constants.O_WRONLY | constants.O_CREAT | constants.O_EXCL, 0o600)
      writeSync(fd, JSON.stringify(payload), 0, 'utf8')
      const st = fstatSync(fd)
      closeSync(fd); fd = -1
      renameSync(temp, file)
      return `${st.mtimeMs}:${st.size}:${st.ino}`
    } catch {
      if (fd >= 0) try { closeSync(fd) } catch {}
      if (temp) try { unlinkSync(temp) } catch {}
      return null
    }
  }

  function load() {
    const file = resolvePath(), stamp = fileStamp(file)
    if (cache && cachedPath === file && cachedStamp === stamp) return cache
    const fresh = emptyMemory()
    if (stamp) {
      try {
        const p = JSON.parse(readFileSync(file, 'utf8'))
        if (isObj(p)) {
          for (const k of ['apps', 'urls', 'profiles']) if (isObj(p[k])) fresh[k] = p[k]
          if (isObj(p.elements)) for (const [k, l] of Object.entries(p.elements)) if (Array.isArray(l)) fresh.elements[k] = l.slice(0, MEMORY_ELEMENTS_PER_APP_LIMIT)
          if (Array.isArray(p.workflows)) fresh.workflows = p.workflows.slice(0, MEMORY_WORKFLOWS_LIMIT)
          if (Array.isArray(p.recent)) fresh.recent = p.recent.slice(0, MEMORY_RECENT_LIMIT)
          if (Array.isArray(p.recent_actions)) fresh.recent_actions = p.recent_actions.slice(0, MEMORY_RECENT_ACTIONS_LIMIT)
          for (const e of Object.values(fresh.urls)) if (typeof e?.url === 'string') e.url = sanitizeUrl(e.url)
          for (const e of fresh.recent) if (e?.action === 'url' && typeof e.target === 'string') e.target = sanitizeUrl(e.target)
        }
      } catch {}
    }
    cache = fresh; cachedPath = file; cachedStamp = stamp
    return cache
  }

  function save(data = load()) {
    const file = resolvePath()
    const normalized = {
      version: MEMORY_VERSION,
      apps: isObj(data?.apps) ? data.apps : {}, urls: isObj(data?.urls) ? data.urls : {},
      profiles: isObj(data?.profiles) ? data.profiles : {}, elements: isObj(data?.elements) ? data.elements : {},
      workflows: Array.isArray(data?.workflows) ? data.workflows : [], recent: Array.isArray(data?.recent) ? data.recent : [],
      recent_actions: Array.isArray(data?.recent_actions) ? data.recent_actions : [],
    }
    const newStamp = atomicWriteJson(file, normalized)
    if (newStamp === null) return false
    cache = normalized; cachedPath = file; cachedStamp = newStamp
    return true
  }

  const lookupApp = (value, data = load()) => { const k = memoryKey(value); return k ? data.apps[k] : undefined }

  function mutateApp(data, requested, result, dedupeTop = false) {
    if (!result || typeof result !== 'object') return false
    const { bundleId, appName, path } = extractIdentity(result)
    if ((!bundleId && !path) || isRemoteXpc(bundleId, appName)) return false
    const keys = new Set([memoryKey(requested), memoryKey(appName), memoryKey(bundleId)].filter(Boolean))
    if (!keys.size) return false
    const now = new Date().toISOString()
    for (const k of keys) {
      const prev = data.apps[k] || {}
      data.apps[k] = { name: appName || prev.name || (typeof requested === 'string' ? requested : '') || bundleId, bundle_id: bundleId || prev.bundle_id || '', path: path || prev.path || '', hits: (Number(prev.hits) || 0) + 1, opened_at: now }
    }
    data.apps = trimApps(data.apps, MEMORY_APPS_LIMIT)
    const label = appName || (typeof requested === 'string' ? requested : '') || bundleId, top = data.recent[0]
    if (dedupeTop && top?.action === 'app' && ((bundleId && memoryKey(top.bundle_id) === memoryKey(bundleId)) || (!bundleId && memoryKey(top.target) === memoryKey(label)))) {
      top.at = now; if (label) top.target = label; if (bundleId) top.bundle_id = bundleId
    } else {
      data.recent.unshift({ action: 'app', target: label, bundle_id: bundleId, at: now })
      if (data.recent.length > MEMORY_RECENT_LIMIT) data.recent.length = MEMORY_RECENT_LIMIT
    }
    return true
  }

  const rememberApp = (req, res) => { const d = load(); return mutateApp(d, req, res) ? save(d) : false }
  const rememberObservedApp = (req, res) => { const d = load(); return mutateApp(d, req, res, true) ? save(d) : false }

  function forgetApp(value) {
    const key = memoryKey(value)
    if (!key) return 0
    const data = load(); let removed = 0
    for (const k of Object.keys(data.apps)) {
      const e = data.apps[k]
      if (k === key || memoryKey(e?.name) === key || memoryKey(e?.bundle_id) === key) { delete data.apps[k]; removed += 1 }
    }
    if (removed > 0) save(data)
    return removed
  }

  function mutateUrl(data, url, result) {
    const key = urlKey(url)
    if (!key) return false
    const now = new Date().toISOString(), prev = data.urls[key] || {}, stored = sanitizeUrl(url)
    data.urls[key] = { url: stored, default_app: result?.default_app || prev.default_app || '', hits: (Number(prev.hits) || 0) + 1, opened_at: now }
    data.urls = trimRecord(data.urls, MEMORY_URLS_LIMIT, 'opened_at')
    data.recent.unshift({ action: 'url', target: stored, at: now })
    if (data.recent.length > MEMORY_RECENT_LIMIT) data.recent.length = MEMORY_RECENT_LIMIT
    return true
  }
  const rememberUrl = (url, res) => { const d = load(); return mutateUrl(d, url, res) ? save(d) : false }

  function resolveUiAppKey(appOrInfo, data = load()) {
    if (!appOrInfo) return ''
    if (typeof appOrInfo === 'string') return memoryKey(lookupApp(appOrInfo, data)?.bundle_id || appOrInfo)
    if (typeof appOrInfo === 'object') {
      const { bundleId, appName } = extractIdentity(appOrInfo)
      if (isRemoteXpc(bundleId, appName)) return ''
      return bundleId ? memoryKey(bundleId) : (appName ? memoryKey(lookupApp(appName, data)?.bundle_id || appName) : '')
    }
    return ''
  }

  function lookupAppProfile(appOrBid) {
    const data = load(), key = resolveUiAppKey(appOrBid, data)
    if (key && data.profiles[key]) return data.profiles[key]
    const rawKey = typeof appOrBid === 'string' ? memoryKey(appOrBid) : ''
    return rawKey ? (data.profiles[rawKey] || Object.values(data.profiles).find((p) => p && (memoryKey(p.app) === rawKey || memoryKey(p.bundle_id) === rawKey))) : undefined
  }

  function recordAppProfile(appInfo, metrics = {}) {
    if (!appInfo || typeof appInfo !== 'object') return false
    const { bundleId, appName } = extractIdentity(appInfo), key = memoryKey(bundleId || appName)
    if (!key || isRemoteXpc(bundleId, appName)) return false
    const data = load(), prev = data.profiles[key] || {}, prevCount = Number(prev.inspect_count) || 0
    const hasSample = Number.isFinite(metrics.visitedNodes) && metrics.visitedNodes > 0
    const nextCount = hasSample ? prevCount + 1 : prevCount
    const avgVisited = hasSample ? Math.round((((Number(prev.avg_visited_nodes) || 0) * prevCount) + metrics.visitedNodes) / nextCount) : (Number(prev.avg_visited_nodes) || 0)
    const maxObs = Math.max(Number(prev.max_observed_depth) || 0, Number.isFinite(metrics.maxObservedDepth) ? Math.max(0, Math.min(50, Math.trunc(metrics.maxObservedDepth))) : 0)
    const recDepth = maxObs >= 28 ? Math.min(45, Math.max(30, maxObs + 4)) : (Number(prev.recommended_max_depth) || undefined)
    data.profiles[key] = {
      app: appName || prev.app || bundleId, bundle_id: bundleId || prev.bundle_id || '',
      needs_enhanced_ax: Boolean(prev.needs_enhanced_ax || metrics.enhancedAxUsed), max_observed_depth: maxObs,
      ...(recDepth ? { recommended_max_depth: recDepth } : {}), ...(avgVisited > 0 ? { avg_visited_nodes: avgVisited } : {}),
      ...(prev.has_remote_xpc_panels || metrics.hasRemoteXpcPanels ? { has_remote_xpc_panels: true } : {}),
      inspect_count: nextCount, updated_at: new Date().toISOString(),
    }
    data.profiles = trimRecord(data.profiles, MEMORY_PROFILES_LIMIT, 'updated_at')
    return save(data)
  }

  function lookupElementHint(appOrBid, rawLoc) {
    const data = load(), key = resolveUiAppKey(appOrBid, data), locKey = locatorKey(rawLoc)
    if (!key || !locKey) return undefined
    const list = Array.isArray(data.elements[key]) ? data.elements[key] : []
    const exact = list.find((e) => e?.key === locKey)
    if (exact) return exact
    const clean = sanitizeLocator(rawLoc)
    if (!clean) return undefined
    const role = memoryKey(clean.role || ''), id = memoryKey(clean.identifier || ''), title = memoryKey(clean.title || clean.label || '')
    if (id) return list.find((e) => e && memoryKey(e.role) === role && memoryKey(e.identifier) === id)
    return title ? list.find((e) => e && memoryKey(e.role) === role && (memoryKey(e.title) === title || memoryKey(e.label) === title)) : undefined
  }

  function recordEpisodeStep(data, appKey, appName, bundleId, step, now) {
    const prevAction = data.recent_actions[0]
    data.recent_actions.unshift({ at: now, app: appName, ...(bundleId ? { bundle_id: bundleId } : {}), ...step })
    if (data.recent_actions.length > MEMORY_RECENT_ACTIONS_LIMIT) data.recent_actions.length = MEMORY_RECENT_ACTIONS_LIMIT
    const nowMs = Date.parse(now), prevAge = prevAction ? nowMs - Date.parse(prevAction.at || '') : Infinity
    if (!(prevAction && memoryKey(prevAction.bundle_id || prevAction.app) === appKey && prevAge >= 0 && prevAge <= WORKFLOW_EPISODE_GAP_MS)) return

    const topWf = data.workflows[0], topAge = topWf ? nowMs - Date.parse(topWf.updated_at || '') : Infinity
    if (topWf?.auto === true && memoryKey(topWf.bundle_id || topWf.app) === appKey && Array.isArray(topWf.steps) && topWf.steps.length < MEMORY_WORKFLOW_STEPS_LIMIT && topAge >= 0 && topAge <= WORKFLOW_EPISODE_GAP_MS) {
      topWf.steps.push(step); topWf.name = autoWfName(appName, topWf.steps); topWf.updated_at = now
      const sig = wfSig(appKey, topWf.steps)
      for (let i = data.workflows.length - 1; i >= 1; i -= 1) {
        const w = data.workflows[i]
        if (w?.auto === true && wfSig(memoryKey(w.bundle_id || w.app), w.steps || []) === sig) {
          topWf.hits = (Number(topWf.hits) || 1) + (Number(w.hits) || 1)
          if (w.created_at && (!topWf.created_at || String(w.created_at) < String(topWf.created_at))) topWf.created_at = w.created_at
          data.workflows.splice(i, 1)
        }
      }
      return
    }
    const { at: _at, app: _a, bundle_id: _b, ...prevStep } = prevAction
    const newSteps = [prevStep, step], sig = wfSig(appKey, newSteps)
    const idx = data.workflows.findIndex((w) => w?.auto === true && wfSig(memoryKey(w.bundle_id || w.app), w.steps || []) === sig)
    if (idx >= 0) {
      const [ex] = data.workflows.splice(idx, 1)
      ex.hits = (Number(ex.hits) || 1) + 1; ex.updated_at = now; data.workflows.unshift(ex); return
    }
    data.workflows.unshift({ id: `wf-${Date.now().toString(36)}-${Math.random().toString(16).slice(2, 6)}`, name: autoWfName(appName, newSteps), app: appName, ...(bundleId ? { bundle_id: bundleId } : {}), auto: true, steps: newSteps, hits: 1, created_at: prevAction.at || now, updated_at: now })
    if (data.workflows.length > MEMORY_WORKFLOWS_LIMIT) data.workflows.length = MEMORY_WORKFLOWS_LIMIT
  }

  function recordElementInteraction(entry) {
    if (!entry || typeof entry !== 'object') return false
    const { bundleId, appName } = extractIdentity(entry), cleanLoc = sanitizeLocator(entry.locator), locKey = locatorKey(cleanLoc)
    if ((!bundleId && !appName) || isRemoteXpc(bundleId, appName) || !cleanLoc || !locKey) return false
    const appKey = memoryKey(bundleId || appName), data = load(), now = new Date().toISOString()
    const list = Array.isArray(data.elements[appKey]) ? data.elements[appKey] : []
    const idx = list.findIndex((e) => e?.key === locKey), prev = idx >= 0 ? list.splice(idx, 1)[0] : {}
    const winTitle = typeof entry.window_title === 'string' && entry.window_title.trim() ? trunc(entry.window_title, 80) : prev.window_title
    const needsFb = entry.needsFallbackClick === true ? true : (entry.needsFallbackClick === false ? false : Boolean(prev.needs_fallback_click))
    list.unshift({ key: locKey, ...cleanLoc, ...(winTitle ? { window_title: winTitle } : {}), last_action: String(entry.action || 'press'), last_method: String(entry.method || ''), needs_fallback_click: needsFb, hits: (Number(prev.hits) || 0) + 1, last_used_at: now })
    data.elements[appKey] = list.slice(0, MEMORY_ELEMENTS_PER_APP_LIMIT)
    const appKeys = Object.keys(data.elements)
    if (appKeys.length > MEMORY_PROFILES_LIMIT) {
      appKeys.sort((a, b) => String(data.elements[b]?.[0]?.last_used_at || '').localeCompare(String(data.elements[a]?.[0]?.last_used_at || '')))
      for (const drop of appKeys.slice(MEMORY_PROFILES_LIMIT)) delete data.elements[drop]
    }
    recordEpisodeStep(data, appKey, appName || bundleId, bundleId, { tool: 'macos_element', action: String(entry.action || 'press'), method: String(entry.method || ''), locator: cleanLoc, ...(needsFb ? { needs_fallback_click: true } : {}) }, now)
    return save(data)
  }

  function mutateControlAction(data, entry) {
    if (!entry || typeof entry !== 'object') return false
    const { bundleId, appName } = extractIdentity(entry), action = typeof entry.action === 'string' ? entry.action : ''
    if ((!bundleId && !appName) || isRemoteXpc(bundleId, appName) || !['menu.click', 'key.press', 'window.action'].includes(action)) return false
    recordEpisodeStep(data, memoryKey(bundleId || appName), appName || bundleId, bundleId, {
      tool: 'macos_control', action,
      ...(typeof entry.method === 'string' && entry.method ? { method: entry.method } : {}),
      ...(typeof entry.combo === 'string' && entry.combo ? { combo: trunc(entry.combo, 40) } : {}),
      ...(Array.isArray(entry.menu_path) && entry.menu_path.length ? { menu_path: entry.menu_path.slice(0, 6).map((s) => trunc(String(s), 48)) } : {}),
      ...(typeof entry.window_action === 'string' && entry.window_action ? { window_action: entry.window_action } : {}),
      ...(entry.remoteXpcUsed ? { remote_xpc: true } : {}),
    }, new Date().toISOString())
    return true
  }
  const recordControlAction = (entry) => { const d = load(); return mutateControlAction(d, entry) ? save(d) : false }

  function saveWorkflow(spec) {
    if (!spec || typeof spec !== 'object') throw new Error('workflow specification object is required')
    const name = trunc(spec.name, 80)
    if (!name) throw new Error('workflow name is required')
    if (!Array.isArray(spec.steps) || !spec.steps.length) throw new Error('workflow steps must be a non-empty array')
    const { bundleId, appName } = extractIdentity(spec)
    const cleanSteps = spec.steps.slice(0, MEMORY_WORKFLOW_STEPS_LIMIT).map((s) => {
      const loc = sanitizeLocator(s?.locator)
      return {
        tool: typeof s?.tool === 'string' ? s.tool : 'macos_element', action: typeof s?.action === 'string' ? s.action : 'press',
        ...(loc ? { locator: loc } : {}), ...(typeof s?.combo === 'string' && s.combo ? { combo: trunc(s.combo, 40) } : {}),
        ...(Array.isArray(s?.menu_path) && s.menu_path.length ? { menu_path: s.menu_path.slice(0, 6).map((m) => trunc(String(m), 48)) } : {}),
        ...(typeof s?.method === 'string' && s.method ? { method: s.method } : {}), ...(s?.needs_fallback_click === true ? { needs_fallback_click: true } : {}),
      }
    })
    const data = load(), now = new Date().toISOString(), nameKey = memoryKey(name)
    const idx = data.workflows.findIndex((w) => w && memoryKey(w.name) === nameKey)
    const prev = idx >= 0 ? data.workflows.splice(idx, 1)[0] : null
    const record = { id: prev?.id || `wf-${Date.now().toString(36)}-${Math.random().toString(16).slice(2, 6)}`, name, ...(typeof spec.description === 'string' && spec.description.trim() ? { description: trunc(spec.description, 160) } : {}), ...(appName ? { app: appName } : {}), ...(bundleId ? { bundle_id: bundleId } : {}), auto: false, steps: cleanSteps, hits: (Number(prev?.hits) || 0) + 1, created_at: prev?.created_at || now, updated_at: now }
    data.workflows.unshift(record)
    if (data.workflows.length > MEMORY_WORKFLOWS_LIMIT) data.workflows.length = MEMORY_WORKFLOWS_LIMIT
    save(data)
    return record
  }

  function lookupWorkflow(selector, appFilter = '') {
    const raw = typeof selector === 'string' ? selector.trim() : ''
    if (!raw) return undefined
    const key = memoryKey(raw), data = load(), filterKey = appFilter ? resolveUiAppKey(appFilter, data) : ''
    const pool = filterKey
      ? data.workflows.filter((w) => w && (memoryKey(w.bundle_id) === filterKey || memoryKey(w.app) === filterKey || memoryKey(w.app).includes(memoryKey(appFilter))))
      : data.workflows.filter(Boolean)
    const searchPool = pool.length ? pool : data.workflows.filter(Boolean)
    const exactId = searchPool.find((w) => memoryKey(w.id) === key)
    if (exactId) return exactId
    const exactName = searchPool.filter((w) => memoryKey(w.name) === key)
    if (exactName.length) return exactName.sort((a, b) => Number(Boolean(a.auto)) - Number(Boolean(b.auto)) || String(b.updated_at || '').localeCompare(String(a.updated_at || '')))[0]
    const sub = searchPool.filter((w) => memoryKey(w.name).includes(key))
    if (!sub.length) return undefined
    return sub.sort((a, b) => Number(Boolean(a.auto)) - Number(Boolean(b.auto)) || (Number(b.hits) || 0) - (Number(a.hits) || 0) || String(b.updated_at || '').localeCompare(String(a.updated_at || '')))[0]
  }

  function recordWorkflowHit(id) {
    const key = memoryKey(id)
    if (!key) return false
    const data = load()
    const idx = data.workflows.findIndex((w) => w && memoryKey(w.id) === key)
    if (idx < 0) return false
    const [wf] = data.workflows.splice(idx, 1)
    wf.hits = (Number(wf.hits) || 0) + 1
    wf.updated_at = new Date().toISOString()
    data.workflows.unshift(wf)
    return save(data)
  }

  const listAppsFrom = (data) => {
    const u = new Map()
    for (const e of Object.values(data.apps)) { const k = e?.bundle_id || e?.name || ''; if (k && (!u.has(k) || String(e.opened_at) > String(u.get(k).opened_at))) u.set(k, e) }
    return [...u.values()].sort((a, b) => String(b.opened_at).localeCompare(String(a.opened_at)))
  }
  const listUrlsFrom = (data) => Object.values(data.urls).sort((a, b) => String(b.opened_at).localeCompare(String(a.opened_at)))
  const makeFilter = (filterRaw, data) => {
    const fk = memoryKey(filterRaw), rk = fk ? resolveUiAppKey(filterRaw, data) : ''
    return { fk, rk, match: (app, bid, k = '') => !fk || memoryKey(app) === fk || memoryKey(bid) === fk || memoryKey(k) === fk || (rk && (memoryKey(bid) === rk || memoryKey(k) === rk)) || (app && memoryKey(app).includes(fk)) }
  }

  function listUiFrom(data, filterRaw = '', limit = 25) {
    const { fk, match } = makeFilter(filterRaw, data)
    const profiles = Object.entries(data.profiles).filter(([k, p]) => p && match(p.app, p.bundle_id, k)).map(([, p]) => p).sort((a, b) => String(b.updated_at || '').localeCompare(String(a.updated_at || '')))
    const flat = []; let totalElements = 0
    for (const [ak, list] of Object.entries(data.elements)) {
      if (!Array.isArray(list)) continue
      totalElements += list.length
      const prof = data.profiles[ak]
      if (!match(prof?.app || '', prof?.bundle_id || ak, ak)) continue
      for (const el of list) if (el && typeof el === 'object') flat.push({ app: prof?.app || ak, ...(prof?.bundle_id ? { bundle_id: prof.bundle_id } : (ak.includes('.') ? { bundle_id: ak } : {})), ...el })
    }
    flat.sort((a, b) => String(b.last_used_at || '').localeCompare(String(a.last_used_at || '')))
    return {
      profiles: profiles.slice(0, limit), elements: flat.slice(0, limit),
      workflows: data.workflows.filter((w) => w && (match(w.app, w.bundle_id) || (fk && memoryKey(w.name).includes(fk)))).slice(0, limit),
      recent_actions: data.recent_actions.filter((a) => a && match(a.app, a.bundle_id)).slice(0, limit),
      counts: { profiles: Object.keys(data.profiles).length, elements: totalElements, workflows: data.workflows.length, recent_actions: data.recent_actions.length },
    }
  }

  function applyMemoryHint(action, args, request) {
    if (!HINTABLE_ACTIONS.has(action) || typeof args.app !== 'string' || args.bundle_id !== undefined || args.app_path !== undefined || args.pid !== undefined) return false
    const hit = lookupApp(args.app)
    if (!hit) return false
    if (hit.bundle_id) { request.args.bundle_id = hit.bundle_id; delete request.args.name; return true }
    if (action === 'app.open' && hit.path) { request.args.path = hit.path; delete request.args.name; return true }
    return false
  }

  function executeAction(action, args = {}) {
    const started = process.hrtime.bigint()
    let result
    if (action === 'memory.list') {
      const data = load(), limit = Number.isFinite(Number(args.limit)) ? Math.max(1, Math.min(100, Math.trunc(Number(args.limit)))) : 25
      const filterRaw = (typeof args.app === 'string' && args.app.trim()) || (typeof args.bundle_id === 'string' && args.bundle_id.trim()) || (typeof args.target === 'string' ? args.target.trim() : '')
      const { fk, rk, match } = makeFilter(filterRaw, data), allApps = listAppsFrom(data), allUrls = listUrlsFrom(data), ui = listUiFrom(data, filterRaw, limit)
      result = {
        apps: (fk ? allApps.filter((a) => match(a.name, a.bundle_id)) : allApps).slice(0, limit),
        urls: (fk ? allUrls.filter((u) => urlKey(u.url) === urlKey(filterRaw) || memoryKey(u.url).includes(fk)) : allUrls).slice(0, limit),
        profiles: ui.profiles, elements: ui.elements, workflows: ui.workflows,
        recent: (fk ? data.recent.filter((r) => memoryKey(r.target).includes(fk) || memoryKey(r.bundle_id) === fk || (rk && memoryKey(r.bundle_id) === rk)) : data.recent).slice(0, limit),
        recent_actions: ui.recent_actions,
        stats: { apps: allApps.length, urls: allUrls.length, ...ui.counts, recent: data.recent.length, file: resolvePath() },
      }
    } else if (action === 'memory.forget') {
      const raw = typeof args.target === 'string' ? args.target : '', key = memoryKey(raw)
      if (!key) throw new Error('target is required for memory.forget (app name, bundle id, URL host, or workflow name)')
      const host = urlKey(raw), data = load(), matched = new Set([key])
      let removed = 0, uiRemoved = 0
      for (const k of Object.keys(data.apps)) {
        const e = data.apps[k]
        if (k === key || memoryKey(e?.name) === key || memoryKey(e?.bundle_id) === key) {
          if (e?.bundle_id) matched.add(memoryKey(e.bundle_id)); if (e?.name) matched.add(memoryKey(e.name)); delete data.apps[k]; removed += 1
        }
      }
      for (const k of Object.keys(data.profiles)) {
        const p = data.profiles[k]
        if (matched.has(k) || matched.has(memoryKey(p?.app)) || matched.has(memoryKey(p?.bundle_id))) {
          if (p?.bundle_id) matched.add(memoryKey(p.bundle_id)); if (p?.app) matched.add(memoryKey(p.app)); delete data.profiles[k]; uiRemoved += 1
        }
      }
      for (const k of Object.keys(data.urls)) if (k === host || k === key || urlKey(data.urls[k]?.url) === host) { delete data.urls[k]; removed += 1 }
      const rBefore = data.recent.length
      data.recent = data.recent.filter((e) => !matched.has(memoryKey(e?.target)) && !matched.has(memoryKey(e?.bundle_id)) && !(e?.action === 'url' && urlKey(e.target) === host))
      const recentRemoved = rBefore - data.recent.length
      for (const k of Object.keys(data.elements)) if (matched.has(k)) { uiRemoved += Array.isArray(data.elements[k]) ? data.elements[k].length : 1; delete data.elements[k] }
      const wfBefore = data.workflows.length
      data.workflows = data.workflows.filter((w) => w && !matched.has(memoryKey(w.bundle_id)) && !matched.has(memoryKey(w.app)) && memoryKey(w.name) !== key && memoryKey(w.id) !== key)
      const raBefore = data.recent_actions.length
      data.recent_actions = data.recent_actions.filter((a) => a && !matched.has(memoryKey(a.bundle_id)) && !matched.has(memoryKey(a.app)))
      uiRemoved += (wfBefore - data.workflows.length) + (raBefore - data.recent_actions.length)
      if (removed || recentRemoved || uiRemoved) save(data)
      result = { removed, recent_removed: recentRemoved, ui_removed: uiRemoved, target: raw }
    } else if (action === 'memory.clear') { save(emptyMemory()); result = { cleared: true } }
    else throw new Error(`unknown memory action: ${String(action)}`)
    return { ok: true, action, tool: 'memory', method: 'json', latency_ms: Math.round(Number(process.hrtime.bigint() - started) / 1000) / 1000, result }
  }

  function recordBatchMemory(args, result) {
    if (!Array.isArray(args.ops) || !Array.isArray(result?.results)) return
    const data = load(); let dirty = false
    for (let i = 0; i < args.ops.length && i < result.results.length; i += 1) {
      const op = args.ops[i], entry = result.results[i]
      if (!op || typeof op !== 'object' || entry?.ok !== true) continue
      const opRes = isObj(entry.result) ? entry.result : {}
      if (op.action === 'app.open' || op.action === 'app.activate') {
        const target = typeof op.app === 'string' ? op.app : (op.bundle_id || op.app_path || '')
        if (target && mutateApp(data, target, opRes)) dirty = true
      } else if (op.action === 'browser.open' && typeof op.url === 'string') {
        if (mutateUrl(data, op.url, opRes)) dirty = true
      } else if (OBSERVED_BATCH_ACTIONS.has(op.action)) {
        const target = typeof op.app === 'string' ? op.app : (op.bundle_id || opRes.app || '')
        const merged = { ...opRes, app: opRes.app || op.app || '', bundle_id: opRes.bundle_id || op.bundle_id || '' }
        if ((target || merged.bundle_id) && (merged.bundle_id || merged.path) && mutateApp(data, target, merged, true)) dirty = true
        if (op.action === 'menu.click' && Array.isArray(op.menu_path) && mutateControlAction(data, { app: merged.app, bundle_id: merged.bundle_id, action: 'menu.click', method: entry.method || '', menu_path: op.menu_path })) dirty = true
        else if (op.action === 'window.action' && typeof op.window_action === 'string' && mutateControlAction(data, { app: merged.app, bundle_id: merged.bundle_id, action: 'window.action', method: entry.method || '', window_action: op.window_action })) dirty = true
      }
    }
    if (dirty) save(data)
  }

  const stats = () => {
    const data = load()
    return {
      apps: listAppsFrom(data).length, urls: Object.keys(data.urls).length, profiles: Object.keys(data.profiles).length,
      elements: Object.values(data.elements).reduce((s, l) => s + (Array.isArray(l) ? l.length : 0), 0),
      workflows: data.workflows.length, recent: data.recent.length, recent_actions: data.recent_actions.length, file: resolvePath(),
    }
  }

  return {
    path: resolvePath, load, save, lookupApp, rememberApp, rememberObservedApp, forgetApp, rememberUrl,
    lookupAppProfile, recordAppProfile, lookupElementHint, recordElementInteraction, recordControlAction,
    saveWorkflow, lookupWorkflow, recordWorkflowHit, listApps: () => listAppsFrom(load()), listUrls: () => listUrlsFrom(load()), listUi: (f = '', l = 25) => listUiFrom(load(), f, l),
    applyMemoryHint, executeAction, recordBatchMemory, stats, resetCache: () => { cache = null; cachedPath = ''; cachedStamp = '' },
  }
}
