import Foundation
import Darwin
import Cocoa
import ApplicationServices
import CoreGraphics

// MARK: - Projection-Pushdown Batched AX Attribute Lists

let BATCH_ATTRS_LEAF: [CFString] = [
    kAXRoleAttribute as CFString, kAXSubroleAttribute as CFString, kAXTitleAttribute as CFString,
    kAXDescriptionAttribute as CFString, kAXLabelAttr, kAXPlaceholderAttr, kAXIdentifierAttribute as CFString,
    kAXValueAttribute as CFString, kAXEnabledAttribute as CFString, kAXFocusedAttribute as CFString,
    kAXPositionAttribute as CFString, kAXSizeAttribute as CFString
]
let BATCH_ATTRS_LEAF_CF: CFArray = BATCH_ATTRS_LEAF as CFArray
let BATCH_ATTRS_WITH_CHILDREN_CF: CFArray = (BATCH_ATTRS_LEAF + [kAXChildrenAttribute as CFString]) as CFArray
let BATCH_ATTRS_WITH_VISROWS_CF: CFArray = (BATCH_ATTRS_LEAF + ["AXVisibleRows" as CFString]) as CFArray

let BATCH_ATTRS_COMPACT_LEAF: [CFString] = [
    kAXRoleAttribute as CFString, kAXTitleAttribute as CFString, kAXDescriptionAttribute as CFString,
    kAXLabelAttr, kAXPlaceholderAttr, kAXIdentifierAttribute as CFString, kAXValueAttribute as CFString,
    kAXEnabledAttribute as CFString, kAXFocusedAttribute as CFString, kAXPositionAttribute as CFString, kAXSizeAttribute as CFString
]
let BATCH_ATTRS_COMPACT_LEAF_CF: CFArray = BATCH_ATTRS_COMPACT_LEAF as CFArray
let BATCH_ATTRS_COMPACT_CHILDREN_CF: CFArray = (BATCH_ATTRS_COMPACT_LEAF + [kAXChildrenAttribute as CFString]) as CFArray
let BATCH_ATTRS_COMPACT_VISROWS_CF: CFArray = (BATCH_ATTRS_COMPACT_LEAF + ["AXVisibleRows" as CFString]) as CFArray

let PROBE_ROLE_SUBROLE_CHILDREN_CF: CFArray = [kAXRoleAttribute as CFString, kAXSubroleAttribute as CFString, kAXChildrenAttribute as CFString] as CFArray
let PROBE_ROLE_SUBROLE_VISROWS_CF: CFArray = [kAXRoleAttribute as CFString, kAXSubroleAttribute as CFString, "AXVisibleRows" as CFString] as CFArray
let PROBE_ROLE_CHILDREN_CF: CFArray = [kAXRoleAttribute as CFString, kAXChildrenAttribute as CFString] as CFArray
let BATCH_WINDOW_ATTRS_CF: CFArray = [
    kAXTitleAttribute as CFString, kAXRoleAttribute as CFString, kAXSubroleAttribute as CFString,
    kAXPositionAttribute as CFString, kAXSizeAttribute as CFString, kAXMinimizedAttribute as CFString, kAXMainAttribute as CFString
] as CFArray

// MARK: - Snapshot Store (Stale Token Protection)

struct SnapshotRecord {
    let snapshotId: String, scopeKey: String, baseScopeKey: String, pid: pid_t, windowId: Int?
    let appName: String, bundleId: String, appPath: String, windowTitle: String
    var elements: [String: AXUIElement], elementMeta: [String: [String: Any]]
}

private var snapshotSeq = 0, snapshotsById: [String: SnapshotRecord] = [:], snapshotOrder: [String] = []
private var activeSnapshotByScope: [String: String] = [:], supersededBy: [String: String] = [:], supersededOrder: [String] = []
private let MAX_SNAPSHOTS = 24, MAX_SUPERSEDED_HISTORY = 200

func activeSnapshotCount() -> Int { snapshotsById.count }
private func allocateSnapshotId() -> String { snapshotSeq += 1; return "s\(snapshotSeq)" }

private func markSuperseded(_ oldSid: String, by newSid: String) {
    supersededBy[oldSid] = newSid; supersededOrder.append(oldSid); snapshotOrder.removeAll { $0 == oldSid }
    if let oldRec = snapshotsById.removeValue(forKey: oldSid), activeSnapshotByScope[oldRec.scopeKey] == oldSid { activeSnapshotByScope.removeValue(forKey: oldRec.scopeKey) }
    while supersededOrder.count > MAX_SUPERSEDED_HISTORY { supersededBy.removeValue(forKey: supersededOrder.removeFirst()) }
}

private func commitSnapshot(_ rec: SnapshotRecord, supersedeScope: Bool) {
    let sid = rec.snapshotId
    if supersedeScope {
        let isFull = (rec.scopeKey == rec.baseScopeKey)
        if let prev = activeSnapshotByScope[rec.scopeKey] { markSuperseded(prev, by: sid) }
        for oldId in snapshotsById.values.filter({ isFull ? ($0.baseScopeKey == rec.baseScopeKey) : ($0.scopeKey == rec.scopeKey) }).map({ $0.snapshotId }) { markSuperseded(oldId, by: sid) }
        activeSnapshotByScope[rec.scopeKey] = sid
    }
    snapshotsById[sid] = rec; snapshotOrder.append(sid)
    while snapshotsById.count > MAX_SNAPSHOTS && !snapshotOrder.isEmpty {
        let oldest = snapshotOrder.removeFirst()
        if let old = snapshotsById.removeValue(forKey: oldest), activeSnapshotByScope[old.scopeKey] == oldest { activeSnapshotByScope.removeValue(forKey: old.scopeKey) }
    }
}

func lookupToken(_ token: String) throws -> (el: AXUIElement, rec: SnapshotRecord) {
    let parts = token.split(separator: ":", maxSplits: 1).map(String.init)
    guard parts.count == 2 else { throw DriverError("BAD_TOKEN", "element_token must have format 's<n>:e<m>' (got '\(token)')") }
    let sid = parts[0]
    if let newer = supersededBy[sid] {
        throw DriverError("STALE_ELEMENT_TOKEN", "element_token '\(token)' belongs to superseded snapshot '\(sid)' (replaced by '\(newer)')", remediation: "call macos_inspect(mode='window_state') or find_elements to get fresh element tokens", detail: ["stale_snapshot": sid, "current_snapshot": newer])
    }
    guard let rec = snapshotsById[sid] else { throw DriverError("ELEMENT_TOKEN_NOT_FOUND", "snapshot '\(sid)' does not exist or was evicted", remediation: "call macos_inspect(mode='window_state') or find_elements first") }
    guard let el = rec.elements[token] else { throw DriverError("ELEMENT_TOKEN_NOT_FOUND", "element_token '\(token)' was not found in snapshot '\(sid)'", remediation: "check the token id returned by macos_inspect") }
    if axCopy(el, kAXRoleAttribute as CFString).0 == .invalidUIElement {
        throw DriverError("STALE_ELEMENT_TOKEN", "element '\(token)' is no longer valid in \(rec.appName) (UI changed)", remediation: "call macos_inspect(mode='window_state') to refresh the accessibility tree")
    }
    return (el, rec)
}

// MARK: - Node Extraction & Filtering

struct BatchedNode {
    let role: String, subrole: String?, title: String?, desc: String?, label: String?, placeholder: String?, identifier: String?, valuePreview: String?
    let enabled: Bool?, focused: Bool?, frame: CGRect?, children: [AXUIElement]
    var isKnownInteractive: Bool { INTERACTIVE_ROLES.contains(role) }
    var editable: Bool { EDITABLE_ROLES.contains(role) }
    var hasText: Bool { title != nil || desc != nil || label != nil || placeholder != nil || valuePreview != nil }
    var hasVisibleArea: Bool { frame == nil || (frame!.width > 0 && frame!.height > 0) }
}

func truncatePreview(_ s: String, maxLen: Int) -> String { s.count <= maxLen ? s : String(s.prefix(maxLen)) + "…" }
func isClickableCandidateRole(_ role: String, hasText: Bool) -> Bool { role == "AXImage" || (hasText && ["AXCell", "AXRow", "AXOutline", "AXGroup", "AXGenericElement", "AXStaticText", "AXHeading"].contains(role)) }
func shouldSkipEmptyContainer(role: String, hasText: Bool, hasExplicitFilter: Bool) -> Bool { !hasExplicitFilter && CONTAINER_ROLES_TO_SKIP_IF_EMPTY.contains(role) && !hasText }

