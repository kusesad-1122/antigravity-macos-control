import Foundation
import Darwin
import Cocoa
import ApplicationServices
import CoreGraphics

// MARK: - Live Process Metadata Registry (Eliminates LaunchServices IPC Storm)

struct CachedAppMeta {
    let pid: pid_t, name: String, bundleId: String, path: String, isRegular: Bool, isRemoteXPC: Bool
    var isHidden: Bool
}

final class LiveAppRegistry {
    static let shared = LiveAppRegistry()
    private var byPid: [pid_t: CachedAppMeta] = [:]
    private var knownPids = Set<pid_t>()
    private var initialized = false
    private var lastSyncUs: UInt64 = 0

    private func record(_ app: NSRunningApplication, pid: pid_t? = nil) -> CachedAppMeta {
        let p = pid ?? app.processIdentifier
        let name = app.localizedName ?? "", bid = app.bundleIdentifier ?? "", path = app.bundleURL?.path ?? ""
        let entry = CachedAppMeta(pid: p, name: name, bundleId: bid, path: path, isRegular: app.activationPolicy == .regular, isRemoteXPC: isRemoteXPCService(bundleId: bid, processName: name), isHidden: app.isHidden)
        if !name.isEmpty || !bid.isEmpty { byPid[p] = entry; knownPids.insert(p) }
        return entry
    }

    func invalidateSyncCache() { lastSyncUs = 0 }

    func ensureInitialized() {
        guard !initialized else { return }
        initialized = true
        let nc = NSWorkspace.shared.notificationCenter
        let appOf: (Notification) -> NSRunningApplication? = { $0.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication }
        nc.addObserver(forName: NSWorkspace.didTerminateApplicationNotification, object: nil, queue: nil) { [weak self] n in
            if let p = appOf(n)?.processIdentifier { self?.byPid.removeValue(forKey: p); self?.knownPids.remove(p); self?.lastSyncUs = 0; invalidateSkyLightTargetCache() }
        }
        nc.addObserver(forName: NSWorkspace.didLaunchApplicationNotification, object: nil, queue: nil) { [weak self] n in
            if let a = appOf(n) { _ = self?.record(a); self?.lastSyncUs = 0; invalidateSkyLightTargetCache() }
        }
        nc.addObserver(forName: NSWorkspace.didHideApplicationNotification, object: nil, queue: nil) { [weak self] n in
            if let p = appOf(n)?.processIdentifier { self?.byPid[p]?.isHidden = true }
        }
        nc.addObserver(forName: NSWorkspace.didUnhideApplicationNotification, object: nil, queue: nil) { [weak self] n in
            if let p = appOf(n)?.processIdentifier { self?.byPid[p]?.isHidden = false }
        }
        for app in NSWorkspace.shared.runningApplications where !app.isTerminated { _ = record(app) }
        let cap = max(512, Int(proc_listallpids(nil, 0)) + 128)
        var buf = [pid_t](repeating: 0, count: cap)
        let n = Int(proc_listallpids(&buf, Int32(cap * MemoryLayout<pid_t>.stride)))
        for i in 0..<max(0, min(n, cap)) where buf[i] > 0 { knownPids.insert(buf[i]) }
        lastSyncUs = nowMicros()
    }

    private func syncLivePids(force: Bool = false) {
        ensureInitialized()
        let now = nowMicros()
        if !force && lastSyncUs > 0 && now &- lastSyncUs < 350_000 { return }
        pumpRunLoop()
        let cap = max(512, Int(proc_listallpids(nil, 0)) + 128)
        var buf = [pid_t](repeating: 0, count: cap)
        let n = Int(proc_listallpids(&buf, Int32(cap * MemoryLayout<pid_t>.stride)))
        guard n > 0 else { return }
        var live = Set<pid_t>(minimumCapacity: n)
        for i in 0..<min(n, cap) {
            let p = buf[i]; if p <= 0 { continue }
            live.insert(p)
            if !knownPids.contains(p) {
                if let ra = NSRunningApplication(processIdentifier: p), !ra.isTerminated { _ = record(ra, pid: p) }
                else { knownPids.insert(p) }
            }
        }
        if knownPids.count > live.count {
            knownPids.formIntersection(live)
            byPid = byPid.filter { live.contains($0.key) }
        }
        lastSyncUs = now
    }

