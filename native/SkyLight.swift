import Foundation
import Darwin
import Cocoa
import ApplicationServices
import CoreGraphics

// MARK: - SkyLight Background Input Bridge (Zero Cursor Hijack, Zero Focus Steal)

final class SkyLightBridge {
    static let shared = SkyLightBridge()

    typealias PostToPidFn = @convention(c) (pid_t, CGEvent) -> Void
    typealias SetAuthMsgFn = @convention(c) (CGEvent, UnsafeMutableRawPointer) -> Void
    typealias SetWindowLocFn = @convention(c) (CGEvent, CGPoint) -> Void
    typealias SetIntFieldFn = @convention(c) (CGEvent, UInt32, Int64) -> Void
    typealias ConnectionIDFn = @convention(c) () -> UInt32
    typealias GetWindowOwnerFn = @convention(c) (UInt32, UInt32, UnsafeMutablePointer<UInt32>) -> Int32
    typealias ConnectionGetPIDFn = @convention(c) (UInt32, UnsafeMutablePointer<pid_t>) -> Int32
    typealias GetConnectionPSNFn = @convention(c) (UInt32, UnsafeMutableRawPointer) -> Int32
    typealias PostEventRecordToFn = @convention(c) (UnsafeRawPointer, UnsafePointer<UInt8>) -> Int32
    typealias GetProcessForPIDFn = @convention(c) (pid_t, UnsafeMutableRawPointer) -> Int32
    typealias FactoryMsgSendFn = @convention(c) (UnsafeMutableRawPointer, Selector, UnsafeMutableRawPointer, Int32, UInt32) -> UnsafeMutableRawPointer?

    let postToPidFn: PostToPidFn?, setAuthMsgFn: SetAuthMsgFn?, setWindowLocFn: SetWindowLocFn?, setIntFieldFn: SetIntFieldFn?
    let connectionIdFn: ConnectionIDFn?, getWindowOwnerFn: GetWindowOwnerFn?, connectionGetPidFn: ConnectionGetPIDFn?
    let getConnectionPSNFn: GetConnectionPSNFn?, postEventRecordToFn: PostEventRecordToFn?, getProcessForPIDFn: GetProcessForPIDFn?
    let factoryMsgSendFn: FactoryMsgSendFn?, authClass: AnyClass?, authSelector: Selector, authSelectorSupported: Bool
    var windowServerConnectionInvalid = false