func shouldFetchActionsForElement(role: String, isKnownInteractive: Bool, editable: Bool, hasText: Bool, hasVisibleArea: Bool, interactiveOnly: Bool, compact: Bool, filterMatched: Bool) -> Bool {
    guard filterMatched else { return false }
    if isKnownInteractive || editable { return (interactiveOnly && !hasVisibleArea) ? false : !compact }
    let clickable = hasVisibleArea && isClickableCandidateRole(role, hasText: hasText)
    if interactiveOnly { return clickable }
    return (CONTAINER_ROLES_TO_SKIP_IF_EMPTY.contains(role) && !hasText) ? false : (compact ? false : clickable)
}

func passesGeometryFilter(frame: CGRect?, includeZeroSize: Bool, visibleOnly: Bool, windowFrame: CGRect?, region: CGRect?) -> (passed: Bool, isZeroSize: Bool) {
    guard let fr = frame else { return (visibleOnly || region != nil) ? (false, false) : (true, false) }
    if fr.width <= 0 || fr.height <= 0 { return (visibleOnly || region != nil || !includeZeroSize) ? (false, true) : (true, true) }
    if visibleOnly, let wf = windowFrame, wf.width > 0 && wf.height > 0, !fr.intersects(wf) { return (false, false) }
    if let reg = region, !fr.intersects(reg) { return (false, false) }
    return (true, false)
}

func filteredElementActions(_ el: AXUIElement) -> [String] { axActions(el).filter { $0 != "AXShowDefaultUI" && $0 != "AXShowAlternateUI" && !$0.contains("\n") && !$0.hasPrefix("Name:") } }

@inline(__always) private func cfItem(_ a: CFArray, _ i: Int, _ n: Int) -> CFTypeRef? {
    guard i < n, let p = CFArrayGetValueAtIndex(a, i) else { return nil }
    let r = Unmanaged<CFTypeRef>.fromOpaque(p).takeUnretainedValue()
    return isAXErrorSentinel(r) ? nil : r
}
@inline(__always) private func cfStr(_ a: CFArray, _ i: Int, _ n: Int) -> String? { (cfItem(a, i, n) as? String).flatMap { $0.isEmpty ? nil : $0 } }
@inline(__always) private func cfBool(_ a: CFArray, _ i: Int, _ n: Int) -> Bool? { cfItem(a, i, n).flatMap { ($0 as? Bool) ?? ($0 as? NSNumber)?.boolValue } }
@inline(__always) private func cfAXList(_ a: CFArray, _ i: Int, _ n: Int) -> [AXUIElement]? { cfItem(a, i, n).flatMap { CFGetTypeID($0) == CFArrayGetTypeID() ? ($0 as? [AXUIElement]) : nil } }

private func resolveChildren(el: AXUIElement, role: String, arr: CFArray?, cnt: Int, childIdx: Int, err: AXError, preferVisRows: Bool, includeScrollbars: Bool) -> [AXUIElement] {
    guard (includeScrollbars || role != "AXScrollBar"), !LEAF_ROLES.contains(role) else { return [] }
    let isColl = (role == "AXTable" || role == "AXOutline" || role == "AXList")
    if err == .success, let arr = arr {
        if preferVisRows {
            if isColl, let vis = cfAXList(arr, childIdx, cnt), !vis.isEmpty { return vis }
            return (axCopy(el, kAXChildrenAttribute as CFString).1 as? [AXUIElement]) ?? []
        }
        if isColl, let vis = axCopy(el, "AXVisibleRows" as CFString).1 as? [AXUIElement], !vis.isEmpty { return vis }
        return cfAXList(arr, childIdx, cnt) ?? []
    }
    return (axCopy(el, kAXChildrenAttribute as CFString).1 as? [AXUIElement]) ?? []
}

func readBatchedNode(_ el: AXUIElement, fetchChildren: Bool, maxValueLen: Int = 140, preferVisRowsFirst: Bool = false, includeScrollbars: Bool = false, compact: Bool = false) -> BatchedNode {
    let attrsCF = compact
        ? (!fetchChildren ? BATCH_ATTRS_COMPACT_LEAF_CF : (preferVisRowsFirst ? BATCH_ATTRS_COMPACT_VISROWS_CF : BATCH_ATTRS_COMPACT_CHILDREN_CF))
        : (!fetchChildren ? BATCH_ATTRS_LEAF_CF : (preferVisRowsFirst ? BATCH_ATTRS_WITH_VISROWS_CF : BATCH_ATTRS_WITH_CHILDREN_CF))
    var valuesCF: CFArray?
    let err = AXUIElementCopyMultipleAttributeValues(el, attrsCF, [], &valuesCF)
    let a = (err == .success) ? valuesCF : nil, n = a.map { CFArrayGetCount($0) } ?? 0, o = compact ? -1 : 0
    let role = a.flatMap { cfStr($0, 0, n) } ?? ""
    let pos = a.flatMap { cfItem($0, 10 + o, n) }.flatMap(extractPoint), size = a.flatMap { cfItem($0, 11 + o, n) }.flatMap(extractSize)
    let kids = fetchChildren ? resolveChildren(el: el, role: role, arr: a, cnt: n, childIdx: 12 + o, err: err, preferVisRows: preferVisRowsFirst, includeScrollbars: includeScrollbars) : []
    return BatchedNode(
        role: role, subrole: compact ? nil : a.flatMap { cfStr($0, 1, n) },
        title: a.flatMap { cfStr($0, 2 + o, n) }, desc: a.flatMap { cfStr($0, 3 + o, n) }, label: a.flatMap { cfStr($0, 4 + o, n) },
        placeholder: a.flatMap { cfStr($0, 5 + o, n) }, identifier: a.flatMap { cfStr($0, 6 + o, n) },
        valuePreview: a.flatMap { cfItem($0, 7 + o, n) }.flatMap { formatValuePreview($0, maxLen: maxValueLen) },
        enabled: a.flatMap { cfBool($0, 8 + o, n) }, focused: a.flatMap { cfBool($0, 9 + o, n) },
        frame: (pos != nil && size != nil) ? CGRect(origin: pos!, size: size!) : nil, children: kids
    )
}

private func readRolePushedNode(_ el: AXUIElement, fetchChildren: Bool, roleLower: String, maxValueLen: Int, preferVisRows: Bool, includeScrollbars: Bool, compact: Bool) -> BatchedNode {
    var valuesCF: CFArray?
    let err = AXUIElementCopyMultipleAttributeValues(el, preferVisRows ? PROBE_ROLE_SUBROLE_VISROWS_CF : PROBE_ROLE_SUBROLE_CHILDREN_CF, [], &valuesCF)
    let a = (err == .success) ? valuesCF : nil, n = a.map { CFArrayGetCount($0) } ?? 0
    let role = a.flatMap { cfStr($0, 0, n) } ?? "", subrole = a.flatMap { cfStr($0, 1, n) }
    let rLow = role.lowercased(), sLow = (subrole ?? "").lowercased()
    let kids = fetchChildren ? resolveChildren(el: el, role: role, arr: a, cnt: n, childIdx: 2, err: err, preferVisRows: preferVisRows, includeScrollbars: includeScrollbars) : []
    if rLow == roleLower || rLow.contains(roleLower) || sLow == roleLower {
        let f = readBatchedNode(el, fetchChildren: false, maxValueLen: maxValueLen, compact: compact)
        return BatchedNode(role: f.role.isEmpty ? role : f.role, subrole: f.subrole ?? subrole, title: f.title, desc: f.desc, label: f.label, placeholder: f.placeholder, identifier: f.identifier, valuePreview: f.valuePreview, enabled: f.enabled, focused: f.focused, frame: f.frame, children: kids)
    }
    return BatchedNode(role: role, subrole: subrole, title: nil, desc: nil, label: nil, placeholder: nil, identifier: nil, valuePreview: nil, enabled: nil, focused: nil, frame: nil, children: kids)
}

func matchesNodeFilter(_ node: BatchedNode, queryLower: String?, roleFilterLower: String?) -> Bool {
    if let rf = roleFilterLower, !rf.isEmpty {
        let r = node.role.lowercased(), s = (node.subrole ?? "").lowercased()
        if r != rf && !r.contains(rf) && s != rf { return false }
    }
    if let q = queryLower, !q.isEmpty {
        if ![node.title, node.desc, node.label, node.placeholder, node.valuePreview, node.identifier, node.role, node.subrole].contains(where: { $0?.lowercased().contains(q) == true }) { return false }
    }
    return true
}

