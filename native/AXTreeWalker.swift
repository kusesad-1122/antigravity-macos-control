import Foundation
import Darwin
import Cocoa
import ApplicationServices
import CoreGraphics

// MARK: - Batched AX Attribute Lists

let BATCH_ATTRS_LEAF: [CFString] = [
    kAXRoleAttribute as CFString,          // 0
    kAXSubroleAttribute as CFString,       // 1
    kAXTitleAttribute as CFString,         // 2
    kAXDescriptionAttribute as CFString,   // 3
    kAXLabelAttr,                          // 4
    kAXPlaceholderAttr,                    // 5
    kAXIdentifierAttribute as CFString,    // 6
    kAXValueAttribute as CFString,         // 7
    kAXEnabledAttribute as CFString,       // 8
    kAXFocusedAttribute as CFString,       // 9
    kAXPositionAttribute as CFString,      // 10
    kAXSizeAttribute as CFString           // 11
]
let BATCH_ATTRS_LEAF_CF: CFArray = BATCH_ATTRS_LEAF as CFArray

let BATCH_ATTRS_WITH_CHILDREN: [CFString] = BATCH_ATTRS_LEAF + [
    kAXChildrenAttribute as CFString,      // 12
    "AXVisibleRows" as CFString            // 13
]
let BATCH_ATTRS_WITH_CHILDREN_CF: CFArray = BATCH_ATTRS_WITH_CHILDREN as CFArray

let BATCH_ATTRS_WITH_VISROWS_CF: CFArray = (BATCH_ATTRS_LEAF + [
    "AXVisibleRows" as CFString            // 12
]) as CFArray

let PROBE_ROLE_CHILDREN_CF: CFArray = [
    kAXRoleAttribute as CFString,          // 0
    kAXChildrenAttribute as CFString       // 1
] as CFArray

let BATCH_WINDOW_ATTRS_CF: CFArray = [
    kAXTitleAttribute as CFString,         // 0
    kAXRoleAttribute as CFString,          // 1
    kAXSubroleAttribute as CFString,       // 2
    kAXPositionAttribute as CFString,      // 3
    kAXSizeAttribute as CFString,          // 4
    kAXMinimizedAttribute as CFString,     // 5
    kAXMainAttribute as CFString           // 6
] as CFArray

// MARK: - Snapshot Store (Stale Token Protection)

struct SnapshotRecord {
    let snapshotId: String
    let scopeKey: String
    let baseScopeKey: String
    let pid: pid_t
    let windowId: Int?
    let appName: String
    let bundleId: String
    let appPath: String
    let windowTitle: String
    let createdAt: Date
    var elements: [String: AXUIElement]
    var elementMeta: [String: [String: Any]]
}

var snapshotSeq: Int = 0
var snapshotsById: [String: SnapshotRecord] = [:]
private var snapshotOrder: [String] = []
private var activeSnapshotByScope: [String: String] = [:]
private var supersededBy: [String: String] = [:]
private var supersededOrder: [String] = []
private let MAX_SNAPSHOTS = 24
private let MAX_SUPERSEDED_HISTORY = 200

func activeSnapshotCount() -> Int {
    snapshotsById.count
}

private func markSuperseded(_ oldSid: String, by newSid: String) {
    supersededBy[oldSid] = newSid
    supersededOrder.append(oldSid)
    snapshotOrder.removeAll { $0 == oldSid }
    if let oldRec = snapshotsById.removeValue(forKey: oldSid) {
        if activeSnapshotByScope[oldRec.scopeKey] == oldSid {
            activeSnapshotByScope.removeValue(forKey: oldRec.scopeKey)
        }
    }
    while supersededOrder.count > MAX_SUPERSEDED_HISTORY {
        let drop = supersededOrder.removeFirst()
        supersededBy.removeValue(forKey: drop)
    }
}

func registerSnapshot(
    scopeKey: String,
    baseScopeKey: String,
    pid: pid_t,
    windowId: Int?,
    appName: String,
    bundleId: String,
    appPath: String,
    windowTitle: String,
    elements: [String: AXUIElement],
    elementMeta: [String: [String: Any]],
    supersedeScope: Bool
) -> String {
    snapshotSeq += 1
    let sid = "s\(snapshotSeq)"
    if supersedeScope {
        let isFullWindowScope = (scopeKey == baseScopeKey)
        if let prev = activeSnapshotByScope[scopeKey] {
            markSuperseded(prev, by: sid)
        }
        let matchingIds = snapshotsById.values.filter {
            isFullWindowScope ? ($0.baseScopeKey == baseScopeKey) : ($0.scopeKey == scopeKey)
        }.map { $0.snapshotId }
        for oldId in matchingIds {
            markSuperseded(oldId, by: sid)
        }
        activeSnapshotByScope[scopeKey] = sid
    }
    snapshotsById[sid] = SnapshotRecord(
        snapshotId: sid,
        scopeKey: scopeKey,
        baseScopeKey: baseScopeKey,
        pid: pid,
        windowId: windowId,
        appName: appName,
        bundleId: bundleId,
        appPath: appPath,
        windowTitle: windowTitle,
        createdAt: Date(),
        elements: elements,
        elementMeta: elementMeta
    )
    snapshotOrder.append(sid)
    while snapshotsById.count > MAX_SNAPSHOTS && !snapshotOrder.isEmpty {
        let oldest = snapshotOrder.removeFirst()
        if let rec = snapshotsById[oldest] {
            if activeSnapshotByScope[rec.scopeKey] == oldest {
                activeSnapshotByScope.removeValue(forKey: rec.scopeKey)
            }
            snapshotsById.removeValue(forKey: oldest)
        }
    }
    return sid
}

func lookupToken(_ token: String) throws -> (el: AXUIElement, rec: SnapshotRecord) {
    let parts = token.split(separator: ":", maxSplits: 1).map(String.init)
    guard parts.count == 2 else {
        throw DriverError("BAD_TOKEN", "element_token must have format 's<n>:e<m>' (got '\(token)')")
    }
    let sid = parts[0]
    if let newer = supersededBy[sid] {
        throw DriverError(
            "STALE_ELEMENT_TOKEN",
            "element_token '\(token)' belongs to superseded snapshot '\(sid)' (replaced by '\(newer)')",
            remediation: "call macos_inspect(mode='window_state') or find_elements to get fresh element tokens",
            detail: ["stale_snapshot": sid, "current_snapshot": newer]
        )
    }
    guard let rec = snapshotsById[sid] else {
        throw DriverError(
            "ELEMENT_TOKEN_NOT_FOUND",
            "snapshot '\(sid)' does not exist or was evicted",
            remediation: "call macos_inspect(mode='window_state') or find_elements first"
        )
    }
    guard let el = rec.elements[token] else {
        throw DriverError(
            "ELEMENT_TOKEN_NOT_FOUND",
            "element_token '\(token)' was not found in snapshot '\(sid)'",
            remediation: "check the token id returned by macos_inspect"
        )
    }
    let (err, _) = axCopy(el, kAXRoleAttribute as CFString)
    if err == .invalidUIElement {
        throw DriverError(
            "STALE_ELEMENT_TOKEN",
            "element '\(token)' is no longer valid in \(rec.appName) (UI changed)",
            remediation: "call macos_inspect(mode='window_state') to refresh the accessibility tree"
        )
    }
    return (el, rec)
}

