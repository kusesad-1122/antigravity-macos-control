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
    typealias GetFrontProcessFn = @convention(c) (UnsafeMutableRawPointer) -> Int32
    typealias GetProcessForPIDFn = @convention(c) (pid_t, UnsafeMutableRawPointer) -> Int32
    typealias FactoryMsgSendFn = @convention(c) (UnsafeMutableRawPointer, Selector, UnsafeMutableRawPointer, Int32, UInt32) -> UnsafeMutableRawPointer?

    let postToPidFn: PostToPidFn?
    let setAuthMsgFn: SetAuthMsgFn?
    let setWindowLocFn: SetWindowLocFn?
    let setIntFieldFn: SetIntFieldFn?
    let connectionIdFn: ConnectionIDFn?
    let getWindowOwnerFn: GetWindowOwnerFn?
    let connectionGetPidFn: ConnectionGetPIDFn?
    let getConnectionPSNFn: GetConnectionPSNFn?
    let postEventRecordToFn: PostEventRecordToFn?
    let getFrontProcessFn: GetFrontProcessFn?
    let getProcessForPIDFn: GetProcessForPIDFn?
    let factoryMsgSendFn: FactoryMsgSendFn?
    let authClass: AnyClass?
    let authSelector: Selector
    let authSelectorSupported: Bool

    /// Tracks WindowServer invalid-connection status (1002) if SLPSPostEventRecordTo ever fails with it.
    var windowServerConnectionInvalid: Bool = false

    private init() {
        _ = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_LAZY | RTLD_GLOBAL)
        let rtldDefault = UnsafeMutableRawPointer(bitPattern: -2)

        func load<T>(_ name: String, as type: T.Type) -> T? {
            guard let sym = dlsym(rtldDefault, name) else { return nil }
            return unsafeBitCast(sym, to: type)
        }

        self.postToPidFn = load("SLEventPostToPid", as: PostToPidFn.self)
        self.setAuthMsgFn = load("SLEventSetAuthenticationMessage", as: SetAuthMsgFn.self)
        self.setWindowLocFn = load("CGEventSetWindowLocation", as: SetWindowLocFn.self)
        self.setIntFieldFn = load("SLEventSetIntegerValueField", as: SetIntFieldFn.self)
        self.connectionIdFn = load("CGSMainConnectionID", as: ConnectionIDFn.self)
        self.getWindowOwnerFn = load("SLSGetWindowOwner", as: GetWindowOwnerFn.self)
        self.connectionGetPidFn = load("SLSConnectionGetPID", as: ConnectionGetPIDFn.self)
        self.getConnectionPSNFn = load("SLSGetConnectionPSN", as: GetConnectionPSNFn.self)
        self.postEventRecordToFn = load("SLPSPostEventRecordTo", as: PostEventRecordToFn.self)
        self.getFrontProcessFn = load("_SLPSGetFrontProcess", as: GetFrontProcessFn.self)
        self.getProcessForPIDFn = load("GetProcessForPID", as: GetProcessForPIDFn.self)
        self.factoryMsgSendFn = load("objc_msgSend", as: FactoryMsgSendFn.self)
        let cls: AnyClass? = NSClassFromString("SLSEventAuthenticationMessage")
        let sel = NSSelectorFromString("messageWithEventRecord:pid:version:")
        self.authClass = cls
        self.authSelector = sel
        self.authSelectorSupported = (cls != nil) && (cls as AnyObject).responds(to: sel)
    }

    var isPostAvailable: Bool { postToPidFn != nil }
    var isAuthAvailable: Bool { setAuthMsgFn != nil && factoryMsgSendFn != nil && authSelectorSupported }
    var isFocusWithoutRaiseAvailable: Bool {
        let hasPsn = (connectionIdFn != nil && getWindowOwnerFn != nil && getConnectionPSNFn != nil)
            || getProcessForPIDFn != nil
        return postEventRecordToFn != nil && hasPsn
    }

    func setIntegerField(_ event: CGEvent, _ field: UInt32, _ value: Int64) {
        if let fn = setIntFieldFn {
            fn(event, field, value)
        } else if let cgField = CGEventField(rawValue: field) {
            event.setIntegerValueField(cgField, value: value)
        }
    }

    func setWindowLocation(_ event: CGEvent, x: Double, y: Double) {
        setWindowLocFn?(event, CGPoint(x: x, y: y))
    }

    /// Extract embedded SLSEventRecord* from CGEventRef (probing offsets 24, 32, 16).
    private func extractEventRecord(_ event: CGEvent) -> UnsafeMutableRawPointer? {
        let ptr = Unmanaged.passUnretained(event).toOpaque()
        for off in [24, 32, 16] {
            if let rec = ptr.advanced(by: off).loadUnaligned(as: UnsafeMutableRawPointer?.self) {
                return rec
            }
        }
        return nil
    }

    /// Post a CGEvent directly to `pid` ONCE via SkyLight `SLEventPostToPid`, falling back to
    /// public `CGEvent.postToPid` ONLY when the SkyLight symbol is absent (never dual-posting).
    @discardableResult
    func postToPid(_ pid: pid_t, event: CGEvent, attachAuthMessage: Bool) -> String {
        guard let postFn = postToPidFn else {
            event.postToPid(pid)
            return "public_pid"
        }
        autoreleasepool {
            if attachAuthMessage,
               authSelectorSupported,
               let cls = authClass,
               let factory = factoryMsgSendFn,
               let setAuth = setAuthMsgFn,
               let record = extractEventRecord(event) {
                let clsPtr = Unmanaged.passUnretained(cls as AnyObject).toOpaque()
                if let msg = factory(clsPtr, authSelector, record, Int32(pid), 0) {
                    setAuth(event, msg)
                }
            }
            postFn(pid, event)
        }
        return "skylight"
    }

    func windowOwnerPid(windowId: Int) -> pid_t? {
        guard let wid32 = safeWindowID32(windowId) else { return nil }
        if let connFn = connectionIdFn,
           let ownerFn = getWindowOwnerFn,
           let pidFn = connectionGetPidFn {
            let mainCid = connFn()
            var ownerCid: UInt32 = 0
            if ownerFn(mainCid, wid32, &ownerCid) == 0 && ownerCid != 0 {
                var pid: pid_t = 0
                if pidFn(ownerCid, &pid) == 0 && pid > 0 {
                    return pid
                }
            }
        }
        let raw = (CGWindowListCopyWindowInfo([.optionAll], kCGNullWindowID) as? [[String: Any]]) ?? []
        for w in raw {
            if (w[kCGWindowNumber as String] as? Int) == windowId,
               let pidInt = w[kCGWindowOwnerPID as String] as? Int, let pid = safePid(pidInt) {
                return pid
            }
        }
        return nil
    }

    func getProcessPSN(windowId: Int?, pid: pid_t) -> [UInt8]? {
        var psn = [UInt8](repeating: 0, count: 8)
        if let wid = windowId, let wid32 = safeWindowID32(wid),
           let connFn = connectionIdFn,
           let ownerFn = getWindowOwnerFn,
           let psnFn = getConnectionPSNFn {
            let mainCid = connFn()
            var ownerCid: UInt32 = 0
            if ownerFn(mainCid, wid32, &ownerCid) == 0 && ownerCid != 0 {
                if psnFn(ownerCid, &psn) == 0 {
                    return psn
                }
            }
        }
        if let pidFn = getProcessForPIDFn {
            if pidFn(pid, &psn) == 0 {
                return psn
            }
        }
        return nil
    }

    private func notePostStatus(_ status: Int32) -> Bool {
        if status == 1002 {
            windowServerConnectionInvalid = true
        }
        return status == 0
    }

    private func postFocusRecord(psn: [UInt8], windowId: Int, direction: UInt8) -> Bool {
        guard let wid32 = safeWindowID32(windowId), let postRec = postEventRecordToFn else { return false }
        var rec = [UInt8](repeating: 0, count: 0xF8)
        rec[0x04] = 0xF8
        rec[0x08] = 0x0D
        rec[0x3C] = UInt8(wid32 & 0xFF)
        rec[0x3D] = UInt8((wid32 >> 8) & 0xFF)
        rec[0x3E] = UInt8((wid32 >> 16) & 0xFF)
        rec[0x3F] = UInt8((wid32 >> 24) & 0xFF)
        rec[0x8A] = direction // 0x01 = focus target, 0x02 = defocus sibling within target pid ONLY
        return psn.withUnsafeBytes { psnPtr in
            rec.withUnsafeBufferPointer { bufPtr in
                notePostStatus(postRec(psnPtr.baseAddress!, bufPtr.baseAddress!))
            }
        }
    }

    private func postMakeKeyRecords(psn: [UInt8], windowId: Int) -> Bool {
        guard let wid32 = safeWindowID32(windowId), let postRec = postEventRecordToFn else { return false }
        var ok = true
        for kind: UInt8 in [0x01, 0x02] {
            var keyRec = [UInt8](repeating: 0, count: 0xF8)
            keyRec[0x04] = 0xF8
            keyRec[0x08] = kind
            keyRec[0x3A] = 0x10
            keyRec[0x3C] = UInt8(wid32 & 0xFF)
            keyRec[0x3D] = UInt8((wid32 >> 8) & 0xFF)
            keyRec[0x3E] = UInt8((wid32 >> 16) & 0xFF)
            keyRec[0x3F] = UInt8((wid32 >> 24) & 0xFF)
            for i in 0x20..<0x30 { keyRec[i] = 0xFF }
            ok = psn.withUnsafeBytes { psnPtr in
                keyRec.withUnsafeBufferPointer { bufPtr in
                    notePostStatus(postRec(psnPtr.baseAddress!, bufPtr.baseAddress!))
                }
            } && ok
        }
        return ok
    }

    private func pollWindowFocused(pid: pid_t, targetWid: Int, budgetMs: Int) -> Bool {
        let deadline = nowMicros() &+ UInt64(max(20, budgetMs)) * 1000
        while true {
            if let now = axFocusedWindowInfo(pid: pid),
               isWindowFocusedOrSheet(focusedWid: now.wid, focusedRootWid: now.rootWid, targetWid: targetWid) {
                return true
            }
            if nowMicros() >= deadline { return false }
            usleep(25_000)
        }
    }

    /// Make `targetWid` of `pid` AppKit-active (and optionally in-app key) for background event
    /// routing WITHOUT raising the window, WITHOUT switching Spaces, and WITHOUT defocusing the
    /// user's frontmost window.
    @discardableResult
    func prepareBackgroundWindow(
        pid: pid_t,
        windowId: Int,
        makeKey: Bool,
        strictKey: Bool = false,
        appActive: Bool = false
    ) throws -> Bool {
        guard windowId > 0 else { return false }
        let cur = axFocusedWindowInfo(pid: pid)
        let alreadyFocused = cur != nil
            && isWindowFocusedOrSheet(focusedWid: cur?.wid, focusedRootWid: cur?.rootWid, targetWid: windowId)

        guard let psn = getProcessPSN(windowId: windowId, pid: pid), postEventRecordToFn != nil else {
            if makeKey && !alreadyFocused {
                _ = axSetFocusedWindow(pid: pid, windowId: windowId)
                _ = pollWindowFocused(pid: pid, targetWid: windowId, budgetMs: 160)
            }
            if makeKey && strictKey, let now = axFocusedWindowInfo(pid: pid),
               !isWindowFocusedOrSheet(focusedWid: now.wid, focusedRootWid: now.rootWid, targetWid: windowId) {
                throw DriverError(
                    "WINDOW_FOCUS_BLOCKED",
                    "target window \(windowId) could not become key window (sibling window \(now.wid) '\(now.title)' still holds focus), so no keys were sent",
                    remediation: "click inside window \(windowId) first, close/answer window \(now.wid), or pass background=false",
                    detail: ["target_window_id": windowId, "blocking_window_id": now.wid, "blocking_window_title": now.title]
                )
            }
            return false
        }

        if !makeKey {
            if let curInfo = cur, !alreadyFocused {
                _ = postFocusRecord(psn: psn, windowId: curInfo.wid, direction: 0x02)
                usleep(30_000)
            }
            return postFocusRecord(psn: psn, windowId: windowId, direction: 0x01)
        }

        if alreadyFocused && axHasFocusedElement(pid: pid) {
            if !appActive {
                return postFocusRecord(psn: psn, windowId: windowId, direction: 0x01)
            }
            return true
        }

        // Step 1: In-app key switch via SkyLight records (defocus sibling of SAME pid only -> focus -> make-key).
        var ok = true
        if let curInfo = cur, !alreadyFocused {
            ok = postFocusRecord(psn: psn, windowId: curInfo.wid, direction: 0x02) && ok
            usleep(60_000)
        }
        ok = postFocusRecord(psn: psn, windowId: windowId, direction: 0x01) && ok
        usleep(60_000)
        ok = postMakeKeyRecords(psn: psn, windowId: windowId) && ok

        if AXIsProcessTrusted() {
            var confirmed = pollWindowFocused(pid: pid, targetWid: windowId, budgetMs: 220)
            if !confirmed {
                // Step 2: AXFocusedWindow + AXMain fallback + re-post focus/make-key records (never raises/steals foreground).
                if axSetFocusedWindow(pid: pid, windowId: windowId) {
                    usleep(40_000)
                    _ = postFocusRecord(psn: psn, windowId: windowId, direction: 0x01)
                    _ = postMakeKeyRecords(psn: psn, windowId: windowId)
                    confirmed = pollWindowFocused(pid: pid, targetWid: windowId, budgetMs: 180)
                }
            }
            if strictKey && !confirmed, let now = axFocusedWindowInfo(pid: pid),
               !isWindowFocusedOrSheet(focusedWid: now.wid, focusedRootWid: now.rootWid, targetWid: windowId) {
                throw DriverError(
                    "WINDOW_FOCUS_BLOCKED",
                    "target window \(windowId) could not become key window (sibling window \(now.wid) '\(now.title)' still holds focus), so no keys were sent",
                    remediation: "click inside window \(windowId) first, close/answer window \(now.wid), or pass background=false",
                    detail: ["target_window_id": windowId, "blocking_window_id": now.wid, "blocking_window_title": now.title]
                )
            }
        }
        return ok
    }
}