func buildElementDict(_ node: BatchedNode, depth: Int, appIsActive: Bool, actions: [String], compact: Bool, includeZeroSize: Bool) -> [String: Any] {
    var info: [String: Any] = ["role": node.role]
    if !compact { info["depth"] = depth; if let s = node.subrole { info["subrole"] = s } }
    let tr: (String) -> String = compact ? { truncatePreview($0, maxLen: 60) } : { $0 }
    if let t = node.title { info["title"] = tr(t) }
    if let d = node.desc, d != node.title { info["description"] = tr(d) }
    if let l = node.label, l != node.title, l != node.desc { info["label"] = tr(l) }
    if let p = node.placeholder { info["placeholder"] = tr(p) }
    if let id = node.identifier { info["identifier"] = id }
    if let v = node.valuePreview { info["value"] = compact ? truncatePreview(v, maxLen: 60) : v }
    if node.enabled == false { info["enabled"] = false }
    if appIsActive && node.focused == true { info["focused"] = true }
    if node.editable { info["editable"] = true }
    if let fr = node.frame {
        if fr.width > 0 && fr.height > 0 { if !compact { info["frame"] = rectDict(fr) }; info["center"] = centerDict(fr) }
        else if includeZeroSize && !compact { info["frame"] = rectDict(fr) }
    }
    if !compact && !actions.isEmpty { info["actions"] = Array(actions.prefix(8)) }
    return info
}

func buildElementLocator(_ node: BatchedNode, depth: Int) -> [String: Any] {
    var loc: [String: Any] = ["role": node.role, "depth": depth]
    if let s = node.subrole { loc["subrole"] = s }
    if let t = node.title { loc["title"] = truncatePreview(t, maxLen: 80) }
    if let l = node.label, l != node.title { loc["label"] = truncatePreview(l, maxLen: 80) }
    if let d = node.desc, d != node.title, d != node.label { loc["description"] = truncatePreview(d, maxLen: 80) }
    if let id = node.identifier { loc["identifier"] = truncatePreview(id, maxLen: 80) }
    return loc
}

func extractElementInfo(_ el: AXUIElement, depth: Int, appIsActive: Bool, fetchActions: Bool, compact: Bool = false) -> (info: [String: Any], locator: [String: Any]) {
    let node = readBatchedNode(el, fetchChildren: false, maxValueLen: compact ? 60 : 140, compact: compact)
    let actions = (fetchActions && !compact && (node.isKnownInteractive || isClickableCandidateRole(node.role, hasText: node.hasText))) ? filteredElementActions(el) : []
    return (buildElementDict(node, depth: depth, appIsActive: appIsActive, actions: actions, compact: compact, includeZeroSize: true), buildElementLocator(node, depth: depth))
}

// MARK: - Level-Synchronous 4-Worker Concurrent BFS Tree Walker

struct WalkOptions {
    let appIsActive: Bool, maxDepth: Int, maxElements: Int, interactiveOnly: Bool, includeScrollbars: Bool
    let includeZeroSize: Bool, visibleOnly: Bool, windowFrame: CGRect?, region: CGRect?, compact: Bool
    let query: String?, roleFilter: String?, budgetMs: Int
}

struct WalkAXResult {
    let rows: [[String: Any]], locators: [[String: Any]], elements: [AXUIElement]
    let visitedCount: Int, maxObservedDepth: Int, skippedZeroSize: Int
    let truncated: Bool, timedOut: Bool, hasWebArea: Bool, hasEmptyWebArea: Bool, rootNode: BatchedNode?
}

func walkAXTree(root: AXUIElement, opts: WalkOptions, probeEmptyWebArea: Bool = false) -> WalkAXResult {
    let deadline = nowMicros() &+ UInt64(max(200, min(10_000, opts.budgetMs))) * 1000
    let queryLower = opts.query?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    let roleLower = opts.roleFilter?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    let hasQuery = queryLower?.isEmpty == false, hasRole = roleLower?.isEmpty == false
    let hasExplicitFilter = hasQuery || hasRole, useRolePushdown = hasRole && !hasQuery, maxValLen = opts.compact ? 60 : 140

    var seen = Set<AXBox>(minimumCapacity: 256)
    var rows: [[String: Any]] = [], keptLocators: [[String: Any]] = [], keptElements: [AXUIElement] = []
    var visitedCount = 0, maxObservedDepth = 0, skippedZeroSize = 0
    var truncated = false, timedOut = false, hasWebArea = false, hasEmptyWebArea = false
    var rootNode: BatchedNode? = nil, effectiveWindowFrame = opts.windowFrame

    struct QItem { let el: AXUIElement, depth: Int, preferVisRows: Bool }
    var currentLevel = [QItem(el: root, depth: 0, preferVisRows: false)], leftoverForProbe: [QItem] = []

    levelLoop: while !currentLevel.isEmpty {
        if nowMicros() > deadline { timedOut = true; break }
        let uniqueLevel = currentLevel.filter { seen.insert(AXBox(el: $0.el)).inserted }
        if uniqueLevel.isEmpty { break }

        var nextLevel: [QItem] = [], offset = 0
        while offset < uniqueLevel.count {
            if nowMicros() > deadline { timedOut = true; break levelLoop }
            let rem = 6000 - visitedCount
            if rem <= 0 { truncated = true; leftoverForProbe = Array(uniqueLevel[offset...]) + nextLevel; break levelLoop }
            let end = min(uniqueLevel.count, offset + min(64, rem))
            let slice = Array(uniqueLevel[offset..<end]); offset = end; let n = slice.count

            var fetched = [BatchedNode?](repeating: nil, count: n)
            let fetchOne: (Int) -> BatchedNode = { i in
                let it = slice[i], needKids = it.depth < opts.maxDepth
                if it.depth == 0 { return readBatchedNode(it.el, fetchChildren: needKids, maxValueLen: maxValLen, preferVisRowsFirst: it.preferVisRows, includeScrollbars: opts.includeScrollbars, compact: false) }
                if useRolePushdown, let rf = roleLower { return readRolePushedNode(it.el, fetchChildren: needKids, roleLower: rf, maxValueLen: maxValLen, preferVisRows: it.preferVisRows, includeScrollbars: opts.includeScrollbars, compact: opts.compact) }
                return readBatchedNode(it.el, fetchChildren: needKids, maxValueLen: maxValLen, preferVisRowsFirst: it.preferVisRows, includeScrollbars: opts.includeScrollbars, compact: opts.compact)
            }
            if n < 6 {
                for i in 0..<n { fetched[i] = fetchOne(i) }
            } else {
                let workers = min(6, min(n, max(4, ProcessInfo.processInfo.activeProcessorCount))), perW = (n + workers - 1) / workers, lock = NSLock()
                DispatchQueue.concurrentPerform(iterations: workers) { w in
                    let s = w * perW, e = min(n, s + perW); guard s < e else { return }
                    var local: [(Int, BatchedNode)] = []; local.reserveCapacity(e - s)
                    for i in s..<e { local.append((i, fetchOne(i))) }
                    lock.lock(); for (i, nd) in local { fetched[i] = nd }; lock.unlock()
                }
            }

            for i in 0..<n {
                guard let node = fetched[i] else { continue }
                let it = slice[i]; visitedCount += 1
                if it.depth > maxObservedDepth { maxObservedDepth = it.depth }
                if it.depth == 0 { rootNode = node; if effectiveWindowFrame == nil, let rf = node.frame, rf.width > 0 && rf.height > 0 { effectiveWindowFrame = rf } }
                if !opts.includeScrollbars && node.role == "AXScrollBar" { continue }

                if it.depth > 0 {
                    let geom = passesGeometryFilter(frame: node.frame, includeZeroSize: opts.includeZeroSize, visibleOnly: opts.visibleOnly, windowFrame: effectiveWindowFrame, region: opts.region)
                    if !geom.passed { if geom.isZeroSize { skippedZeroSize += 1 } }
                    else if matchesNodeFilter(node, queryLower: queryLower, roleFilterLower: roleLower) {
                        let isKnown = node.isKnownInteractive || node.editable
                        let skipEmpty = shouldSkipEmptyContainer(role: node.role, hasText: node.hasText, hasExplicitFilter: hasExplicitFilter)
                        let needActs = opts.interactiveOnly && !isKnown && node.hasVisibleArea && isClickableCandidateRole(node.role, hasText: node.hasText)
                        if !(opts.interactiveOnly && !isKnown && !needActs) && !(!opts.interactiveOnly && skipEmpty && node.role != "AXWindow") {
                            if !needActs && rows.count >= opts.maxElements { truncated = true; leftoverForProbe = Array(slice[(i + 1)...]) + Array(uniqueLevel[offset...]) + nextLevel; break levelLoop }
                            let fetchActs = shouldFetchActionsForElement(role: node.role, isKnownInteractive: node.isKnownInteractive, editable: node.editable, hasText: node.hasText, hasVisibleArea: node.hasVisibleArea, interactiveOnly: opts.interactiveOnly, compact: opts.compact, filterMatched: true)
                            let acts = fetchActs ? filteredElementActions(it.el) : []
                            let strong = acts.contains(where: { ACTIONABLE_AX_ACTIONS.contains($0) && $0 != "AXShowMenu" })
                            let interactive = isKnown ? node.hasVisibleArea : (node.role == "AXImage" ? (strong && node.hasVisibleArea) : (strong && node.hasText && node.hasVisibleArea))
                            if opts.interactiveOnly ? interactive : (!skipEmpty || interactive || node.role == "AXWindow") {
                                if rows.count >= opts.maxElements { truncated = true; leftoverForProbe = Array(slice[(i + 1)...]) + Array(uniqueLevel[offset...]) + nextLevel; break levelLoop }
                                rows.append(buildElementDict(node, depth: it.depth, appIsActive: opts.appIsActive, actions: acts, compact: opts.compact, includeZeroSize: opts.includeZeroSize))
                                keptLocators.append(buildElementLocator(node, depth: it.depth)); keptElements.append(it.el)
                            }
                        }
                    }
                }
                if it.depth < opts.maxDepth {
                    if node.role == "AXWebArea" { hasWebArea = true; if node.children.isEmpty { hasEmptyWebArea = true } }
                    let childVis = (node.role == "AXScrollArea")
                    for c in node.children { nextLevel.append(QItem(el: c, depth: it.depth + 1, preferVisRows: childVis)) }
                }
            }
        }
        currentLevel = nextLevel
    }

    if probeEmptyWebArea && !hasEmptyWebArea && truncated && !timedOut {
        let probeDl = min(deadline, nowMicros() &+ 150_000)
        var head = 0, probed = 0
        while head < leftoverForProbe.count && probed < 300 && nowMicros() <= probeDl {
            let it = leftoverForProbe[head]; head += 1
            guard seen.insert(AXBox(el: it.el)).inserted else { continue }
            probed += 1
            var valsCF: CFArray?
            guard AXUIElementCopyMultipleAttributeValues(it.el, PROBE_ROLE_CHILDREN_CF, [], &valsCF) == .success, let a = valsCF else { continue }
            let n = CFArrayGetCount(a), role = cfStr(a, 0, n) ?? ""
            if role == "AXScrollBar" || it.depth >= opts.maxDepth { continue }
            let kids = cfAXList(a, 1, n) ?? []
            if role == "AXWebArea" && kids.isEmpty { hasEmptyWebArea = true; break }
            for c in kids { leftoverForProbe.append(QItem(el: c, depth: it.depth + 1, preferVisRows: false)) }
        }
    }
    return WalkAXResult(rows: rows, locators: keptLocators, elements: keptElements, visitedCount: visitedCount, maxObservedDepth: maxObservedDepth, skippedZeroSize: skippedZeroSize, truncated: truncated, timedOut: timedOut, hasWebArea: hasWebArea, hasEmptyWebArea: hasEmptyWebArea, rootNode: rootNode)
}

