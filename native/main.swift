import Foundation
import Darwin
import Cocoa
import ApplicationServices
import CoreGraphics

// MARK: - Unified Command Dispatch

func handleRequest(_ req: [String: Any], batchDepth: Int = 0) -> [String: Any] {
    let t0 = nowMicros()
    pumpRunLoop()
    let cmd = req["cmd"] as? String ?? ""
    let args = req["args"] as? [String: Any] ?? [:]

    if cmd == "batch" {
        if batchDepth > 0 {
            return [
                "ok": false,
                "cmd": "batch",
                "latency_us": Int(nowMicros() &- t0),
                "error": ["code": "BAD_ARGS", "message": "nested batch ops are not allowed"]
            ]
        }
        guard let ops = args["ops"] as? [[String: Any]], !ops.isEmpty else {
            return [
                "ok": false,
                "cmd": "batch",
                "latency_us": Int(nowMicros() &- t0),
                "error": ["code": "BAD_ARGS", "message": "ops must be a non-empty array for batch"]
            ]
        }
        var results: [[String: Any]] = []
        results.reserveCapacity(ops.count)
        var allOK = true
        for op in ops {
            let res = handleRequest(op, batchDepth: batchDepth + 1)
            if (res["ok"] as? Bool) != true { allOK = false }
            results.append(res)
        }
        return [
            "ok": allOK,
            "cmd": "batch",
            "method": "batch",
            "latency_us": Int(nowMicros() &- t0),
            "result": ["count": results.count, "results": results]
        ]
    }

    do {
        let out = try runCommand(cmd, args)
        var resp: [String: Any] = [
            "ok": true,
            "cmd": cmd,
            "latency_us": Int(nowMicros() &- t0)
        ]
        if let m = out["method"] { resp["method"] = m }
        if let res = out["result"] { resp["result"] = res }
        return resp
    } catch let e as DriverError {
        var err: [String: Any] = ["code": e.code, "message": e.message]
        if let r = e.remediation { err["remediation"] = r }
        if let d = e.detail { err["detail"] = d }
        return [
            "ok": false,
            "cmd": cmd,
            "latency_us": Int(nowMicros() &- t0),
            "error": err
        ]
    } catch {
        return [
            "ok": false,
            "cmd": cmd,
            "latency_us": Int(nowMicros() &- t0),
            "error": ["code": "INTERNAL", "message": "\(error)"]
        ]
    }
}