    func meta(for app: NSRunningApplication) -> CachedAppMeta {
        ensureInitialized()
        let pid = app.processIdentifier
        return byPid[pid] ?? record(app, pid: pid)
    }

    func liveRegularApps() -> [[String: Any]] {
        syncLivePids(force: true)
        let frontPid = NSWorkspace.shared.frontmostApplication?.processIdentifier ?? -1
        return byPid.values.filter { $0.isRegular }.map { m in
            ["app": m.name, "bundle_id": m.bundleId, "pid": Int(m.pid), "active": m.pid == frontPid, "hidden": m.isHidden, "path": m.path]
        }
    }

    func liveRemoteXPCPids(excluding hostPid: pid_t) -> [pid_t: (name: String, bundleId: String)] {
        syncLivePids(force: false)
        var out: [pid_t: (String, String)] = [:]
        for m in byPid.values where m.isRemoteXPC && m.pid != hostPid { out[m.pid] = (m.name, m.bundleId) }
        return out
    }
}

func appInfoDict(_ app: NSRunningApplication) -> [String: Any] {
    let m = LiveAppRegistry.shared.meta(for: app)
    return ["app": m.name, "bundle_id": m.bundleId, "pid": Int(m.pid), "active": app.isActive, "hidden": m.isHidden, "path": m.path]
}

// MARK: - Unified CoreGraphics Window Scanner

struct CGWindowEntry { let wid: Int, ownerPid: pid_t, layer: Int, alpha: Double, ownerName: String, title: String, bounds: CGRect?, rawBounds: [String: Any]? }

func scanCGWindows(_ options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]) -> [CGWindowEntry] {
    guard let raw = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] else { return [] }
    var out: [CGWindowEntry] = []; out.reserveCapacity(raw.count)
    for w in raw {
        guard let wid = w[kCGWindowNumber as String] as? Int, wid > 0,
              let pidInt = w[kCGWindowOwnerPID as String] as? Int, let pid = safePid(pidInt) else { continue }
        let rb = w[kCGWindowBounds as String] as? [String: Any]
        let rect = rb.map { CGRect(x: numVal($0["X"]), y: numVal($0["Y"]), width: numVal($0["Width"]), height: numVal($0["Height"])) }
        out.append(CGWindowEntry(wid: wid, ownerPid: pid, layer: (w[kCGWindowLayer as String] as? Int) ?? 0, alpha: (w[kCGWindowAlpha as String] as? Double) ?? 1.0, ownerName: (w[kCGWindowOwnerName as String] as? String) ?? "", title: (w[kCGWindowName as String] as? String) ?? "", bounds: rect, rawBounds: rb))
    }
    return out
}

// MARK: - App URL Resolution (Cached Localized Display Names)

private var localizedAppCache: [String: URL] = [:]
private var localizedAppCacheUs: UInt64 = 0

private func lookupLocalizedAppURL(_ bareLower: String) -> URL? {
    let now = nowMicros()
    if localizedAppCacheUs == 0 || now &- localizedAppCacheUs > 30_000_000 {
        var map: [String: URL] = [:]
        let fm = FileManager.default
        let strip: (String) -> String = { ($0.hasSuffix(".app") ? String($0.dropLast(4)) : $0).lowercased() }
        if fm.fileExists(atPath: "/System/Library/CoreServices/Finder.app") {
            map[strip(fm.displayName(atPath: "/System/Library/CoreServices/Finder.app"))] = URL(fileURLWithPath: "/System/Library/CoreServices/Finder.app")
        }
        for dir in ["/Applications", "/System/Applications", "/Applications/Utilities", "/System/Applications/Utilities", NSHomeDirectory() + "/Applications"] {
            for entry in (try? fm.contentsOfDirectory(atPath: dir)) ?? [] where entry.hasSuffix(".app") {
                let full = dir + "/" + entry
                let key = strip(fm.displayName(atPath: full))
                if map[key] == nil { map[key] = URL(fileURLWithPath: full) }
            }
        }
        localizedAppCache = map; localizedAppCacheUs = now
    }
    return localizedAppCache[bareLower]
}