// MARK: - Snapshot & Element Action Handlers

func handleSnapshotOrFind(cmd: String, args: [String: Any]) throws -> [String: Any] {
    try requireAX(cmd)
    let isFind = cmd == "ax.find", rootTok = strVal(args["root_token"]), compact = boolVal(args["compact"], default: false)
    let noCommit = boolVal(args["no_commit"], default: false), sameWinTok = strVal(args["same_window_as_token"])
    let visibleOnly = boolVal(args["visible_only"], default: false), regionRect = try parseRegionArg(args["region"])
    let targetPid: pid_t, appName: String, appBundleId: String, appPath: String, appActive: Bool, appHidden: Bool
    let appEl: AXUIElement, walkRoot: AXUIElement, totalWindows: Int
    var wid: Int?, windowTitle = "", windowRole = "AXWindow", windowFrame: CGRect? = nil, windowMinimized: Bool? = nil
    var baseScopeKey = "", scopeKey = "", explicitPendingWeb = false

    if let rt = rootTok {
        let (rootEl, rec) = try lookupToken(rt)
        let ra = NSRunningApplication(processIdentifier: rec.pid), m = ra.map { LiveAppRegistry.shared.meta(for: $0) }
        targetPid = rec.pid; appName = m?.name ?? rec.appName; appBundleId = m?.bundleId ?? rec.bundleId; appPath = m?.path ?? rec.appPath
        appActive = ra?.isActive ?? false; appHidden = m?.isHidden ?? false
        appEl = axElementApp(targetPid, timeoutSec: 0.7); walkRoot = rootEl; wid = rec.windowId ?? axWindowIDForElement(rootEl)
        totalWindows = 1; windowTitle = rec.windowTitle
        windowFrame = visibleOnly ? (wid.flatMap { windowOwnerApp(windowId: $0)?.bounds } ?? axWindowFrameForElement(rootEl)) : nil
        baseScopeKey = rec.baseScopeKey; scopeKey = "\(rec.baseScopeKey)#root:\(rt)"
    } else if let st = sameWinTok {
        let (_, rec) = try lookupToken(st)
        let ra = NSRunningApplication(processIdentifier: rec.pid), m = ra.map { LiveAppRegistry.shared.meta(for: $0) }
        targetPid = rec.pid; appName = m?.name ?? rec.appName; appBundleId = m?.bundleId ?? rec.bundleId; appPath = m?.path ?? rec.appPath
        appActive = ra?.isActive ?? false; appHidden = m?.isHidden ?? false
        appEl = axElementApp(targetPid, timeoutSec: 0.7)
        let (win, resolvedWid, winCount) = try resolveWindow(appEl: appEl, windowId: rec.windowId, windowIndex: nil, windowTitle: rec.windowTitle.isEmpty ? nil : rec.windowTitle)
        walkRoot = win; wid = resolvedWid; totalWindows = winCount
    } else {
        let (app, reqWid) = try resolveApp(args), m = LiveAppRegistry.shared.meta(for: app)
        targetPid = m.pid; appName = m.name; appBundleId = m.bundleId; appPath = m.path; appActive = app.isActive; appHidden = m.isHidden
        appEl = axElementApp(targetPid, timeoutSec: 0.45)
        if boolVal(args["enable_enhanced_ax"], default: false) {
            let e1Set = axIsSettable(appEl, kAXManualAccessibilityAttr), e1 = axSet(appEl, kAXManualAccessibilityAttr, kCFBooleanTrue)
            let e2Set = axIsSettable(appEl, kAXEnhancedUserInterfaceAttr), e2 = axSet(appEl, kAXEnhancedUserInterfaceAttr, kCFBooleanTrue)
            markEnhancedAttempted(targetPid)
            if e1 == .success { if !isEnhancedEffective(targetPid) { markEnhancedEffective(targetPid); usleep(35_000) } }
            else if isEnhancedAXSetEffective(err: e1, wasSettable: e1Set) || isEnhancedAXSetEffective(err: e2, wasSettable: e2Set) {
                explicitPendingWeb = true; if !isEnhancedEffective(targetPid) { usleep(35_000) }
            }
        }
        let (win, resolvedWid, winCount) = try resolveWindow(appEl: appEl, windowId: reqWid, windowIndex: optInt(args["window_index"]), windowTitle: strVal(args["window_title"]))
        walkRoot = win; wid = resolvedWid; totalWindows = winCount
    }

    let disableAuto = (rootTok != nil) || boolVal(args["disable_auto_enhanced_ax"], default: false), alreadyEnh = isEnhancedAttempted(targetPid)
    let walkOpts = WalkOptions(
        appIsActive: appActive, maxDepth: max(1, min(50, intVal(args["max_depth"], default: isFind ? 32 : 30))),
        maxElements: max(1, min(500, intVal(args["max_elements"], default: isFind ? 40 : 120))),
        interactiveOnly: boolVal(args["interactive_only"], default: false), includeScrollbars: boolVal(args["include_scrollbars"], default: false),
        includeZeroSize: boolVal(args["include_zero_size"], default: false), visibleOnly: visibleOnly, windowFrame: windowFrame,
        region: regionRect, compact: compact, query: strVal(args["query"]), roleFilter: strVal(args["role"]),
        budgetMs: max(300, min(8000, intVal(args["budget_ms"], default: 2500)))
    )
    var walk = walkAXTree(root: walkRoot, opts: walkOpts, probeEmptyWebArea: !disableAuto && !alreadyEnh)
    if explicitPendingWeb && walk.hasWebArea { markEnhancedEffective(targetPid) }

    if shouldAutoEnableEnhancedAX(disableAuto: disableAuto, alreadyEnhanced: alreadyEnh, visitedCount: walk.visitedCount, rowCount: walk.rows.count, hasEmptyWebArea: walk.hasEmptyWebArea) {
        let before = (walk.visitedCount, walk.rows.count, walk.hasEmptyWebArea)
        let rootRole = walk.rootNode?.role ?? axString(walkRoot, kAXRoleAttribute as CFString) ?? "AXWindow"
        let e1Set = axIsSettable(appEl, kAXManualAccessibilityAttr), e1 = axSet(appEl, kAXManualAccessibilityAttr, kCFBooleanTrue)
        var e2Set = false, e2: AXError = .failure
        if shouldTryEnhancedUserInterface(hasEmptyWebArea: walk.hasEmptyWebArea, manualAxResult: e1, rootRole: rootRole) {
            e2Set = axIsSettable(appEl, kAXEnhancedUserInterfaceAttr); e2 = axSet(appEl, kAXEnhancedUserInterfaceAttr, kCFBooleanTrue)
        }
        markEnhancedAttempted(targetPid)
        if isEnhancedAXSetEffective(err: e1, wasSettable: e1Set) || isEnhancedAXSetEffective(err: e2, wasSettable: e2Set) {
            usleep(45_000)
            walk = walkAXTree(root: walkRoot, opts: walkOpts, probeEmptyWebArea: false)
            if didEnhancedAXActuallyHelp(manualAxSucceeded: e1 == .success, beforeVisited: before.0, afterVisited: walk.visitedCount, beforeRows: before.1, afterRows: walk.rows.count, beforeEmptyWebArea: before.2, afterEmptyWebArea: walk.hasEmptyWebArea) { markEnhancedEffective(targetPid) }
        }
    }

    if rootTok == nil {
        windowTitle = walk.rootNode?.title ?? axString(walkRoot, kAXTitleAttribute as CFString) ?? ""
        windowRole = (walk.rootNode?.role.isEmpty == false ? walk.rootNode!.role : nil) ?? "AXWindow"
        windowFrame = walk.rootNode?.frame ?? axFrame(walkRoot)
        windowMinimized = axBool(walkRoot, kAXMinimizedAttribute as CFString)
        baseScopeKey = "\(targetPid):\(wid.map(String.init) ?? (windowTitle.isEmpty ? "win0" : windowTitle))"; scopeKey = baseScopeKey
    }

    let sid = noCommit ? "" : allocateSnapshotId()
    var elemMap: [String: AXUIElement] = [:], elemMeta: [String: [String: Any]] = [:], boxToToken: [AXBox: String] = [:], taggedRows: [[String: Any]] = []
    taggedRows.reserveCapacity(walk.rows.count)
    for (idx, row) in walk.rows.enumerated() {
        if noCommit { taggedRows.append(row); continue }
        let tok = "\(sid):e\(idx + 1)"; var copy = row; copy["token"] = tok; taggedRows.append(copy)
        let el = walk.elements[idx]; elemMap[tok] = el; elemMeta[tok] = walk.locators[idx]; boxToToken[AXBox(el: el)] = tok
    }

    var focusedInfo: [String: Any]? = nil
    if let fel = asAX(axCopy(appEl, kAXFocusedUIElementAttribute as CFString).1) {
        let ex = extractElementInfo(fel, depth: 0, appIsActive: appActive, fetchActions: !compact && !noCommit, compact: compact)
        var fInfo = ex.info
        if !noCommit {
            if let existing = boxToToken[AXBox(el: fel)] { fInfo["token"] = existing }
            else { let ft = "\(sid):e\(taggedRows.count + 1)"; elemMap[ft] = fel; elemMeta[ft] = ex.locator; fInfo["token"] = ft }
        }
        focusedInfo = fInfo
    }

    if !noCommit {
        commitSnapshot(SnapshotRecord(snapshotId: sid, scopeKey: scopeKey, baseScopeKey: baseScopeKey, pid: targetPid, windowId: wid, appName: appName, bundleId: appBundleId, appPath: appPath, windowTitle: windowTitle, elements: elemMap, elementMeta: elemMeta), supersedeScope: !isFind)
    }

    var winInfo: [String: Any] = ["title": windowTitle, "role": windowRole, "total_windows": totalWindows]
    if let w = wid { winInfo["window_id"] = w }; if let f = windowFrame { winInfo["frame"] = rectDict(f) }; if let m = windowMinimized { winInfo["minimized"] = m }
    var appDict: [String: Any] = ["name": appName, "bundle_id": appBundleId, "pid": Int(targetPid), "active": appActive, "hidden": appHidden]
    if !appPath.isEmpty { appDict["path"] = appPath }

    var result: [String: Any] = [
        "app": appDict, "window": winInfo, "element_count": taggedRows.count,
        "visited_nodes": walk.visitedCount, "max_element_depth": walk.maxObservedDepth,
        "enhanced_ax_used": isEnhancedEffective(targetPid), "truncated": walk.truncated, "timed_out": walk.timedOut, "elements": taggedRows
    ]
    if !noCommit { result["snapshot_id"] = sid }
    if walk.skippedZeroSize > 0 { result["skipped_zero_size"] = walk.skippedZeroSize }
    if compact { result["compact"] = true }
    if let rt = rootTok {
        var rm: [String: Any] = ["token": rt]
        if let rn = walk.rootNode {
            rm["role"] = rn.role; if let t = rn.title { rm["title"] = t }; if let l = rn.label, l != rn.title { rm["label"] = l }
            if let fr = rn.frame, fr.width > 0 && fr.height > 0 { rm["frame"] = rectDict(fr) }
        }
        result["root"] = rm
    }
    if let fi = focusedInfo { result["focused"] = fi }
    if boolVal(args["include_screenshot"], default: false) {
        guard let cw = wid, cw > 0 else { throw DriverError("CAPTURE_FAILED", "target window has no capturable CGWindowID (e.g. Finder desktop surface); omit include_screenshot or target a standard window") }
        var cap = try captureImage(windowId: cw, displayIndex: nil, maxWidth: max(320, min(2560, intVal(args["max_width"], default: 1280))), format: strVal(args["format"]) ?? "jpeg", quality: numVal(args["quality"], default: 0.8))
        let cb = (rootTok != nil) ? (windowOwnerApp(windowId: cw)?.bounds ?? axWindowFrameForElement(walkRoot) ?? windowFrame) : (windowFrame ?? axFrame(walkRoot))
        if let f = cb { cap["logical_bounds"] = rectDict(f) }
        result["screenshot"] = cap
    }
    return ["method": isFind ? "ax.find" : "ax.snapshot", "result": result]
}

