import Foundation
import Darwin
import Cocoa
import ApplicationServices
import CoreGraphics

// MARK: - App & Screen Info

func appInfoDict(_ app: NSRunningApplication) -> [String: Any] {
    [
        "app": app.localizedName ?? "",
        "bundle_id": app.bundleIdentifier ?? "",
        "pid": Int(app.processIdentifier),
        "active": app.isActive,
        "hidden": app.isHidden,
        "path": app.bundleURL?.path ?? ""
    ]
}

func findAppURL(_ name: String, scanLocalizedDisplayNames: Bool = false) -> URL? {
    if name.hasPrefix("/") || name.hasSuffix(".app") {
        if FileManager.default.fileExists(atPath: name) { return URL(fileURLWithPath: name) }
    }
    let bare = name.hasSuffix(".app") ? String(name.dropLast(4)) : name
    let dirs = [
        "/Applications", "/System/Applications", "/Applications/Utilities",
        "/System/Applications/Utilities", "/System/Library/CoreServices",
        NSHomeDirectory() + "/Applications"
    ]
    for d in dirs {
        let cand = d + "/" + bare + ".app"
        if FileManager.default.fileExists(atPath: cand) { return URL(fileURLWithPath: cand) }
    }
    guard scanLocalizedDisplayNames else { return nil }
    // Fallback for localized app display names (e.g., "文本编辑" -> TextEdit.app) on cold start.
    let fm = FileManager.default
    let displayScanDirs = [
        "/Applications", "/System/Applications", "/Applications/Utilities",
        "/System/Applications/Utilities", NSHomeDirectory() + "/Applications"
    ]
    let specialApps = ["/System/Library/CoreServices/Finder.app"]
    for full in specialApps where fm.fileExists(atPath: full) {
        let display = fm.displayName(atPath: full)
        let displayBare = display.hasSuffix(".app") ? String(display.dropLast(4)) : display
        if displayBare.caseInsensitiveCompare(bare) == .orderedSame {
            return URL(fileURLWithPath: full)
        }
    }
    for d in displayScanDirs {
        guard let entries = try? fm.contentsOfDirectory(atPath: d) else { continue }
        for entry in entries where entry.hasSuffix(".app") {
            let full = d + "/" + entry
            let display = fm.displayName(atPath: full)
            let displayBare = display.hasSuffix(".app") ? String(display.dropLast(4)) : display
            if displayBare.caseInsensitiveCompare(bare) == .orderedSame {
                return URL(fileURLWithPath: full)
            }
        }
    }
    return nil
}

func resolveAppURL(_ args: [String: Any]) throws -> URL {
    if let p = strVal(args["path"]) {
        if FileManager.default.fileExists(atPath: p) { return URL(fileURLWithPath: p) }
        throw DriverError("APP_NOT_FOUND", "no such path: \(p)")
    }
    if let b = strVal(args["bundle_id"]) {
        if let u = NSWorkspace.shared.urlForApplication(withBundleIdentifier: b) { return u }
        throw DriverError("APP_NOT_FOUND", "no installed application with bundle id \(b)")
    }
    if let n = strVal(args["name"]) ?? strVal(args["app"]) {
        if let u = NSWorkspace.shared.urlForApplication(withBundleIdentifier: n) { return u }
        if let u = findAppURL(n, scanLocalizedDisplayNames: true) { return u }
        throw DriverError("APP_NOT_FOUND", "cannot locate application '\(n)'")
    }
    throw DriverError("BAD_ARGS", "app.open needs one of: name, bundle_id, path")
}

struct ScreenGeometry {
    var visibleAX: CGRect
    var fullHeight: CGFloat
    var scale: Double
    var menuBarBottom: CGFloat
}

func screenGeometry() -> ScreenGeometry {
    let primary = NSScreen.screens.first ?? NSScreen.main
    let sf = primary?.frame ?? CGRect(x: 0, y: 0, width: 1440, height: 900)
    let vf = primary?.visibleFrame ?? sf
    let axVF = CGRect(x: vf.origin.x, y: sf.maxY - vf.maxY, width: vf.width, height: vf.height)
    return ScreenGeometry(
        visibleAX: axVF,
        fullHeight: sf.height,
        scale: Double(primary?.backingScaleFactor ?? 1.0),
        menuBarBottom: axVF.minY
    )
}