    private init() {
        _ = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_LAZY | RTLD_GLOBAL)
        let rtld = UnsafeMutableRawPointer(bitPattern: -2)
        func load<T>(_ n: String, _: T.Type) -> T? { dlsym(rtld, n).map { unsafeBitCast($0, to: T.self) } }
        postToPidFn = load("SLEventPostToPid", PostToPidFn.self)
        setAuthMsgFn = load("SLEventSetAuthenticationMessage", SetAuthMsgFn.self)
        setWindowLocFn = load("CGEventSetWindowLocation", SetWindowLocFn.self)
        setIntFieldFn = load("SLEventSetIntegerValueField", SetIntFieldFn.self)
        connectionIdFn = load("CGSMainConnectionID", ConnectionIDFn.self)
        getWindowOwnerFn = load("SLSGetWindowOwner", GetWindowOwnerFn.self)
        connectionGetPidFn = load("SLSConnectionGetPID", ConnectionGetPIDFn.self)
        getConnectionPSNFn = load("SLSGetConnectionPSN", GetConnectionPSNFn.self)
        postEventRecordToFn = load("SLPSPostEventRecordTo", PostEventRecordToFn.self)
        getProcessForPIDFn = load("GetProcessForPID", GetProcessForPIDFn.self)
        factoryMsgSendFn = load("objc_msgSend", FactoryMsgSendFn.self)
        authClass = NSClassFromString("SLSEventAuthenticationMessage")
        authSelector = NSSelectorFromString("messageWithEventRecord:pid:version:")
        authSelectorSupported = authClass != nil && (authClass as AnyObject).responds(to: authSelector)
    }

    var isPostAvailable: Bool { postToPidFn != nil }
    var isAuthAvailable: Bool { setAuthMsgFn != nil && factoryMsgSendFn != nil && authSelectorSupported }
    var isFocusWithoutRaiseAvailable: Bool {
        postEventRecordToFn != nil && ((connectionIdFn != nil && getWindowOwnerFn != nil && getConnectionPSNFn != nil) || getProcessForPIDFn != nil)
    }

    func setIntegerField(_ ev: CGEvent, _ field: UInt32, _ value: Int64) {
        if let fn = setIntFieldFn { fn(ev, field, value) }
        else if let f = CGEventField(rawValue: field) { ev.setIntegerValueField(f, value: value) }
    }

    func setWindowLocation(_ ev: CGEvent, x: Double, y: Double) { setWindowLocFn?(ev, CGPoint(x: x, y: y)) }

    private func extractEventRecord(_ event: CGEvent) -> UnsafeMutableRawPointer? {
        let ptr = Unmanaged.passUnretained(event).toOpaque()
        for off in [24, 32, 16] {
            if let rec = ptr.advanced(by: off).loadUnaligned(as: UnsafeMutableRawPointer?.self) {
                let addr = UInt(bitPattern: rec)
                if addr > 0x10000 && (addr & 0x7) == 0 { return rec }
            }
        }
        return nil
    }

    @discardableResult
    func postToPid(_ pid: pid_t, event: CGEvent, attachAuthMessage: Bool) -> String {
        guard let postFn = postToPidFn else { event.postToPid(pid); return "public_pid" }
        autoreleasepool {
            if attachAuthMessage, authSelectorSupported, let cls = authClass, let factory = factoryMsgSendFn,
               let setAuth = setAuthMsgFn, let rec = extractEventRecord(event),
               let msg = factory(Unmanaged.passUnretained(cls as AnyObject).toOpaque(), authSelector, rec, Int32(pid), 0) {
                setAuth(event, msg)
            }
            postFn(pid, event)
        }
        return "skylight"
    }

    func windowOwnerPid(windowId: Int) -> pid_t? {
        guard let wid32 = safeWindowID32(windowId) else { return nil }
        if let cFn = connectionIdFn, let oFn = getWindowOwnerFn, let pFn = connectionGetPidFn {
            var ownerCid: UInt32 = 0, pid: pid_t = 0
            if oFn(cFn(), wid32, &ownerCid) == 0 && ownerCid != 0 && pFn(ownerCid, &pid) == 0 && pid > 0 { return pid }
        }
        return scanCGWindows([.optionAll]).first(where: { $0.wid == windowId })?.ownerPid
    }

    func getProcessPSN(windowId: Int?, pid: pid_t) -> [UInt8]? {
        var psn = [UInt8](repeating: 0, count: 8)
        if let wid = windowId, let wid32 = safeWindowID32(wid), let cFn = connectionIdFn, let oFn = getWindowOwnerFn, let psnFn = getConnectionPSNFn {
            var ownerCid: UInt32 = 0
            if oFn(cFn(), wid32, &ownerCid) == 0 && ownerCid != 0 && psnFn(ownerCid, &psn) == 0 { return psn }
        }
        return (getProcessForPIDFn?(pid, &psn) == 0) ? psn : nil
    }

    private func noteStatus(_ s: Int32) -> Bool {
        if s == 0 { windowServerConnectionInvalid = false; return true }
        if s == 1002 { windowServerConnectionInvalid = true }
        return false
    }

    private func postRecord(psn: [UInt8], wid32: UInt32, _ fill: (inout [UInt8]) -> Void) -> Bool {
        guard let postRec = postEventRecordToFn else { return false }
        var rec = [UInt8](repeating: 0, count: 0xF8)
        rec[0x04] = 0xF8
        rec[0x3C] = UInt8(wid32 & 0xFF); rec[0x3D] = UInt8((wid32 >> 8) & 0xFF)
        rec[0x3E] = UInt8((wid32 >> 16) & 0xFF); rec[0x3F] = UInt8((wid32 >> 24) & 0xFF)
        fill(&rec)
        return psn.withUnsafeBytes { p in rec.withUnsafeBufferPointer { b in noteStatus(postRec(p.baseAddress!, b.baseAddress!)) } }
    }

    private func postFocus(psn: [UInt8], wid: Int, dir: UInt8) -> Bool {
        safeWindowID32(wid).map { postRecord(psn: psn, wid32: $0) { $0[0x08] = 0x0D; $0[0x8A] = dir } } ?? false
    }

    private func postMakeKey(psn: [UInt8], wid: Int) -> Bool {
        guard let wid32 = safeWindowID32(wid) else { return false }
        return ([0x01, 0x02] as [UInt8]).reduce(true) { ok, k in
            postRecord(psn: psn, wid32: wid32) { r in r[0x08] = k; r[0x3A] = 0x10; for i in 0x20..<0x30 { r[i] = 0xFF } } && ok
        }
    }

    private var lastBgFocusKey: (pid: pid_t, wid: Int, makeKey: Bool, atUs: UInt64)? = nil

    func resetFocusCache() { lastBgFocusKey = nil }

    func isRecentlyFocused(pid: pid_t, windowId: Int, makeKey: Bool, maxAgeUs: UInt64 = 1_200_000) -> Bool {
        guard let last = lastBgFocusKey else { return false }
        return last.pid == pid && last.wid == windowId && (!makeKey || last.makeKey) && (nowMicros() &- last.atUs) < maxAgeUs
    }

    private func pollFocused(pid: pid_t, targetWid: Int, budgetMs: Int) -> Bool {
        let dl = nowMicros() &+ UInt64(max(20, budgetMs)) * 1000
        while true {
            if let now = axFocusedWindowInfo(pid: pid), isWindowFocusedOrSheet(focusedWid: now.wid, focusedRootWid: now.rootWid, targetWid: targetWid) { return true }
            if nowMicros() >= dl { return false }
            usleep(4_000)
        }
    }

    private func checkStrictKey(pid: pid_t, windowId: Int) throws {
        if let now = axFocusedWindowInfo(pid: pid), !isWindowFocusedOrSheet(focusedWid: now.wid, focusedRootWid: now.rootWid, targetWid: windowId) {
            throw DriverError("WINDOW_FOCUS_BLOCKED", "target window \(windowId) could not become key window (sibling window \(now.wid) '\(now.title)' still holds focus), so no keys were sent", remediation: "click inside window \(windowId) first, close/answer window \(now.wid), or pass background=false", detail: ["target_window_id": windowId, "blocking_window_id": now.wid, "blocking_window_title": now.title])
        }
    }

    @discardableResult
    func prepareBackgroundWindow(pid: pid_t, windowId: Int, makeKey: Bool, strictKey: Bool = false, appActive: Bool = false) throws -> Bool {
        guard windowId > 0 else { return false }
        let cur = axFocusedWindowInfo(pid: pid)
        let alreadyFocused = cur != nil && isWindowFocusedOrSheet(focusedWid: cur?.wid, focusedRootWid: cur?.rootWid, targetWid: windowId)

        guard let psn = getProcessPSN(windowId: windowId, pid: pid), postEventRecordToFn != nil else {
            if makeKey && !alreadyFocused { _ = axSetFocusedWindow(pid: pid, windowId: windowId); _ = pollFocused(pid: pid, targetWid: windowId, budgetMs: 140) }
            if makeKey && strictKey { try checkStrictKey(pid: pid, windowId: windowId) }
            return false
        }
        if !makeKey {
            if let c = cur, !alreadyFocused { _ = postFocus(psn: psn, wid: c.wid, dir: 0x02); usleep(10_000) }
            let ok = postFocus(psn: psn, wid: windowId, dir: 0x01)
            if ok { lastBgFocusKey = (pid, windowId, false, nowMicros()) }
            return ok
        }
        if alreadyFocused && axHasFocusedElement(pid: pid) {
            let ok = appActive ? true : postFocus(psn: psn, wid: windowId, dir: 0x01)
            if ok { lastBgFocusKey = (pid, windowId, true, nowMicros()) }
            return ok
        }

        var ok = true
        if let c = cur, !alreadyFocused { ok = postFocus(psn: psn, wid: c.wid, dir: 0x02) && ok; usleep(18_000) }
        ok = postFocus(psn: psn, wid: windowId, dir: 0x01) && ok; usleep(18_000)
        ok = postMakeKey(psn: psn, wid: windowId) && ok

        if AXIsProcessTrusted() {
            var confirmed = pollFocused(pid: pid, targetWid: windowId, budgetMs: 160)
            if !confirmed && axSetFocusedWindow(pid: pid, windowId: windowId) {
                usleep(15_000); _ = postFocus(psn: psn, wid: windowId, dir: 0x01); _ = postMakeKey(psn: psn, wid: windowId)
                confirmed = pollFocused(pid: pid, targetWid: windowId, budgetMs: 140)
            }
            if strictKey && !confirmed { try checkStrictKey(pid: pid, windowId: windowId) }
            if confirmed { lastBgFocusKey = (pid, windowId, true, nowMicros()) }
        } else if ok {
            lastBgFocusKey = (pid, windowId, true, nowMicros())
        }
        return ok
    }
}

