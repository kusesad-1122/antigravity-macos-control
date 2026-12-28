import Foundation
import Darwin
import Cocoa
import ApplicationServices
import CoreGraphics

// MARK: - Unified Command Dispatch

func handleRequest(_ req: [String: Any], batchDepth: Int = 0) -> [String: Any] {
    let t0 = nowMicros()
    let cmd = req["cmd"] as? String ?? ""
    let args = req["args"] as? [String: Any] ?? [:]

    if cmd == "batch" {
        if batchDepth > 0 {
            return ["ok": false, "cmd": "batch", "latency_us": Int(nowMicros() &- t0), "error": ["code": "BAD_ARGS", "message": "nested batch ops are not allowed"]]
        }
        guard let ops = args["ops"] as? [[String: Any]], !ops.isEmpty else {
            return ["ok": false, "cmd": "batch", "latency_us": Int(nowMicros() &- t0), "error": ["code": "BAD_ARGS", "message": "ops must be a non-empty array for batch"]]
        }
        var results: [[String: Any]] = []
        results.reserveCapacity(ops.count)
        var allOK = true
        for op in ops {
            let res = handleRequest(op, batchDepth: batchDepth + 1)
            if (res["ok"] as? Bool) != true { allOK = false }
            results.append(res)
        }
        return ["ok": allOK, "cmd": "batch", "method": "batch", "latency_us": Int(nowMicros() &- t0), "result": ["count": results.count, "results": results]]
    }

    do {
        let out = try runCommand(cmd, args)
        var resp: [String: Any] = ["ok": true, "cmd": cmd, "latency_us": Int(nowMicros() &- t0)]
        if let m = out["method"] { resp["method"] = m }
        if let res = out["result"] { resp["result"] = res }
        return resp
    } catch let e as DriverError {
        var err: [String: Any] = ["code": e.code, "message": e.message]
        if let r = e.remediation { err["remediation"] = r }
        if let d = e.detail { err["detail"] = d }
        return ["ok": false, "cmd": cmd, "latency_us": Int(nowMicros() &- t0), "error": err]
    } catch {
        return ["ok": false, "cmd": cmd, "latency_us": Int(nowMicros() &- t0), "error": ["code": "INTERNAL", "message": "\(error)"]]
    }
}