func findAppURL(_ name: String, scanLocalizedDisplayNames: Bool = false) -> URL? {
    let fm = FileManager.default
    if (name.hasPrefix("/") || name.hasSuffix(".app")) && fm.fileExists(atPath: name) { return URL(fileURLWithPath: name) }
    let bare = name.hasSuffix(".app") ? String(name.dropLast(4)) : name
    for d in ["/Applications", "/System/Applications", "/Applications/Utilities", "/System/Applications/Utilities", "/System/Library/CoreServices", NSHomeDirectory() + "/Applications"] {
        let cand = d + "/" + bare + ".app"
        if fm.fileExists(atPath: cand) { return URL(fileURLWithPath: cand) }
    }
    return scanLocalizedDisplayNames ? lookupLocalizedAppURL(bare.lowercased()) : nil
}

func resolveAppURL(_ args: [String: Any]) throws -> URL {
    if let p = strVal(args["path"]) {
        guard FileManager.default.fileExists(atPath: p) else { throw DriverError("APP_NOT_FOUND", "no such path: \(p)") }
        return URL(fileURLWithPath: p)
    }
    if let b = strVal(args["bundle_id"]) {
        guard let u = NSWorkspace.shared.urlForApplication(withBundleIdentifier: b) else { throw DriverError("APP_NOT_FOUND", "no installed application with bundle id \(b)") }
        return u
    }
    if let n = strVal(args["name"]) ?? strVal(args["app"]) {
        if let u = NSWorkspace.shared.urlForApplication(withBundleIdentifier: n) ?? findAppURL(n, scanLocalizedDisplayNames: true) { return u }
        throw DriverError("APP_NOT_FOUND", "cannot locate application '\(n)'")
    }
    throw DriverError("BAD_ARGS", "app.open needs one of: name, bundle_id, path")
}

// MARK: - Multi-Display Screen Geometry

struct ScreenGeometry { var visibleAX: CGRect; var fullHeight: CGFloat; var scale: Double; var menuBarBottom: CGFloat }

func screenGeometry(containing point: CGPoint? = nil) -> ScreenGeometry {
    let screens = NSScreen.screens, primary = screens.first ?? NSScreen.main, primaryH = primary?.frame.height ?? 900
    let chosen = point.flatMap { pt in screens.count > 1 ? screens.first(where: { $0.frame.contains(CGPoint(x: pt.x, y: primaryH - pt.y)) }) : nil } ?? primary
    let sf = chosen?.frame ?? CGRect(x: 0, y: 0, width: 1440, height: primaryH), vf = chosen?.visibleFrame ?? sf
    let axVF = CGRect(x: vf.origin.x, y: primaryH - vf.maxY, width: vf.width, height: vf.height)
    return ScreenGeometry(visibleAX: axVF, fullHeight: primaryH, scale: Double(chosen?.backingScaleFactor ?? 1.0), menuBarBottom: axVF.minY)
}

func activeDisplayIDs() -> [CGDirectDisplayID] {
    var ids = [CGDirectDisplayID](repeating: 0, count: 16), actual: UInt32 = 0
    CGGetActiveDisplayList(UInt32(ids.count), &ids, &actual)
    return Array(ids.prefix(Int(actual)))
}

func displayBoundsFor(index displayIndex: Int?) throws -> CGRect {
    let ids = activeDisplayIDs()
    guard let idx = displayIndex else { return CGDisplayBounds(CGMainDisplayID()) }
    guard idx >= 1 && idx <= ids.count else { throw DriverError("BAD_ARGS", "display index \(idx) out of range (active displays: \(ids.count))", detail: ["display": idx, "active_displays": ids.count]) }
    return CGDisplayBounds(ids[idx - 1])
}