func displayBoundsFor(index displayIndex: Int?) throws -> CGRect {
    var count: UInt32 = 0
    CGGetActiveDisplayList(0, nil, &count)
    var ids = [CGDirectDisplayID](repeating: 0, count: Int(max(count, 1)))
    var actual: UInt32 = 0
    CGGetActiveDisplayList(UInt32(ids.count), &ids, &actual)
    let total = Int(actual)
    if let idx = displayIndex {
        guard idx >= 1 && idx <= total else {
            throw DriverError(
                "BAD_ARGS",
                "display index \(idx) out of range (active displays: \(total))",
                detail: ["display": idx, "active_displays": total]
            )
        }
        return CGDisplayBounds(ids[idx - 1])
    }
    return CGDisplayBounds(CGMainDisplayID())
}

func screenInfoDict() -> [String: Any] {
    var count: UInt32 = 0
    CGGetActiveDisplayList(0, nil, &count)
    var ids = [CGDirectDisplayID](repeating: 0, count: Int(max(count, 1)))
    var actual: UInt32 = 0
    CGGetActiveDisplayList(UInt32(ids.count), &ids, &actual)
    var displays: [[String: Any]] = []
    for i in 0..<Int(actual) {
        let id = ids[i]
        displays.append([
            "id": Int(id),
            "bounds": rectDict(CGDisplayBounds(id)),
            "primary": id == CGMainDisplayID()
        ])
    }
    let geom = screenGeometry()
    let cursorPt: CGPoint
    if let cgLoc = CGEvent(source: nil)?.location {
        cursorPt = cgLoc
    } else {
        let loc = NSEvent.mouseLocation
        cursorPt = CGPoint(x: loc.x, y: geom.fullHeight - loc.y)
    }
    return [
        "displays": displays,
        "count": Int(actual),
        "main": rectDict(CGDisplayBounds(CGMainDisplayID())),
        "visible_frame": rectDict(geom.visibleAX),
        "cursor": ["x": Double(cursorPt.x), "y": Double(cursorPt.y)],
        "scale": geom.scale
    ]
}

// MARK: - App & Window Resolution

func windowOwnerApp(windowId: Int? = nil) -> (app: NSRunningApplication, windowId: Int, bounds: CGRect?)? {
    func scan(_ options: CGWindowListOption, layerZeroOnly: Bool) -> (app: NSRunningApplication, windowId: Int, bounds: CGRect?)? {
        let raw = (CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]]) ?? []
        for w in raw {
            let layer = (w[kCGWindowLayer as String] as? Int) ?? 0
            if layerZeroOnly && layer != 0 { continue }
            guard let wid = w[kCGWindowNumber as String] as? Int else { continue }
            if let wanted = windowId, wid != wanted { continue }
            guard let pidInt = w[kCGWindowOwnerPID as String] as? Int,
                  let pid = safePid(pidInt),
                  let app = NSRunningApplication(processIdentifier: pid) else { continue }
            var rect: CGRect? = nil
            if let b = w[kCGWindowBounds as String] as? [String: Any] {
                rect = CGRect(
                    x: numVal(b["X"]),
                    y: numVal(b["Y"]),
                    width: numVal(b["Width"]),
                    height: numVal(b["Height"])
                )
            }
            return (app, wid, rect)
        }
        return nil
    }
    if let hit = scan([.optionOnScreenOnly, .excludeDesktopElements], layerZeroOnly: true) {
        return hit
    }
    if windowId != nil {
        return scan([.optionOnScreenOnly, .excludeDesktopElements], layerZeroOnly: false)
            ?? scan([.optionAll, .excludeDesktopElements], layerZeroOnly: true)
            ?? scan([.optionAll, .excludeDesktopElements], layerZeroOnly: false)
    }
    return nil
}