// MARK: - Accessibility Tree Walking

struct BatchedNode {
    let role: String
    let subrole: String?
    let title: String?
    let desc: String?
    let label: String?
    let placeholder: String?
    let identifier: String?
    let valuePreview: String?
    let enabled: Bool?
    let focused: Bool?
    let frame: CGRect?
    let children: [AXUIElement]

    var isKnownInteractive: Bool { INTERACTIVE_ROLES.contains(role) }
    var editable: Bool { EDITABLE_ROLES.contains(role) }
    var hasText: Bool { title != nil || desc != nil || label != nil || placeholder != nil || valuePreview != nil }
    var hasVisibleArea: Bool { frame == nil || (frame!.width > 0 && frame!.height > 0) }
}

func truncatePreview(_ s: String, maxLen: Int) -> String {
    if s.count <= maxLen { return s }
    return String(s.prefix(maxLen)) + "…"
}

func isClickableCandidateRole(_ role: String, hasText: Bool) -> Bool {
    if role == "AXImage" { return true }
    if !hasText { return false }
    return role == "AXCell"
        || role == "AXRow"
        || role == "AXOutline"
        || role == "AXGroup"
        || role == "AXGenericElement"
        || role == "AXStaticText"
        || role == "AXHeading"
}

func shouldSkipEmptyContainer(
    role: String,
    hasText: Bool,
    hasExplicitFilter: Bool
) -> Bool {
    if hasExplicitFilter { return false }
    return CONTAINER_ROLES_TO_SKIP_IF_EMPTY.contains(role) && !hasText
}

func shouldFetchActionsForElement(
    role: String,
    isKnownInteractive: Bool,
    editable: Bool,
    hasText: Bool,
    hasVisibleArea: Bool,
    interactiveOnly: Bool,
    compact: Bool,
    filterMatched: Bool
) -> Bool {
    if !filterMatched { return false }
    if isKnownInteractive || editable {
        if interactiveOnly && !hasVisibleArea { return false }
        return !compact
    }
    let clickableCandidate = hasVisibleArea && isClickableCandidateRole(role, hasText: hasText)
    if interactiveOnly {
        return clickableCandidate
    }
    if CONTAINER_ROLES_TO_SKIP_IF_EMPTY.contains(role) && !hasText {
        return false
    }
    if compact { return false }
    return clickableCandidate
}

func passesGeometryFilter(
    frame: CGRect?,
    includeZeroSize: Bool,
    visibleOnly: Bool,
    windowFrame: CGRect?,
    region: CGRect?
) -> (passed: Bool, isZeroSize: Bool) {
    guard let fr = frame else {
        if visibleOnly || region != nil {
            return (false, false)
        }
        return (true, false)
    }
    let hasArea = fr.width > 0 && fr.height > 0
    if !hasArea {
        if visibleOnly || region != nil || !includeZeroSize {
            return (false, true)
        }
        return (true, true)
    }
    if visibleOnly, let wf = windowFrame, wf.width > 0 && wf.height > 0 {
        if !fr.intersects(wf) {
            return (false, false)
        }
    }
    if let reg = region {
        if !fr.intersects(reg) {
            return (false, false)
        }
    }
    return (true, false)
}

func filteredElementActions(_ el: AXUIElement) -> [String] {
    axActions(el).filter {
        $0 != "AXShowDefaultUI" && $0 != "AXShowAlternateUI" && !$0.contains("\n") && !$0.hasPrefix("Name:")
    }
}

func readBatchedNode(
    _ el: AXUIElement,
    fetchChildren: Bool,
    maxValueLen: Int = 140,
    preferVisRowsFirst: Bool = false,
    includeScrollbars: Bool = false
) -> BatchedNode {
    var valuesCF: CFArray?
    let attrsCF: CFArray
    if !fetchChildren {
        attrsCF = BATCH_ATTRS_LEAF_CF
    } else if preferVisRowsFirst {
        attrsCF = BATCH_ATTRS_WITH_VISROWS_CF
    } else {
        attrsCF = BATCH_ATTRS_WITH_CHILDREN_CF
    }
    let err = AXUIElementCopyMultipleAttributeValues(el, attrsCF, [], &valuesCF)
    let arr = (err == .success ? (valuesCF as? [Any]) : nil) ?? []

    func getStr(_ idx: Int) -> String? {
        guard idx < arr.count, !isAXErrorSentinel(arr[idx]), let s = arr[idx] as? String, !s.isEmpty else { return nil }
        return s
    }
    func getBool(_ idx: Int) -> Bool? {
        guard idx < arr.count, !isAXErrorSentinel(arr[idx]) else { return nil }
        if let b = arr[idx] as? Bool { return b }
        if let n = arr[idx] as? NSNumber { return n.boolValue }
        return nil
    }

    let role = getStr(0) ?? ""
    let subrole = getStr(1)
    let title = getStr(2)
    let desc = getStr(3)
    let label = getStr(4)
    let placeholder = getStr(5)
    let identifier = getStr(6)
    let valuePreview = (7 < arr.count && !isAXErrorSentinel(arr[7])) ? formatValuePreview(arr[7], maxLen: maxValueLen) : nil
    let enabled = getBool(8)
    let focused = getBool(9)
    let pos = (10 < arr.count && !isAXErrorSentinel(arr[10])) ? extractPoint(arr[10]) : nil
    let size = (11 < arr.count && !isAXErrorSentinel(arr[11])) ? extractSize(arr[11]) : nil
    let frame: CGRect? = (pos != nil && size != nil) ? CGRect(origin: pos!, size: size!) : nil

    var children: [AXUIElement] = []
    if fetchChildren && (includeScrollbars || role != "AXScrollBar") {
        let isCollection = (role == "AXTable" || role == "AXOutline" || role == "AXList")
        if err == .success {
            if preferVisRowsFirst {
                if isCollection, 12 < arr.count, !isAXErrorSentinel(arr[12]),
                   let visRows = arr[12] as? [AXUIElement], !visRows.isEmpty {
                    children = visRows
                } else {
                    let (ce, cv) = axCopy(el, kAXChildrenAttribute as CFString)
                    if ce == .success, let rawChildren = cv as? [AXUIElement] {
                        children = rawChildren
                    }
                }
            } else {
                if isCollection,
                   13 < arr.count, !isAXErrorSentinel(arr[13]),
                   let visRows = arr[13] as? [AXUIElement], !visRows.isEmpty {
                    children = visRows
                } else if 12 < arr.count, !isAXErrorSentinel(arr[12]),
                          let rawChildren = arr[12] as? [AXUIElement] {
                    children = rawChildren
                }
            }
        } else {
            let (ce, cv) = axCopy(el, kAXChildrenAttribute as CFString)
            if ce == .success, let rawChildren = cv as? [AXUIElement] {
                children = rawChildren
            }
        }
    }

    return BatchedNode(
        role: role,
        subrole: subrole,
        title: title,
        desc: desc,
        label: label,
        placeholder: placeholder,
        identifier: identifier,
        valuePreview: valuePreview,
        enabled: enabled,
        focused: focused,
        frame: frame,
        children: children
    )
}

