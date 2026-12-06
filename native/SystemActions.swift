import Foundation
import Darwin
import Cocoa
import ApplicationServices
import CoreGraphics

// MARK: - App Lifecycle, System, Preferences, Clipboard & Diagnostics

private final class AppLaunchBox {
    let lock = NSLock()
    var app: NSRunningApplication?
    var error: Error?
    var finished = false
}

func handleAppOpen(_ args: [String: Any]) throws -> [String: Any] {
    let url = try resolveAppURL(args)
    let config = NSWorkspace.OpenConfiguration()
    config.activates = true
    let box = AppLaunchBox()
    let mainRunLoop = CFRunLoopGetMain()

    NSWorkspace.shared.openApplication(at: url, configuration: config) { app, err in
        box.lock.lock()
        box.app = app
        box.error = err
        box.finished = true
        box.lock.unlock()
        if let rl = mainRunLoop {
            CFRunLoopWakeUp(rl)
        }
    }

    let deadline = Date().addingTimeInterval(15.0)
    while Date() < deadline {
        box.lock.lock()
        let done = box.finished
        box.lock.unlock()
        if done { break }
        CFRunLoopRunInMode(.defaultMode, 0.01, true)
    }

    box.lock.lock()
    let launchedApp = box.app
    let launchError = box.error
    box.lock.unlock()

    if let err = launchError {
        throw DriverError("APP_LAUNCH_FAILED", "launch failed for \(url.path): \(err.localizedDescription)")
    }
    guard let app = launchedApp else {
        throw DriverError("APP_LAUNCH_FAILED", "timed out waiting for \(url.path) to launch")
    }
    var info = appInfoDict(app)
    info["launched"] = true
    return ["method": "nsWorkspace.openApplication", "result": info]
}

func handleAppActivate(_ args: [String: Any]) throws -> [String: Any] {
    let (app, _) = try resolveApp(args)
    let ok: Bool
    if #available(macOS 14.0, *) {
        ok = app.activate(options: [.activateAllWindows])
    } else {
        ok = app.activate(options: [.activateAllWindows, .activateIgnoringOtherApps])
    }
    var info = appInfoDict(app)
    info["activated"] = ok
    return ["method": "nsRunningApplication.activate", "result": info]
}

func handleAppQuit(_ args: [String: Any]) throws -> [String: Any] {
    let (app, _) = try resolveApp(args)
    let forced = boolVal(args["force"], default: false)
    let ok = forced ? app.forceTerminate() : app.terminate()
    var info = appInfoDict(app)
    info["quit"] = ok
    return [
        "method": forced ? "nsRunningApplication.forceTerminate" : "nsRunningApplication.terminate",
        "result": info
    ]
}

func handleAppList() -> [String: Any] {
    pumpRunLoop()
    let apps = NSWorkspace.shared.runningApplications
        .filter { $0.activationPolicy == .regular && !$0.isTerminated }
        .map { appInfoDict($0) }
    return ["method": "nsWorkspace.runningApplications", "result": ["count": apps.count, "apps": apps]]
}

func handleAppFrontmost() throws -> [String: Any] {
    pumpRunLoop()
    guard let app = NSWorkspace.shared.frontmostApplication, !app.isTerminated else {
        throw DriverError("APP_NOT_FOUND", "no frontmost application")
    }
    return ["method": "nsWorkspace.frontmostApplication", "result": appInfoDict(app)]
}

func handleWorkspaceState() -> [String: Any] {
    pumpRunLoop()
    let apps = NSWorkspace.shared.runningApplications
        .filter { $0.activationPolicy == .regular && !$0.isTerminated }
        .map { appInfoDict($0) }
    var res: [String: Any] = ["count": apps.count, "apps": apps]
    if let front = NSWorkspace.shared.frontmostApplication, !front.isTerminated {
        res["frontmost"] = appInfoDict(front)
    }
    return ["method": "nsWorkspace.live", "result": res]
}

func handleBrowserOpen(_ args: [String: Any]) throws -> [String: Any] {
    guard let s = strVal(args["url"]), let url = URL(string: s), url.scheme != nil else {
        throw DriverError("BAD_URL", "invalid URL '\(args["url"] as? String ?? "")'")
    }
    let opened = NSWorkspace.shared.open(url)
    guard opened else {
        throw DriverError("URL_OPEN_FAILED", "NSWorkspace.open failed for '\(s)'")
    }
    let defaultApp = NSWorkspace.shared.urlForApplication(toOpen: url)
    return [
        "method": "nsWorkspace.openURL",
        "result": [
            "url": s,
            "opened": true,
            "default_app": defaultApp?.path ?? ""
        ]
    ]
}