func screenInfoDict() -> [String: Any] {
    let ids = activeDisplayIDs(), mainId = CGMainDisplayID(), geom = screenGeometry()
    let cursorPt = CGEvent(source: nil)?.location ?? CGPoint(x: NSEvent.mouseLocation.x, y: geom.fullHeight - NSEvent.mouseLocation.y)
    return [
        "displays": ids.map { ["id": Int($0), "bounds": rectDict(CGDisplayBounds($0)), "primary": $0 == mainId] as [String: Any] },
        "count": ids.count, "main": rectDict(CGDisplayBounds(mainId)), "visible_frame": rectDict(geom.visibleAX),
        "cursor": ["x": Double(cursorPt.x), "y": Double(cursorPt.y)], "scale": geom.scale
    ]
}

// MARK: - App & Window Resolution

func windowOwnerApp(windowId: Int? = nil) -> (app: NSRunningApplication, windowId: Int, bounds: CGRect?)? {
    func pick(_ list: [CGWindowEntry], layerZeroOnly: Bool) -> (NSRunningApplication, Int, CGRect?)? {
        for w in list where (!layerZeroOnly || w.layer == 0) && (windowId == nil || w.wid == windowId!) {
            if let app = NSRunningApplication(processIdentifier: w.ownerPid) { return (app, w.wid, w.bounds) }
        }
        return nil
    }
    let onScreen = scanCGWindows([.optionOnScreenOnly, .excludeDesktopElements])
    if let hit = pick(onScreen, layerZeroOnly: true) { return hit }
    guard windowId != nil else { return nil }
    if let hit = pick(onScreen, layerZeroOnly: false) { return hit }
    let all = scanCGWindows([.optionAll, .excludeDesktopElements])
    return pick(all, layerZeroOnly: true) ?? pick(all, layerZeroOnly: false)
}

func resolveApp(_ args: [String: Any]) throws -> (app: NSRunningApplication, requestedWindowId: Int?) {
    pumpRunLoop()
    if let wid = optInt(args["window_id"]), wid > 0 {
        guard let owner = windowOwnerApp(windowId: wid) else { throw DriverError("WINDOW_NOT_FOUND", "no on-screen window with window_id \(wid)") }
        return (owner.app, wid)
    }
    let hasTarget = optInt(args["pid"]) != nil || strVal(args["bundle_id"]) != nil || strVal(args["app"]) != nil || strVal(args["name"]) != nil
    if let pid = optInt(args["pid"]).flatMap(safePid), let a = NSRunningApplication(processIdentifier: pid), !a.isTerminated { return (a, nil) }
    if let b = strVal(args["bundle_id"]) {
        if let a = NSRunningApplication.runningApplications(withBundleIdentifier: b).first(where: { !$0.isTerminated }) { return (a, nil) }
        if let url = findAppURL(b), let bid = Bundle(url: url)?.bundleIdentifier,
           let a = NSRunningApplication.runningApplications(withBundleIdentifier: bid).first(where: { !$0.isTerminated }) { return (a, nil) }
    }
    if let n = strVal(args["app"]) ?? strVal(args["name"]) {
        let name = n.hasSuffix(".app") ? String(n.dropLast(4)) : n
        if let a = NSRunningApplication.runningApplications(withBundleIdentifier: name).first(where: { !$0.isTerminated }) { return (a, nil) }
        let running = NSWorkspace.shared.runningApplications.filter { !$0.isTerminated }
        if let a = running.first(where: { LiveAppRegistry.shared.meta(for: $0).name.caseInsensitiveCompare(name) == .orderedSame }) { return (a, nil) }
        if let a = running.first(where: { ((LiveAppRegistry.shared.meta(for: $0).path as NSString).lastPathComponent as NSString).deletingPathExtension.caseInsensitiveCompare(name) == .orderedSame }) { return (a, nil) }
        if let url = findAppURL(name), let bid = Bundle(url: url)?.bundleIdentifier,
           let a = NSRunningApplication.runningApplications(withBundleIdentifier: bid).first(where: { !$0.isTerminated }) { return (a, nil) }
        if let a = running.first(where: { LiveAppRegistry.shared.meta(for: $0).name.localizedCaseInsensitiveContains(name) }) { return (a, nil) }
    }
    if !hasTarget {
        if let f = NSWorkspace.shared.frontmostApplication, !f.isTerminated,
           let arr = axCopy(axElementApp(f.processIdentifier), kAXWindowsAttribute as CFString).1 as? [AXUIElement], !arr.isEmpty { return (f, nil) }
        if let owner = windowOwnerApp() { return (owner.app, owner.windowId) }
        if let f = NSWorkspace.shared.frontmostApplication, !f.isTerminated { return (f, nil) }
    }
    throw DriverError("APP_NOT_FOUND", "no matching running application", remediation: "open the app first or pass pid / bundle_id / app / window_id", detail: ["args": args])
}