func runCommand(_ cmd: String, _ args: [String: Any]) throws -> [String: Any] {
    switch cmd {
    case "ping": return handlePing()
    case "version": return ["method": "version", "result": ["version": ENGINE_VERSION]]
    case "doctor": return handleDoctor()
    case "shutdown": return ["method": "shutdown", "result": ["bye": true]]
    case "sleep":
        let ms = clampedInt(numVal(args["ms"]), min: 0, max: 5000)
        if ms > 0 { usleep(useconds_t(ms * 1000)) }
        return ["method": "sleep", "result": ["ms": ms]]

    // Foreground Global HID
    case "text.set":
        return try foregroundTextSet(args["text"] as? String ?? "")
    case "text.type":
        let text = args["text"] as? String ?? ""
        try requirePostEventAccess("text.type")
        typeGlobalUnicode(text)
        return ["method": "cgevent.unicode", "result": ["chars": text.count]]
    case "key.press", "key.down", "key.up":
        guard let combo = strVal(args["combo"]) else { throw DriverError("BAD_ARGS", "combo is required for \(cmd)") }
        try requirePostEventAccess(cmd)
        if cmd == "key.press" {
            let count = max(1, min(20, intVal(args["count"], default: 1)))
            try postGlobalKeyCombo(combo, count: count)
            return ["method": "cgevent.key", "result": ["combo": combo, "count": count]]
        }
        let parsed = try parseKeyCombo(combo, layout: readCurrentKeyLayout())
        let down = (cmd == "key.down")
        let flags = down ? parsed.flags : (modifierKeyAndFlag(combo) != nil ? [] : pidKeyUpFlags(parsed.flags))
        postGlobalCGKey(parsed.keyCode, flags, down: down)
        return ["method": down ? "cgevent.keyDown" : "cgevent.keyUp", "result": ["combo": combo]]
    case "mouse.move":
        guard let x = optDouble(args["x"]), let y = optDouble(args["y"]) else { throw DriverError("BAD_ARGS", "x and y are required for mouse.move") }
        try requirePostEventAccess("mouse.move")
        postGlobalMouse(.mouseMoved, CGPoint(x: x, y: y))
        return ["method": "cgevent.mouseMoved", "result": ["x": x, "y": y]]
    case "mouse.click":
        guard let x = optDouble(args["x"]), let y = optDouble(args["y"]) else { throw DriverError("BAD_ARGS", "x and y are required for mouse.click") }
        try requirePostEventAccess("mouse.click")
        let buttonName = (strVal(args["button"]) ?? "left").lowercased()
        let spec = try mouseButtonSpec(buttonName)
        let p = CGPoint(x: x, y: y), count = max(1, min(3, intVal(args["count"], default: 1)))
        postGlobalMouse(.mouseMoved, p, button: spec.cgButton)
        for i in 1...count {
            postGlobalMouse(spec.down, p, button: spec.cgButton, clickState: Int64(i)); usleep(15_000)
            postGlobalMouse(spec.up, p, button: spec.cgButton, clickState: Int64(i))
            if i < count { usleep(45_000) }
        }
        return ["method": "cgevent.mouseClick", "result": ["x": x, "y": y, "button": buttonName, "count": count]]
    case "mouse.drag":
        guard let fx = optDouble(args["from_x"]), let fy = optDouble(args["from_y"]),
              let tx = optDouble(args["to_x"]), let ty = optDouble(args["to_y"]) else {
            throw DriverError("BAD_ARGS", "from_x, from_y, to_x, to_y are required for mouse.drag")
        }
        try requirePostEventAccess("mouse.drag")
        let buttonName = (strVal(args["button"]) ?? "left").lowercased()
        let spec = try mouseButtonSpec(buttonName)
        let from = CGPoint(x: fx, y: fy), to = CGPoint(x: tx, y: ty)
        let dur = max(0, min(2000, intVal(args["duration_ms"], default: 160)))
        let steps = max(2, min(60, dur / 8 == 0 ? 2 : dur / 8))
        postGlobalMouse(.mouseMoved, from, button: spec.cgButton)
        postGlobalMouse(spec.down, from, button: spec.cgButton)
        for i in 1...steps {
            let t = CGFloat(i) / CGFloat(steps)
            postGlobalMouse(spec.dragged, CGPoint(x: from.x + (to.x - from.x) * t, y: from.y + (to.y - from.y) * t), button: spec.cgButton)
            usleep(useconds_t(max(1, dur / steps)) * 1000)
        }
        postGlobalMouse(spec.up, to, button: spec.cgButton)
        return ["method": "cgevent.mouseDrag", "result": ["from": ["x": fx, "y": fy], "to": ["x": tx, "y": ty], "button": buttonName, "duration_ms": dur]]
    case "mouse.scroll":
        guard let dyOpt = optDouble(args["dy"]) else { throw DriverError("BAD_ARGS", "dy is required for mouse.scroll") }
        try requirePostEventAccess("mouse.scroll")
        let dy = clampedInt32(dyOpt, min: -1000, max: 1000), dx = clampedInt32(optDouble(args["dx"]) ?? 0, min: -1000, max: 1000)
        CGEvent(scrollWheelEvent2Source: CGEventSource(stateID: .hidSystemState), units: .line, wheelCount: 2, wheel1: dy, wheel2: dx, wheel3: 0)?.post(tap: .cghidEventTap)
        return ["method": "cgevent.scroll", "result": ["dy": Int(dy), "dx": Int(dx)]]

    // Apps, Windows, System & Inspection
    case "app.open": return try handleAppOpen(args)
    case "app.activate": return try handleAppActivate(args)
    case "app.quit": return try handleAppQuit(args)
    case "app.list": return handleAppList()
    case "app.frontmost": return try handleAppFrontmost()
    case "workspace.state": return handleWorkspaceState()
    case "window.list": return listCGWindows(args)
    case "window.list.ax": return try listAXWindows(args, method: "ax.windowList")
    case "window.action": return try windowAction(args["action"] as? String ?? "", args)
    case "browser.open", "url.open": return try handleBrowserOpen(args)
    case "spotlight.open": return try handleSpotlightOpen(args)
    case "clipboard.get":
        let text = pasteboardString() ?? ""
        return ["method": "nspasteboard.get", "result": ["text": text, "chars": text.count]]
    case "clipboard.set":
        let text = args["text"] as? String ?? ""
        return ["method": "nspasteboard.set", "result": ["chars": text.count, "change_count": setPasteboardString(text)]]
    case "settings.read": return try handleSettings("read", args)
    case "settings.write": return try handleSettings("write", args)
    case "settings.delete": return try handleSettings("delete", args)
    case "menu.click": return try menuClick(args)
    case "shortcut.list": return try handleShortcutList()
    case "shortcut.run": return try handleShortcutRun(args)
    case "screen.info": return ["method": "coreGraphics.screen", "result": screenInfoDict()]
    case "ax.info": return try handleAXInfo(args)
    case "ax.prompt": return handleAXPrompt()
    case "ax.windows": return try listAXWindows(args, method: "ax.windows")
    case "ax.snapshot", "ax.find": return try handleSnapshotOrFind(cmd: cmd, args: args)
    case "ax.focused": return try handleAXFocused(args)
    case "ax.act": return try handleElementAction(args)
    case "ax.act_locator": return try handleElementActionByLocator(args)
    case "capture": return try handleCaptureCommand(args)
    case "overlay.pulse": return try handleOverlayPulse(args)
    case "overlay.cursor": return try handleOverlayCursor(args)
    case "overlay.config": return handleOverlayConfig(args)

    // SkyLight Background Input & Cursor Preservation
    case "bg.click":
        guard let x = optDouble(args["x"]), let y = optDouble(args["y"]) else { throw DriverError("BAD_ARGS", "x and y are required for bg.click") }
        let btn = (strVal(args["button"]) ?? "left").lowercased()
        let pt = CGPoint(x: x, y: y)
        let target = try resolveBackgroundTarget(args, hitTestPoint: pt)
        return ["method": "skylight.bg.click", "result": try performBackgroundClick(target: target, point: pt, button: btn, count: intVal(args["count"], default: 1), modifiers: (args["modifiers"] as? [String]) ?? [], sendPrimer: boolVal(args["primer"], default: true))]
    case "bg.move":
        guard let x = optDouble(args["x"]), let y = optDouble(args["y"]) else { throw DriverError("BAD_ARGS", "x and y are required for bg.move") }
        let pt = CGPoint(x: x, y: y)
        let target = try resolveBackgroundTarget(args, hitTestPoint: pt)
        return ["method": "skylight.bg.move", "result": try performBackgroundMove(target: target, point: pt, revealAlternateUI: boolVal(args["reveal_alternate_ui"], default: true))]
    case "bg.drag":
        guard let fx = optDouble(args["from_x"]), let fy = optDouble(args["from_y"]), let tx = optDouble(args["to_x"]), let ty = optDouble(args["to_y"]) else {
            throw DriverError("BAD_ARGS", "from_x, from_y, to_x, to_y are required for bg.drag")
        }
        let fromPt = CGPoint(x: fx, y: fy), toPt = CGPoint(x: tx, y: ty)
        let target = try resolveBackgroundTarget(args, hitTestPoint: fromPt)
        return ["method": "skylight.bg.drag", "result": try performBackgroundDrag(target: target, from: fromPt, to: toPt, button: (strVal(args["button"]) ?? "left").lowercased(), durationMs: intVal(args["duration_ms"], default: 160), stepsArg: optInt(args["steps"]), modifiers: (args["modifiers"] as? [String]) ?? [])]
    case "bg.scroll":
        guard let dyOpt = optDouble(args["dy"]) else { throw DriverError("BAD_ARGS", "dy is required for bg.scroll") }
        let explicitPt = optDouble(args["x"]).flatMap { x in optDouble(args["y"]).map { CGPoint(x: x, y: $0) } }
        let target = try resolveBackgroundTarget(args, hitTestPoint: explicitPt)
        guard let pt = explicitPt ?? target.windowBounds.map({ CGPoint(x: $0.midX, y: $0.midY) }) else {
            throw DriverError("BAD_ARGS", "bg.scroll needs x/y or a target window with known bounds")
        }
        return ["method": "skylight.bg.scroll", "result": try performBackgroundScroll(target: target, point: pt, dy: clampedInt(dyOpt, min: -100, max: 100), dx: clampedInt(optDouble(args["dx"]) ?? 0, min: -100, max: 100), ticks: intVal(args["ticks"], default: 1))]
    case "bg.key":
        guard let combo = strVal(args["combo"]) else { throw DriverError("BAD_ARGS", "combo is required for bg.key") }
        let mode = (strVal(args["mode"]) ?? "press").lowercased()
        guard ["press", "down", "up"].contains(mode) else { throw DriverError("BAD_ARGS", "mode must be one of press, down, up") }
        let target = try resolveBackgroundTarget(args)
        return ["method": "skylight.bg.key", "result": try performBackgroundKey(target: target, combo: combo, mode: mode, count: intVal(args["count"], default: 1), noAuth: boolVal(args["no_auth"], default: false))]
    case "bg.type":
        guard let text = args["text"] as? String else { throw DriverError("BAD_ARGS", "text is required for bg.type") }
        let target = try resolveBackgroundTarget(args)
        return ["method": "skylight.bg.type", "result": try performBackgroundType(target: target, text: text, delayMs: intVal(args["delay_ms"], default: 0), noAuth: boolVal(args["no_auth"], default: false))]
    case "bg.text_set": return try performBackgroundTextSet(args)
    case "cursor.pos":
        guard let loc = CGEvent(source: nil)?.location else { throw DriverError("CURSOR_ERROR", "could not read hardware cursor position") }
        return ["method": "cgEvent.cursor", "result": ["x": Double(loc.x), "y": Double(loc.y)]]
    case "cursor.restore":
        guard let x = optDouble(args["x"]), let y = optDouble(args["y"]) else { throw DriverError("BAD_ARGS", "x and y are required for cursor.restore") }
        let err = CGWarpMouseCursorPosition(CGPoint(x: x, y: y))
        CGAssociateMouseAndMouseCursorPosition(boolean_t(1))
        guard err == .success else { throw DriverError("CURSOR_RESTORE_FAILED", "CGWarpMouseCursorPosition failed (\(err.rawValue))") }
        return ["method": "cgDisplay.warpRestore", "result": ["x": x, "y": y, "restored": true]]
    default:
        throw DriverError("UNKNOWN_COMMAND", "unknown command '\(cmd)'")
    }
}