private let NAMED_AX_ACTIONS: [String: (ax: String, label: String)] = [
    "press": (kAXPressAction as String, "press"), "click": (kAXPressAction as String, "press"), "open": ("AXOpen", "open"),
    "pick": (kAXPickAction as String, "pick"), "confirm": (kAXConfirmAction as String, "confirm"), "cancel": (kAXCancelAction as String, "cancel"),
    "show_menu": (kAXShowMenuAction as String, "show_menu"), "right_click": (kAXShowMenuAction as String, "show_menu"),
    "increment": (kAXIncrementAction as String, "increment"), "decrement": (kAXDecrementAction as String, "decrement"),
    "raise": (kAXRaiseAction as String, "raise"), "scroll_into_view": (kAXScrollToVisibleAction as String, "scroll_into_view")
]

// MARK: - Locator Specification, Scoring & Short-Circuit Resolution

struct LocatorSpec {
    let roleLower: String?
    let subroleLower: String?
    let titleLower: String?
    let labelLower: String?
    let descLower: String?
    let idLower: String?
    let queryLower: String?
    let depthHint: Int?

    var hasConstraint: Bool {
        roleLower != nil || subroleLower != nil || titleLower != nil || labelLower != nil || descLower != nil || idLower != nil || queryLower != nil
    }
}