// MARK: - Coordinate Stamping & Remote XPC Auto-Routing

func shouldStampWindowLocalForClick(majorVersion: Int = ProcessInfo.processInfo.operatingSystemVersion.majorVersion) -> Bool { majorVersion >= 27 }

func clickStampPoint(screen: CGPoint, windowOrigin: CGPoint?, majorVersion: Int = ProcessInfo.processInfo.operatingSystemVersion.majorVersion) -> (Double, Double) {
    (shouldStampWindowLocalForClick(majorVersion: majorVersion) ? windowOrigin : nil).map { (Double(screen.x - $0.x), Double(screen.y - $0.y)) } ?? (Double(screen.x), Double(screen.y))
}

func scrollStampPoint(screen: CGPoint, windowOrigin: CGPoint?) -> (Double, Double) {
    windowOrigin.map { (Double(screen.x - $0.x), Double(screen.y - $0.y)) } ?? (Double(screen.x), Double(screen.y))
}

func isRemoteXPCService(bundleId: String, processName: String = "") -> Bool {
    let b = bundleId.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    if b.contains(".xpc.") || b.hasSuffix("viewservice") || b.contains("openandsavepanelservice") { return true }
    let n = processName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    return n.contains("open and save panel service") || n.contains("view service")
}

func rectsRoughlyEqual(_ a: CGRect, _ b: CGRect, tol: CGFloat = 8) -> Bool {
    abs(a.origin.x - b.origin.x) <= tol && abs(a.origin.y - b.origin.y) <= tol && abs(a.size.width - b.size.width) <= tol && abs(a.size.height - b.size.height) <= tol
}