// MARK: - Window Coordinate Stamping & Remote XPC Auto-Routing

/// On macOS 27+, WindowServer treats `CGEventSetWindowLocation` on pid-routed clicks/drags as
/// window-local; on macOS <= 26, it treats it as screen coordinates (while scrollWheel always
/// expects window-local coordinates).
func shouldStampWindowLocalForClick(majorVersion: Int = ProcessInfo.processInfo.operatingSystemVersion.majorVersion) -> Bool {
    return majorVersion >= 27
}

func clickStampPoint(screen: CGPoint, windowOrigin: CGPoint?, majorVersion: Int = ProcessInfo.processInfo.operatingSystemVersion.majorVersion) -> (Double, Double) {
    if shouldStampWindowLocalForClick(majorVersion: majorVersion), let orig = windowOrigin {
        return (Double(screen.x - orig.x), Double(screen.y - orig.y))
    }
    return (Double(screen.x), Double(screen.y))
}

func scrollStampPoint(screen: CGPoint, windowOrigin: CGPoint?) -> (Double, Double) {
    if let orig = windowOrigin {
        return (Double(screen.x - orig.x), Double(screen.y - orig.y))
    }
    return (Double(screen.x), Double(screen.y))
}

func isRemoteXPCService(bundleId: String, processName: String = "") -> Bool {
    let b = bundleId.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    if b.contains(".xpc.") || b.hasSuffix("viewservice") || b.contains("openandsavepanelservice") {
        return true
    }
    let n = processName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    if n.contains("open and save panel service") || n.contains("view service") {
        return true
    }
    return false
}