func parseLocatorSpec(_ raw: Any?) throws -> LocatorSpec {
    func norm(_ v: Any?) -> String? {
        guard let s = v as? String else { return nil }
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return t.isEmpty ? nil : t
    }
    if let q = raw as? String {
        let spec = LocatorSpec(roleLower: nil, subroleLower: nil, titleLower: nil, labelLower: nil, descLower: nil, idLower: nil, queryLower: norm(q), depthHint: nil)
        guard spec.hasConstraint else { throw DriverError("BAD_ARGS", "locator string cannot be empty") }
        return spec
    }
    guard let dict = raw as? [String: Any] else {
        throw DriverError("BAD_ARGS", "locator must be an object {role, title, label, description, identifier, subrole, query, depth} or non-empty query string")
    }
    let spec = LocatorSpec(
        roleLower: norm(dict["role"]),
        subroleLower: norm(dict["subrole"]),
        titleLower: norm(dict["title"]),
        labelLower: norm(dict["label"]),
        descLower: norm(dict["description"]),
        idLower: norm(dict["identifier"]),
        queryLower: norm(dict["query"]),
        depthHint: optInt(dict["depth"]).flatMap { $0 >= 0 ? $0 : nil }
    )
    guard spec.hasConstraint else {
        throw DriverError("BAD_ARGS", "locator must include at least one of role, subrole, title, label, description, identifier, query")
    }
    return spec
}

func scoreLocatorMatch(node: BatchedNode, depth: Int, spec: LocatorSpec) -> Int {
    let rLow = node.role.lowercased()
    let sLow = (node.subrole ?? "").lowercased()
    if let rf = spec.roleLower, rLow != rf && !rLow.contains(rf) && sLow != rf { return 0 }
    if let sf = spec.subroleLower, sLow != sf { return 0 }

    let idLow = node.identifier?.lowercased() ?? ""
    let tLow = node.title?.lowercased() ?? ""
    let lLow = node.label?.lowercased() ?? ""
    let dLow = node.desc?.lowercased() ?? ""

    var score = (spec.roleLower != nil) ? ((rLow == spec.roleLower!) ? 20 : 10) : 5
    if let wantId = spec.idLower {
        if idLow == wantId { score += 100 }
        else if !idLow.isEmpty && idLow.contains(wantId) { score += 45 }
        else { return 0 }
    }

    let textFields = [tLow, lLow, dLow].filter { !$0.isEmpty }
    func scoreText(_ want: String, primary: String) -> Int {
        if !primary.isEmpty && primary == want { return 50 }
        if textFields.contains(want) { return 35 }
        if !primary.isEmpty && primary.contains(want) { return 25 }
        if textFields.contains(where: { $0.contains(want) }) { return 15 }
        return 0
    }
    var textRequired = false, textMatched = false
    if let wt = spec.titleLower { textRequired = true; let s = scoreText(wt, primary: tLow); if s > 0 { score += s; textMatched = true } }
    if let wl = spec.labelLower { textRequired = true; let s = scoreText(wl, primary: lLow); if s > 0 { score += s; textMatched = true } }
    if let wd = spec.descLower { textRequired = true; let s = scoreText(wd, primary: dLow); if s > 0 { score += s; textMatched = true } }
    if textRequired && !textMatched { return 0 }

    if let q = spec.queryLower {
        let hay = [node.title, node.desc, node.label, node.placeholder, node.valuePreview, node.identifier, node.role, node.subrole]
        guard hay.contains(where: { $0?.lowercased().contains(q) == true }) else { return 0 }
        score += 20
    }
    if node.hasVisibleArea { score += 8 }
    if let dh = spec.depthHint {
        if depth == dh { score += 10 }
        else if abs(depth - dh) <= 2 { score += 5 }
    }
    return score
}

func findBestElementByLocator(root: AXUIElement, spec: LocatorSpec, maxDepth: Int, budgetMs: Int, includeZeroSize: Bool) -> (el: AXUIElement, node: BatchedNode, depth: Int, score: Int, visited: Int, timedOut: Bool)? {
    let deadline = nowMicros() &+ UInt64(max(200, min(8_000, budgetMs))) * 1000
    let useRolePushdown = spec.roleLower != nil && spec.queryLower == nil
    var seen = Set<AXBox>(minimumCapacity: 256)
    var best: (el: AXUIElement, node: BatchedNode, depth: Int, score: Int)? = nil
    var visited = 0, timedOut = false

    struct QItem { let el: AXUIElement, depth: Int, preferVisRows: Bool }
    var currentLevel = [QItem(el: root, depth: 0, preferVisRows: false)]
    let strongThreshold = (spec.idLower != nil) ? 118 : ((spec.titleLower != nil || spec.labelLower != nil || spec.descLower != nil) ? 78 : 0)

    levelLoop: while !currentLevel.isEmpty {
        if nowMicros() > deadline { timedOut = true; break }
        let uniqueLevel = currentLevel.filter { seen.insert(AXBox(el: $0.el)).inserted }
        if uniqueLevel.isEmpty { break }

        var nextLevel: [QItem] = [], offset = 0
        while offset < uniqueLevel.count {
            if nowMicros() > deadline { timedOut = true; break levelLoop }
            let rem = 6000 - visited
            if rem <= 0 { break levelLoop }
            let end = min(uniqueLevel.count, offset + min(64, rem))
            let slice = Array(uniqueLevel[offset..<end]); offset = end; let n = slice.count

            var fetched = [BatchedNode?](repeating: nil, count: n)
            let fetchOne: (Int) -> BatchedNode = { i in
                let it = slice[i], needKids = it.depth < maxDepth
                if useRolePushdown, let rf = spec.roleLower, it.depth > 0 {
                    return readRolePushedNode(it.el, fetchChildren: needKids, roleLower: rf, maxValueLen: 80, preferVisRows: it.preferVisRows, includeScrollbars: false, compact: false)
                }
                return readBatchedNode(it.el, fetchChildren: needKids, maxValueLen: 80, preferVisRowsFirst: it.preferVisRows, includeScrollbars: false, compact: false)
            }
            if n < 6 {
                for i in 0..<n { fetched[i] = fetchOne(i) }
            } else {
                let workers = min(6, min(n, max(4, ProcessInfo.processInfo.activeProcessorCount))), perW = (n + workers - 1) / workers, lock = NSLock()
                DispatchQueue.concurrentPerform(iterations: workers) { w in
                    let s = w * perW, e = min(n, s + perW); guard s < e else { return }
                    var local: [(Int, BatchedNode)] = []; local.reserveCapacity(e - s)
                    for i in s..<e { local.append((i, fetchOne(i))) }
                    lock.lock(); for (i, nd) in local { fetched[i] = nd }; lock.unlock()
                }
            }

            for i in 0..<n {
                guard let node = fetched[i] else { continue }
                let it = slice[i]; visited += 1
                if node.role == "AXScrollBar" { continue }
                if it.depth > 0 {
                    if includeZeroSize || node.hasVisibleArea {
                        let sc = scoreLocatorMatch(node: node, depth: it.depth, spec: spec)
                        if sc > 0 && (best == nil || sc > best!.score) {
                            best = (it.el, node, it.depth, sc)
                            // Immediate short-circuit on exact visible identifier match.
                            if spec.idLower != nil && sc >= 120 && node.hasVisibleArea {
                                return (it.el, node, it.depth, sc, visited, false)
                            }
                        }
                    }
                }
                if it.depth < maxDepth {
                    let childVis = (node.role == "AXScrollArea")
                    for c in node.children { nextLevel.append(QItem(el: c, depth: it.depth + 1, preferVisRows: childVis)) }
                }
            }
        }
        // Stop at the shallowest BFS level once we have a strong exact match.
        if let b = best, strongThreshold > 0 && b.score >= strongThreshold && b.node.hasVisibleArea {
            return (b.el, b.node, b.depth, b.score, visited, false)
        }
        currentLevel = nextLevel
    }
    guard let b = best else { return nil }
    return (b.el, b.node, b.depth, b.score, visited, timedOut)
}

func handleElementAction(_ args: [String: Any]) throws -> [String: Any] {
    try requireAX("ax.act")
    guard let token = strVal(args["element_token"]) ?? strVal(args["token"]) else { throw DriverError("BAD_ARGS", "element_token is required") }
    let (el, rec) = try lookupToken(token)
    return try performElementActionOn(el: el, rec: rec, tokenLabel: token, args: args, methodPrefix: "")
}