// MARK: - Main NDJSON Loop (Buffered C getline + Per-Request AutoreleasePool)

if CommandLine.arguments.contains("--version") {
    print("antigravity-macos-driver \(ENGINE_VERSION)")
    exit(0)
}
if CommandLine.arguments.contains("--self-test") {
    runSelfTests()
}

let headlessApp = NSApplication.shared
headlessApp.setActivationPolicy(.prohibited)
pumpRunLoop()

DispatchQueue.global(qos: .userInteractive).async {
    var linePtr: UnsafeMutablePointer<CChar>? = nil
    var lineCap: Int = 0
    defer { free(linePtr) }

    while true {
        let n = getline(&linePtr, &lineCap, stdin)
        if n < 0 {
            DispatchQueue.main.async { fflush(stdout); exit(0) }
            return
        }
        if n == 0 { continue }
        guard let base = linePtr else { continue }
        if n > 16 * 1024 * 1024 {
            DispatchQueue.main.async {
                writeJsonLine(["ok": false, "error": ["code": "BAD_REQUEST", "message": "request line exceeds 16 MiB"]])
            }
            continue
        }
        var len = n
        while len > 0 && (base[len - 1] == 0x0A || base[len - 1] == 0x0D || base[len - 1] == 0x20 || base[len - 1] == 0x09) { len -= 1 }
        var start = 0
        while start < len && (base[start] == 0x20 || base[start] == 0x09) { start += 1 }
        if start >= len { continue }
        let data = Data(bytes: base.advanced(by: start), count: len - start)
        guard let req = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            DispatchQueue.main.sync { writeJsonLine(["ok": false, "error": ["code": "BAD_REQUEST", "message": "invalid JSON line"]]) }
            continue
        }
        let reqCmd = req["cmd"] as? String ?? ""
        let reqArgs = req["args"] as? [String: Any] ?? [:]

        // Run capture off the main thread to avoid macOS 26 SLSHWCaptureDesktopProxying
        // / ScreenCaptureKit main-queue deadlock while keeping AX/AppKit state serialized on main.
        if reqCmd == "capture" {
            let t0 = nowMicros()
            var plan: CaptureTargetPlan? = nil
            var planErr: [String: Any]? = nil
            DispatchQueue.main.sync {
                autoreleasepool {
                    do { plan = try resolveCaptureTargetPlan(reqArgs) }
                    catch let e as DriverError {
                        var err: [String: Any] = ["code": e.code, "message": e.message]
                        if let r = e.remediation { err["remediation"] = r }
                        if let d = e.detail { err["detail"] = d }
                        planErr = err
                    } catch { planErr = ["code": "INTERNAL", "message": "\(error)"] }
                }
            }
            if let err = planErr {
                writeJsonLine(["ok": false, "cmd": "capture", "latency_us": Int(nowMicros() &- t0), "error": err])
                continue
            }
            autoreleasepool {
                do {
                    let out = try executeCapturePlan(plan!)
                    var resp: [String: Any] = ["ok": true, "cmd": "capture", "latency_us": Int(nowMicros() &- t0)]
                    if let m = out["method"] { resp["method"] = m }
                    if let res = out["result"] { resp["result"] = res }
                    writeJsonLine(resp)
                } catch let e as DriverError {
                    var err: [String: Any] = ["code": e.code, "message": e.message]
                    if let r = e.remediation { err["remediation"] = r }
                    if let d = e.detail { err["detail"] = d }
                    writeJsonLine(["ok": false, "cmd": "capture", "latency_us": Int(nowMicros() &- t0), "error": err])
                } catch {
                    writeJsonLine(["ok": false, "cmd": "capture", "latency_us": Int(nowMicros() &- t0), "error": ["code": "INTERNAL", "message": "\(error)"]])
                }
            }
            continue
        }

        if (reqCmd == "ax.snapshot" || reqCmd == "ax.find") && boolVal(reqArgs["include_screenshot"], default: false) {
            let t0 = nowMicros()
            var strippedArgs = reqArgs
            strippedArgs["include_screenshot"] = false
            var resp: [String: Any] = [:]
            DispatchQueue.main.sync {
                autoreleasepool { resp = handleRequest(["cmd": reqCmd, "args": strippedArgs]) }
            }
            if (resp["ok"] as? Bool) == true, var result = resp["result"] as? [String: Any] {
                let winInfo = result["window"] as? [String: Any]
                let wid = optInt(winInfo?["window_id"])
                if let cw = wid, cw > 0 {
                    autoreleasepool {
                        do {
                            var cap = try captureImage(
                                windowId: cw, displayIndex: nil,
                                maxWidth: max(320, min(2560, intVal(reqArgs["max_width"], default: 1280))),
                                format: strVal(reqArgs["format"]) ?? "jpeg",
                                quality: numVal(reqArgs["quality"], default: 0.8)
                            )
                            if let f = winInfo?["frame"] { cap["logical_bounds"] = f }
                            result["screenshot"] = cap
                            resp["result"] = result
                        } catch let e as DriverError {
                            var err: [String: Any] = ["code": e.code, "message": e.message]
                            if let r = e.remediation { err["remediation"] = r }
                            resp = ["ok": false, "cmd": reqCmd, "latency_us": Int(nowMicros() &- t0), "error": err]
                        } catch {
                            resp = ["ok": false, "cmd": reqCmd, "latency_us": Int(nowMicros() &- t0), "error": ["code": "INTERNAL", "message": "\(error)"]]
                        }
                    }
                } else {
                    resp = ["ok": false, "cmd": reqCmd, "latency_us": Int(nowMicros() &- t0), "error": ["code": "CAPTURE_FAILED", "message": "target window has no capturable CGWindowID (e.g. Finder desktop surface); omit include_screenshot or target a standard window"]]
                }
                resp["latency_us"] = Int(nowMicros() &- t0)
            }
            writeJsonLine(resp)
            continue
        }

        DispatchQueue.main.sync {
            autoreleasepool {
                writeJsonLine(handleRequest(req))
                if reqCmd == "shutdown" { fflush(stdout); exit(0) }
            }
        }
    }
}

headlessApp.run()
