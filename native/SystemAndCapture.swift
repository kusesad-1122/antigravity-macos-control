import Foundation
import Darwin
import Cocoa
import ApplicationServices
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
import ScreenCaptureKit

// MARK: - App Lifecycle, Preferences, Shortcuts & Diagnostics

private final class SyncBox<T> {
    let lock = NSLock(); var value: T
    init(_ v: T) { value = v }
    func set(_ v: T) { lock.lock(); value = v; lock.unlock() }
    func get() -> T { lock.lock(); defer { lock.unlock() }; return value }
}

func handleAppOpen(_ args: [String: Any]) throws -> [String: Any] {
    let url = try resolveAppURL(args)
    let cfg = NSWorkspace.OpenConfiguration(); cfg.activates = true
    let box = SyncBox<(app: NSRunningApplication?, err: Error?, done: Bool)>((nil, nil, false)), rl = CFRunLoopGetMain()
    NSWorkspace.shared.openApplication(at: url, configuration: cfg) { a, e in box.set((a, e, true)); if let rl = rl { CFRunLoopWakeUp(rl) } }
    let deadline = Date().addingTimeInterval(15.0)
    while Date() < deadline && !box.get().done { CFRunLoopRunInMode(.defaultMode, 0.01, true) }
    let st = box.get()
    if let e = st.err { throw DriverError("APP_LAUNCH_FAILED", "launch failed for \(url.path): \(e.localizedDescription)") }
    guard let app = st.app else { throw DriverError("APP_LAUNCH_FAILED", "timed out waiting for \(url.path) to launch") }
    LiveAppRegistry.shared.invalidateSyncCache(); invalidateSkyLightTargetCache()
    var info = appInfoDict(app); info["launched"] = true
    return ["method": "nsWorkspace.openApplication", "result": info]
}

func handleAppActivate(_ args: [String: Any]) throws -> [String: Any] {
    let (app, _) = try resolveApp(args)
    let ok: Bool
    if #available(macOS 14.0, *) { ok = app.activate(options: [.activateAllWindows]) }
    else { ok = app.activate(options: [.activateAllWindows, .activateIgnoringOtherApps]) }
    invalidateSkyLightTargetCache()
    var info = appInfoDict(app); info["activated"] = ok
    return ["method": "nsRunningApplication.activate", "result": info]
}

func handleAppQuit(_ args: [String: Any]) throws -> [String: Any] {
    let (app, _) = try resolveApp(args), forced = boolVal(args["force"], default: false)
    LiveAppRegistry.shared.invalidateSyncCache(); invalidateSkyLightTargetCache()
    var info = appInfoDict(app); info["quit"] = forced ? app.forceTerminate() : app.terminate()
    return ["method": forced ? "nsRunningApplication.forceTerminate" : "nsRunningApplication.terminate", "result": info]
}

func handleAppList() -> [String: Any] {
    let apps = LiveAppRegistry.shared.liveRegularApps()
    return ["method": "nsWorkspace.runningApplications", "result": ["count": apps.count, "apps": apps]]
}

func handleAppFrontmost() throws -> [String: Any] {
    pumpRunLoop()
    guard let app = NSWorkspace.shared.frontmostApplication, !app.isTerminated else { throw DriverError("APP_NOT_FOUND", "no frontmost application") }
    return ["method": "nsWorkspace.frontmostApplication", "result": appInfoDict(app)]
}

func handleWorkspaceState() -> [String: Any] {
    let apps = LiveAppRegistry.shared.liveRegularApps()
    var res: [String: Any] = ["count": apps.count, "apps": apps]
    if let f = NSWorkspace.shared.frontmostApplication, !f.isTerminated { res["frontmost"] = appInfoDict(f) }
    return ["method": "nsWorkspace.live", "result": res]
}

func handleBrowserOpen(_ args: [String: Any]) throws -> [String: Any] {
    guard let s = strVal(args["url"]), !s.contains(where: { $0 == "\r" || $0 == "\n" || $0 == "\0" }),
          let url = URL(string: s), let scheme = url.scheme, !scheme.isEmpty else {
        throw DriverError("BAD_URL", "invalid URL '\(args["url"] as? String ?? "")'")
    }
    guard NSWorkspace.shared.open(url) else { throw DriverError("URL_OPEN_FAILED", "NSWorkspace.open failed for '\(s)'") }
    return ["method": "nsWorkspace.openURL", "result": ["url": s, "opened": true, "default_app": NSWorkspace.shared.urlForApplication(toOpen: url)?.path ?? ""]]
}