func rectsRoughlyEqual(_ a: CGRect, _ b: CGRect, tol: CGFloat = 8) -> Bool {
    abs(a.origin.x - b.origin.x) <= tol
        && abs(a.origin.y - b.origin.y) <= tol
        && abs(a.size.width - b.size.width) <= tol
        && abs(a.size.height - b.size.height) <= tol
}

struct BackgroundTarget {
    let pid: pid_t
    let hostPid: pid_t
    let appName: String
    let bundleId: String
    let appPath: String
    let appActive: Bool
    let windowId: Int?
    let hostWindowId: Int?
    let windowBounds: CGRect?
    let hasExplicitWindowSelector: Bool
    let remoteXpcPid: pid_t?
    let remoteXpcBundleId: String?

    init(
        pid: pid_t,
        hostPid: pid_t? = nil,
        appName: String,
        bundleId: String,
        appPath: String = "",
        appActive: Bool,
        windowId: Int?,
        hostWindowId: Int? = nil,
        windowBounds: CGRect?,
        hasExplicitWindowSelector: Bool,
        remoteXpcPid: pid_t? = nil,
        remoteXpcBundleId: String? = nil
    ) {
        self.pid = pid
        self.hostPid = hostPid ?? pid
        self.appName = appName
        self.bundleId = bundleId
        self.appPath = appPath
        self.appActive = appActive
        self.windowId = windowId
        self.hostWindowId = hostWindowId ?? windowId
        self.windowBounds = windowBounds
        self.hasExplicitWindowSelector = hasExplicitWindowSelector
        self.remoteXpcPid = remoteXpcPid
        self.remoteXpcBundleId = remoteXpcBundleId
    }
}