func resolveApp(_ args: [String: Any]) throws -> (app: NSRunningApplication, requestedWindowId: Int?) {
    pumpRunLoop()
    if let wid = optInt(args["window_id"]), wid > 0 {
        if let owner = windowOwnerApp(windowId: wid) {
            return (owner.app, wid)
        }
        throw DriverError("WINDOW_NOT_FOUND", "no on-screen window with window_id \(wid)")
    }
    let hasTarget = optInt(args["pid"]) != nil
        || strVal(args["bundle_id"]) != nil
        || strVal(args["app"]) != nil
        || strVal(args["name"]) != nil
    if let pidInt = optInt(args["pid"]), let pid = safePid(pidInt),
       let a = NSRunningApplication(processIdentifier: pid), !a.isTerminated {
        return (a, nil)
    }
    if let b = strVal(args["bundle_id"]) {
        if let a = NSRunningApplication.runningApplications(withBundleIdentifier: b).first(where: { !$0.isTerminated }) {
            return (a, nil)
        }
        if let url = findAppURL(b), let bundle = Bundle(url: url), let bid = bundle.bundleIdentifier,
           let a = NSRunningApplication.runningApplications(withBundleIdentifier: bid).first(where: { !$0.isTerminated }) {
            return (a, nil)
        }
    }
    if let n = strVal(args["app"]) ?? strVal(args["name"]) {
        let name = n.hasSuffix(".app") ? String(n.dropLast(4)) : n
        if let a = NSRunningApplication.runningApplications(withBundleIdentifier: name).first(where: { !$0.isTerminated }) {
            return (a, nil)
        }
        let running = NSWorkspace.shared.runningApplications.filter { !$0.isTerminated }
        if let a = running.first(where: { ($0.localizedName ?? "").caseInsensitiveCompare(name) == .orderedSame }) {
            return (a, nil)
        }
        if let a = running.first(where: {
            let bundleBase = $0.bundleURL?.deletingPathExtension().lastPathComponent ?? ""
            return bundleBase.caseInsensitiveCompare(name) == .orderedSame
        }) {
            return (a, nil)
        }
        if let url = findAppURL(name), let bundle = Bundle(url: url), let bid = bundle.bundleIdentifier,
           let a = NSRunningApplication.runningApplications(withBundleIdentifier: bid).first(where: { !$0.isTerminated }) {
            return (a, nil)
        }
        if let a = running.first(where: { ($0.localizedName ?? "").localizedCaseInsensitiveContains(name) }) {
            return (a, nil)
        }
    }
    if !hasTarget {
        if let f = NSWorkspace.shared.frontmostApplication, !f.isTerminated {
            let appEl = axElementApp(f.processIdentifier)
            let (_, wv) = axCopy(appEl, kAXWindowsAttribute as CFString)
            if let arr = wv as? [AXUIElement], !arr.isEmpty {
                return (f, nil)
            }
        }
        if let owner = windowOwnerApp() {
            return (owner.app, owner.windowId)
        }
        if let f = NSWorkspace.shared.frontmostApplication, !f.isTerminated {
            return (f, nil)
        }
    }
    throw DriverError(
        "APP_NOT_FOUND",
        "no matching running application",
        remediation: "open the app first or pass pid / bundle_id / app / window_id",
        detail: ["args": args]
    )
}