struct BackgroundTarget {
    let pid: pid_t, hostPid: pid_t, appName: String, bundleId: String, appPath: String, appActive: Bool
    let windowId: Int?, hostWindowId: Int?, windowBounds: CGRect?, hasExplicitWindowSelector: Bool
    let remoteXpcPid: pid_t?, remoteXpcBundleId: String?

    init(pid: pid_t, hostPid: pid_t? = nil, appName: String, bundleId: String, appPath: String = "", appActive: Bool, windowId: Int?, hostWindowId: Int? = nil, windowBounds: CGRect?, hasExplicitWindowSelector: Bool, remoteXpcPid: pid_t? = nil, remoteXpcBundleId: String? = nil) {
        self.pid = pid; self.hostPid = hostPid ?? pid; self.appName = appName; self.bundleId = bundleId; self.appPath = appPath
        self.appActive = appActive; self.windowId = windowId; self.hostWindowId = hostWindowId ?? windowId; self.windowBounds = windowBounds
        self.hasExplicitWindowSelector = hasExplicitWindowSelector; self.remoteXpcPid = remoteXpcPid; self.remoteXpcBundleId = remoteXpcBundleId
    }
}

func attachTargetMetadata(_ target: BackgroundTarget, into res: inout [String: Any]) {
    if !target.bundleId.isEmpty { res["bundle_id"] = target.bundleId }
    if !target.appPath.isEmpty { res["path"] = target.appPath }
    if let wid = target.windowId { res["window_id"] = wid }
    if let xpcPid = target.remoteXpcPid {
        res["remote_xpc_pid"] = Int(xpcPid); res["host_pid"] = Int(target.hostPid)
        if let bid = target.remoteXpcBundleId, !bid.isEmpty { res["remote_xpc_bundle_id"] = bid }
        if let hwid = target.hostWindowId, hwid != target.windowId { res["host_window_id"] = hwid }
    }
}

struct RemoteXPCWindowEntry { let wid: Int, ownerPid: pid_t, ownerName: String, bundleId: String, bounds: CGRect }

private var cachedXpcWindows: (entries: [RemoteXPCWindowEntry], atUs: UInt64)? = nil

func remoteXPCWindows(excluding hostPid: pid_t) -> [RemoteXPCWindowEntry] {
    let now = nowMicros()
    let entries: [RemoteXPCWindowEntry]
    if let hit = cachedXpcWindows, (now &- hit.atUs) < 350_000 {
        entries = hit.entries
    } else {
        let xpcApps = LiveAppRegistry.shared.liveRemoteXPCPids(excluding: -1)
        if xpcApps.isEmpty {
            entries = []
        } else {
            entries = scanCGWindows([.optionAll, .excludeDesktopElements]).compactMap { w in
                guard w.layer >= 0 && w.layer <= 110, w.alpha > 0.01, let info = xpcApps[w.ownerPid], let r = w.bounds, r.width >= 2 && r.height >= 2 else { return nil }
                return RemoteXPCWindowEntry(wid: w.wid, ownerPid: w.ownerPid, ownerName: info.name.isEmpty ? w.ownerName : info.name, bundleId: info.bundleId, bounds: r)
            }
        }
        cachedXpcWindows = (entries, now)
    }
    if entries.isEmpty { return [] }
    return entries.filter { $0.ownerPid != hostPid }
}