func attachTargetMetadata(_ target: BackgroundTarget, into res: inout [String: Any]) {
    if !target.bundleId.isEmpty { res["bundle_id"] = target.bundleId }
    if !target.appPath.isEmpty { res["path"] = target.appPath }
    if let wid = target.windowId { res["window_id"] = wid }
    if let xpcPid = target.remoteXpcPid {
        res["remote_xpc_pid"] = Int(xpcPid)
        res["host_pid"] = Int(target.hostPid)
        if let xpcBid = target.remoteXpcBundleId, !xpcBid.isEmpty {
            res["remote_xpc_bundle_id"] = xpcBid
        }
        if let hwid = target.hostWindowId, hwid != target.windowId {
            res["host_window_id"] = hwid
        }
    }
}

struct RemoteXPCWindowEntry {
    let wid: Int
    let ownerPid: pid_t
    let ownerName: String
    let bundleId: String
    let bounds: CGRect
}

func remoteXPCWindows(excluding hostPid: pid_t) -> [RemoteXPCWindowEntry] {
    let raw = (CGWindowListCopyWindowInfo([.optionAll, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]]) ?? []
    var out: [RemoteXPCWindowEntry] = []
    for w in raw {
        let layer = (w[kCGWindowLayer as String] as? Int) ?? 0
        if layer < 0 || layer > 110 { continue }
        guard let wid = w[kCGWindowNumber as String] as? Int, wid > 0 else { continue }
        if let alpha = w[kCGWindowAlpha as String] as? Double, alpha <= 0.01 { continue }
        guard let ownerPidInt = w[kCGWindowOwnerPID as String] as? Int, pid_t(ownerPidInt) != hostPid else { continue }
        let ownerPid = pid_t(ownerPidInt)
        let ownerName = (w[kCGWindowOwnerName as String] as? String) ?? ""
        let ra = NSRunningApplication(processIdentifier: ownerPid)
        let bid = ra?.bundleIdentifier ?? ""
        let locName = ra?.localizedName ?? ownerName
        guard isRemoteXPCService(bundleId: bid, processName: locName) else { continue }
        guard let b = w[kCGWindowBounds as String] as? [String: Any] else { continue }
        let rect = CGRect(
            x: numVal(b["X"]),
            y: numVal(b["Y"]),
            width: numVal(b["Width"]),
            height: numVal(b["Height"])
        )
        if rect.width >= 2 && rect.height >= 2 {
            out.append(RemoteXPCWindowEntry(wid: wid, ownerPid: ownerPid, ownerName: locName, bundleId: bid, bounds: rect))
        }
    }
    return out
}