func handleElementActionByLocator(_ args: [String: Any]) throws -> [String: Any] {
    try requireAX("ax.act_locator")
    let spec = try parseLocatorSpec(args["locator"])
    let rootTok = strVal(args["root_token"])
    let includeZeroSize = boolVal(args["include_zero_size"], default: false)
    let maxDepth = max(1, min(50, intVal(args["max_depth"], default: 36)))
    let budgetMs = max(300, min(8000, intVal(args["budget_ms"], default: 2500)))

    let targetPid: pid_t, appName: String, appBundleId: String, appPath: String
    let appEl: AXUIElement, walkRoot: AXUIElement, wid: Int?, windowTitle: String

    if let rt = rootTok {
        let (rootEl, rec) = try lookupToken(rt)
        let ra = NSRunningApplication(processIdentifier: rec.pid), m = ra.map { LiveAppRegistry.shared.meta(for: $0) }
        targetPid = rec.pid; appName = m?.name ?? rec.appName; appBundleId = m?.bundleId ?? rec.bundleId; appPath = m?.path ?? rec.appPath
        appEl = axElementApp(targetPid, timeoutSec: 0.45); walkRoot = rootEl; wid = rec.windowId ?? axWindowIDForElement(rootEl); windowTitle = rec.windowTitle
    } else {
        let (app, reqWid) = try resolveApp(args), m = LiveAppRegistry.shared.meta(for: app)
        targetPid = m.pid; appName = m.name; appBundleId = m.bundleId; appPath = m.path
        appEl = axElementApp(targetPid, timeoutSec: 0.45)
        if boolVal(args["enable_enhanced_ax"], default: false) {
            let e1Set = axIsSettable(appEl, kAXManualAccessibilityAttr), e1 = axSet(appEl, kAXManualAccessibilityAttr, kCFBooleanTrue)
            let e2Set = axIsSettable(appEl, kAXEnhancedUserInterfaceAttr), e2 = axSet(appEl, kAXEnhancedUserInterfaceAttr, kCFBooleanTrue)
            markEnhancedAttempted(targetPid)
            if e1 == .success { if !isEnhancedEffective(targetPid) { markEnhancedEffective(targetPid); usleep(35_000) } }
            else if isEnhancedAXSetEffective(err: e1, wasSettable: e1Set) || isEnhancedAXSetEffective(err: e2, wasSettable: e2Set) {
                if !isEnhancedEffective(targetPid) { usleep(35_000) }
            }
        }
        let (win, resolvedWid, _) = try resolveWindow(appEl: appEl, windowId: reqWid, windowIndex: optInt(args["window_index"]), windowTitle: strVal(args["window_title"]))
        walkRoot = win; wid = resolvedWid; windowTitle = axString(win, kAXTitleAttribute as CFString) ?? ""
    }

    // Ultra-fast shortcut (<1ms): check focused element first when locator has a strong exact constraint.
    var match: (el: AXUIElement, node: BatchedNode, depth: Int, score: Int, visited: Int, timedOut: Bool)? = nil
    if rootTok == nil, let fel = asAX(axCopy(appEl, kAXFocusedUIElementAttribute as CFString).1) {
        let node = readBatchedNode(fel, fetchChildren: false, maxValueLen: 80, compact: false)
        let sc = scoreLocatorMatch(node: node, depth: 0, spec: spec)
        if sc >= 78 && (includeZeroSize || node.hasVisibleArea) {
            match = (fel, node, 0, sc, 1, false)
        }
    }
    if match == nil {
        match = findBestElementByLocator(root: walkRoot, spec: spec, maxDepth: maxDepth, budgetMs: budgetMs, includeZeroSize: includeZeroSize)
    }
    if match == nil && rootTok == nil && !isEnhancedAttempted(targetPid) && !boolVal(args["disable_auto_enhanced_ax"], default: false) {
        let e1Set = axIsSettable(appEl, kAXManualAccessibilityAttr), e1 = axSet(appEl, kAXManualAccessibilityAttr, kCFBooleanTrue)
        let e2Set = axIsSettable(appEl, kAXEnhancedUserInterfaceAttr), e2 = axSet(appEl, kAXEnhancedUserInterfaceAttr, kCFBooleanTrue)
        markEnhancedAttempted(targetPid)
        if isEnhancedAXSetEffective(err: e1, wasSettable: e1Set) || isEnhancedAXSetEffective(err: e2, wasSettable: e2Set) {
            usleep(45_000)
            match = findBestElementByLocator(root: walkRoot, spec: spec, maxDepth: maxDepth, budgetMs: budgetMs, includeZeroSize: includeZeroSize)
            if match != nil { markEnhancedEffective(targetPid) }
        }
    }
    if match == nil, let fel = asAX(axCopy(appEl, kAXFocusedUIElementAttribute as CFString).1) {
        let node = readBatchedNode(fel, fetchChildren: false, maxValueLen: 80, compact: false)
        let sc = scoreLocatorMatch(node: node, depth: 0, spec: spec)
        if sc > 0 && (includeZeroSize || node.hasVisibleArea) {
            match = (fel, node, 0, sc, 1, false)
        }
    }

    guard let hit = match else {
        throw DriverError("ELEMENT_NOT_FOUND", "no element matched locator in \(appName)", remediation: "refresh with macos_inspect(mode='window_state' or 'find_elements') to verify the locator or check window state", detail: ["app": appName, "bundle_id": appBundleId, "pid": Int(targetPid), "window_id": wid ?? 0])
    }

    let locDict = buildElementLocator(hit.node, depth: hit.depth)
    let rec = SnapshotRecord(
        snapshotId: "locator", scopeKey: "\(targetPid):\(wid.map(String.init) ?? "win0")", baseScopeKey: "\(targetPid):\(wid.map(String.init) ?? "win0")",
        pid: targetPid, windowId: wid, appName: appName, bundleId: appBundleId, appPath: appPath, windowTitle: windowTitle,
        elements: ["locator": hit.el], elementMeta: ["locator": locDict]
    )
    var out = try performElementActionOn(el: hit.el, rec: rec, tokenLabel: "locator", args: args, methodPrefix: "locator+")
    if var res = out["result"] as? [String: Any] {
        res["matched_by"] = "locator"
        res["matched_score"] = hit.score
        res["visited_nodes"] = hit.visited
        out["result"] = res
    }
    return out
}