func detectRemoteXPCForElement(_ el: AXUIElement, hostPid: pid_t, hostWid: Int?, xpcWins: [RemoteXPCWindowEntry]) -> (pid: pid_t, wid: Int?)? {
    func isXpc(_ p: pid_t) -> Bool {
        xpcWins.contains(where: { $0.ownerPid == p }) || (NSRunningApplication(processIdentifier: p).map { LiveAppRegistry.shared.meta(for: $0).isRemoteXPC } ?? false)
    }
    if let ep = axElementPid(el), ep != hostPid, isXpc(ep) { return (ep, axWindowIDForElement(el)) }
    if let ew = axWindowIDForElement(el), ew > 0, ew != hostWid, let op = SkyLightBridge.shared.windowOwnerPid(windowId: ew), op != hostPid, isXpc(op) { return (op, ew) }
    return nil
}

func resolveRemoteXPCIfNeeded(_ target: BackgroundTarget, hitTestPoint: CGPoint? = nil) -> BackgroundTarget {
    if target.remoteXpcPid != nil { return target }
    if isRemoteXPCService(bundleId: target.bundleId, processName: target.appName) {
        return BackgroundTarget(pid: target.pid, hostPid: target.hostPid, appName: target.appName, bundleId: target.bundleId, appPath: target.appPath, appActive: target.appActive, windowId: target.windowId, hostWindowId: target.hostWindowId, windowBounds: target.windowBounds, hasExplicitWindowSelector: target.hasExplicitWindowSelector, remoteXpcPid: target.pid, remoteXpcBundleId: target.bundleId)
    }
    let xpcWins = remoteXPCWindows(excluding: target.hostPid)
    guard !xpcWins.isEmpty else { return target }
    if let hb = target.windowBounds, !xpcWins.contains(where: { $0.bounds.intersects(hb) || (!target.appName.isEmpty && $0.ownerName.localizedCaseInsensitiveContains("(\(target.appName))")) }) { return target }

    func upgrade(xpcPid: pid_t, preferredWid: Int?, sheetFrame: CGRect?) -> BackgroundTarget {
        let all = xpcWins.filter { $0.ownerPid == xpcPid }, real = all.filter { $0.bounds.width > 80 && $0.bounds.height > 40 }
        let owned = real.isEmpty ? all : real
        let area: (RemoteXPCWindowEntry) -> CGFloat = { $0.bounds.width * $0.bounds.height }
        var picked: (Int?, CGRect?) = (preferredWid ?? target.windowId, target.windowBounds)
        if let sf = sheetFrame, let sh = owned.first(where: { rectsRoughlyEqual($0.bounds, sf, tol: 12) }), hitTestPoint == nil || sh.bounds.contains(hitTestPoint!) { picked = (sh.wid, sh.bounds) }
        else if let pt = hitTestPoint, let hit = owned.first(where: { $0.bounds.contains(pt) }) { picked = (hit.wid, hit.bounds) }
        else if let pw = preferredWid, let exact = owned.first(where: { $0.wid == pw }) { picked = (exact.wid, exact.bounds) }
        else if let hb = target.windowBounds, let m = owned.first(where: { rectsRoughlyEqual($0.bounds, hb, tol: 12) }) ?? owned.filter({ $0.bounds.intersects(hb) }).max(by: { area($0) < area($1) }) { picked = (m.wid, m.bounds) }
        else if let largest = owned.max(by: { area($0) < area($1) }) { picked = (largest.wid, largest.bounds) }
        let xpcBid = NSRunningApplication(processIdentifier: xpcPid)?.bundleIdentifier ?? all.first?.bundleId ?? ""
        return BackgroundTarget(pid: xpcPid, hostPid: target.hostPid, appName: target.appName, bundleId: target.bundleId, appPath: target.appPath, appActive: target.appActive, windowId: picked.0, hostWindowId: target.hostWindowId ?? target.windowId, windowBounds: picked.1 ?? target.windowBounds, hasExplicitWindowSelector: target.hasExplicitWindowSelector, remoteXpcPid: xpcPid, remoteXpcBundleId: xpcBid)
    }

    let hostWid = target.hostWindowId ?? target.windowId
    var detectedSheetFrame: CGRect? = nil
    if AXIsProcessTrusted() {
        let appEl = axElementApp(target.hostPid, timeoutSec: 0.35)
        func inspectSheet(_ el: AXUIElement, depth: Int) -> (pid: pid_t, wid: Int?)? {
            if let sf = axFrame(el), sf.width > 0 && sf.height > 0 { detectedSheetFrame = sf }
            var hit = detectRemoteXPCForElement(el, hostPid: target.hostPid, hostWid: hostWid, xpcWins: xpcWins)
            guard depth < 3, let kids = axCopy(el, kAXChildrenAttribute as CFString).1 as? [AXUIElement] else { return hit }
            for sc in kids.reversed().prefix(16) where axString(sc, kAXRoleAttribute as CFString) == "AXSheet" {
                if let n = inspectSheet(sc, depth: depth + 1) { return n }
            }
            if hit == nil { for sc in kids.prefix(8) { if let h = detectRemoteXPCForElement(sc, hostPid: target.hostPid, hostWid: hostWid, xpcWins: xpcWins) { hit = h; break } } }
            return hit
        }

        var foundXpc: (pid: pid_t, wid: Int?)? = nil
        let focusedWin = asAX(axCopy(appEl, kAXFocusedWindowAttribute as CFString).1)
        if let fw = focusedWin, hostWid == nil || axElementBelongsToWindowOrSheet(fw, targetWid: hostWid!) {
            foundXpc = axString(fw, kAXRoleAttribute as CFString) == "AXSheet" ? inspectSheet(fw, depth: 0) : detectRemoteXPCForElement(fw, hostPid: target.hostPid, hostWid: hostWid, xpcWins: xpcWins)
        }
        if foundXpc == nil {
            let hostWin: AXUIElement? = hostWid.flatMap { hw in (axCopy(appEl, kAXWindowsAttribute as CFString).1 as? [AXUIElement])?.first(where: { axWindowID($0) == hw }) } ?? focusedWin.flatMap { (hostWid == nil || axWindowID($0) == hostWid) ? $0 : nil }
            if let hw = hostWin {
                for sh in ((axCopy(hw, "AXSheets" as CFString).1 as? [AXUIElement]) ?? []).reversed().prefix(4) { if let h = inspectSheet(sh, depth: 0) { foundXpc = h; break } }
                if foundXpc == nil, let kids = axCopy(hw, kAXChildrenAttribute as CFString).1 as? [AXUIElement] {
                    for c in kids.reversed().prefix(64) {
                        if let h = (axString(c, kAXRoleAttribute as CFString) == "AXSheet") ? inspectSheet(c, depth: 0) : detectRemoteXPCForElement(c, hostPid: target.hostPid, hostWid: hostWid, xpcWins: xpcWins) { foundXpc = h; break }
                    }
                }
            }
        }
        if foundXpc == nil, let fel = asAX(axCopy(appEl, kAXFocusedUIElementAttribute as CFString).1) {
            let cfw = hostWid != nil ? axFocusedWindowInfo(pid: target.hostPid) : nil
            if hostWid == nil || (cfw != nil && isWindowFocusedOrSheet(focusedWid: cfw?.wid, focusedRootWid: cfw?.rootWid, targetWid: hostWid!)) || axElementBelongsToWindowOrSheet(fel, targetWid: hostWid!) {
                foundXpc = detectRemoteXPCForElement(fel, hostPid: target.hostPid, hostWid: hostWid, xpcWins: xpcWins)
            }
        }
        if let hit = foundXpc { return upgrade(xpcPid: hit.pid, preferredWid: hit.wid, sheetFrame: detectedSheetFrame) }
    }
    if let hb = target.windowBounds, let m = xpcWins.first(where: { rectsRoughlyEqual($0.bounds, hb, tol: 6) && ((!target.appName.isEmpty && $0.ownerName.localizedCaseInsensitiveContains(target.appName)) || rectsRoughlyEqual($0.bounds, hb, tol: 2)) }) {
        return upgrade(xpcPid: m.ownerPid, preferredWid: m.wid, sheetFrame: detectedSheetFrame)
    }
    return target
}