func resolveRemoteXPCIfNeeded(_ target: BackgroundTarget, hitTestPoint: CGPoint? = nil) -> BackgroundTarget {
    if target.remoteXpcPid != nil {
        return target
    }
    if isRemoteXPCService(bundleId: target.bundleId, processName: target.appName) {
        return BackgroundTarget(
            pid: target.pid,
            hostPid: target.hostPid,
            appName: target.appName,
            bundleId: target.bundleId,
            appPath: target.appPath,
            appActive: target.appActive,
            windowId: target.windowId,
            hostWindowId: target.hostWindowId,
            windowBounds: target.windowBounds,
            hasExplicitWindowSelector: target.hasExplicitWindowSelector,
            remoteXpcPid: target.pid,
            remoteXpcBundleId: target.bundleId
        )
    }

    let xpcWins = remoteXPCWindows(excluding: target.hostPid)
    if xpcWins.isEmpty {
        return target
    }

    if let hb = target.windowBounds {
        let hasCandidate = xpcWins.contains { xw in
            if xw.bounds.intersects(hb) { return true }
            if !target.appName.isEmpty && xw.ownerName.localizedCaseInsensitiveContains("(\(target.appName))") {
                return true
            }
            return false
        }
        if !hasCandidate {
            return target
        }
    }

    func pickWindowForXpc(xpcPid: pid_t, preferredWid: Int?, sheetFrame: CGRect?) -> (wid: Int?, bounds: CGRect?) {
        let ownedAll = xpcWins.filter { $0.ownerPid == xpcPid }
        let ownedReal = ownedAll.filter { $0.bounds.width > 80 && $0.bounds.height > 40 }
        let owned = ownedReal.isEmpty ? ownedAll : ownedReal
        if let sf = sheetFrame, let sh = owned.first(where: { rectsRoughlyEqual($0.bounds, sf, tol: 12) }) {
            if let pt = hitTestPoint {
                if sh.bounds.contains(pt) { return (sh.wid, sh.bounds) }
            } else {
                return (sh.wid, sh.bounds)
            }
        }
        if let pt = hitTestPoint, let hit = owned.first(where: { $0.bounds.contains(pt) }) {
            return (hit.wid, hit.bounds)
        }
        if let pw = preferredWid, let exact = owned.first(where: { $0.wid == pw }) {
            return (exact.wid, exact.bounds)
        }
        if let hb = target.windowBounds {
            if let byBounds = owned.first(where: { rectsRoughlyEqual($0.bounds, hb, tol: 12) }) {
                return (byBounds.wid, byBounds.bounds)
            }
            let overlapping = owned.filter { $0.bounds.intersects(hb) }
            if let bestOverlap = overlapping.max(by: { ($0.bounds.width * $0.bounds.height) < ($1.bounds.width * $1.bounds.height) }) {
                return (bestOverlap.wid, bestOverlap.bounds)
            }
        }
        if let largest = owned.max(by: { ($0.bounds.width * $0.bounds.height) < ($1.bounds.width * $1.bounds.height) }) {
            return (largest.wid, largest.bounds)
        }
        return (preferredWid ?? target.windowId, target.windowBounds)
    }

    func upgrade(xpcPid: pid_t, preferredWid: Int?, sheetFrame: CGRect?) -> BackgroundTarget {
        let picked = pickWindowForXpc(xpcPid: xpcPid, preferredWid: preferredWid, sheetFrame: sheetFrame)
        let xpcApp = NSRunningApplication(processIdentifier: xpcPid)
        let xpcBid = xpcApp?.bundleIdentifier ?? xpcWins.first(where: { $0.ownerPid == xpcPid })?.bundleId ?? ""
        return BackgroundTarget(
            pid: xpcPid,
            hostPid: target.hostPid,
            appName: target.appName,
            bundleId: target.bundleId,
            appPath: target.appPath,
            appActive: target.appActive,
            windowId: picked.wid,
            hostWindowId: target.hostWindowId ?? target.windowId,
            windowBounds: picked.bounds ?? target.windowBounds,
            hasExplicitWindowSelector: target.hasExplicitWindowSelector,
            remoteXpcPid: xpcPid,
            remoteXpcBundleId: xpcBid
        )
    }

    let hostWid = target.hostWindowId ?? target.windowId
    var detectedSheetFrame: CGRect? = nil

    if AXIsProcessTrusted() {
        let appEl = axElementApp(target.hostPid, timeoutSec: 0.35)

        func inspectElementForXpc(_ el: AXUIElement) -> (pid: pid_t, wid: Int?)? {
            if let ep = axElementPid(el), ep != target.hostPid {
                let ra = NSRunningApplication(processIdentifier: ep)
                if xpcWins.contains(where: { $0.ownerPid == ep }) || isRemoteXPCService(bundleId: ra?.bundleIdentifier ?? "", processName: ra?.localizedName ?? "") {
                    return (ep, axWindowIDForElement(el))
                }
            }
            if let ew = axWindowIDForElement(el), ew > 0, ew != hostWid {
                if let op = SkyLightBridge.shared.windowOwnerPid(windowId: ew), op != target.hostPid {
                    let ra = NSRunningApplication(processIdentifier: op)
                    if xpcWins.contains(where: { $0.ownerPid == op }) || isRemoteXPCService(bundleId: ra?.bundleIdentifier ?? "", processName: ra?.localizedName ?? "") {
                        return (op, ew)
                    }
                }
            }
            return nil
        }

        func inspectSheetForXpc(_ sheetEl: AXUIElement, depth: Int) -> (pid: pid_t, wid: Int?)? {
            if let sf = axFrame(sheetEl), sf.width > 0 && sf.height > 0 {
                detectedSheetFrame = sf
            }
            var sheetHit = inspectElementForXpc(sheetEl)
            guard depth < 3 else { return sheetHit }
            let (sce, scv) = axCopy(sheetEl, kAXChildrenAttribute as CFString)
            if sce == .success, let skids = scv as? [AXUIElement] {
                for sc in skids.reversed().prefix(16) {
                    if (axString(sc, kAXRoleAttribute as CFString) ?? "") == "AXSheet" {
                        if let nested = inspectSheetForXpc(sc, depth: depth + 1) {
                            return nested
                        }
                    }
                }
                if sheetHit == nil {
                    for sc in skids.prefix(8) {
                        if let hit = inspectElementForXpc(sc) {
                            sheetHit = hit
                            break
                        }
                    }
                }
            }
            return sheetHit
        }

        var foundXpc: (pid: pid_t, wid: Int?)? = nil

        let (fwe, fwv) = axCopy(appEl, kAXFocusedWindowAttribute as CFString)
        let focusedWinEl: AXUIElement? = (fwe == .success) ? asAX(fwv) : nil
        if let fw = focusedWinEl {
            let fwMatchesTarget = hostWid == nil || axElementBelongsToWindowOrSheet(fw, targetWid: hostWid!)
            if fwMatchesTarget {
                let fwRole = axString(fw, kAXRoleAttribute as CFString) ?? ""
                if fwRole == "AXSheet" {
                    foundXpc = inspectSheetForXpc(fw, depth: 0)
                } else {
                    foundXpc = inspectElementForXpc(fw)
                }
            }
        }

        if foundXpc == nil {
            var hostWin: AXUIElement? = nil
            if let hwid = hostWid, hwid > 0 {
                let (we, wv) = axCopy(appEl, kAXWindowsAttribute as CFString)
                if we == .success, let wins = wv as? [AXUIElement] {
                    hostWin = wins.first(where: { axWindowID($0) == hwid })
                }
            }
            if hostWin == nil, let fw = focusedWinEl {
                if hostWid == nil || axWindowID(fw) == hostWid {
                    hostWin = fw
                }
            }

            if let hw = hostWin {
                let (she, shv) = axCopy(hw, "AXSheets" as CFString)
                if she == .success, let sheets = shv as? [AXUIElement] {
                    for sh in sheets.reversed().prefix(4) {
                        if let hit = inspectSheetForXpc(sh, depth: 0) {
                            foundXpc = hit
                            break
                        }
                    }
                }
                if foundXpc == nil {
                    let (ce, cv) = axCopy(hw, kAXChildrenAttribute as CFString)
                    if ce == .success, let kids = cv as? [AXUIElement] {
                        for child in kids.reversed().prefix(64) {
                            let role = axString(child, kAXRoleAttribute as CFString) ?? ""
                            if role == "AXSheet" {
                                if let hit = inspectSheetForXpc(child, depth: 0) {
                                    foundXpc = hit
                                    break
                                }
                            } else if let hit = inspectElementForXpc(child) {
                                foundXpc = hit
                                break
                            }
                        }
                    }
                }
            }
        }

        if foundXpc == nil {
            let (fe, fv) = axCopy(appEl, kAXFocusedUIElementAttribute as CFString)
            if fe == .success, let fel = asAX(fv) {
                let curFocusedWin = axFocusedWindowInfo(pid: target.hostPid)
                let focusedMatchesTarget: Bool
                if let hwid = hostWid {
                    focusedMatchesTarget = (curFocusedWin != nil && isWindowFocusedOrSheet(focusedWid: curFocusedWin?.wid, focusedRootWid: curFocusedWin?.rootWid, targetWid: hwid))
                        || axElementBelongsToWindowOrSheet(fel, targetWid: hwid)
                } else {
                    focusedMatchesTarget = true
                }
                if focusedMatchesTarget, let hit = inspectElementForXpc(fel) {
                    foundXpc = hit
                }
            }
        }

        if let hit = foundXpc {
            return upgrade(xpcPid: hit.pid, preferredWid: hit.wid, sheetFrame: detectedSheetFrame)
        }
    }

    if let hb = target.windowBounds {
        if let match = xpcWins.first(where: { xw in
            let closeBounds = rectsRoughlyEqual(xw.bounds, hb, tol: 6)
            if !closeBounds { return false }
            if !target.appName.isEmpty && xw.ownerName.localizedCaseInsensitiveContains(target.appName) {
                return true
            }
            return rectsRoughlyEqual(xw.bounds, hb, tol: 2)
        }) {
            return upgrade(xpcPid: match.ownerPid, preferredWid: match.wid, sheetFrame: detectedSheetFrame)
        }
    }

    return target
}