func runCommand(_ cmd: String, _ args: [String: Any]) throws -> [String: Any] {
    switch cmd {
    // MARK: Health & Lifecycle
    case "ping":
        return handlePing()

    case "version":
        return ["method": "version", "result": ["version": ENGINE_VERSION]]

    case "doctor":
        return handleDoctor()

    case "sleep":
        let ms = clampedInt(numVal(args["ms"]), min: 0, max: 5000)
        usleep(useconds_t(ms * 1000))
        return ["method": "sleep", "result": ["ms": ms]]

    case "shutdown":
        return ["method": "shutdown", "result": ["bye": true]]

    // MARK: Foreground Global HID Input
    case "text.set":
        let text = args["text"] as? String ?? ""
        return try foregroundTextSet(text)

    case "text.type":
        let text = args["text"] as? String ?? ""
        try requirePostEventAccess("text.type")
        typeGlobalUnicode(text)
        return ["method": "cgevent.unicode", "result": ["chars": text.count]]

    case "key.press":
        guard let combo = strVal(args["combo"]) else {
            throw DriverError("BAD_ARGS", "combo is required for key.press")
        }
        let count = max(1, min(20, intVal(args["count"], default: 1)))
        try requirePostEventAccess("key.press")
        try postGlobalKeyCombo(combo, count: count)
        return ["method": "cgevent.key", "result": ["combo": combo, "count": count]]

    case "key.down":
        guard let combo = strVal(args["combo"]) else {
            throw DriverError("BAD_ARGS", "combo is required for key.down")
        }
        try requirePostEventAccess("key.down")
        let parsed = try parseKeyCombo(combo, layout: readCurrentKeyLayout())
        postGlobalCGKey(parsed.keyCode, parsed.flags, down: true)
        return ["method": "cgevent.keyDown", "result": ["combo": combo]]

    case "key.up":
        guard let combo = strVal(args["combo"]) else {
            throw DriverError("BAD_ARGS", "combo is required for key.up")
        }
        try requirePostEventAccess("key.up")
        let parsed = try parseKeyCombo(combo, layout: readCurrentKeyLayout())
        let isStandaloneMod = modifierKeyAndFlag(combo) != nil
        postGlobalCGKey(parsed.keyCode, isStandaloneMod ? [] : pidKeyUpFlags(parsed.flags), down: false)
        return ["method": "cgevent.keyUp", "result": ["combo": combo]]

    case "mouse.move":
        guard let xVal = optDouble(args["x"]), let yVal = optDouble(args["y"]) else {
            throw DriverError("BAD_ARGS", "x and y are required for mouse.move")
        }
        let p = CGPoint(x: xVal, y: yVal)
        try requirePostEventAccess("mouse.move")
        postGlobalMouse(.mouseMoved, p)
        return ["method": "cgevent.mouseMoved", "result": ["x": Double(p.x), "y": Double(p.y)]]

    case "mouse.click":
        guard let xVal = optDouble(args["x"]), let yVal = optDouble(args["y"]) else {
            throw DriverError("BAD_ARGS", "x and y are required for mouse.click")
        }
        try requirePostEventAccess("mouse.click")
        let p = CGPoint(x: xVal, y: yVal)
        let buttonName = (strVal(args["button"]) ?? "left").lowercased()
        guard ["left", "right", "middle"].contains(buttonName) else {
            throw DriverError("BAD_ARGS", "button must be one of left, right, middle")
        }
        let button = cgMouseButton(buttonName)
        let count = max(1, min(3, intVal(args["count"], default: 1)))
        let types = cgMouseTypes(button)
        postGlobalMouse(.mouseMoved, p, button: button)
        for i in 1...count {
            postGlobalMouse(types.down, p, button: button, clickState: Int64(i))
            usleep(20_000)
            postGlobalMouse(types.up, p, button: button, clickState: Int64(i))
            if i < count { usleep(55_000) }
        }
        return [
            "method": "cgevent.mouseClick",
            "result": ["x": Double(p.x), "y": Double(p.y), "button": buttonName, "count": count]
        ]

    case "mouse.drag":
        guard let fx = optDouble(args["from_x"]), let fy = optDouble(args["from_y"]),
              let tx = optDouble(args["to_x"]), let ty = optDouble(args["to_y"]) else {
            throw DriverError("BAD_ARGS", "from_x, from_y, to_x, to_y are required for mouse.drag")
        }
        try requirePostEventAccess("mouse.drag")
        let buttonName = (strVal(args["button"]) ?? "left").lowercased()
        guard ["left", "right", "middle"].contains(buttonName) else {
            throw DriverError("BAD_ARGS", "button must be one of left, right, middle")
        }
        let button = cgMouseButton(buttonName)
        let types = cgMouseTypes(button)
        let from = CGPoint(x: fx, y: fy)
        let to = CGPoint(x: tx, y: ty)
        let duration = max(0, min(2000, intVal(args["duration_ms"], default: 160)))
        let steps = max(2, min(60, duration / 8 == 0 ? 2 : duration / 8))
        postGlobalMouse(.mouseMoved, from, button: button)
        postGlobalMouse(types.down, from, button: button)
        for i in 1...steps {
            let t = CGFloat(i) / CGFloat(steps)
            let p = CGPoint(x: from.x + (to.x - from.x) * t, y: from.y + (to.y - from.y) * t)
            postGlobalMouse(types.dragged, p, button: button)
            usleep(useconds_t(max(1, duration / steps)) * 1000)
        }
        postGlobalMouse(types.up, to, button: button)
        return [
            "method": "cgevent.mouseDrag",
            "result": [
                "from": ["x": Double(from.x), "y": Double(from.y)],
                "to": ["x": Double(to.x), "y": Double(to.y)],
                "button": buttonName,
                "duration_ms": duration
            ]
        ]

    case "mouse.scroll":
        guard let dyOpt = optDouble(args["dy"]) else {
            throw DriverError("BAD_ARGS", "dy is required for mouse.scroll")
        }
        try requirePostEventAccess("mouse.scroll")
        let dy = clampedInt32(dyOpt, min: -1000, max: 1000)
        let dx = clampedInt32(optDouble(args["dx"]) ?? 0, min: -1000, max: 1000)
        let src = CGEventSource(stateID: .hidSystemState)
        if let e = CGEvent(scrollWheelEvent2Source: src, units: .line, wheelCount: 2, wheel1: dy, wheel2: dx, wheel3: 0) {
            e.post(tap: .cghidEventTap)
        }
        return ["method": "cgevent.scroll", "result": ["dy": Int(dy), "dx": Int(dx)]]

    // MARK: Apps, Windows, Menus & System
    case "app.open":
        return try handleAppOpen(args)

    case "app.activate":
        return try handleAppActivate(args)

    case "app.quit":
        return try handleAppQuit(args)

    case "app.list":
        return handleAppList()

    case "app.frontmost":
        return try handleAppFrontmost()

    case "workspace.state":
        return handleWorkspaceState()

    case "window.list":
        return listCGWindows(args)

    case "window.list.ax":
        return try listAXWindows(args, method: "ax.windowList")

    case "window.action":
        let action = args["action"] as? String ?? ""
        return try windowAction(action, args)

    case "browser.open", "url.open":
        return try handleBrowserOpen(args)

    case "spotlight.open":
        return try handleSpotlightOpen(args)

    case "clipboard.get":
        let text = pasteboardString() ?? ""
        return ["method": "nspasteboard.get", "result": ["text": text, "chars": text.count]]

    case "clipboard.set":
        let text = args["text"] as? String ?? ""
        let count = setPasteboardString(text)
        return ["method": "nspasteboard.set", "result": ["chars": text.count, "change_count": count]]

    case "settings.read":
        return try handleSettingsRead(args)

    case "settings.write":
        return try handleSettingsWrite(args)

    case "settings.delete":
        return try handleSettingsDelete(args)

    case "menu.click":
        return try menuClick(args)

    case "shortcut.list":
        return try handleShortcutList()

    case "shortcut.run":
        return try handleShortcutRun(args)

    case "screen.info":
        return ["method": "coreGraphics.screen", "result": screenInfoDict()]

    case "ax.info":
        return try handleAXInfo(args)

    case "ax.prompt":
        return handleAXPrompt()

    // MARK: Accessibility Tree Inspection, Element Tokens & Capture
    case "ax.windows":
        return try listAXWindows(args, method: "ax.windows")

    case "ax.snapshot", "ax.find":
        return try handleSnapshotOrFind(cmd: cmd, args: args)

    case "ax.act":
        return try handleElementAction(args)

    case "capture":
        return try handleCaptureCommand(args)

    // MARK: SkyLight Background Input & Cursor Preservation
    case "bg.click":
        guard let xVal = optDouble(args["x"]), let yVal = optDouble(args["y"]) else {
            throw DriverError("BAD_ARGS", "x and y are required for bg.click")
        }
        let button = (strVal(args["button"]) ?? "left").lowercased()
        guard ["left", "right", "middle"].contains(button) else {
            throw DriverError("BAD_ARGS", "button must be one of left, right, middle")
        }
        let count = intVal(args["count"], default: 1)
        let mods = (args["modifiers"] as? [String]) ?? []
        let sendPrimer = boolVal(args["primer"], default: true)
        let pt = CGPoint(x: xVal, y: yVal)
        let target = try resolveBackgroundTarget(args, hitTestPoint: pt, requireWindow: false)
        let res = try performBackgroundClick(target: target, point: pt, button: button, count: count, modifiers: mods, sendPrimer: sendPrimer)
        return ["method": "skylight.bg.click", "result": res]

    case "bg.move":
        guard let xVal = optDouble(args["x"]), let yVal = optDouble(args["y"]) else {
            throw DriverError("BAD_ARGS", "x and y are required for bg.move")
        }
        let revealAlt = boolVal(args["reveal_alternate_ui"], default: true)
        let pt = CGPoint(x: xVal, y: yVal)
        let target = try resolveBackgroundTarget(args, hitTestPoint: pt, requireWindow: false)
        let res = try performBackgroundMove(target: target, point: pt, revealAlternateUI: revealAlt)
        return ["method": "skylight.bg.move", "result": res]

    case "bg.drag":
        guard let fx = optDouble(args["from_x"]), let fy = optDouble(args["from_y"]),
              let tx = optDouble(args["to_x"]), let ty = optDouble(args["to_y"]) else {
            throw DriverError("BAD_ARGS", "from_x, from_y, to_x, to_y are required for bg.drag")
        }
        let button = (strVal(args["button"]) ?? "left").lowercased()
        guard ["left", "right", "middle"].contains(button) else {
            throw DriverError("BAD_ARGS", "button must be one of left, right, middle")
        }
        let dur = intVal(args["duration_ms"], default: 160)
        let steps = optInt(args["steps"])
        let mods = (args["modifiers"] as? [String]) ?? []
        let fromPt = CGPoint(x: fx, y: fy)
        let toPt = CGPoint(x: tx, y: ty)
        let target = try resolveBackgroundTarget(args, hitTestPoint: fromPt, requireWindow: false)
        let res = try performBackgroundDrag(target: target, from: fromPt, to: toPt, button: button, durationMs: dur, stepsArg: steps, modifiers: mods)
        return ["method": "skylight.bg.drag", "result": res]

    case "bg.scroll":
        guard let dyOpt = optDouble(args["dy"]) else {
            throw DriverError("BAD_ARGS", "dy is required for bg.scroll")
        }
        let dyVal = clampedInt(dyOpt, min: -100, max: 100)
        let dxVal = clampedInt(optDouble(args["dx"]) ?? 0, min: -100, max: 100)
        let ticks = intVal(args["ticks"], default: 1)
        let explicitX = optDouble(args["x"])
        let explicitY = optDouble(args["y"])
        let explicitPt: CGPoint? = (explicitX != nil && explicitY != nil) ? CGPoint(x: explicitX!, y: explicitY!) : nil
        let target = try resolveBackgroundTarget(args, hitTestPoint: explicitPt, requireWindow: false)
        let scrollPt: CGPoint
        if let p = explicitPt {
            scrollPt = p
        } else if let b = target.windowBounds {
            scrollPt = CGPoint(x: b.midX, y: b.midY)
        } else {
            throw DriverError("BAD_ARGS", "bg.scroll needs x/y or a target window with known bounds")
        }
        let res = try performBackgroundScroll(target: target, point: scrollPt, dy: dyVal, dx: dxVal, ticks: ticks)
        return ["method": "skylight.bg.scroll", "result": res]

    case "bg.key":
        guard let combo = strVal(args["combo"]) else {
            throw DriverError("BAD_ARGS", "combo is required for bg.key")
        }
        let mode = (strVal(args["mode"]) ?? "press").lowercased()
        guard ["press", "down", "up"].contains(mode) else {
            throw DriverError("BAD_ARGS", "mode must be one of press, down, up")
        }
        let count = intVal(args["count"], default: 1)
        let noAuth = boolVal(args["no_auth"], default: false)
        let target = try resolveBackgroundTarget(args, hitTestPoint: nil, requireWindow: false)
        let res = try performBackgroundKey(target: target, combo: combo, mode: mode, count: count, noAuth: noAuth)
        return ["method": "skylight.bg.key", "result": res]

    case "bg.type":
        guard let text = args["text"] as? String else {
            throw DriverError("BAD_ARGS", "text is required for bg.type")
        }
        let delayMs = intVal(args["delay_ms"], default: 0)
        let noAuth = boolVal(args["no_auth"], default: false)
        let target = try resolveBackgroundTarget(args, hitTestPoint: nil, requireWindow: false)
        let res = try performBackgroundType(target: target, text: text, delayMs: delayMs, noAuth: noAuth)
        return ["method": "skylight.bg.type", "result": res]

    case "bg.text_set":
        return try performBackgroundTextSet(args)

    case "cursor.pos":
        guard let loc = CGEvent(source: nil)?.location else {
            throw DriverError("CURSOR_ERROR", "could not read hardware cursor position")
        }
        return [
            "method": "cgEvent.cursor",
            "result": ["x": Double(loc.x), "y": Double(loc.y)]
        ]

    case "cursor.restore":
        guard let xVal = optDouble(args["x"]), let yVal = optDouble(args["y"]) else {
            throw DriverError("BAD_ARGS", "x and y are required for cursor.restore")
        }
        let pt = CGPoint(x: xVal, y: yVal)
        let err = CGWarpMouseCursorPosition(pt)
        CGAssociateMouseAndMouseCursorPosition(boolean_t(1))
        guard err == .success else {
            throw DriverError("CURSOR_RESTORE_FAILED", "CGWarpMouseCursorPosition failed (\(err.rawValue))")
        }
        return [
            "method": "cgDisplay.warpRestore",
            "result": ["x": xVal, "y": yVal, "restored": true]
        ]

    default:
        throw DriverError("UNKNOWN_COMMAND", "unknown command '\(cmd)'")
    }
}

// MARK: - Main NDJSON Loop

setbuf(stdout, nil)
setbuf(stderr, nil)

if CommandLine.arguments.contains("--version") {
    print("antigravity-macos-driver \(ENGINE_VERSION)")
    exit(0)
}

if CommandLine.arguments.contains("--self-test") {
    runSelfTests()
}

// Initialize headless AppKit application (no Dock icon, no focus steal) so
// CFRunLoopRunInMode keeps NSWorkspace.shared.runningApplications and
// frontmostApplication continuously live across app launches and switches.
let headlessApp = NSApplication.shared
headlessApp.setActivationPolicy(.prohibited)
pumpRunLoop()

while let line = readLine(strippingNewline: true) {
    let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
    if trimmed.isEmpty { continue }
    guard let data = trimmed.data(using: .utf8),
          let req = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
        print(jsonLine(["ok": false, "error": ["code": "BAD_REQUEST", "message": "invalid JSON line"]]))
        continue
    }
    let resp = handleRequest(req)
    print(jsonLine(resp))
    if (req["cmd"] as? String) == "shutdown" {
        break
    }
}