func appMatchesRequested(_ app: NSRunningApplication, args: [String: Any]) -> Bool {
    if let reqPid = optInt(args["pid"]) { guard safePid(reqPid) == app.processIdentifier else { return false } }
    let m = LiveAppRegistry.shared.meta(for: app)
    if let reqBid = strVal(args["bundle_id"]), m.bundleId.caseInsensitiveCompare(reqBid) != .orderedSame {
        guard let url = findAppURL(reqBid), let r = Bundle(url: url)?.bundleIdentifier, m.bundleId.caseInsensitiveCompare(r) == .orderedSame else { return false }
    }
    if let rawName = strVal(args["app"]) ?? strVal(args["name"]) {
        let want = rawName.hasSuffix(".app") ? String(rawName.dropLast(4)) : rawName
        let base = ((m.path as NSString).lastPathComponent as NSString).deletingPathExtension
        var ok = m.bundleId.caseInsensitiveCompare(want) == .orderedSame || m.name.caseInsensitiveCompare(want) == .orderedSame || base.caseInsensitiveCompare(want) == .orderedSame || m.name.localizedCaseInsensitiveContains(want)
        if !ok, let url = findAppURL(want), let r = Bundle(url: url)?.bundleIdentifier { ok = m.bundleId.caseInsensitiveCompare(r) == .orderedSame }
        if !ok { return false }
    }
    return true
}