func appMatchesRequested(_ app: NSRunningApplication, args: [String: Any]) -> Bool {
    if let reqPid = optInt(args["pid"]) {
        guard let safe = safePid(reqPid), safe == app.processIdentifier else {
            return false
        }
    }
    if let reqBid = strVal(args["bundle_id"]) {
        let actualBid = app.bundleIdentifier ?? ""
        if actualBid.caseInsensitiveCompare(reqBid) != .orderedSame {
            if let url = findAppURL(reqBid), let bundle = Bundle(url: url), let resolvedBid = bundle.bundleIdentifier {
                if actualBid.caseInsensitiveCompare(resolvedBid) != .orderedSame { return false }
            } else {
                return false
            }
        }
    }
    if let rawName = strVal(args["app"]) ?? strVal(args["name"]) {
        let want = rawName.hasSuffix(".app") ? String(rawName.dropLast(4)) : rawName
        let actualBid = app.bundleIdentifier ?? ""
        let actualLoc = app.localizedName ?? ""
        let bundleBase = app.bundleURL?.deletingPathExtension().lastPathComponent ?? ""
        var matched = actualBid.caseInsensitiveCompare(want) == .orderedSame
            || actualLoc.caseInsensitiveCompare(want) == .orderedSame
            || bundleBase.caseInsensitiveCompare(want) == .orderedSame
            || actualLoc.localizedCaseInsensitiveContains(want)
        if !matched, let url = findAppURL(want), let bundle = Bundle(url: url), let resolvedBid = bundle.bundleIdentifier {
            matched = actualBid.caseInsensitiveCompare(resolvedBid) == .orderedSame
        }
        if !matched { return false }
    }
    return true
}