func resolveWindow(appEl: AXUIElement, windowId: Int?, windowIndex: Int?, windowTitle: String?) throws -> (window: AXUIElement, windowId: Int?, totalWindows: Int) {
    let windows = (axCopy(appEl, kAXWindowsAttribute as CFString).1 as? [AXUIElement]) ?? []
    if let wid = windowId {
        if let w = windows.first(where: { axWindowID($0) == wid }) { return (w, wid, windows.count) }
        if let tb = windowOwnerApp(windowId: wid)?.bounds,
           let best = windows.compactMap({ w -> (AXUIElement, CGFloat)? in
               guard let f = axFrame(w) else { return nil }
               return (w, abs(f.origin.x - tb.origin.x) + abs(f.origin.y - tb.origin.y) + abs(f.width - tb.width) + abs(f.height - tb.height))
           }).min(by: { $0.1 < $1.1 }), best.1 < 20 { return (best.0, wid, windows.count) }
        throw DriverError("WINDOW_NOT_FOUND", "no accessible AX window matching window_id \(wid)", remediation: "call macos_inspect(mode='ax_windows') to list live window_ids", detail: ["requested_window_id": wid, "available_window_ids": windows.compactMap(axWindowID), "total_windows": windows.count])
    }
    if let title = windowTitle, !title.isEmpty {
        if let m = windows.first(where: { (axString($0, kAXTitleAttribute as CFString) ?? "").localizedCaseInsensitiveContains(title) }) { return (m, axWindowID(m), windows.count) }
        throw DriverError("WINDOW_NOT_FOUND", "no accessible window with title matching '\(title)'", remediation: "check available window titles via macos_inspect(mode='ax_windows')", detail: ["requested_title": title, "available_titles": windows.prefix(20).map { axString($0, kAXTitleAttribute as CFString) ?? "" }, "total_windows": windows.count])
    }
    if let idx = windowIndex {
        guard idx >= 0 && idx < windows.count else { throw DriverError("WINDOW_NOT_FOUND", "window_index \(idx) out of range (total_windows: \(windows.count))", remediation: "pass a 0-based window_index < \(windows.count) or omit window_index", detail: ["requested_window_index": idx, "total_windows": windows.count]) }
        return (windows[idx], axWindowID(windows[idx]), windows.count)
    }
    for attr in [kAXFocusedWindowAttribute as CFString, kAXMainWindowAttribute as CFString] {
        if let w = asAX(axCopy(appEl, attr).1), axString(w, kAXRoleAttribute as CFString) != "AXScrollArea" { return (w, axWindowID(w), max(1, windows.count)) }
    }
    if let w = windows.first(where: { axString($0, kAXRoleAttribute as CFString) != "AXScrollArea" }) ?? windows.first { return (w, axWindowID(w), windows.count) }
    throw DriverError("WINDOW_NOT_FOUND", "target application has no accessible windows", remediation: "ensure the application has an open (non-minimized) window, or activate/open it first")
}

func focusedWindow(_ appEl: AXUIElement) throws -> AXUIElement {
    let (e1, v1) = axCopy(appEl, kAXFocusedWindowAttribute as CFString)
    if e1 == .success, let w = asAX(v1) { return w }
    let (e2, v2) = axCopy(appEl, kAXWindowsAttribute as CFString)
    if e2 == .success, let w = (v2 as? [AXUIElement])?.first { return w }
    throw axError("get focused window", e1 == .success ? e2 : e1)
}