func cgWindowForPid(_ pid: pid_t, containing pt: CGPoint) -> (wid: Int, bounds: CGRect)? {
    let list = scanCGWindows([.optionOnScreenOnly, .excludeDesktopElements])
    func pick(_ l0: Bool) -> (Int, CGRect)? {
        for w in list where (l0 ? w.layer == 0 : w.layer != 0) && w.ownerPid == pid && w.alpha > 0.01 {
            if let r = w.bounds, r.width >= 2 && r.height >= 2 && r.contains(pt) { return (w.wid, r) }
        }
        return nil
    }
    return pick(true) ?? pick(false)
}

func windowAtScreenPoint(_ pt: CGPoint) -> BackgroundTarget? {
    let myPid = getpid()
    for w in scanCGWindows([.optionOnScreenOnly, .excludeDesktopElements]) where w.layer == 0 && w.alpha > 0.01 && w.ownerPid != myPid {
        guard let rect = w.bounds, rect.width >= 2 && rect.height >= 2 && rect.contains(pt) else { continue }
        let app = NSRunningApplication(processIdentifier: w.ownerPid)
        let m = app.map { LiveAppRegistry.shared.meta(for: $0) }
        return BackgroundTarget(pid: w.ownerPid, appName: m?.name ?? w.ownerName, bundleId: m?.bundleId ?? "", appPath: m?.path ?? "", appActive: app?.isActive ?? false, windowId: w.wid, windowBounds: rect, hasExplicitWindowSelector: false)
    }
    return nil
}

func firstCGWindowForPid(_ pid: pid_t) -> (wid: Int, bounds: CGRect)? {
    for opts: CGWindowListOption in [[.optionOnScreenOnly, .excludeDesktopElements], [.optionAll, .excludeDesktopElements]] {
        for w in scanCGWindows(opts) where w.layer == 0 && w.ownerPid == pid {
            if let r = w.bounds, r.width >= 2 && r.height >= 2 { return (w.wid, r) }
        }
    }
    return nil
}

// MARK: - Short-TTL Background Target Cache

private var cachedBgTarget: (key: String, target: BackgroundTarget, atUs: UInt64)? = nil

func invalidateSkyLightTargetCache() {
    cachedBgTarget = nil
    cachedXpcWindows = nil
    SkyLightBridge.shared.resetFocusCache()
}