func handleSpotlightOpen(_ args: [String: Any]) throws -> [String: Any] {
    try requirePostEventAccess("spotlight.open")
    let query = args["query"] as? String ?? ""
    try postGlobalKeyCombo("cmd+space")
    var injected = false
    if !query.isEmpty {
        usleep(180_000)
        typeGlobalUnicode(query)
        injected = true
    }
    return ["method": "cgevent.spotlight", "result": ["query": query, "injected": injected]]
}

func handleSettingsRead(_ args: [String: Any]) throws -> [String: Any] {
    guard let domain = strVal(args["domain"]), let key = strVal(args["key"]) else {
        throw DriverError("BAD_ARGS", "settings.read needs domain and key")
    }
    let v = CFPreferencesCopyValue(
        key as CFString,
        domain as CFString,
        kCFPreferencesCurrentUser,
        kCFPreferencesAnyHost
    )
    return [
        "method": "cfpreferences.read",
        "result": [
            "domain": domain,
            "key": key,
            "found": v != nil,
            "value": jsonValue(v)
        ]
    ]
}

func handleSettingsWrite(_ args: [String: Any]) throws -> [String: Any] {
    guard let domain = strVal(args["domain"]),
          let key = strVal(args["key"]),
          let value = args["value"] as? String else {
        throw DriverError("BAD_ARGS", "settings.write needs domain, key and value")
    }
    let type = (args["type"] as? String) ?? "string"
    guard let plist = plistValue(value, type: type) else {
        throw DriverError("BAD_VALUE", "cannot encode '\(value)' as \(type)")
    }
    CFPreferencesSetValue(
        key as CFString,
        plist,
        domain as CFString,
        kCFPreferencesCurrentUser,
        kCFPreferencesAnyHost
    )
    let synced = CFPreferencesAppSynchronize(domain as CFString)
    return [
        "method": "cfpreferences.write",
        "result": [
            "domain": domain,
            "key": key,
            "type": type,
            "synced": synced
        ]
    ]
}

func handleSettingsDelete(_ args: [String: Any]) throws -> [String: Any] {
    guard let domain = strVal(args["domain"]), let key = strVal(args["key"]) else {
        throw DriverError("BAD_ARGS", "settings.delete needs domain and key")
    }
    CFPreferencesSetValue(
        key as CFString,
        nil,
        domain as CFString,
        kCFPreferencesCurrentUser,
        kCFPreferencesAnyHost
    )
    let synced = CFPreferencesAppSynchronize(domain as CFString)
    return [
        "method": "cfpreferences.delete",
        "result": [
            "domain": domain,
            "key": key,
            "synced": synced
        ]
    ]
}

private func runProcessCapture(
    executable: String,
    arguments: [String],
    timeoutSec: TimeInterval
) throws -> (status: Int32, stdout: String, stderr: String) {
    let proc = Process()
    proc.executableURL = URL(fileURLWithPath: executable)
    proc.arguments = arguments
    let outPipe = Pipe()
    let errPipe = Pipe()
    proc.standardOutput = outPipe
    proc.standardError = errPipe
    do {
        try proc.run()
    } catch {
        throw DriverError("SHORTCUT_FAILED", "spawn failed: \(error)")
    }
    var outData = Data()
    var errData = Data()
    let ioGroup = DispatchGroup()
    ioGroup.enter()
    DispatchQueue.global(qos: .utility).async {
        outData = outPipe.fileHandleForReading.readDataToEndOfFile()
        ioGroup.leave()
    }
    ioGroup.enter()
    DispatchQueue.global(qos: .utility).async {
        errData = errPipe.fileHandleForReading.readDataToEndOfFile()
        ioGroup.leave()
    }
    let deadline = Date().addingTimeInterval(timeoutSec)
    while proc.isRunning {
        if Date() > deadline {
            proc.terminate()
            usleep(50_000)
            if proc.isRunning { kill(proc.processIdentifier, SIGKILL) }
            _ = ioGroup.wait(timeout: .now() + 0.5)
            throw DriverError("SHORTCUT_FAILED", "command timed out after \(Int(timeoutSec))s")
        }
        usleep(5_000)
    }
    proc.waitUntilExit()
    _ = ioGroup.wait(timeout: .now() + 1.0)
    return (
        proc.terminationStatus,
        String(data: outData, encoding: .utf8) ?? "",
        String(data: errData, encoding: .utf8) ?? ""
    )
}

func handleShortcutList() throws -> [String: Any] {
    guard let bin = findExecutable("shortcuts") else {
        throw DriverError("SHORTCUTS_MISSING", "shortcuts(1) is not available")
    }
    let res = try runProcessCapture(executable: bin, arguments: ["list"], timeoutSec: 10.0)
    let names = res.stdout.split(separator: "\n").map(String.init).filter { !$0.isEmpty }
    return ["method": "shortcuts.list", "result": ["count": names.count, "shortcuts": names]]
}