func resolveWindow(appEl: AXUIElement, windowId: Int?, windowIndex: Int?, windowTitle: String?) throws -> (window: AXUIElement, windowId: Int?, totalWindows: Int) {
    let (err, wv) = axCopy(appEl, kAXWindowsAttribute as CFString)
    let windows = (err == .success ? (wv as? [AXUIElement]) : nil) ?? []

    if let wid = windowId {
        for w in windows {
            if axWindowID(w) == wid {
                return (w, wid, windows.count)
            }
        }
        if let owner = windowOwnerApp(windowId: wid), let targetBounds = owner.bounds {
            var best: AXUIElement? = nil
            var bestDist = Double.greatestFiniteMagnitude
            for w in windows {
                if let f = axFrame(w) {
                    let dist = abs(f.origin.x - targetBounds.origin.x) + abs(f.origin.y - targetBounds.origin.y)
                        + abs(f.width - targetBounds.width) + abs(f.height - targetBounds.height)
                    if dist < bestDist {
                        bestDist = dist
                        best = w
                    }
                }
            }
            if let b = best, bestDist < 20 {
                return (b, wid, windows.count)
            }
        }
        let availableIds = windows.compactMap { axWindowID($0) }
        throw DriverError(
            "WINDOW_NOT_FOUND",
            "no accessible AX window matching window_id \(wid)",
            remediation: "call macos_inspect(mode='ax_windows') to list live window_ids",
            detail: ["requested_window_id": wid, "available_window_ids": availableIds, "total_windows": windows.count]
        )
    }

    if let title = windowTitle, !title.isEmpty {
        if let match = windows.first(where: {
            (axString($0, kAXTitleAttribute as CFString) ?? "").localizedCaseInsensitiveContains(title)
        }) {
            return (match, axWindowID(match), windows.count)
        }
        let titles = windows.prefix(20).map { axString($0, kAXTitleAttribute as CFString) ?? "" }
        throw DriverError(
            "WINDOW_NOT_FOUND",
            "no accessible window with title matching '\(title)'",
            remediation: "check available window titles via macos_inspect(mode='ax_windows')",
            detail: ["requested_title": title, "available_titles": titles, "total_windows": windows.count]
        )
    }

    if let idx = windowIndex {
        guard idx >= 0 && idx < windows.count else {
            throw DriverError(
                "WINDOW_NOT_FOUND",
                "window_index \(idx) out of range (total_windows: \(windows.count))",
                remediation: "pass a 0-based window_index < \(windows.count) or omit window_index",
                detail: ["requested_window_index": idx, "total_windows": windows.count]
            )
        }
        let w = windows[idx]
        return (w, axWindowID(w), windows.count)
    }

    let (fe, fv) = axCopy(appEl, kAXFocusedWindowAttribute as CFString)
    if fe == .success, let fw = asAX(fv), (axString(fw, kAXRoleAttribute as CFString) ?? "") != "AXScrollArea" {
        return (fw, axWindowID(fw), max(1, windows.count))
    }

    let (me, mv) = axCopy(appEl, kAXMainWindowAttribute as CFString)
    if me == .success, let mw = asAX(mv), (axString(mw, kAXRoleAttribute as CFString) ?? "") != "AXScrollArea" {
        return (mw, axWindowID(mw), max(1, windows.count))
    }

    if let realWin = windows.first(where: { (axString($0, kAXRoleAttribute as CFString) ?? "") != "AXScrollArea" }) {
        return (realWin, axWindowID(realWin), windows.count)
    }

    if let first = windows.first {
        return (first, axWindowID(first), windows.count)
    }

    throw DriverError(
        "WINDOW_NOT_FOUND",
        "target application has no accessible windows",
        remediation: "ensure the application has an open (non-minimized) window, or activate/open it first"
    )
}

func focusedWindow(_ appEl: AXUIElement) throws -> AXUIElement {
    let (e1, v1) = axCopy(appEl, kAXFocusedWindowAttribute as CFString)
    if e1 == .success, let w = asAX(v1) { return w }
    let (e2, v2) = axCopy(appEl, kAXWindowsAttribute as CFString)
    if e2 == .success, let arr = v2 as? [AXUIElement], let w = arr.first { return w }
    throw axError("get focused window", e1 == .success ? e2 : e1)
}

// MARK: - Window Placement & Menu Click