// MARK: - Window Placement, Menu Click & Window Listing

func setWindowFrame(_ win: AXUIElement, _ rect: CGRect, applyPosition: Bool = true, applySize: Bool = true) throws -> [String: Any] {
    var p = rect.origin, s = rect.size
    guard let pv = AXValueCreate(.cgPoint, &p), let sv = AXValueCreate(.cgSize, &s) else { throw DriverError("AX_VALUE_CREATE_FAILED", "could not create AX geometry values") }
    var ePos: AXError = .success, eSize: AXError = .success, actual: CGRect? = nil, applied = false
    for delay: useconds_t in [0, 15_000, 35_000] {
        if delay > 0 { usleep(delay) }
        if applySize { eSize = axSet(win, kAXSizeAttribute as CFString, sv); if eSize != .success { throw axError("set window size", eSize) } }
        if applyPosition { ePos = axSet(win, kAXPositionAttribute as CFString, pv); if ePos != .success { throw axError("set window position", ePos) } }
        actual = axFrame(win)
        if let a = actual, (!applyPosition || (abs(a.origin.x - rect.origin.x) < 3 && abs(a.origin.y - rect.origin.y) < 3)),
           (!applySize || (abs(a.width - rect.width) < 3 && abs(a.height - rect.height) < 3)) { applied = true; break }
    }
    var info: [String: Any] = ["requested": rectDict(rect), "ax_position_error": Int(ePos.rawValue), "ax_size_error": Int(eSize.rawValue), "applied": applied]
    if let a = actual { info["actual"] = rectDict(a) }
    return info
}

func windowAction(_ action: String, _ args: [String: Any]) throws -> [String: Any] {
    try requireAX("window.action")
    let (app, reqWid) = try resolveApp(args)
    let appEl = axElementApp(app.processIdentifier, timeoutSec: 0.8)
    let win = (reqWid != nil || optInt(args["window_index"]) != nil || strVal(args["window_title"]) != nil)
        ? try resolveWindow(appEl: appEl, windowId: reqWid, windowIndex: optInt(args["window_index"]), windowTitle: strVal(args["window_title"])).window
        : try focusedWindow(appEl)
    let curFrame = axFrame(win), vf = screenGeometry(containing: curFrame.map { CGPoint(x: $0.midX, y: $0.midY) }).visibleAX
    var frame = curFrame ?? CGRect(x: vf.minX, y: vf.minY, width: vf.width / 2, height: vf.height)
    let meta = LiveAppRegistry.shared.meta(for: app)

    switch action {
    case "left-half":   frame = CGRect(x: vf.minX, y: vf.minY, width: vf.width / 2, height: vf.height)
    case "right-half":  frame = CGRect(x: vf.midX, y: vf.minY, width: vf.width / 2, height: vf.height)
    case "top-half":    frame = CGRect(x: vf.minX, y: vf.minY, width: vf.width, height: vf.height / 2)
    case "bottom-half": frame = CGRect(x: vf.minX, y: vf.midY, width: vf.width, height: vf.height / 2)
    case "maximize":    frame = vf
    case "center":
        let w = min(optDouble(args["w"]).map { max(80, CGFloat($0)) } ?? frame.width, vf.width)
        let h = min(optDouble(args["h"]).map { max(60, CGFloat($0)) } ?? frame.height, vf.height)
        frame = CGRect(x: vf.midX - w / 2, y: vf.midY - h / 2, width: w, height: h)
    case "move": frame = CGRect(x: CGFloat(numVal(args["x"])), y: CGFloat(numVal(args["y"])), width: frame.width, height: frame.height)
    case "resize": frame = CGRect(x: frame.origin.x, y: frame.origin.y, width: max(80, CGFloat(numVal(args["w"]))), height: max(60, CGFloat(numVal(args["h"]))))
    case "fullscreen":
        let enabled = boolVal(args["enabled"], default: true)
        var res: [String: Any] = ["action": action, "app": meta.name, "bundle_id": meta.bundleId, "pid": Int(meta.pid)]
        if (axCopy(win, kAXFullScreenAttr).1 as? Bool) == enabled { res["unchanged"] = true; return ["method": "ax.window", "result": res] }
        let err = axSet(win, kAXFullScreenAttr, enabled ? kCFBooleanTrue : kCFBooleanFalse)
        guard err == .success else { throw axError("toggle fullscreen", err) }
        res["enabled"] = enabled; return ["method": "ax.window", "result": res]
    default: throw DriverError("BAD_ACTION", "unknown window action '\(action)'")
    }

    var apply = try setWindowFrame(win, frame, applyPosition: action != "resize", applySize: action != "move")
    invalidateSkyLightTargetCache()
    apply["action"] = action; apply["app"] = meta.name; apply["bundle_id"] = meta.bundleId; apply["path"] = meta.path; apply["pid"] = Int(meta.pid)
    if let wid = axWindowID(win) { apply["window_id"] = wid }
    return ["method": "ax.window", "result": apply]
}