func handleSpotlightOpen(_ args: [String: Any]) throws -> [String: Any] {
    try requirePostEventAccess("spotlight.open")
    let query = args["query"] as? String ?? ""
    try postGlobalKeyCombo("cmd+space")
    if !query.isEmpty { usleep(160_000); typeGlobalUnicode(query) }
    return ["method": "cgevent.spotlight", "result": ["query": query, "injected": !query.isEmpty]]
}

func handleSettings(_ op: String, _ args: [String: Any]) throws -> [String: Any] {
    guard let domain = strVal(args["domain"]), let key = strVal(args["key"]) else { throw DriverError("BAD_ARGS", "settings.\(op) needs domain and key") }
    switch op {
    case "read":
        let v = CFPreferencesCopyValue(key as CFString, domain as CFString, kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
        return ["method": "cfpreferences.read", "result": ["domain": domain, "key": key, "found": v != nil, "value": jsonValue(v)]]
    case "write":
        guard let value = args["value"] as? String else { throw DriverError("BAD_ARGS", "settings.write needs domain, key and value") }
        let type = (args["type"] as? String) ?? "string"
        guard let plist = plistValue(value, type: type) else { throw DriverError("BAD_VALUE", "cannot encode '\(value)' as \(type)") }
        CFPreferencesSetValue(key as CFString, plist, domain as CFString, kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
        return ["method": "cfpreferences.write", "result": ["domain": domain, "key": key, "type": type, "synced": CFPreferencesAppSynchronize(domain as CFString)]]
    default:
        CFPreferencesSetValue(key as CFString, nil, domain as CFString, kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
        return ["method": "cfpreferences.delete", "result": ["domain": domain, "key": key, "synced": CFPreferencesAppSynchronize(domain as CFString)]]
    }
}

func runProcessCapture(executable: String, arguments: [String], timeoutSec: TimeInterval, errorCode: String = "SHORTCUT_FAILED") throws -> (status: Int32, stdout: String, stderr: String) {
    let proc = Process(), outPipe = Pipe(), errPipe = Pipe(), exitSem = DispatchSemaphore(value: 0)
    proc.executableURL = URL(fileURLWithPath: executable); proc.arguments = arguments
    proc.standardOutput = outPipe; proc.standardError = errPipe
    proc.terminationHandler = { _ in exitSem.signal() }
    do { try proc.run() } catch { throw DriverError(errorCode, "spawn failed: \(error)") }
    let outBox = SyncBox(Data()), errBox = SyncBox(Data()), ioGroup = DispatchGroup()
    ioGroup.enter(); DispatchQueue.global(qos: .utility).async { outBox.set(outPipe.fileHandleForReading.readDataToEndOfFile()); ioGroup.leave() }
    ioGroup.enter(); DispatchQueue.global(qos: .utility).async { errBox.set(errPipe.fileHandleForReading.readDataToEndOfFile()); ioGroup.leave() }
    if exitSem.wait(timeout: .now() + timeoutSec) == .timedOut {
        proc.terminate()
        if exitSem.wait(timeout: .now() + 0.1) == .timedOut { kill(proc.processIdentifier, SIGKILL) }
        _ = ioGroup.wait(timeout: .now() + 0.5)
        throw DriverError(errorCode, "command timed out after \(Int(timeoutSec))s")
    }
    _ = ioGroup.wait(timeout: .now() + 1.0)
    return (proc.terminationStatus, String(data: outBox.get(), encoding: .utf8) ?? "", String(data: errBox.get(), encoding: .utf8) ?? "")
}

func handleShortcutList() throws -> [String: Any] {
    guard let bin = findExecutable("shortcuts") else { throw DriverError("SHORTCUTS_MISSING", "shortcuts(1) is not available") }
    let names = try runProcessCapture(executable: bin, arguments: ["list"], timeoutSec: 10.0).stdout.split(separator: "\n").map(String.init).filter { !$0.isEmpty }
    return ["method": "shortcuts.list", "result": ["count": names.count, "shortcuts": names]]
}

func handleShortcutRun(_ args: [String: Any]) throws -> [String: Any] {
    guard let name = strVal(args["name"]) else { throw DriverError("BAD_ARGS", "shortcut.run needs a name") }
    guard let bin = findExecutable("shortcuts") else { throw DriverError("SHORTCUTS_MISSING", "shortcuts(1) is not available") }
    let res = try runProcessCapture(executable: bin, arguments: ["run", name], timeoutSec: 18.0)
    guard res.status == 0 else {
        throw DriverError("SHORTCUT_FAILED", res.stderr.isEmpty ? "shortcuts exited \(res.status)" : res.stderr.trimmingCharacters(in: .whitespacesAndNewlines), detail: ["name": name, "status": Int(res.status)])
    }
    return ["method": "shortcuts.run", "result": ["name": name, "stdout": res.stdout.trimmingCharacters(in: .whitespacesAndNewlines)]]
}

func handleAXInfo(_ args: [String: Any]) throws -> [String: Any] {
    try requireAX("ax.info")
    let (app, _) = try resolveApp(args), appEl = axElementApp(app.processIdentifier, timeoutSec: 0.6)
    var info = appInfoDict(app)
    let (err, v) = axCopy(appEl, kAXFocusedUIElementAttribute as CFString)
    if err == .success, let el = asAX(v) {
        info["focused"] = [
            "role": axString(el, kAXRoleAttribute as CFString) ?? "", "subrole": axString(el, kAXSubroleAttribute as CFString) ?? "",
            "title": axString(el, kAXTitleAttribute as CFString) ?? "", "value_preview": String((axString(el, kAXValueAttribute as CFString) ?? "").prefix(160))
        ]
    } else { info["focused_error"] = Int(err.rawValue) }
    if let win = try? focusedWindow(appEl), let f = axFrame(win) { info["window_frame"] = rectDict(f) }
    return ["method": "ax.info", "result": info]
}

func handleAXPrompt() -> [String: Any] {
    let trusted = AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary)
    return ["method": "ax.prompt", "result": ["trusted": trusted, "binary": driverExecutablePath, "note": "Grant Accessibility permission in System Settings → Privacy & Security → Accessibility to your host app (Antigravity) or this binary."]]
}

private func baseDiagnostics(forceRefreshTCC: Bool) -> [String: Any] {
    let sl = SkyLightBridge.shared, postOk = cachedPostEventAccess(forceRefresh: forceRefreshTCC)
    return [
        "version": ENGINE_VERSION, "pid": Int(getpid()), "uptime_s": Int(Date().timeIntervalSince(ENGINE_STARTED)),
        "ax_trusted": AXIsProcessTrusted(), "post_event_access": postOk, "event_post_access": postOk,
        "screen_capture_access": cachedScreenCaptureAccess(forceRefresh: forceRefreshTCC),
        "window_id_spi": axGetWindowFn != nil, "skylight_post_spi": sl.isPostAvailable,
        "skylight_focus_spi": sl.isFocusWithoutRaiseAvailable, "skylight_auth_spi": sl.isAuthAvailable,
        "windowserver_connection_invalid": sl.windowServerConnectionInvalid, "active_snapshots": activeSnapshotCount(),
        "virtual_cursor": VirtualCursorController.shared.statusDict()
    ]
}

func handlePing() -> [String: Any] { var r = baseDiagnostics(forceRefreshTCC: false); r["pong"] = true; return ["method": "native.driver", "result": r] }

func handleDoctor() -> [String: Any] {
    var tools: [String: String] = [:]
    for name in ["osascript", "open", "pbcopy", "pbpaste", "defaults", "shortcuts", "screencapture"] { if let p = findExecutable(name) { tools[name] = p } }
    var r = baseDiagnostics(forceRefreshTCC: true)
    r["binary"] = driverExecutablePath; r["event_listen_access"] = cachedListenEventAccess(forceRefresh: true)
    r["screen"] = screenInfoDict(); r["fallback_tools"] = tools
    return ["method": "doctor", "result": r]
}

// MARK: - Ultra-Fast In-Process Screenshot Capture

private typealias CGWindowListCreateImageFn = @convention(c) (CGRect, CGWindowListOption, CGWindowID, CGWindowImageOption) -> Unmanaged<CGImage>?
private typealias CGDisplayCreateImageFn = @convention(c) (CGDirectDisplayID) -> Unmanaged<CGImage>?
private let cgWinImgFn: CGWindowListCreateImageFn? = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "CGWindowListCreateImage").map { unsafeBitCast($0, to: CGWindowListCreateImageFn.self) }
private let cgDispImgFn: CGDisplayCreateImageFn? = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "CGDisplayCreateImage").map { unsafeBitCast($0, to: CGDisplayCreateImageFn.self) }