func matchesNodeFilter(_ node: BatchedNode, queryLower: String?, roleFilterLower: String?) -> Bool {
    if let rf = roleFilterLower, !rf.isEmpty {
        let role = node.role.lowercased()
        let subrole = (node.subrole ?? "").lowercased()
        if role != rf && !role.contains(rf) && subrole != rf {
            return false
        }
    }
    if let q = queryLower, !q.isEmpty {
        let candidates: [String?] = [
            node.title,
            node.desc,
            node.label,
            node.placeholder,
            node.valuePreview,
            node.identifier,
            node.role,
            node.subrole
        ]
        var hit = false
        for s in candidates {
            if let s = s, s.lowercased().contains(q) {
                hit = true
                break
            }
        }
        if !hit { return false }
    }
    return true
}

func buildElementDict(
    _ node: BatchedNode,
    depth: Int,
    appIsActive: Bool,
    actions: [String],
    compact: Bool,
    includeZeroSize: Bool
) -> [String: Any] {
    var info: [String: Any] = ["role": node.role]
    if !compact {
        info["depth"] = depth
        if let s = node.subrole { info["subrole"] = s }
    }
    let maxStr = compact ? 60 : 10000
    if let t = node.title { info["title"] = compact ? truncatePreview(t, maxLen: maxStr) : t }
    if let d = node.desc, d != node.title { info["description"] = compact ? truncatePreview(d, maxLen: maxStr) : d }
    if let l = node.label, l != node.title, l != node.desc { info["label"] = compact ? truncatePreview(l, maxLen: maxStr) : l }
    if let p = node.placeholder { info["placeholder"] = compact ? truncatePreview(p, maxLen: maxStr) : p }
    if let id = node.identifier { info["identifier"] = id }
    if let v = node.valuePreview { info["value"] = compact ? truncatePreview(v, maxLen: 60) : v }
    if let e = node.enabled, !e { info["enabled"] = false }
    if appIsActive, let f = node.focused, f { info["focused"] = true }
    if node.editable { info["editable"] = true }
    if let fr = node.frame {
        if fr.width > 0 && fr.height > 0 {
            if !compact { info["frame"] = rectDict(fr) }
            info["center"] = centerDict(fr)
        } else if includeZeroSize && !compact {
            info["frame"] = rectDict(fr)
        }
    }
    if !compact && !actions.isEmpty {
        info["actions"] = Array(actions.prefix(8))
    }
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

func extractElementInfo(
    _ el: AXUIElement,
    depth: Int,
    appIsActive: Bool,
    fetchActions: Bool,
    compact: Bool = false
) -> (info: [String: Any], locator: [String: Any], role: String, isInteractive: Bool, hasText: Bool) {
    let node = readBatchedNode(el, fetchChildren: false, maxValueLen: compact ? 60 : 140)
    let shouldQueryActions = fetchActions && !compact && (
        node.isKnownInteractive || isClickableCandidateRole(node.role, hasText: node.hasText)
    )
    let actions = shouldQueryActions ? filteredElementActions(el) : []
    let hasStrongAction = actions.contains(where: { ACTIONABLE_AX_ACTIONS.contains($0) && $0 != "AXShowMenu" })
    let isInteractive: Bool
    if node.isKnownInteractive || node.editable {
        isInteractive = node.hasVisibleArea
    } else if node.role == "AXImage" {
        isInteractive = hasStrongAction && node.hasVisibleArea
    } else {
        isInteractive = hasStrongAction && node.hasText && node.hasVisibleArea
    }
    let info = buildElementDict(node, depth: depth, appIsActive: appIsActive, actions: actions, compact: compact, includeZeroSize: true)
    let locator = buildElementLocator(node, depth: depth)
    return (info, locator, node.role, isInteractive, node.hasText)
}

struct WalkAXResult {
    let rows: [[String: Any]]
    let locators: [[String: Any]]
    let elements: [AXUIElement]
    let visitedCount: Int
    let maxObservedDepth: Int
    let skippedZeroSize: Int
    let truncated: Bool
    let timedOut: Bool
    let hasWebArea: Bool
    let hasEmptyWebArea: Bool
    let rootNode: BatchedNode?
}

func walkAXTree(
    root: AXUIElement,
    appIsActive: Bool,
    maxDepth: Int,
    maxElements: Int,
    interactiveOnly: Bool,
    includeScrollbars: Bool,
    includeZeroSize: Bool,
    visibleOnly: Bool,
    windowFrame: CGRect?,
    region: CGRect?,
    compact: Bool,
    query: String?,
    roleFilter: String?,
    budgetMs: Int,
    probeEmptyWebArea: Bool = false
) -> WalkAXResult {
    let deadline = nowMicros() &+ UInt64(max(200, min(10_000, budgetMs))) * 1000
    let queryLower = query?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    let roleLower = roleFilter?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

    var seen = Set<AXBox>()
    var rows: [[String: Any]] = []
    var keptLocators: [[String: Any]] = []
    var keptElements: [AXUIElement] = []
    var visitedCount = 0
    var maxObservedDepth = 0
    var skippedZeroSize = 0
    var truncated = false
    var timedOut = false
    var hasWebArea = false
    var hasEmptyWebArea = false
    var rootNode: BatchedNode? = nil
    var effectiveWindowFrame = windowFrame

    let hasExplicitFilter = (queryLower != nil && !queryLower!.isEmpty) || (roleLower != nil && !roleLower!.isEmpty)
    var queue: [(el: AXUIElement, depth: Int, preferVisRowsFirst: Bool)] = [(root, 0, false)]
    var head = 0

    while head < queue.count {
        if nowMicros() > deadline {
            timedOut = true
            break
        }
        let (el, depth, preferVisRowsFirst) = queue[head]
        head += 1

        let box = AXBox(el: el)
        if seen.contains(box) { continue }
        seen.insert(box)
        visitedCount += 1
        if visitedCount > 6000 {
            truncated = true
            break
        }
        if depth > maxObservedDepth {
            maxObservedDepth = depth
        }

        let needChildren = depth < maxDepth
        let node = readBatchedNode(
            el,
            fetchChildren: needChildren,
            maxValueLen: compact ? 60 : 140,
            preferVisRowsFirst: preferVisRowsFirst,
            includeScrollbars: includeScrollbars
        )
        if depth == 0 {
            rootNode = node
            if effectiveWindowFrame == nil, let rf = node.frame, rf.width > 0 && rf.height > 0 {
                effectiveWindowFrame = rf
            }
        }

        if !includeScrollbars && node.role == "AXScrollBar" {
            continue
        }

        if depth > 0 {
            let geom = passesGeometryFilter(
                frame: node.frame,
                includeZeroSize: includeZeroSize,
                visibleOnly: visibleOnly,
                windowFrame: effectiveWindowFrame,
                region: region
            )
            if !geom.passed {
                if geom.isZeroSize { skippedZeroSize += 1 }
            } else {
                let filterMatched = matchesNodeFilter(node, queryLower: queryLower, roleFilterLower: roleLower)
                if filterMatched {
                    let isKnown = node.isKnownInteractive || node.editable
                    let skipEmpty = shouldSkipEmptyContainer(role: node.role, hasText: node.hasText, hasExplicitFilter: hasExplicitFilter)
                    let needActionsForKeepDecision = interactiveOnly && !isKnown && node.hasVisibleArea && isClickableCandidateRole(node.role, hasText: node.hasText)

                    if interactiveOnly && !isKnown && !needActionsForKeepDecision {
                        // Guaranteed non-interactive: skip with zero AXUIElementCopyActionNames IPC.
                    } else if !interactiveOnly && skipEmpty && node.role != "AXWindow" {
                        // Empty container with no text: skip with zero AXUIElementCopyActionNames IPC.
                    } else {
                        if !needActionsForKeepDecision && rows.count >= maxElements {
                            truncated = true
                            break
                        }
                        let fetchActs = shouldFetchActionsForElement(
                            role: node.role,
                            isKnownInteractive: node.isKnownInteractive,
                            editable: node.editable,
                            hasText: node.hasText,
                            hasVisibleArea: node.hasVisibleArea,
                            interactiveOnly: interactiveOnly,
                            compact: compact,
                            filterMatched: true
                        )
                        let actions = fetchActs ? filteredElementActions(el) : []
                        let hasStrongAction = actions.contains(where: { ACTIONABLE_AX_ACTIONS.contains($0) && $0 != "AXShowMenu" })
                        let isInteractive: Bool
                        if isKnown {
                            isInteractive = node.hasVisibleArea
                        } else if node.role == "AXImage" {
                            isInteractive = hasStrongAction && node.hasVisibleArea
                        } else {
                            isInteractive = hasStrongAction && node.hasText && node.hasVisibleArea
                        }
                        let keepByMode = interactiveOnly ? isInteractive : (!skipEmpty || isInteractive || node.role == "AXWindow")
                        if keepByMode {
                            if rows.count >= maxElements {
                                truncated = true
                                break
                            }
                            rows.append(buildElementDict(
                                node,
                                depth: depth,
                                appIsActive: appIsActive,
                                actions: actions,
                                compact: compact,
                                includeZeroSize: includeZeroSize
                            ))
                            keptLocators.append(buildElementLocator(node, depth: depth))
                            keptElements.append(el)
                        }
                    }
                }
            }
        }

        if !needChildren { continue }

        if node.role == "AXWebArea" {
            hasWebArea = true
            if node.children.isEmpty {
                hasEmptyWebArea = true
            }
        }

        let childPreferVisRows = (node.role == "AXScrollArea")
        for child in node.children {
            queue.append((child, depth + 1, childPreferVisRows))
        }
    }

    if probeEmptyWebArea && !hasEmptyWebArea && truncated && !timedOut {
        let probeDeadline = min(deadline, nowMicros() &+ 150_000)
        var probed = 0
        while head < queue.count && probed < 300 && nowMicros() <= probeDeadline {
            let (el, depth, _) = queue[head]
            head += 1
            let box = AXBox(el: el)
            if seen.contains(box) { continue }
            seen.insert(box)
            probed += 1
            var valsCF: CFArray?
            let err = AXUIElementCopyMultipleAttributeValues(el, PROBE_ROLE_CHILDREN_CF, [], &valsCF)
            guard err == .success, let arr = valsCF as? [Any] else { continue }
            let role = (arr.count > 0 && !isAXErrorSentinel(arr[0]) ? (arr[0] as? String) : nil) ?? ""
            if role == "AXScrollBar" { continue }
            if depth >= maxDepth { continue }
            let children = (arr.count > 1 && !isAXErrorSentinel(arr[1]) ? (arr[1] as? [AXUIElement]) : nil) ?? []
            if role == "AXWebArea" && children.isEmpty {
                hasEmptyWebArea = true
                break
            }
            for child in children {
                queue.append((child, depth + 1, false))
            }
        }
    }

    return WalkAXResult(
        rows: rows,
        locators: keptLocators,
        elements: keptElements,
        visitedCount: visitedCount,
        maxObservedDepth: maxObservedDepth,
        skippedZeroSize: skippedZeroSize,
        truncated: truncated,
        timedOut: timedOut,
        hasWebArea: hasWebArea,
        hasEmptyWebArea: hasEmptyWebArea,
        rootNode: rootNode
    )
}

// MARK: - Snapshot & Element Action Command Handlers

func handleSnapshotOrFind(cmd: String, args: [String: Any]) throws -> [String: Any] {
    try requireAX(cmd)
    let isFind = cmd == "ax.find"
    let rootTokenArg = strVal(args["root_token"])
    let maxDepth = max(1, min(50, intVal(args["max_depth"], default: isFind ? 32 : 30)))
    let maxElements = max(1, min(500, intVal(args["max_elements"], default: isFind ? 40 : 120)))
    let interactiveOnly = boolVal(args["interactive_only"], default: false)
    let includeScrollbars = boolVal(args["include_scrollbars"], default: false)
    let includeZeroSize = boolVal(args["include_zero_size"], default: false)
    let visibleOnly = boolVal(args["visible_only"], default: false)
    let compact = boolVal(args["compact"], default: false)
    let regionRect = try parseRegionArg(args["region"])
    let query = strVal(args["query"])
    let roleFilter = strVal(args["role"])
    let budgetMs = max(300, min(8000, intVal(args["budget_ms"], default: 2500)))

    let targetPid: pid_t
    let appName: String
    let appBundleId: String
    let appPath: String
    let appActive: Bool
    let appHidden: Bool
    let appEl: AXUIElement
    let walkRoot: AXUIElement
    var wid: Int?
    let totalWindows: Int
    var windowTitle: String
    var windowRole: String
    var windowFrame: CGRect?
    var windowMinimized: Bool? = nil
    let baseScopeKey: String
    let scopeKey: String
    let usingRootToken = (rootTokenArg != nil)
    var explicitEnhancedPendingWebArea = false

    if let rootTok = rootTokenArg {
        let (rootEl, rootRec) = try lookupToken(rootTok)
        let ra = NSRunningApplication(processIdentifier: rootRec.pid)
        targetPid = rootRec.pid
        appName = ra?.localizedName ?? rootRec.appName
        appBundleId = ra?.bundleIdentifier ?? rootRec.bundleId
        appPath = ra?.bundleURL?.path ?? rootRec.appPath
        appActive = ra?.isActive ?? false
        appHidden = ra?.isHidden ?? false
        appEl = axElementApp(targetPid, timeoutSec: 0.7)
        walkRoot = rootEl
        wid = rootRec.windowId ?? axWindowIDForElement(rootEl)
        totalWindows = 1
        windowTitle = rootRec.windowTitle
        windowRole = "AXWindow"
        windowFrame = visibleOnly ? (wid.flatMap { windowOwnerApp(windowId: $0)?.bounds } ?? axWindowFrameForElement(rootEl)) : nil
        baseScopeKey = rootRec.baseScopeKey
        scopeKey = "\(rootRec.baseScopeKey)#root:\(rootTok)"
    } else {
        let (app, reqWid) = try resolveApp(args)
        targetPid = app.processIdentifier
        appName = app.localizedName ?? ""
        appBundleId = app.bundleIdentifier ?? ""
        appPath = app.bundleURL?.path ?? ""
        appActive = app.isActive
        appHidden = app.isHidden
        appEl = axElementApp(targetPid, timeoutSec: 0.7)

        if boolVal(args["enable_enhanced_ax"], default: false) {
            let e1Settable = axIsSettable(appEl, kAXManualAccessibilityAttr)
            let e1 = AXUIElementSetAttributeValue(appEl, kAXManualAccessibilityAttr, kCFBooleanTrue)
            let e2Settable = axIsSettable(appEl, kAXEnhancedUserInterfaceAttr)
            let e2 = AXUIElementSetAttributeValue(appEl, kAXEnhancedUserInterfaceAttr, kCFBooleanTrue)
            enhancedAttemptedPids.insert(targetPid)
            if e1 == .success {
                if !enhancedEffectivePids.contains(targetPid) {
                    enhancedEffectivePids.insert(targetPid)
                    usleep(60_000)
                }
            } else if isEnhancedAXSetEffective(err: e1, wasSettable: e1Settable)
                || isEnhancedAXSetEffective(err: e2, wasSettable: e2Settable) {
                explicitEnhancedPendingWebArea = true
                if !enhancedEffectivePids.contains(targetPid) {
                    usleep(60_000)
                }
            }
        }

        let windowIndex = optInt(args["window_index"])
        let windowTitleArg = strVal(args["window_title"])
        let (win, resolvedWid, winCount) = try resolveWindow(
            appEl: appEl,
            windowId: reqWid,
            windowIndex: windowIndex,
            windowTitle: windowTitleArg
        )
        walkRoot = win
        wid = resolvedWid
        totalWindows = winCount
        windowTitle = ""
        windowRole = "AXWindow"
        windowFrame = nil
        baseScopeKey = "\(targetPid):\(wid.map(String.init) ?? (axString(win, kAXTitleAttribute as CFString) ?? "win0"))"
        scopeKey = baseScopeKey
    }

    let disableAutoEnhanced = usingRootToken || boolVal(args["disable_auto_enhanced_ax"], default: false)
    let alreadyEnhanced = enhancedAttemptedPids.contains(targetPid)

    var walk = walkAXTree(
        root: walkRoot,
        appIsActive: appActive,
        maxDepth: maxDepth,
        maxElements: maxElements,
        interactiveOnly: interactiveOnly,
        includeScrollbars: includeScrollbars,
        includeZeroSize: includeZeroSize,
        visibleOnly: visibleOnly,
        windowFrame: windowFrame,
        region: regionRect,
        compact: compact,
        query: query,
        roleFilter: roleFilter,
        budgetMs: budgetMs,
        probeEmptyWebArea: !disableAutoEnhanced && !alreadyEnhanced
    )

    if explicitEnhancedPendingWebArea && walk.hasWebArea {
        enhancedEffectivePids.insert(targetPid)
    }

    if shouldAutoEnableEnhancedAX(
        disableAuto: disableAutoEnhanced,
        alreadyEnhanced: alreadyEnhanced,
        visitedCount: walk.visitedCount,
        rowCount: walk.rows.count,
        hasEmptyWebArea: walk.hasEmptyWebArea
    ) {
        let beforeVisited = walk.visitedCount
        let beforeRows = walk.rows.count
        let beforeEmptyWebArea = walk.hasEmptyWebArea
        let rootRole = walk.rootNode?.role ?? axString(walkRoot, kAXRoleAttribute as CFString) ?? "AXWindow"
        let e1Settable = axIsSettable(appEl, kAXManualAccessibilityAttr)
        let e1 = AXUIElementSetAttributeValue(appEl, kAXManualAccessibilityAttr, kCFBooleanTrue)
        var e2Settable = false
        var e2: AXError = .failure
        if shouldTryEnhancedUserInterface(hasEmptyWebArea: walk.hasEmptyWebArea, manualAxResult: e1, rootRole: rootRole) {
            e2Settable = axIsSettable(appEl, kAXEnhancedUserInterfaceAttr)
            e2 = AXUIElementSetAttributeValue(appEl, kAXEnhancedUserInterfaceAttr, kCFBooleanTrue)
        }
        enhancedAttemptedPids.insert(targetPid)
        if isEnhancedAXSetEffective(err: e1, wasSettable: e1Settable)
            || isEnhancedAXSetEffective(err: e2, wasSettable: e2Settable) {
            usleep(80_000)
            walk = walkAXTree(
                root: walkRoot,
                appIsActive: appActive,
                maxDepth: maxDepth,
                maxElements: maxElements,
                interactiveOnly: interactiveOnly,
                includeScrollbars: includeScrollbars,
                includeZeroSize: includeZeroSize,
                visibleOnly: visibleOnly,
                windowFrame: windowFrame,
                region: regionRect,
                compact: compact,
                query: query,
                roleFilter: roleFilter,
                budgetMs: budgetMs,
                probeEmptyWebArea: false
            )
            if didEnhancedAXActuallyHelp(
                manualAxSucceeded: e1 == .success,
                beforeVisited: beforeVisited,
                afterVisited: walk.visitedCount,
                beforeRows: beforeRows,
                afterRows: walk.rows.count,
                beforeEmptyWebArea: beforeEmptyWebArea,
                afterEmptyWebArea: walk.hasEmptyWebArea
            ) {
                enhancedEffectivePids.insert(targetPid)
            }
        }
    }

    if !usingRootToken {
        windowTitle = walk.rootNode?.title ?? axString(walkRoot, kAXTitleAttribute as CFString) ?? ""
        windowRole = (walk.rootNode?.role.isEmpty == false ? walk.rootNode!.role : nil) ?? "AXWindow"
        windowFrame = walk.rootNode?.frame ?? axFrame(walkRoot)
        windowMinimized = axBool(walkRoot, kAXMinimizedAttribute as CFString)
    }

    let nextSid = "s\(snapshotSeq + 1)"
    var elemMap: [String: AXUIElement] = [:]
    var elemMeta: [String: [String: Any]] = [:]
    var boxToToken: [AXBox: String] = [:]
    var taggedRows: [[String: Any]] = []
    taggedRows.reserveCapacity(walk.rows.count)
    for (idx, row) in walk.rows.enumerated() {
        let token = "\(nextSid):e\(idx + 1)"
        var copy = row
        copy["token"] = token
        taggedRows.append(copy)
        let el = walk.elements[idx]
        elemMap[token] = el
        elemMeta[token] = walk.locators[idx]
        boxToToken[AXBox(el: el)] = token
    }

    var focusedInfo: [String: Any]? = nil
    let (fe, fv) = axCopy(appEl, kAXFocusedUIElementAttribute as CFString)
    if fe == .success, let fel = asAX(fv) {
        let extractedFocus = extractElementInfo(fel, depth: 0, appIsActive: appActive, fetchActions: !compact, compact: compact)
        var fInfo = extractedFocus.info
        let fBox = AXBox(el: fel)
        if let existingToken = boxToToken[fBox] {
            fInfo["token"] = existingToken
        } else {
            let fToken = "\(nextSid):e\(taggedRows.count + 1)"
            elemMap[fToken] = fel
            elemMeta[fToken] = extractedFocus.locator
            fInfo["token"] = fToken
        }
        focusedInfo = fInfo
    }

    let sid = registerSnapshot(
        scopeKey: scopeKey,
        baseScopeKey: baseScopeKey,
        pid: targetPid,
        windowId: wid,
        appName: appName,
        bundleId: appBundleId,
        appPath: appPath,
        windowTitle: windowTitle,
        elements: elemMap,
        elementMeta: elemMeta,
        supersedeScope: !isFind
    )

    var windowInfo: [String: Any] = [
        "title": windowTitle,
        "role": windowRole,
        "total_windows": totalWindows
    ]
    if let w = wid { windowInfo["window_id"] = w }
    if let f = windowFrame { windowInfo["frame"] = rectDict(f) }
    if let min = windowMinimized { windowInfo["minimized"] = min }

    var appDict: [String: Any] = [
        "name": appName,
        "bundle_id": appBundleId,
        "pid": Int(targetPid),
        "active": appActive,
        "hidden": appHidden
    ]
    if !appPath.isEmpty { appDict["path"] = appPath }

    var result: [String: Any] = [
        "snapshot_id": sid,
        "app": appDict,
        "window": windowInfo,
        "element_count": taggedRows.count,
        "visited_nodes": walk.visitedCount,
        "max_element_depth": walk.maxObservedDepth,
        "enhanced_ax_used": enhancedEffectivePids.contains(targetPid),
        "truncated": walk.truncated,
        "timed_out": walk.timedOut,
        "elements": taggedRows
    ]
    if walk.skippedZeroSize > 0 {
        result["skipped_zero_size"] = walk.skippedZeroSize
    }
    if compact {
        result["compact"] = true
    }
    if let rootTok = rootTokenArg {
        var rootMeta: [String: Any] = ["token": rootTok]
        if let rn = walk.rootNode {
            rootMeta["role"] = rn.role
            if let t = rn.title { rootMeta["title"] = t }
            if let l = rn.label, l != rn.title { rootMeta["label"] = l }
            if let fr = rn.frame, fr.width > 0 && fr.height > 0 { rootMeta["frame"] = rectDict(fr) }
        }
        result["root"] = rootMeta
    }
    if let fi = focusedInfo {
        result["focused"] = fi
    }

    if boolVal(args["include_screenshot"], default: false) {
        guard let captureWid = wid, captureWid > 0 else {
            throw DriverError(
                "CAPTURE_FAILED",
                "target window has no capturable CGWindowID (e.g. Finder desktop surface); omit include_screenshot or target a standard window"
            )
        }
        let maxW = max(320, min(2560, intVal(args["max_width"], default: 1280)))
        let fmt = strVal(args["format"]) ?? "jpeg"
        let quality = numVal(args["quality"], default: 0.8)
        var cap = try captureImage(windowId: captureWid, displayIndex: nil, maxWidth: maxW, format: fmt, quality: quality)
        let capBounds: CGRect? = usingRootToken
            ? (windowOwnerApp(windowId: captureWid)?.bounds ?? axWindowFrameForElement(walkRoot) ?? windowFrame)
            : (windowFrame ?? axFrame(walkRoot))
        if let f = capBounds { cap["logical_bounds"] = rectDict(f) }
        result["screenshot"] = cap
    }

    return ["method": isFind ? "ax.find" : "ax.snapshot", "result": result]
}

func handleElementAction(_ args: [String: Any]) throws -> [String: Any] {
    try requireAX("ax.act")
    guard let token = strVal(args["element_token"]) ?? strVal(args["token"]) else {
        throw DriverError("BAD_ARGS", "element_token is required")
    }
    let action = (strVal(args["action"]) ?? "press").lowercased()
    let (el, rec) = try lookupToken(token)

    var method = "ax.\(action)"
    var applied = false
    let appActive = NSRunningApplication(processIdentifier: rec.pid)?.isActive ?? false
    let hostElemWid = rec.windowId ?? axWindowIDForElement(el)

    func buildElementBackgroundTarget(hitPoint: CGPoint?) -> BackgroundTarget {
        let winBounds = hostElemWid.flatMap { windowOwnerApp(windowId: $0)?.bounds } ?? axWindowFrameForElement(el)
        let xpcWins = remoteXPCWindows(excluding: rec.pid)
        if !xpcWins.isEmpty {
            if let ep = axElementPid(el), ep != rec.pid {
                let ra = NSRunningApplication(processIdentifier: ep)
                if xpcWins.contains(where: { $0.ownerPid == ep }) || isRemoteXPCService(bundleId: ra?.bundleIdentifier ?? "", processName: ra?.localizedName ?? "") {
                    let ew = axWindowIDForElement(el) ?? xpcWins.first(where: { $0.ownerPid == ep && (hitPoint == nil || $0.bounds.contains(hitPoint!)) })?.wid ?? hostElemWid
                    let eb = xpcWins.first(where: { $0.wid == ew })?.bounds ?? winBounds
                    return BackgroundTarget(
                        pid: ep,
                        hostPid: rec.pid,
                        appName: rec.appName,
                        bundleId: rec.bundleId,
                        appPath: rec.appPath,
                        appActive: appActive,
                        windowId: ew,
                        hostWindowId: hostElemWid,
                        windowBounds: eb,
                        hasExplicitWindowSelector: ew != nil,
                        remoteXpcPid: ep,
                        remoteXpcBundleId: ra?.bundleIdentifier ?? ""
                    )
                }
            }
            if let ew = axWindowIDForElement(el), ew > 0, ew != hostElemWid,
               let op = SkyLightBridge.shared.windowOwnerPid(windowId: ew), op != rec.pid {
                let ra = NSRunningApplication(processIdentifier: op)
                if xpcWins.contains(where: { $0.ownerPid == op }) || isRemoteXPCService(bundleId: ra?.bundleIdentifier ?? "", processName: ra?.localizedName ?? "") {
                    let eb = xpcWins.first(where: { $0.wid == ew })?.bounds ?? winBounds
                    return BackgroundTarget(
                        pid: op,
                        hostPid: rec.pid,
                        appName: rec.appName,
                        bundleId: rec.bundleId,
                        appPath: rec.appPath,
                        appActive: appActive,
                        windowId: ew,
                        hostWindowId: hostElemWid,
                        windowBounds: eb,
                        hasExplicitWindowSelector: true,
                        remoteXpcPid: op,
                        remoteXpcBundleId: ra?.bundleIdentifier ?? ""
                    )
                }
            }
        }
        let base = BackgroundTarget(
            pid: rec.pid,
            appName: rec.appName,
            bundleId: rec.bundleId,
            appPath: rec.appPath,
            appActive: appActive,
            windowId: hostElemWid,
            windowBounds: winBounds,
            hasExplicitWindowSelector: hostElemWid != nil
        )
        return resolveRemoteXPCIfNeeded(base, hitTestPoint: hitPoint)
    }

    var detail: [String: Any] = [
        "element_token": token,
        "snapshot_id": rec.snapshotId,
        "app": rec.appName,
        "pid": Int(rec.pid),
        "app_active": appActive,
        "action": action
    ]
    if !rec.bundleId.isEmpty { detail["bundle_id"] = rec.bundleId }
    if !rec.appPath.isEmpty { detail["path"] = rec.appPath }
    if !rec.windowTitle.isEmpty { detail["window_title"] = rec.windowTitle }
    if let loc = rec.elementMeta[token] { detail["locator"] = loc }
    if let wid = hostElemWid, wid > 0 {
        detail["window_id"] = wid
    }

    func attachFrameIfVisible(_ target: AXUIElement, into dict: inout [String: Any]) {
        if let f = axFrame(target) {
            dict["frame"] = rectDict(f)
            if f.width > 0 && f.height > 0 {
                dict["center"] = centerDict(f)
            }
        }
    }

    func attachRemoteXPCFallbackInfoIfNeeded(into dict: inout [String: Any]) {
        var hitPt: CGPoint? = nil
        if let c = dict["center"] as? [String: Any], let cx = optDouble(c["x"]), let cy = optDouble(c["y"]) {
            hitPt = CGPoint(x: cx, y: cy)
        }
        let resolved = buildElementBackgroundTarget(hitPoint: hitPt)
        if let xpcPid = resolved.remoteXpcPid {
            dict["host_pid"] = Int(rec.pid)
            dict["remote_xpc_pid"] = Int(xpcPid)
            if let xpcBid = resolved.remoteXpcBundleId, !xpcBid.isEmpty {
                dict["remote_xpc_bundle_id"] = xpcBid
            }
            if let wid = resolved.windowId, wid > 0 {
                dict["remote_xpc_window_id"] = wid
                if hostElemWid == nil {
                    dict["window_id"] = wid
                } else if let hwid = hostElemWid, hwid != wid {
                    dict["host_window_id"] = hwid
                }
            }
        }
    }

    func performNamed(_ axName: String, label: String) throws {
        let err = AXUIElementPerformAction(el, axName as CFString)
        if err == .success {
            applied = true
            method = "ax.performAction.\(axName)"
        } else {
            detail["ax_error"] = Int(err.rawValue)
            attachFrameIfVisible(el, into: &detail)
            attachRemoteXPCFallbackInfoIfNeeded(into: &detail)
            detail["available_actions"] = axActions(el)
            throw DriverError(
                "AX_ACTION_UNSUPPORTED",
                "\(axName) failed on \(token) (AXError \(err.rawValue))",
                remediation: (label == "press" || label == "show_menu")
                    ? "pass fallback_click=true or click at center coordinates via macos_control"
                    : nil,
                detail: detail
            )
        }
    }

    switch action {
    case "read", "inspect":
        let (info, _, _, _, _) = extractElementInfo(el, depth: 0, appIsActive: appActive, fetchActions: true)
        detail["element"] = info
        applied = true
        method = "ax.read"

    case "press", "click":
        try performNamed(kAXPressAction as String, label: "press")

    case "open":
        try performNamed("AXOpen", label: "open")

    case "pick":
        try performNamed(kAXPickAction as String, label: "pick")

    case "confirm":
        try performNamed(kAXConfirmAction as String, label: "confirm")

    case "cancel":
        try performNamed(kAXCancelAction as String, label: "cancel")

    case "show_menu", "right_click":
        try performNamed(kAXShowMenuAction as String, label: "show_menu")

    case "increment":
        try performNamed(kAXIncrementAction as String, label: "increment")

    case "decrement":
        try performNamed(kAXDecrementAction as String, label: "decrement")

    case "raise":
        try performNamed(kAXRaiseAction as String, label: "raise")

    case "scroll_into_view":
        try performNamed(kAXScrollToVisibleAction as String, label: "scroll_into_view")

    case "custom":
        guard let axAction = strVal(args["ax_action"]) else {
            throw DriverError("BAD_ARGS", "ax_action is required when action is 'custom'")
        }
        try performNamed(axAction, label: axAction)

    case "focus":
        let err = AXUIElementSetAttributeValue(el, kAXFocusedAttribute as CFString, kCFBooleanTrue)
        guard err == .success else {
            throw DriverError("AX_ACTION_UNSUPPORTED", "focus failed on \(token) (AXError \(err.rawValue))")
        }
        applied = true
        method = "ax.setFocused"

    case "set_value", "type":
        guard let text = args["text"] as? String else {
            throw DriverError("BAD_ARGS", "text is required for set_value")
        }
        let append = boolVal(args["append"], default: false)
        let role = axString(el, kAXRoleAttribute as CFString) ?? ""
        if !role.isEmpty { detail["role"] = role }
        let isSecure = (axString(el, kAXSubroleAttribute as CFString) ?? "") == "AXSecureTextField"
        let valSettable = axIsSettable(el, kAXValueAttribute as CFString)
        let beforeVal: String? = isSecure ? nil : axString(el, kAXValueAttribute as CFString)
        var finalText = text
        if append, !isSecure, let cur = beforeVal {
            finalText = cur + text
        }

        func pollReadback(mode: ReadbackMode, hadBeforeVal: Bool, attrSettable: Bool, textEmpty: Bool) -> (matched: Bool, full: String?) {
            var lastVal: String? = nil
            for i in 0..<4 {
                let (rbErr, raw) = axCopy(el, kAXValueAttribute as CFString)
                lastVal = (rbErr == .success) ? (raw as? String) : nil
                if let full = lastVal {
                    if matchesReadback(full, mode: mode) { return (true, full) }
                } else if i == 0 && shouldAcceptNilReadback(
                    isSecure: isSecure,
                    valSettable: attrSettable,
                    textEmpty: textEmpty,
                    hadBeforeString: hadBeforeVal,
                    afterErr: rbErr
                ) {
                    return (true, nil)
                }
                if i < 3 { usleep(20_000) }
            }
            return (false, lastVal)
        }

        let canTryAXValue = !append || (!isSecure && beforeVal != nil)
        let errVal: AXError = canTryAXValue
            ? AXUIElementSetAttributeValue(el, kAXValueAttribute as CFString, finalText as CFString)
            : .attributeUnsupported
        var valueStuck = false
        var fullReadback: String? = nil
        if errVal == .success {
            if isSecure {
                valueStuck = true
            } else {
                let mode: ReadbackMode = append
                    ? .append(expected: finalText, before: beforeVal, suffix: text)
                    : .exact(finalText)
                let check = pollReadback(
                    mode: mode,
                    hadBeforeVal: beforeVal != nil,
                    attrSettable: valSettable,
                    textEmpty: finalText.isEmpty
                )
                valueStuck = check.matched
                fullReadback = check.full
            }
        }

        if errVal == .success && valueStuck {
            applied = true
            detail["chars"] = finalText.count
            if !isSecure, let rb = formatValuePreview(fullReadback, maxLen: 200) {
                detail["value_preview"] = rb
            }
            method = "ax.setValue"
        } else {
            var errSel: AXError = .failure
            var selStuck = false
            let selSettable = axIsSettable(el, kAXSelectedTextAttribute as CFString)
            let canTrySelectedText = !text.isEmpty || !append
            if canTrySelectedText {
                let beforeSelVal: String? = isSecure ? nil : (axString(el, kAXValueAttribute as CFString) ?? beforeVal)
                let charCount = axInt(el, kAXNumberOfCharactersAttribute as CFString) ?? beforeSelVal?.utf16.count
                var rangeReady = true
                if !isSecure, let prev = beforeSelVal, !prev.isEmpty {
                    let totalLen = charCount ?? prev.utf16.count
                    if append {
                        let setOk = axSetSelectedRange(el, location: totalLen, length: 0)
                        if let curRange = axSelectedRange(el) {
                            rangeReady = (curRange.location == totalLen && curRange.length == 0)
                        } else {
                            rangeReady = setOk
                        }
                    } else {
                        let setOk = axSetSelectedRange(el, location: 0, length: totalLen)
                        if let curRange = axSelectedRange(el) {
                            rangeReady = (curRange.location == 0 && curRange.length >= totalLen)
                        } else if let curSel = axString(el, kAXSelectedTextAttribute as CFString) {
                            rangeReady = (curSel == prev)
                        } else {
                            rangeReady = setOk
                        }
                    }
                } else if isSecure, let totalLen = charCount, totalLen > 0 {
                    if append {
                        rangeReady = axSetSelectedRange(el, location: totalLen, length: 0)
                    } else {
                        rangeReady = axSetSelectedRange(el, location: 0, length: totalLen)
                    }
                }

                if rangeReady {
                    errSel = AXUIElementSetAttributeValue(el, kAXSelectedTextAttribute as CFString, text as CFString)
                    if errSel == .success {
                        if isSecure {
                            selStuck = true
                        } else {
                            let check = pollReadback(
                                mode: selectedTextReadbackMode(append: append, text: text, before: beforeSelVal),
                                hadBeforeVal: beforeSelVal != nil,
                                attrSettable: selSettable,
                                textEmpty: text.isEmpty && !append
                            )
                            selStuck = check.matched
                            fullReadback = check.full
                        }
                    }
                } else {
                    errSel = .attributeUnsupported
                }
            }
            if errSel == .success && selStuck {
                applied = true
                detail["chars"] = text.count
                if !isSecure, let rb = formatValuePreview(fullReadback, maxLen: 200) {
                    detail["value_preview"] = rb
                }
                method = "ax.setSelectedText"
            } else if errVal == .success {
                applied = false
                detail["chars"] = finalText.count
                if !isSecure, let rb = formatValuePreview(fullReadback, maxLen: 200) {
                    detail["value_preview"] = rb
                }
                method = "ax.setValue"
            } else {
                attachFrameIfVisible(el, into: &detail)
                attachRemoteXPCFallbackInfoIfNeeded(into: &detail)
                detail["ax_value_error"] = Int(errVal.rawValue)
                detail["ax_selected_text_error"] = Int(errSel.rawValue)
                throw DriverError(
                    "AX_SET_VALUE_FAILED",
                    "element \(token) rejected AXValue (\(errVal.rawValue)) and AXSelectedText (\(errSel.rawValue))",
                    remediation: "pass fallback_click=true or focus the element and use macos_control(action='text.set')",
                    detail: detail
                )
            }
        }

    case "hover":
        guard let frame = axFrame(el), frame.width > 0 && frame.height > 0 else {
            throw DriverError("ELEMENT_NO_FRAME", "element \(token) has no visible frame to hover")
        }
        let pt = CGPoint(x: frame.midX, y: frame.midY)
        let target = buildElementBackgroundTarget(hitPoint: pt)
        let moveRes = try performBackgroundMove(
            target: target,
            point: pt,
            revealAlternateUI: true,
            directElement: el
        )
        detail["hover"] = moveRes
        if let xpcPid = target.remoteXpcPid { detail["remote_xpc_pid"] = Int(xpcPid) }
        detail["background"] = true
        detail["cursor_moved"] = false
        applied = true
        method = (moveRes["alternate_ui_revealed"] as? Bool == true) ? "ax.showAlternateUI+bg.move" : "bg.move"

    case "double_click":
        guard let frame = axFrame(el), frame.width > 0 && frame.height > 0 else {
            throw DriverError("ELEMENT_NO_FRAME", "element \(token) has no visible frame to double_click")
        }
        let pt = CGPoint(x: frame.midX, y: frame.midY)
        let target = buildElementBackgroundTarget(hitPoint: pt)
        let mods = (args["modifiers"] as? [String]) ?? []
        let clickRes = try performBackgroundClick(
            target: target,
            point: pt,
            button: "left",
            count: 2,
            modifiers: mods,
            sendPrimer: true
        )
        detail["click"] = clickRes
        if let xpcPid = target.remoteXpcPid { detail["remote_xpc_pid"] = Int(xpcPid) }
        detail["background"] = true
        detail["cursor_moved"] = false
        applied = true
        method = "bg.double_click"

    case "scroll":
        guard let frame = axFrame(el), frame.width > 0 && frame.height > 0 else {
            throw DriverError("ELEMENT_NO_FRAME", "element \(token) has no visible frame to scroll")
        }
        guard let dyOpt = optDouble(args["dy"]) else {
            throw DriverError("BAD_ARGS", "dy is required for element scroll")
        }
        let dyVal = clampedInt(dyOpt, min: -100, max: 100)
        let dxVal = clampedInt(optDouble(args["dx"]) ?? 0, min: -100, max: 100)
        let ticks = intVal(args["ticks"], default: 1)
        let pt = CGPoint(x: frame.midX, y: frame.midY)
        let target = buildElementBackgroundTarget(hitPoint: pt)
        let scrollRes = try performBackgroundScroll(
            target: target,
            point: pt,
            dy: dyVal,
            dx: dxVal,
            ticks: ticks
        )
        detail["scroll"] = scrollRes
        if let xpcPid = target.remoteXpcPid { detail["remote_xpc_pid"] = Int(xpcPid) }
        detail["background"] = true
        detail["cursor_moved"] = false
        applied = true
        method = "bg.scroll"

    default:
        throw DriverError("BAD_ACTION", "unknown element action '\(action)'")
    }

    attachFrameIfVisible(el, into: &detail)
    if (action == "set_value" || action == "type") && !applied {
        attachRemoteXPCFallbackInfoIfNeeded(into: &detail)
    }
    detail["applied"] = applied
    return ["method": method, "result": detail]
}