func unwrapMenuContainer(_ children: [AXUIElement]) -> [AXUIElement] {
    guard children.count == 1, axString(children[0], kAXRoleAttribute as CFString) == "AXMenu",
          let inner = axCopy(children[0], kAXChildrenAttribute as CFString).1 as? [AXUIElement] else { return children }
    return inner
}

func menuClick(_ args: [String: Any]) throws -> [String: Any] {
    try requireAX("menu.click")
    let (app, _) = try resolveApp(args)
    guard let path = args["path"] as? [String], !path.isEmpty else { throw DriverError("BAD_ARGS", "menu.click needs a menu path") }
    let (berr, bv) = axCopy(axElementApp(app.processIdentifier, timeoutSec: 0.8), kAXMenuBarAttribute as CFString)
    guard berr == .success, let bar = asAX(bv) else { throw axError("get menu bar", berr) }

    var current = bar, visited: [String] = [], openedStack: [AXUIElement] = [], succeeded = false
    defer { if !succeeded { for o in openedStack.reversed() { _ = AXUIElementPerformAction(o, kAXCancelAction as CFString) } } }

    for (idx, title) in path.enumerated() {
        var children = unwrapMenuContainer((axCopy(current, kAXChildrenAttribute as CFString).1 as? [AXUIElement]) ?? [])
        if children.isEmpty, idx > 0 {
            _ = AXUIElementPerformAction(current, kAXPressAction as CFString); openedStack.append(current); usleep(30_000)
            children = unwrapMenuContainer((axCopy(current, kAXChildrenAttribute as CFString).1 as? [AXUIElement]) ?? [])
        }
        var found: AXUIElement? = nil, available: [String] = []
        for child in children {
            let t = axString(child, kAXTitleAttribute as CFString) ?? axString(child, kAXDescriptionAttribute as CFString) ?? ""
            if !t.isEmpty { available.append(t) }
            if found == nil && t.caseInsensitiveCompare(title) == .orderedSame { found = child }
        }
        guard let match = found else { throw DriverError("MENU_ITEM_NOT_FOUND", "menu item '\(title)' not found (path: \(visited.joined(separator: " > ")))", detail: ["available": Array(available.prefix(30))]) }
        visited.append(title); current = match
        if idx < path.count - 1 && unwrapMenuContainer((axCopy(match, kAXChildrenAttribute as CFString).1 as? [AXUIElement]) ?? []).isEmpty {
            _ = AXUIElementPerformAction(match, kAXPressAction as CFString); openedStack.append(match); usleep(30_000)
        }
    }
    let press = AXUIElementPerformAction(current, kAXPressAction as CFString)
    guard press == .success else { throw axError("press menu item", press) }
    succeeded = true
    let m = LiveAppRegistry.shared.meta(for: app)
    return ["method": "ax.menuPress", "result": ["app": m.name, "bundle_id": m.bundleId, "path": m.path, "pid": Int(m.pid), "menu_path": path]]
}