func setWindowFrame(
    _ win: AXUIElement,
    _ rect: CGRect,
    applyPosition: Bool = true,
    applySize: Bool = true
) throws -> [String: Any] {
    var p = rect.origin
    var s = rect.size
    guard let pv = AXValueCreate(.cgPoint, &p), let sv = AXValueCreate(.cgSize, &s) else {
        throw DriverError("AX_VALUE_CREATE_FAILED", "could not create AX geometry values")
    }
    var ePos: AXError = .success
    var eSize: AXError = .success
    var actual = axFrame(win)
    var applied = false
    // Apply size first: some AppKit apps ignore AXSize immediately after an AXPosition change.
    for attempt in 0..<3 {
        if applySize {
            eSize = axSet(win, kAXSizeAttribute as CFString, sv)
            if eSize != .success { throw axError("set window size", eSize) }
            usleep(25_000)
        }
        if applyPosition {
            ePos = axSet(win, kAXPositionAttribute as CFString, pv)
            if ePos != .success { throw axError("set window position", ePos) }
            usleep(25_000)
        }
        usleep(40_000)
        actual = axFrame(win)
        if let a = actual {
            var matches = true
            if applyPosition {
                matches = matches && abs(a.origin.x - rect.origin.x) < 3 && abs(a.origin.y - rect.origin.y) < 3
            }
            if applySize {
                matches = matches && abs(a.width - rect.width) < 3 && abs(a.height - rect.height) < 3
            }
            applied = matches
            if matches { break }
        }
        if attempt < 2 { usleep(30_000) }
    }
    var info: [String: Any] = [
        "requested": rectDict(rect),
        "ax_position_error": Int(ePos.rawValue),
        "ax_size_error": Int(eSize.rawValue),
        "applied": applied
    ]
    if let a = actual { info["actual"] = rectDict(a) }
    return info
}

func windowAction(_ action: String, _ args: [String: Any]) throws -> [String: Any] {
    try requireAX("window.action")
    let (app, reqWid) = try resolveApp(args)
    let appEl = axElementApp(app.processIdentifier, timeoutSec: 0.8)
    let hasWinSel = reqWid != nil || optInt(args["window_index"]) != nil || strVal(args["window_title"]) != nil
    let win: AXUIElement
    if hasWinSel {
        win = try resolveWindow(
            appEl: appEl,
            windowId: reqWid,
            windowIndex: optInt(args["window_index"]),
            windowTitle: strVal(args["window_title"])
        ).window
    } else {
        win = try focusedWindow(appEl)
    }

    let vf = screenGeometry().visibleAX
    var frame = axFrame(win) ?? CGRect(x: vf.minX, y: vf.minY, width: vf.width / 2, height: vf.height)

    switch action {
    case "left-half":
        frame = CGRect(x: vf.minX, y: vf.minY, width: vf.width / 2, height: vf.height)
    case "right-half":
        frame = CGRect(x: vf.midX, y: vf.minY, width: vf.width / 2, height: vf.height)
    case "top-half":
        frame = CGRect(x: vf.minX, y: vf.minY, width: vf.width, height: vf.height / 2)
    case "bottom-half":
        frame = CGRect(x: vf.minX, y: vf.midY, width: vf.width, height: vf.height / 2)
    case "maximize":
        frame = vf
    case "center":
        let reqW = optDouble(args["w"]).map { max(80, CGFloat($0)) } ?? frame.width
        let reqH = optDouble(args["h"]).map { max(60, CGFloat($0)) } ?? frame.height
        let w = min(reqW, vf.width)
        let h = min(reqH, vf.height)
        frame = CGRect(x: vf.midX - w / 2, y: vf.midY - h / 2, width: w, height: h)
    case "move":
        frame = CGRect(x: CGFloat(numVal(args["x"])), y: CGFloat(numVal(args["y"])), width: frame.width, height: frame.height)
    case "resize":
        frame = CGRect(
            x: frame.origin.x,
            y: frame.origin.y,
            width: max(80, CGFloat(numVal(args["w"]))),
            height: max(60, CGFloat(numVal(args["h"])))
        )
    case "fullscreen":
        let enabled = boolVal(args["enabled"], default: true)
        let (_, cur) = axCopy(win, kAXFullScreenAttr)
        if let c = cur as? Bool, c == enabled {
            return [
                "method": "ax.window",
                "result": [
                    "action": action,
                    "app": app.localizedName ?? "",
                    "bundle_id": app.bundleIdentifier ?? "",
                    "pid": Int(app.processIdentifier),
                    "unchanged": true
                ]
            ]
        }
        let err = axSet(win, kAXFullScreenAttr, enabled ? kCFBooleanTrue : kCFBooleanFalse)
        guard err == .success else { throw axError("toggle fullscreen", err) }
        return [
            "method": "ax.window",
            "result": [
                "action": action,
                "app": app.localizedName ?? "",
                "bundle_id": app.bundleIdentifier ?? "",
                "pid": Int(app.processIdentifier),
                "enabled": enabled
            ]
        ]
    default:
        throw DriverError("BAD_ACTION", "unknown window action '\(action)'")
    }

    let onlyMove = action == "move"
    let onlyResize = action == "resize"
    var apply = try setWindowFrame(
        win,
        frame,
        applyPosition: !onlyResize,
        applySize: !onlyMove
    )
    apply["action"] = action
    apply["app"] = app.localizedName ?? ""
    apply["bundle_id"] = app.bundleIdentifier ?? ""
    apply["path"] = app.bundleURL?.path ?? ""
    apply["pid"] = Int(app.processIdentifier)
    if let wid = axWindowID(win) { apply["window_id"] = wid }
    return ["method": "ax.window", "result": apply]
}