func cgWindowForPid(_ pid: pid_t, containing pt: CGPoint) -> (wid: Int, bounds: CGRect)? {
    let raw = (CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]]) ?? []
    func scan(layerZeroOnly: Bool) -> (wid: Int, bounds: CGRect)? {
        for w in raw {
            let layer = (w[kCGWindowLayer as String] as? Int) ?? 0
            if layerZeroOnly && layer != 0 { continue }
            if !layerZeroOnly && layer == 0 { continue }
            guard let ownerPid = w[kCGWindowOwnerPID as String] as? Int, pid_t(ownerPid) == pid else { continue }
            guard let wid = w[kCGWindowNumber as String] as? Int, wid > 0 else { continue }
            if let alpha = w[kCGWindowAlpha as String] as? Double, alpha <= 0.01 { continue }
            guard let b = w[kCGWindowBounds as String] as? [String: Any] else { continue }
            let rect = CGRect(
                x: numVal(b["X"]),
                y: numVal(b["Y"]),
                width: numVal(b["Width"]),
                height: numVal(b["Height"])
            )
            if rect.width >= 2 && rect.height >= 2 && rect.contains(pt) {
                return (wid, rect)
            }
        }
        return nil
    }
    return scan(layerZeroOnly: true) ?? scan(layerZeroOnly: false)
}

func windowAtScreenPoint(_ pt: CGPoint) -> BackgroundTarget? {
    let myPid = getpid()
    let raw = (CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]]) ?? []
    for w in raw {
        guard let layer = w[kCGWindowLayer as String] as? Int, layer == 0 else { continue }
        guard let wid = w[kCGWindowNumber as String] as? Int, wid > 0 else { continue }
        if let alpha = w[kCGWindowAlpha as String] as? Double, alpha <= 0.01 { continue }
        guard let pidInt = w[kCGWindowOwnerPID as String] as? Int, pid_t(pidInt) != myPid else { continue }
        guard let b = w[kCGWindowBounds as String] as? [String: Any] else { continue }
        let rect = CGRect(
            x: numVal(b["X"]),
            y: numVal(b["Y"]),
            width: numVal(b["Width"]),
            height: numVal(b["Height"])
        )
        guard rect.width >= 2 && rect.height >= 2 && rect.contains(pt) else { continue }
        let app = NSRunningApplication(processIdentifier: pid_t(pidInt))
        return BackgroundTarget(
            pid: pid_t(pidInt),
            appName: app?.localizedName ?? (w[kCGWindowOwnerName as String] as? String ?? ""),
            bundleId: app?.bundleIdentifier ?? "",
            appPath: app?.bundleURL?.path ?? "",
            appActive: app?.isActive ?? false,
            windowId: wid,
            windowBounds: rect,
            hasExplicitWindowSelector: false
        )
    }
    return nil
}

func firstCGWindowForPid(_ pid: pid_t) -> (wid: Int, bounds: CGRect)? {
    func scan(_ opts: CGWindowListOption) -> (wid: Int, bounds: CGRect)? {
        let raw = (CGWindowListCopyWindowInfo(opts, kCGNullWindowID) as? [[String: Any]]) ?? []
        for w in raw {
            guard let layer = w[kCGWindowLayer as String] as? Int, layer == 0 else { continue }
            guard let ownerPid = w[kCGWindowOwnerPID as String] as? Int, pid_t(ownerPid) == pid else { continue }
            guard let wid = w[kCGWindowNumber as String] as? Int, wid > 0 else { continue }
            guard let b = w[kCGWindowBounds as String] as? [String: Any] else { continue }
            let rect = CGRect(
                x: numVal(b["X"]),
                y: numVal(b["Y"]),
                width: numVal(b["Width"]),
                height: numVal(b["Height"])
            )
            if rect.width >= 2 && rect.height >= 2 {
                return (wid, rect)
            }
        }
        return nil
    }
    return scan([.optionOnScreenOnly, .excludeDesktopElements]) ?? scan([.optionAll, .excludeDesktopElements])
}