func listCGWindows(_ args: [String: Any]) -> [String: Any] {
    let wantAppBare = (strVal(args["app"]) ?? strVal(args["name"])).map { $0.hasSuffix(".app") ? String($0.dropLast(4)) : $0 }
    let filterBundle = strVal(args["bundle_id"]), filterPid = optInt(args["pid"]).flatMap(safePid)
    let needsLookup = (wantAppBare != nil || filterBundle != nil)
    var windows: [[String: Any]] = []
    for w in scanCGWindows([.optionOnScreenOnly, .excludeDesktopElements]) where w.layer == 0 {
        if let wantPid = filterPid, w.ownerPid != wantPid { continue }
        if needsLookup {
            if let ra = NSRunningApplication(processIdentifier: w.ownerPid) {
                let m = LiveAppRegistry.shared.meta(for: ra)
                if let wb = filterBundle, m.bundleId.caseInsensitiveCompare(wb) != .orderedSame { continue }
                if let want = wantAppBare {
                    let base = ((m.path as NSString).lastPathComponent as NSString).deletingPathExtension
                    if !(w.ownerName.localizedCaseInsensitiveContains(want) || m.name.localizedCaseInsensitiveContains(want) || base.caseInsensitiveCompare(want) == .orderedSame || m.bundleId.caseInsensitiveCompare(want) == .orderedSame) { continue }
                }
            } else if filterBundle != nil || (wantAppBare != nil && !w.ownerName.localizedCaseInsensitiveContains(wantAppBare!)) { continue }
        }
        var item: [String: Any] = ["app": w.ownerName, "pid": Int(w.ownerPid), "window_id": w.wid]
        if !w.title.isEmpty { item["title"] = w.title }
        if let b = w.rawBounds { item["bounds"] = b }
        windows.append(item)
    }
    return ["method": "coreGraphics.windowList", "result": ["count": windows.count, "windows": windows]]
}

func listAXWindows(_ args: [String: Any], method: String = "ax.windows") throws -> [String: Any] {
    try requireAX(method)
    let (app, _) = try resolveApp(args)
    let (err, wv) = axCopy(axElementApp(app.processIdentifier, timeoutSec: 0.6), kAXWindowsAttribute as CFString)
    guard err == .success, let arr = wv as? [AXUIElement] else { throw DriverError("AX_ERROR", "failed to enumerate AX windows (AXError \(err.rawValue))") }
    let items: [[String: Any]] = arr.enumerated().map { (idx, w) in
        var valuesCF: CFArray?
        let bArr = (AXUIElementCopyMultipleAttributeValues(w, BATCH_WINDOW_ATTRS_CF, [], &valuesCF) == .success ? (valuesCF as? [Any]) : nil) ?? []
        func bStr(_ i: Int) -> String? { i < bArr.count && !isAXErrorSentinel(bArr[i]) ? (bArr[i] as? String) : nil }
        func bBool(_ i: Int) -> Bool? { guard i < bArr.count, !isAXErrorSentinel(bArr[i]) else { return nil }; return (bArr[i] as? Bool) ?? (bArr[i] as? NSNumber)?.boolValue }
        var row: [String: Any] = ["index": idx, "title": bStr(0) ?? "", "role": bStr(1) ?? "AXWindow", "subrole": bStr(2) ?? ""]
        if let wid = axWindowID(w) { row["window_id"] = wid }
        if 4 < bArr.count, !isAXErrorSentinel(bArr[3]), !isAXErrorSentinel(bArr[4]), let p = extractPoint(bArr[3]), let s = extractSize(bArr[4]) { row["frame"] = rectDict(CGRect(origin: p, size: s)) }
        if let m = bBool(5) { row["minimized"] = m }
        if let main = bBool(6) { row["main"] = main }
        return row
    }
    let m = LiveAppRegistry.shared.meta(for: app)
    return ["method": method, "result": ["app": m.name, "bundle_id": m.bundleId, "path": m.path, "pid": Int(m.pid), "count": items.count, "windows": items]]
}