func menuClick(_ args: [String: Any]) throws -> [String: Any] {
    try requireAX("menu.click")
    let (app, _) = try resolveApp(args)
    guard let path = args["path"] as? [String], !path.isEmpty else {
        throw DriverError("BAD_ARGS", "menu.click needs a menu path")
    }
    let appEl = axElementApp(app.processIdentifier, timeoutSec: 0.8)
    let (berr, bv) = axCopy(appEl, kAXMenuBarAttribute as CFString)
    guard berr == .success, let bar = asAX(bv) else { throw axError("get menu bar", berr) }

    var current = bar
    var visited: [String] = []
    for (idx, title) in path.enumerated() {
        var (cerr, cv) = axCopy(current, kAXChildrenAttribute as CFString)
        var children = ((cerr == .success ? cv : nil) as? [AXUIElement]) ?? []
        if children.isEmpty, idx > 0 {
            _ = AXUIElementPerformAction(current, kAXPressAction as CFString)
            usleep(60_000)
            (cerr, cv) = axCopy(current, kAXChildrenAttribute as CFString)
            children = ((cerr == .success ? cv : nil) as? [AXUIElement]) ?? []
        }
        var found: AXUIElement? = nil
        var available: [String] = []
        for child in children {
            let t = axString(child, kAXTitleAttribute as CFString)
                ?? axString(child, kAXDescriptionAttribute as CFString) ?? ""
            if !t.isEmpty { available.append(t) }
            if found == nil, t.caseInsensitiveCompare(title) == .orderedSame {
                found = child
            }
        }
        guard let match = found else {
            throw DriverError(
                "MENU_ITEM_NOT_FOUND",
                "menu item '\(title)' not found (path: \(visited.joined(separator: " > ")))",
                remediation: nil,
                detail: ["available": Array(available.prefix(30))]
            )
        }
        visited.append(title)
        current = match
        if idx < path.count - 1 {
            _ = AXUIElementPerformAction(match, kAXPressAction as CFString)
            usleep(50_000)
        }
    }
    let press = AXUIElementPerformAction(current, kAXPressAction as CFString)
    guard press == .success else { throw axError("press menu item", press) }
    return [
        "method": "ax.menuPress",
        "result": [
            "app": app.localizedName ?? "",
            "bundle_id": app.bundleIdentifier ?? "",
            "path": app.bundleURL?.path ?? "",
            "pid": Int(app.processIdentifier),
            "menu_path": path
        ]
    ]
}

// MARK: - Window Listing (CoreGraphics + Batched AX)