func handleShortcutRun(_ args: [String: Any]) throws -> [String: Any] {
    guard let name = strVal(args["name"]) else {
        throw DriverError("BAD_ARGS", "shortcut.run needs a name")
    }
    guard let bin = findExecutable("shortcuts") else {
        throw DriverError("SHORTCUTS_MISSING", "shortcuts(1) is not available")
    }
    let res = try runProcessCapture(executable: bin, arguments: ["run", name], timeoutSec: 18.0)
    guard res.status == 0 else {
        throw DriverError(
            "SHORTCUT_FAILED",
            res.stderr.isEmpty ? "shortcuts exited \(res.status)" : res.stderr.trimmingCharacters(in: .whitespacesAndNewlines),
            detail: ["name": name, "status": Int(res.status)]
        )
    }
    return [
        "method": "shortcuts.run",
        "result": [
            "name": name,
            "stdout": res.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        ]
    ]
}

func handleAXInfo(_ args: [String: Any]) throws -> [String: Any] {
    try requireAX("ax.info")
    let (app, _) = try resolveApp(args)
    let appEl = axElementApp(app.processIdentifier, timeoutSec: 0.6)
    var info = appInfoDict(app)
    let (err, v) = axCopy(appEl, kAXFocusedUIElementAttribute as CFString)
    if err == .success, let el = asAX(v) {
        info["focused"] = [
            "role": axString(el, kAXRoleAttribute as CFString) ?? "",
            "subrole": axString(el, kAXSubroleAttribute as CFString) ?? "",
            "title": axString(el, kAXTitleAttribute as CFString) ?? "",
            "value_preview": String((axString(el, kAXValueAttribute as CFString) ?? "").prefix(160))
        ]
    } else {
        info["focused_error"] = Int(err.rawValue)
    }
    if let win = try? focusedWindow(appEl), let f = axFrame(win) {
        info["window_frame"] = rectDict(f)
    }
    return ["method": "ax.info", "result": info]
}

func handleAXPrompt() -> [String: Any] {
    let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
    let trusted = AXIsProcessTrustedWithOptions(opts)
    return [
        "method": "ax.prompt",
        "result": [
            "trusted": trusted,
            "binary": driverExecutablePath,
            "note": "Grant Accessibility permission in System Settings → Privacy & Security → Accessibility to your host app (Antigravity) or this binary."
        ]
    ]
}

func handlePing() -> [String: Any] {
    let sl = SkyLightBridge.shared
    return [
        "method": "native.driver",
        "result": [
            "pong": true,
            "version": ENGINE_VERSION,
            "pid": Int(getpid()),
            "uptime_s": Int(Date().timeIntervalSince(ENGINE_STARTED)),
            "ax_trusted": AXIsProcessTrusted(),
            "post_event_access": CGPreflightPostEventAccess(),
            "event_post_access": CGPreflightPostEventAccess(),
            "screen_capture_access": CGPreflightScreenCaptureAccess(),
            "window_id_spi": axGetWindowFn != nil,
            "skylight_post_spi": sl.isPostAvailable,
            "skylight_focus_spi": sl.isFocusWithoutRaiseAvailable,
            "skylight_auth_spi": sl.isAuthAvailable,
            "windowserver_connection_invalid": sl.windowServerConnectionInvalid,
            "active_snapshots": activeSnapshotCount()
        ]
    ]
}

func handleDoctor() -> [String: Any] {
    let sl = SkyLightBridge.shared
    var fallbackTools: [String: String] = [:]
    for name in ["osascript", "open", "pbcopy", "pbpaste", "defaults", "shortcuts", "screencapture"] {
        if let p = findExecutable(name) { fallbackTools[name] = p }
    }
    return [
        "method": "doctor",
        "result": [
            "version": ENGINE_VERSION,
            "pid": Int(getpid()),
            "binary": driverExecutablePath,
            "uptime_s": Int(Date().timeIntervalSince(ENGINE_STARTED)),
            "ax_trusted": AXIsProcessTrusted(),
            "post_event_access": CGPreflightPostEventAccess(),
            "event_post_access": CGPreflightPostEventAccess(),
            "event_listen_access": CGPreflightListenEventAccess(),
            "screen_capture_access": CGPreflightScreenCaptureAccess(),
            "window_id_spi": axGetWindowFn != nil,
            "skylight_post_spi": sl.isPostAvailable,
            "skylight_focus_spi": sl.isFocusWithoutRaiseAvailable,
            "skylight_auth_spi": sl.isAuthAvailable,
            "windowserver_connection_invalid": sl.windowServerConnectionInvalid,
            "active_snapshots": activeSnapshotCount(),
            "screen": screenInfoDict(),
            "fallback_tools": fallbackTools
        ]
    ]
}