func resolveBackgroundTarget(_ args: [String: Any], hitTestPoint: CGPoint? = nil, requireWindow: Bool = false) throws -> BackgroundTarget {
    let hasExplicitWindowId = (optInt(args["window_id"]) ?? 0) > 0
    let hasExplicitTitleOrIndex = strVal(args["window_title"]) != nil || optInt(args["window_index"]) != nil
    let hasExplicitWindowSelector = hasExplicitWindowId || hasExplicitTitleOrIndex
    let hasExplicitApp = optInt(args["pid"]) != nil
        || strVal(args["bundle_id"]) != nil
        || strVal(args["app"]) != nil
        || strVal(args["name"]) != nil
        || hasExplicitTitleOrIndex

    if !hasExplicitWindowId && !hasExplicitApp, let pt = hitTestPoint {
        if let hit = windowAtScreenPoint(pt) {
            return resolveRemoteXPCIfNeeded(hit, hitTestPoint: pt)
        }
        throw DriverError(
            "WINDOW_NOT_FOUND",
            "no layer-0 application window found at (\(pt.x), \(pt.y)) for background delivery",
            remediation: "pass app/bundle_id/pid/window_id explicitly, or set background=false to interact with Desktop/MenuBar/Dock via global HID"
        )
    }

    if hasExplicitWindowId, let wid = optInt(args["window_id"]), wid > 0 {
        if let owner = windowOwnerApp(windowId: wid) {
            if !appMatchesRequested(owner.app, args: args) {
                throw DriverError(
                    "WINDOW_NOT_FOUND",
                    "window_id \(wid) belongs to '\(owner.app.localizedName ?? "")' (pid \(owner.app.processIdentifier), bundle_id '\(owner.app.bundleIdentifier ?? "")'), which does not match the requested target",
                    detail: [
                        "window_id": wid,
                        "owner_pid": Int(owner.app.processIdentifier),
                        "owner_app": owner.app.localizedName ?? "",
                        "owner_bundle_id": owner.app.bundleIdentifier ?? ""
                    ]
                )
            }
            return resolveRemoteXPCIfNeeded(BackgroundTarget(
                pid: owner.app.processIdentifier,
                appName: owner.app.localizedName ?? "",
                bundleId: owner.app.bundleIdentifier ?? "",
                appPath: owner.app.bundleURL?.path ?? "",
                appActive: owner.app.isActive,
                windowId: wid,
                windowBounds: owner.bounds,
                hasExplicitWindowSelector: true
            ), hitTestPoint: hitTestPoint)
        }
    }

    let (app, reqWid) = try resolveApp(args)
    var resolvedWid: Int? = reqWid
    var resolvedBounds: CGRect? = nil

    if let wid = resolvedWid, let owner = windowOwnerApp(windowId: wid) {
        resolvedBounds = owner.bounds
    }

    if !hasExplicitWindowSelector, let pt = hitTestPoint,
       let hitWin = cgWindowForPid(app.processIdentifier, containing: pt) {
        resolvedWid = hitWin.wid
        resolvedBounds = hitWin.bounds
    }

    if resolvedWid == nil || resolvedBounds == nil || hasExplicitTitleOrIndex {
        if AXIsProcessTrusted() {
            let appEl = axElementApp(app.processIdentifier, timeoutSec: 0.6)
            if let (win, wid, _) = try? resolveWindow(
                appEl: appEl,
                windowId: resolvedWid,
                windowIndex: optInt(args["window_index"]),
                windowTitle: strVal(args["window_title"])
            ) {
                resolvedWid = wid ?? resolvedWid
                resolvedBounds = axFrame(win) ?? resolvedBounds
            } else if hasExplicitTitleOrIndex {
                _ = try resolveWindow(
                    appEl: appEl,
                    windowId: resolvedWid,
                    windowIndex: optInt(args["window_index"]),
                    windowTitle: strVal(args["window_title"])
                )
            }
        }
    }

    if (resolvedWid == nil || resolvedBounds == nil), let cgWin = firstCGWindowForPid(app.processIdentifier) {
        if resolvedWid == nil { resolvedWid = cgWin.wid }
        if resolvedBounds == nil { resolvedBounds = cgWin.bounds }
    }

    if requireWindow && (resolvedWid == nil || resolvedWid == 0) {
        throw DriverError(
            "WINDOW_NOT_FOUND",
            "target application '\(app.localizedName ?? "")' has no addressable window_id for background pointer delivery",
            remediation: "open a window in the target app or pass background=false for global HID input"
        )
    }

    return resolveRemoteXPCIfNeeded(BackgroundTarget(
        pid: app.processIdentifier,
        appName: app.localizedName ?? "",
        bundleId: app.bundleIdentifier ?? "",
        appPath: app.bundleURL?.path ?? "",
        appActive: app.isActive,
        windowId: resolvedWid,
        windowBounds: resolvedBounds,
        hasExplicitWindowSelector: hasExplicitWindowSelector
    ), hitTestPoint: hitTestPoint)
}