func listCGWindows(_ args: [String: Any]) -> [String: Any] {
    let raw = (CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]]) ?? []
    let filterApp = strVal(args["app"]) ?? strVal(args["name"])
    let filterBundle = strVal(args["bundle_id"])
    let filterPid = optInt(args["pid"]).flatMap(safePid)
    let wantAppBare: String? = filterApp.map { $0.hasSuffix(".app") ? String($0.dropLast(4)) : $0 }

    let needsAppLookup = (wantAppBare != nil || filterBundle != nil)
    var runningByPid: [pid_t: NSRunningApplication] = [:]
    if needsAppLookup {
        for app in NSWorkspace.shared.runningApplications where !app.isTerminated {
            runningByPid[app.processIdentifier] = app
        }
    }

    var windows: [[String: Any]] = []
    for w in raw {
        guard let layer = w[kCGWindowLayer as String] as? Int, layer == 0 else { continue }
        let owner = (w[kCGWindowOwnerName as String] as? String) ?? ""
        let pidInt = (w[kCGWindowOwnerPID as String] as? Int) ?? 0
        if let wantPid = filterPid, pidInt != Int(wantPid) { continue }
        if needsAppLookup {
            let ra = safePid(pidInt).flatMap { runningByPid[$0] ?? NSRunningApplication(processIdentifier: $0) }
            let actualBid = ra?.bundleIdentifier ?? ""
            if let wantBid = filterBundle {
                if actualBid.caseInsensitiveCompare(wantBid) != .orderedSame { continue }
            }
            if let want = wantAppBare {
                let actualLoc = ra?.localizedName ?? ""
                let bundleBase = ra?.bundleURL?.deletingPathExtension().lastPathComponent ?? ""
                let matched = owner.localizedCaseInsensitiveContains(want)
                    || actualLoc.localizedCaseInsensitiveContains(want)
                    || bundleBase.caseInsensitiveCompare(want) == .orderedSame
                    || actualBid.caseInsensitiveCompare(want) == .orderedSame
                if !matched { continue }
            }
        }
        var item: [String: Any] = [
            "app": owner,
            "pid": pidInt,
            "window_id": (w[kCGWindowNumber as String] as? Int) ?? 0
        ]
        if let title = w[kCGWindowName as String] as? String, !title.isEmpty { item["title"] = title }
        if let b = w[kCGWindowBounds as String] as? [String: Any] { item["bounds"] = b }
        windows.append(item)
    }
    return ["method": "coreGraphics.windowList", "result": ["count": windows.count, "windows": windows]]
}

func listAXWindows(_ args: [String: Any], method: String = "ax.windows") throws -> [String: Any] {
    try requireAX(method)
    let (app, _) = try resolveApp(args)
    let appEl = axElementApp(app.processIdentifier, timeoutSec: 0.6)
    let (err, wv) = axCopy(appEl, kAXWindowsAttribute as CFString)
    guard err == .success, let arr = wv as? [AXUIElement] else {
        throw DriverError("AX_ERROR", "failed to enumerate AX windows (AXError \(err.rawValue))")
    }
    let items: [[String: Any]] = arr.enumerated().map { (idx, w) in
        var valuesCF: CFArray?
        let bErr = AXUIElementCopyMultipleAttributeValues(w, BATCH_WINDOW_ATTRS_CF, [], &valuesCF)
        let bArr = (bErr == .success ? (valuesCF as? [Any]) : nil) ?? []
        func bStr(_ i: Int) -> String? {
            guard i < bArr.count, !isAXErrorSentinel(bArr[i]), let s = bArr[i] as? String else { return nil }
            return s
        }
        func bBool(_ i: Int) -> Bool? {
            guard i < bArr.count, !isAXErrorSentinel(bArr[i]) else { return nil }
            if let b = bArr[i] as? Bool { return b }
            if let n = bArr[i] as? NSNumber { return n.boolValue }
            return nil
        }
        var row: [String: Any] = [
            "index": idx,
            "title": bStr(0) ?? "",
            "role": bStr(1) ?? "AXWindow",
            "subrole": bStr(2) ?? ""
        ]
        if let wid = axWindowID(w) { row["window_id"] = wid }
        if 4 < bArr.count, !isAXErrorSentinel(bArr[3]), !isAXErrorSentinel(bArr[4]),
           let p = extractPoint(bArr[3]), let s = extractSize(bArr[4]) {
            row["frame"] = rectDict(CGRect(origin: p, size: s))
        }
        if let m = bBool(5) { row["minimized"] = m }
        if let main = bBool(6) { row["main"] = main }
        return row
    }
    return [
        "method": method,
        "result": [
            "app": app.localizedName ?? "",
            "bundle_id": app.bundleIdentifier ?? "",
            "path": app.bundleURL?.path ?? "",
            "pid": Int(app.processIdentifier),
            "count": items.count,
            "windows": items
        ]
    ]
}