func resolveBackgroundTarget(_ args: [String: Any], hitTestPoint: CGPoint? = nil, requireWindow: Bool = false) throws -> BackgroundTarget {
    let reqWidArg = optInt(args["window_id"]), hasExplicitWindowId = (reqWidArg ?? 0) > 0
    let hasExplicitTitleOrIndex = strVal(args["window_title"]) != nil || optInt(args["window_index"]) != nil
    let hasExplicitWinSel = hasExplicitWindowId || hasExplicitTitleOrIndex
    let hasExplicitApp = optInt(args["pid"]) != nil || strVal(args["bundle_id"]) != nil || strVal(args["app"]) != nil || strVal(args["name"]) != nil || hasExplicitTitleOrIndex

    // Fast path: reuse resolved target metadata briefly during rapid bursts of pointer/scroll/key events
    // (only when no remote XPC panel exists, no title/index selector, and hitTestPoint is inside cached bounds).
    if hasExplicitApp && !hasExplicitTitleOrIndex {
        let key = "\(optInt(args["pid"]) ?? 0)|\(strVal(args["bundle_id"]) ?? "")|\(strVal(args["app"]) ?? strVal(args["name"]) ?? "")|\(reqWidArg ?? 0)"
        if let hit = cachedBgTarget, hit.key == key, (nowMicros() &- hit.atUs) < 350_000,
           (hitTestPoint == nil || (hit.target.windowBounds?.contains(hitTestPoint!) ?? false)),
           remoteXPCWindows(excluding: hit.target.hostPid).isEmpty {
            return hit.target
        }
    }

    if !hasExplicitWindowId && !hasExplicitApp, let pt = hitTestPoint {
        guard let hit = windowAtScreenPoint(pt) else {
            throw DriverError("WINDOW_NOT_FOUND", "no layer-0 application window found at (\(pt.x), \(pt.y)) for background delivery", remediation: "pass app/bundle_id/pid/window_id explicitly, or set background=false to interact with Desktop/MenuBar/Dock via global HID")
        }
        return resolveRemoteXPCIfNeeded(hit, hitTestPoint: pt)
    }
    if let wid = reqWidArg, wid > 0, let owner = windowOwnerApp(windowId: wid) {
        let m = LiveAppRegistry.shared.meta(for: owner.app)
        guard appMatchesRequested(owner.app, args: args) else {
            throw DriverError("WINDOW_NOT_FOUND", "window_id \(wid) belongs to '\(m.name)' (pid \(m.pid), bundle_id '\(m.bundleId)'), which does not match the requested target", detail: ["window_id": wid, "owner_pid": Int(m.pid), "owner_app": m.name, "owner_bundle_id": m.bundleId])
        }
        let resolved = resolveRemoteXPCIfNeeded(BackgroundTarget(pid: m.pid, appName: m.name, bundleId: m.bundleId, appPath: m.path, appActive: owner.app.isActive, windowId: wid, windowBounds: owner.bounds, hasExplicitWindowSelector: true), hitTestPoint: hitTestPoint)
        if !hasExplicitTitleOrIndex && resolved.remoteXpcPid == nil {
            let key = "\(optInt(args["pid"]) ?? 0)|\(strVal(args["bundle_id"]) ?? "")|\(strVal(args["app"]) ?? strVal(args["name"]) ?? "")|\(wid)"
            cachedBgTarget = (key, resolved, nowMicros())
        }
        return resolved
    }

    let (app, reqWid) = try resolveApp(args)
    let m = LiveAppRegistry.shared.meta(for: app)
    var resolvedWid = reqWid, resolvedBounds = reqWid.flatMap { windowOwnerApp(windowId: $0)?.bounds }
    if !hasExplicitWinSel, let pt = hitTestPoint, let hit = cgWindowForPid(m.pid, containing: pt) { resolvedWid = hit.wid; resolvedBounds = hit.bounds }
    if (resolvedWid == nil || resolvedBounds == nil || hasExplicitTitleOrIndex) && AXIsProcessTrusted() {
        let appEl = axElementApp(m.pid, timeoutSec: 0.45)
        if hasExplicitTitleOrIndex {
            let (win, wid, _) = try resolveWindow(appEl: appEl, windowId: resolvedWid, windowIndex: optInt(args["window_index"]), windowTitle: strVal(args["window_title"]))
            resolvedWid = wid ?? resolvedWid; resolvedBounds = axFrame(win) ?? resolvedBounds
        } else if let (win, wid, _) = try? resolveWindow(appEl: appEl, windowId: resolvedWid, windowIndex: nil, windowTitle: nil) {
            resolvedWid = wid ?? resolvedWid; resolvedBounds = axFrame(win) ?? resolvedBounds
        }
    }
    if (resolvedWid == nil || resolvedBounds == nil), let cg = firstCGWindowForPid(m.pid) {
        resolvedWid = resolvedWid ?? cg.wid; resolvedBounds = resolvedBounds ?? cg.bounds
    }
    if requireWindow && (resolvedWid ?? 0) == 0 {
        throw DriverError("WINDOW_NOT_FOUND", "target application '\(m.name)' has no addressable window_id for background pointer delivery", remediation: "open a window in the target app or pass background=false for global HID input")
    }
    let resolved = resolveRemoteXPCIfNeeded(BackgroundTarget(pid: m.pid, appName: m.name, bundleId: m.bundleId, appPath: m.path, appActive: app.isActive, windowId: resolvedWid, windowBounds: resolvedBounds, hasExplicitWindowSelector: hasExplicitWinSel), hitTestPoint: hitTestPoint)
    if !hasExplicitTitleOrIndex && resolved.remoteXpcPid == nil {
        let key = "\(optInt(args["pid"]) ?? 0)|\(strVal(args["bundle_id"]) ?? "")|\(strVal(args["app"]) ?? strVal(args["name"]) ?? "")|\(reqWidArg ?? 0)"
        cachedBgTarget = (key, resolved, nowMicros())
    }
    return resolved
}