private func isUniformBlackFrame(_ cg: CGImage) -> Bool {
    let w = 32, h = 18
    var buf = [UInt8](repeating: 0, count: w * h * 4)
    guard let ctx = CGContext(
        data: &buf, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
        space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
    ) else { return false }
    ctx.interpolationQuality = .low
    ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
    var maxCh: UInt8 = 0
    var i = 0
    while i < buf.count {
        if buf[i] > maxCh { maxCh = buf[i] }
        if buf[i + 1] > maxCh { maxCh = buf[i + 1] }
        if buf[i + 2] > maxCh { maxCh = buf[i + 2] }
        if maxCh > 3 { return false }
        i += 4
    }
    return true
}

private func captureInProcess(windowId: Int?, displayIndex: Int?, maxWidth: Int) -> (image: CGImage, origW: Int, origH: Int)? {
    // On macOS 26+, legacy CGDisplayCreateImage / CGWindowListCreateImage route through
    // RPScreenRecorder and can stall ~9s returning a solid-black frame or time out.
    let useLegacyCG = ProcessInfo.processInfo.operatingSystemVersion.majorVersion < 26
    if useLegacyCG {
        if let wid = windowId, wid > 0 {
            if let wid32 = safeWindowID32(wid), let cg = cgWinImgFn?(.null, .optionIncludingWindow, wid32, [.boundsIgnoreFraming, .bestResolution])?.takeRetainedValue(), cg.width > 0 && cg.height > 0 {
                return (cg, cg.width, cg.height)
            }
        } else {
            let ids = activeDisplayIDs()
            let dispId = displayIndex.flatMap { ($0 >= 1 && $0 <= ids.count) ? ids[$0 - 1] : nil } ?? CGMainDisplayID()
            if let cg = cgDispImgFn?(dispId)?.takeRetainedValue(), cg.width > 0 && cg.height > 0 { return (cg, cg.width, cg.height) }
        }
    }
    if #available(macOS 14.0, *) {
        let contentBox = SyncBox<SCShareableContent?>(nil), sem = DispatchSemaphore(value: 0)
        SCShareableContent.getExcludingDesktopWindows(false, onScreenWindowsOnly: windowId == nil) { c, _ in contentBox.set(c); sem.signal() }
        guard sem.wait(timeout: .now() + 2.5) == .success, let content = contentBox.get() else { return nil }
        let filter: SCContentFilter, origW: Int, origH: Int
        if let wid = windowId, wid > 0 {
            guard let scWin = content.windows.first(where: { Int($0.windowID) == wid }) else { return nil }
            filter = SCContentFilter(desktopIndependentWindow: scWin); origW = max(1, Int(scWin.frame.width * 2)); origH = max(1, Int(scWin.frame.height * 2))
        } else {
            let idx = (displayIndex ?? 1) - 1; guard idx >= 0 && idx < content.displays.count else { return nil }
            let d = content.displays[idx]; filter = SCContentFilter(display: d, excludingWindows: []); origW = d.width; origH = d.height
        }
        let cfg = SCStreamConfiguration(), tw = (maxWidth > 0 && origW > maxWidth) ? maxWidth : origW
        cfg.width = tw; cfg.height = max(1, Int((Double(origH) * Double(tw) / Double(max(1, origW))).rounded()))
        cfg.scalesToFit = true; cfg.showsCursor = false; cfg.ignoreShadowsSingleWindow = true
        let imgBox = SyncBox<CGImage?>(nil), capSem = DispatchSemaphore(value: 0)
        SCScreenshotManager.captureImage(contentFilter: filter, configuration: cfg) { cg, _ in imgBox.set(cg); capSem.signal() }
        if capSem.wait(timeout: .now() + 3.5) == .success, let cg = imgBox.get() { return (cg, origW, origH) }
    }
    return nil
}