func performElementActionOn(el: AXUIElement, rec: SnapshotRecord, tokenLabel: String, args: [String: Any], methodPrefix: String) throws -> [String: Any] {
    let token = tokenLabel
    let action = (strVal(args["action"]) ?? "press").lowercased()
    let appActive = NSRunningApplication(processIdentifier: rec.pid)?.isActive ?? false
    let hostElemWid = rec.windowId ?? axWindowIDForElement(el)
    var method = "\(methodPrefix)ax.\(action)", applied = false

    func buildElemBgTarget(hitPoint: CGPoint?) -> BackgroundTarget {
        let winBounds = hostElemWid.flatMap { windowOwnerApp(windowId: $0)?.bounds } ?? axWindowFrameForElement(el)
        let xpcWins = remoteXPCWindows(excluding: rec.pid)
        if !xpcWins.isEmpty, let hit = detectRemoteXPCForElement(el, hostPid: rec.pid, hostWid: hostElemWid, xpcWins: xpcWins) {
            let ew = hit.wid ?? xpcWins.first(where: { $0.ownerPid == hit.pid && (hitPoint == nil || $0.bounds.contains(hitPoint!)) })?.wid ?? hostElemWid
            let eb = xpcWins.first(where: { $0.wid == ew })?.bounds ?? winBounds
            let xpcBid = NSRunningApplication(processIdentifier: hit.pid)?.bundleIdentifier ?? xpcWins.first(where: { $0.ownerPid == hit.pid })?.bundleId ?? ""
            return BackgroundTarget(pid: hit.pid, hostPid: rec.pid, appName: rec.appName, bundleId: rec.bundleId, appPath: rec.appPath, appActive: appActive, windowId: ew, hostWindowId: hostElemWid, windowBounds: eb, hasExplicitWindowSelector: ew != nil, remoteXpcPid: hit.pid, remoteXpcBundleId: xpcBid)
        }
        return resolveRemoteXPCIfNeeded(BackgroundTarget(pid: rec.pid, appName: rec.appName, bundleId: rec.bundleId, appPath: rec.appPath, appActive: appActive, windowId: hostElemWid, windowBounds: winBounds, hasExplicitWindowSelector: hostElemWid != nil), hitTestPoint: hitPoint)
    }

    var detail: [String: Any] = ["element_token": token, "snapshot_id": rec.snapshotId, "app": rec.appName, "pid": Int(rec.pid), "app_active": appActive, "action": action]
    if !rec.bundleId.isEmpty { detail["bundle_id"] = rec.bundleId }; if !rec.appPath.isEmpty { detail["path"] = rec.appPath }
    if !rec.windowTitle.isEmpty { detail["window_title"] = rec.windowTitle }; if let loc = rec.elementMeta[token] { detail["locator"] = loc }
    if let wid = hostElemWid, wid > 0 { detail["window_id"] = wid }

    func attachFrame(_ d: inout [String: Any]) { if let f = axFrame(el) { d["frame"] = rectDict(f); if f.width > 0 && f.height > 0 { d["center"] = centerDict(f) } } }
    func attachRemoteXPC(_ d: inout [String: Any]) {
        let c = d["center"] as? [String: Any], hitPt = optDouble(c?["x"]).flatMap { x in optDouble(c?["y"]).map { CGPoint(x: x, y: $0) } }
        let r = buildElemBgTarget(hitPoint: hitPt)
        if let xp = r.remoteXpcPid {
            d["host_pid"] = Int(rec.pid); d["remote_xpc_pid"] = Int(xp)
            if let b = r.remoteXpcBundleId, !b.isEmpty { d["remote_xpc_bundle_id"] = b }
            if let w = r.windowId, w > 0 { d["remote_xpc_window_id"] = w; if hostElemWid == nil { d["window_id"] = w } else if hostElemWid != w { d["host_window_id"] = hostElemWid! } }
        }
    }
    func performNamed(_ axName: String, label: String) throws {
        let err = AXUIElementPerformAction(el, axName as CFString)
        if err == .success { applied = true; method = "ax.performAction.\(axName)"; return }
        detail["ax_error"] = Int(err.rawValue); attachFrame(&detail); attachRemoteXPC(&detail); detail["available_actions"] = axActions(el)
        throw DriverError("AX_ACTION_UNSUPPORTED", "\(axName) failed on \(token) (AXError \(err.rawValue))", remediation: (label == "press" || label == "show_menu") ? "pass fallback_click=true or click at center coordinates via macos_control" : nil, detail: detail)
    }

    if let spec = NAMED_AX_ACTIONS[action] { try performNamed(spec.ax, label: spec.label) }
    else {
        switch action {
        case "read", "inspect": detail["element"] = extractElementInfo(el, depth: 0, appIsActive: appActive, fetchActions: true).info; applied = true; method = "ax.read"
        case "custom":
            guard let axAct = strVal(args["ax_action"]) else { throw DriverError("BAD_ARGS", "ax_action is required when action is 'custom'") }
            try performNamed(axAct, label: axAct)
        case "focus":
            let err = axSet(el, kAXFocusedAttribute as CFString, kCFBooleanTrue)
            guard err == .success else { throw DriverError("AX_ACTION_UNSUPPORTED", "focus failed on \(token) (AXError \(err.rawValue))") }
            applied = true; method = "ax.setFocused"
        case "set_value", "type":
            guard let text = args["text"] as? String else { throw DriverError("BAD_ARGS", "text is required for set_value") }
            if let role = axString(el, kAXRoleAttribute as CFString), !role.isEmpty { detail["role"] = role }
            let out = setAXElementText(el, text: text, append: boolVal(args["append"], default: false))
            if out.applied || out.errVal == .success {
                applied = out.applied; detail["chars"] = out.chars; method = out.applied ? out.method : "ax.setValue"
                if !out.isSecure, let rb = formatValuePreview(out.fullReadback, maxLen: 200) { detail["value_preview"] = rb }
            } else {
                attachFrame(&detail); attachRemoteXPC(&detail); detail["ax_value_error"] = Int(out.errVal.rawValue); detail["ax_selected_text_error"] = Int(out.errSel.rawValue)
                throw DriverError("AX_SET_VALUE_FAILED", "element \(token) rejected AXValue (\(out.errVal.rawValue)) and AXSelectedText (\(out.errSel.rawValue))", remediation: "pass fallback_click=true or focus the element and use macos_control(action='text.set')", detail: detail)
            }
        case "hover", "double_click", "scroll":
            guard let frame = axFrame(el), frame.width > 0 && frame.height > 0 else { throw DriverError("ELEMENT_NO_FRAME", "element \(token) has no visible frame to \(action)") }
            let pt = CGPoint(x: frame.midX, y: frame.midY), target = buildElemBgTarget(hitPoint: pt)
            if action == "hover" {
                let r = try performBackgroundMove(target: target, point: pt, revealAlternateUI: true, directElement: el)
                detail["hover"] = r; method = (r["alternate_ui_revealed"] as? Bool == true) ? "ax.showAlternateUI+bg.move" : "bg.move"
            } else if action == "double_click" {
                detail["click"] = try performBackgroundClick(target: target, point: pt, button: "left", count: 2, modifiers: (args["modifiers"] as? [String]) ?? [], sendPrimer: true); method = "bg.double_click"
            } else {
                guard let dyOpt = optDouble(args["dy"]) else { throw DriverError("BAD_ARGS", "dy is required for element scroll") }
                detail["scroll"] = try performBackgroundScroll(target: target, point: pt, dy: clampedInt(dyOpt, min: -100, max: 100), dx: clampedInt(optDouble(args["dx"]) ?? 0, min: -100, max: 100), ticks: intVal(args["ticks"], default: 1)); method = "bg.scroll"
            }
            if let xp = target.remoteXpcPid { detail["remote_xpc_pid"] = Int(xp) }
            detail["background"] = true; detail["cursor_moved"] = false; applied = true
        default: throw DriverError("BAD_ACTION", "unknown element action '\(action)'")
        }
    }

    attachFrame(&detail)
    if (action == "set_value" || action == "type") && !applied { attachRemoteXPC(&detail) }
    if applied && action != "read" && action != "inspect", let c = detail["center"] as? [String: Any],
       let cx = optDouble(c["x"]), let cy = optDouble(c["y"]),
       !["hover", "double_click", "scroll"].contains(action) {
        let vKind: String = (action == "show_menu" || action == "right_click") ? "right_click"
            : ((action == "set_value" || action == "type") ? "type" : "click")
        emitVirtualCursorAsync(kind: vKind, x: CGFloat(cx), y: CGFloat(cy))
    }
    detail["applied"] = applied
    let finalMethod = (!methodPrefix.isEmpty && !method.hasPrefix(methodPrefix)) ? (methodPrefix + method) : method
    return ["method": finalMethod, "result": detail]
}

// MARK: - Fast Non-Invalidating Focused Probe

func handleAXFocused(_ args: [String: Any]) throws -> [String: Any] {
    try requireAX("ax.focused")
    let (app, reqWid) = try resolveApp(args)
    let m = LiveAppRegistry.shared.meta(for: app)
    let appEl = axElementApp(m.pid, timeoutSec: 0.4)
    var appDict: [String: Any] = ["name": m.name, "bundle_id": m.bundleId, "pid": Int(m.pid), "active": app.isActive]
    if !m.path.isEmpty { appDict["path"] = m.path }

    var out: [String: Any] = ["app": appDict]
    if let fw = asAX(axCopy(appEl, kAXFocusedWindowAttribute as CFString).1) {
        var winDict: [String: Any] = ["title": axString(fw, kAXTitleAttribute as CFString) ?? ""]
        if let wid = axWindowID(fw) ?? reqWid { winDict["window_id"] = wid }
        if let fr = axFrame(fw), fr.width > 0 && fr.height > 0 { winDict["frame"] = rectDict(fr) }
        out["window"] = winDict
    } else if let rw = reqWid {
        out["window"] = ["window_id": rw]
    }
    if let fel = asAX(axCopy(appEl, kAXFocusedUIElementAttribute as CFString).1) {
        var info = extractElementInfo(fel, depth: 0, appIsActive: app.isActive, fetchActions: false, compact: true).info
        if axString(fel, kAXSubroleAttribute as CFString) == "AXSecureTextField" {
            info.removeValue(forKey: "value")
            info["secure"] = true
        }
        out["focused"] = info
    }
    return ["method": "ax.focused", "result": out]
}