private func captureViaCLI(windowId: Int?, displayIndex: Int?, maxWidth: Int) throws -> (image: CGImage, origW: Int, origH: Int) {
    let rawPath = (NSTemporaryDirectory() as NSString).appendingPathComponent("ag-macos-cap-\(getpid())-\(UUID().uuidString).png")
    defer { try? FileManager.default.removeItem(atPath: rawPath) }
    let scArgs = ["-x"] + ((windowId ?? 0) > 0 ? ["-o", "-l", String(windowId!)] : (displayIndex ?? 0) > 0 ? ["-D", String(displayIndex!)] : ["-m"]) + [rawPath]
    let res = try runProcessCapture(executable: "/usr/sbin/screencapture", arguments: scArgs, timeoutSec: 10.0, errorCode: "CAPTURE_FAILED")
    guard res.status == 0, FileManager.default.fileExists(atPath: rawPath) else {
        throw DriverError("CAPTURE_FAILED", res.stderr.isEmpty ? "screencapture exited \(res.status)" : res.stderr.trimmingCharacters(in: .whitespacesAndNewlines))
    }
    let rawData = try Data(contentsOf: URL(fileURLWithPath: rawPath))
    guard let src = CGImageSourceCreateWithData(rawData as CFData, [kCGImageSourceShouldCache: false] as CFDictionary) else {
        throw DriverError("CAPTURE_DECODE_FAILED", "could not decode captured screenshot")
    }
    let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any]
    let propW = (props?[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue ?? 0
    let propH = (props?[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue ?? 0
    // Decode eagerly before returning: CGImageSourceCreateImageAtIndex is lazy and would read black once rawPath is deleted.
    let cg: CGImage?
    if maxWidth > 0 && propW > maxWidth {
        let thumbOpts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxWidth,
        ]
        cg = CGImageSourceCreateThumbnailAtIndex(src, 0, thumbOpts as CFDictionary)
    } else {
        cg = CGImageSourceCreateImageAtIndex(src, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary)
    }
    guard let image = cg else {
        throw DriverError("CAPTURE_DECODE_FAILED", "could not decode captured screenshot")
    }
    return (image, propW > 0 ? propW : image.width, propH > 0 ? propH : image.height)
}

func captureImage(windowId: Int?, displayIndex: Int?, maxWidth: Int, format: String, quality: Double) throws -> [String: Any] {
    guard cachedScreenCaptureAccess() else {
        throw DriverError("SCREEN_RECORDING_PERMISSION_MISSING", "Screen Recording permission is required for screenshot capture", remediation: "Grant Screen Recording permission in System Settings → Privacy & Security → Screen & System Audio Recording, then retry. For fast control without screenshots, omit include_screenshot.")
    }
    var outImg: CGImage; let origW: Int, origH: Int
    if ProcessInfo.processInfo.operatingSystemVersion.majorVersion >= 26 {
        do {
            let cli = try captureViaCLI(windowId: windowId, displayIndex: displayIndex, maxWidth: maxWidth)
            outImg = cli.image; origW = cli.origW; origH = cli.origH
        } catch let cliError {
            if let fast = captureInProcess(windowId: windowId, displayIndex: displayIndex, maxWidth: maxWidth) {
                outImg = fast.image; origW = fast.origW; origH = fast.origH
            } else {
                throw cliError
            }
        }
    } else if let fast = captureInProcess(windowId: windowId, displayIndex: displayIndex, maxWidth: maxWidth) {
        if isUniformBlackFrame(fast.image), let cli = try? captureViaCLI(windowId: windowId, displayIndex: displayIndex, maxWidth: maxWidth) {
            outImg = cli.image; origW = cli.origW; origH = cli.origH
        } else {
            outImg = fast.image; origW = fast.origW; origH = fast.origH
        }
    } else {
        let cli = try captureViaCLI(windowId: windowId, displayIndex: displayIndex, maxWidth: maxWidth)
        outImg = cli.image; origW = cli.origW; origH = cli.origH
    }

    var finalW = outImg.width, finalH = outImg.height
    if maxWidth > 0 && finalW > maxWidth {
        finalW = maxWidth; finalH = max(1, Int((Double(finalH) * Double(maxWidth) / Double(outImg.width)).rounded()))
        if let ctx = CGContext(data: nil, width: finalW, height: finalH, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue) {
            ctx.interpolationQuality = .medium; ctx.draw(outImg, in: CGRect(x: 0, y: 0, width: finalW, height: finalH))
            if let scaled = ctx.makeImage() { outImg = scaled }
        }
    }
    let useJpeg = format.lowercased() == "jpeg" || format.lowercased() == "jpg"
    let outData = NSMutableData()
    guard let dest = CGImageDestinationCreateWithData(outData, (useJpeg ? UTType.jpeg : UTType.png).identifier as CFString, 1, nil) else {
        throw DriverError("CAPTURE_ENCODE_FAILED", "failed to create image encoder")
    }
    CGImageDestinationAddImage(dest, outImg, useJpeg ? ([kCGImageDestinationLossyCompressionQuality: max(0.3, min(1.0, quality))] as CFDictionary) : nil)
    guard CGImageDestinationFinalize(dest) else { throw DriverError("CAPTURE_ENCODE_FAILED", "failed to finalize encoded screenshot") }
    let data = outData as Data
    return ["mime_type": useJpeg ? "image/jpeg" : "image/png", "data_base64": data.base64EncodedString(), "bytes": data.count, "width": finalW, "height": finalH, "original_width": origW, "original_height": origH]
}

struct CaptureTargetPlan {
    let windowId: Int?, displayIndex: Int?, maxWidth: Int, format: String, quality: Double, logicalBounds: CGRect?
}

func resolveCaptureTargetPlan(_ args: [String: Any]) throws -> CaptureTargetPlan {
    let maxW = max(320, min(2560, intVal(args["max_width"], default: 1280))), fmt = strVal(args["format"]) ?? "jpeg"
    let quality = numVal(args["quality"], default: 0.8), displayIndex = optInt(args["display"])
    var targetWid = optInt(args["window_id"]), logicalBounds: CGRect? = nil
    let wantsWindow = targetWid != nil || optInt(args["pid"]) != nil || strVal(args["bundle_id"]) != nil || strVal(args["app"]) != nil || strVal(args["window_title"]) != nil || optInt(args["window_index"]) != nil

    if targetWid == nil && wantsWindow {
        try requireAX("capture")
        let (app, reqWid) = try resolveApp(args)
        let (win, wid, _) = try resolveWindow(appEl: axElementApp(app.processIdentifier, timeoutSec: 0.6), windowId: reqWid, windowIndex: optInt(args["window_index"]), windowTitle: strVal(args["window_title"]))
        guard let rw = wid, rw > 0 else { throw DriverError("WINDOW_NOT_FOUND", "resolved target window has no capturable CGWindowID", remediation: "target a standard application window or omit app/window filters to capture a display") }
        targetWid = rw; logicalBounds = axFrame(win)
    } else if let wid = targetWid {
        guard let owner = windowOwnerApp(windowId: wid) else { throw DriverError("WINDOW_NOT_FOUND", "no window with window_id \(wid)") }
        logicalBounds = owner.bounds
    } else {
        logicalBounds = try displayBoundsFor(index: displayIndex)
    }
    return CaptureTargetPlan(windowId: targetWid, displayIndex: displayIndex, maxWidth: maxW, format: fmt, quality: quality, logicalBounds: logicalBounds)
}

func executeCapturePlan(_ plan: CaptureTargetPlan) throws -> [String: Any] {
    var cap = try captureImage(windowId: plan.windowId, displayIndex: plan.displayIndex, maxWidth: plan.maxWidth, format: plan.format, quality: plan.quality)
    if let wid = plan.windowId { cap["window_id"] = wid }
    if let lb = plan.logicalBounds { cap["logical_bounds"] = rectDict(lb) }
    return ["method": plan.windowId != nil ? "screencapture.window" : "screencapture.display", "result": cap]
}

func handleCaptureCommand(_ args: [String: Any]) throws -> [String: Any] {
    try executeCapturePlan(try resolveCaptureTargetPlan(args))
}
