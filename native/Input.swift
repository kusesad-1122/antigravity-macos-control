import Foundation
import Darwin
import Cocoa
import Carbon
import ApplicationServices
import CoreGraphics

// MARK: - Keyboard Layout Cache & Combo Parsing

private let MODIFIER_MAP: [String: (CGKeyCode, CGEventFlags)] = [
    "cmd": (55, .maskCommand), "command": (55, .maskCommand), "super": (55, .maskCommand), "meta": (55, .maskCommand), "win": (55, .maskCommand),
    "shift": (56, .maskShift), "opt": (58, .maskAlternate), "option": (58, .maskAlternate), "alt": (58, .maskAlternate),
    "ctrl": (59, .maskControl), "control": (59, .maskControl), "fn": (63, .maskSecondaryFn)
]

private let KEY_ALIASES: [String: String] = [
    "pgdn": "pagedown", "pgdown": "pagedown", "pgup": "pageup", "arrowleft": "left", "leftarrow": "left",
    "arrowright": "right", "rightarrow": "right", "arrowup": "up", "uparrow": "up", "arrowdown": "down", "downarrow": "down",
    "forwarddelete": "forward_delete", "fwddelete": "forward_delete", "deleteforward": "forward_delete",
    "bksp": "backspace", "kpenter": "enter", "numpadenter": "enter"
]

private let KEY_CODES: [String: CGKeyCode] = [
    "return": 36, "enter": 36, "tab": 48, "space": 49, "delete": 51, "backspace": 51, "escape": 53, "esc": 53,
    "command": 55, "cmd": 55, "super": 55, "meta": 55, "win": 55, "shift": 56, "capslock": 57,
    "option": 58, "opt": 58, "alt": 58, "control": 59, "ctrl": 59, "fn": 63,
    "home": 115, "pageup": 116, "del": 117, "forward_delete": 117, "end": 119, "pagedown": 121,
    "left": 123, "right": 124, "down": 125, "up": 126,
    "f1": 122, "f2": 120, "f3": 99, "f4": 118, "f5": 96, "f6": 97, "f7": 98, "f8": 100, "f9": 101, "f10": 109, "f11": 103, "f12": 111,
    "a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7, "c": 8, "v": 9, "b": 11, "q": 12, "w": 13, "e": 14, "r": 15, "y": 16, "t": 17,
    "1": 18, "2": 19, "3": 20, "4": 21, "6": 22, "5": 23, "=": 24, "9": 25, "7": 26, "-": 27, "8": 28, "0": 29,
    "]": 30, "o": 31, "u": 32, "[": 33, "i": 34, "p": 35, "l": 37, "j": 38, "'": 39, "k": 40, ";": 41, "\\": 42, ",": 43, "/": 44, "n": 45, "m": 46, ".": 47, "`": 50
]

func modifierKeyAndFlag(_ raw: String) -> (CGKeyCode, CGEventFlags)? { MODIFIER_MAP[raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()] }

func parseModifierFlagsList(_ raw: [String]) -> (flags: CGEventFlags, keys: [(CGKeyCode, CGEventFlags)]) {
    var flags: CGEventFlags = [], keys: [(CGKeyCode, CGEventFlags)] = []
    for m in raw {
        if let (code, flag) = modifierKeyAndFlag(m), !keys.contains(where: { $0.0 == code }) { flags.insert(flag); keys.append((code, flag)) }
    }
    return (flags, keys)
}

func canonicalKeyName(_ raw: String) -> String {
    let lower = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    if lower.count < 2 { return lower }
    let compact = lower.filter { $0 != " " && $0 != "_" && $0 != "-" }
    return KEY_ALIASES[compact] ?? compact
}

func keyNameToCode(_ raw: String) -> CGKeyCode? { KEY_CODES[canonicalKeyName(raw)] }

struct KeyLayout: Equatable {
    let plain: [(CGKeyCode, Character)], command: [(CGKeyCode, Character)], control: [(CGKeyCode, Character)]
    init(plain: [(CGKeyCode, Character)], command: [(CGKeyCode, Character)], control: [(CGKeyCode, Character)]) {
        let named = Set(plain.compactMap { (c, ch) -> CGKeyCode? in ch.unicodeScalars.allSatisfy { $0.value < 0x20 || $0.value == 0x7F } ? c : nil })
        self.plain = plain; self.command = command; self.control = control.filter { !named.contains($0.0) }
    }
    static func == (l: KeyLayout, r: KeyLayout) -> Bool {
        func eq(_ a: [(CGKeyCode, Character)], _ b: [(CGKeyCode, Character)]) -> Bool { a.count == b.count && zip(a, b).allSatisfy { $0.0 == $1.0 && $0.1 == $1.1 } }
        return eq(l.plain, r.plain) && eq(l.command, r.command) && eq(l.control, r.control)
    }
}

private var cachedLayoutKey = "", cachedLayout: KeyLayout? = nil

func readCurrentKeyLayout() -> KeyLayout? {
    guard let src = TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue() ?? TISCopyCurrentASCIICapableKeyboardLayoutInputSource()?.takeRetainedValue() else { return nil }
    let kbdType = UInt32(LMGetKbdType())
    let idStr = TISGetInputSourceProperty(src, kTISPropertyInputSourceID).flatMap { unsafeBitCast($0, to: CFTypeRef.self) as? String } ?? ""
    let cacheKey = "\(idStr)#\(kbdType)"
    if !idStr.isEmpty && cacheKey == cachedLayoutKey, let hit = cachedLayout { return hit }

    var rawPtr = TISGetInputSourceProperty(src, kTISPropertyUnicodeKeyLayoutData)
    if rawPtr == nil, let ascii = TISCopyCurrentASCIICapableKeyboardLayoutInputSource()?.takeRetainedValue() {
        rawPtr = TISGetInputSourceProperty(ascii, kTISPropertyUnicodeKeyLayoutData)
    }
    guard let rawPtr = rawPtr, let bytes = CFDataGetBytePtr(unsafeBitCast(rawPtr, to: CFData.self)) else { return nil }
    let layoutPtr = UnsafeRawPointer(bytes).assumingMemoryBound(to: UCKeyboardLayout.self)

    func translate(_ kc: UInt16, _ mod: UInt32) -> Character? {
        var dead: UInt32 = 0, chars = [UniChar](repeating: 0, count: 4), len = 0
        let st = UCKeyTranslate(layoutPtr, kc, UInt16(kUCKeyActionDisplay), mod, kbdType, OptionBits(kUCKeyTranslateNoDeadKeysBit), &dead, chars.count, &len, &chars)
        return (st == noErr && len == 1) ? UnicodeScalar(chars[0]).map(Character.init) : nil
    }
    var plain: [(CGKeyCode, Character)] = [], cmd: [(CGKeyCode, Character)] = [], ctrl: [(CGKeyCode, Character)] = []
    for code: UInt16 in 0...50 {
        if let c = translate(code, 0) { plain.append((CGKeyCode(code), c)) }
        if let c = translate(code, 0x01) { cmd.append((CGKeyCode(code), c)) }
        if let c = translate(code, 0x10) { ctrl.append((CGKeyCode(code), c)) }
    }
    let result = KeyLayout(plain: plain, command: cmd, control: ctrl)
    if !idStr.isEmpty { cachedLayoutKey = cacheKey; cachedLayout = result }
    return result
}

func chordKeyCode(_ key: String, flags: CGEventFlags, layout: KeyLayout?) -> CGKeyCode? {
    let us = keyNameToCode(key), name = canonicalKeyName(key)
    guard name.count == 1, let ch = name.first, let layout = layout, !ch.isWhitespace, !ch.unicodeScalars.allSatisfy({ $0.value < 0x20 || $0.value == 0x7F }) else { return us }
    let wantLower = String(ch).lowercased()
    var ctrlTarget: Character? = nil
    let keys: [(CGKeyCode, Character)]
    if flags.contains(.maskCommand) { keys = layout.command }
    else if flags.contains(.maskControl) {
        if let a = wantLower.first?.asciiValue, a >= 97 && a <= 122 { ctrlTarget = Character(UnicodeScalar(a & 0x1F)) }
        keys = layout.control
    } else { keys = layout.plain }
    let matches = keys.compactMap { (c, t) -> CGKeyCode? in (String(t).lowercased() == wantLower || (ctrlTarget != nil && t == ctrlTarget!)) ? c : nil }
    if let usCode = us, matches.contains(usCode) { return usCode }
    return matches.first(where: { code in layout.plain.contains(where: { $0.0 == code && String($0.1).lowercased() == wantLower }) }) ?? matches.first ?? us
}

struct ParsedKeyCombo: Equatable { let keyCode: CGKeyCode, flags: CGEventFlags }

func parseKeyCombo(_ combo: String, layout: KeyLayout? = nil) throws -> ParsedKeyCombo {
    let trimmed = combo.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { throw DriverError("BAD_ARGS", "combo is required") }
    if trimmed == "+" || trimmed.lowercased() == "plus" { return ParsedKeyCombo(keyCode: chordKeyCode("=", flags: .maskShift, layout: layout) ?? 24, flags: .maskShift) }
    if trimmed.hasPrefix("+") || (trimmed.hasSuffix("+") && !trimmed.hasSuffix("++")) { throw DriverError("BAD_ARGS", "invalid key combo '\(combo)'") }
    var parts: [String]
    if trimmed.hasSuffix("++") {
        let p = String(trimmed.dropLast(2))
        guard !p.isEmpty && !p.hasSuffix("+") else { throw DriverError("BAD_ARGS", "invalid key combo '\(combo)'") }
        parts = p.split(separator: "+", omittingEmptySubsequences: false).map(String.init) + ["+"]
    } else {
        parts = trimmed.split(separator: "+", omittingEmptySubsequences: false).map(String.init)
    }
    guard !parts.isEmpty, !parts.contains(where: { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) else { throw DriverError("BAD_ARGS", "invalid key combo '\(combo)'") }

    var flags: CGEventFlags = []
    for mod in parts.dropLast() {
        guard let (_, f) = modifierKeyAndFlag(mod) else { throw DriverError("BAD_ARGS", "unknown modifier '\(mod)' in combo '\(combo)'") }
        flags.insert(f)
    }
    let keyPart = parts.last!
    if let (code, f) = modifierKeyAndFlag(keyPart) { flags.insert(f); return ParsedKeyCombo(keyCode: code, flags: flags) }
    if keyPart == "+" || keyPart.lowercased() == "plus" { flags.insert(.maskShift); return ParsedKeyCombo(keyCode: chordKeyCode("=", flags: flags, layout: layout) ?? 24, flags: flags) }
    guard let code = chordKeyCode(keyPart, flags: flags, layout: layout) else { throw DriverError("BAD_ARGS", "unknown key name '\(keyPart)' in combo '\(combo)'") }
    return ParsedKeyCombo(keyCode: code, flags: flags)
}

@inline(__always) func pidKeyUpFlags(_ flags: CGEventFlags) -> CGEventFlags { flags.subtracting(.maskCommand) }

enum TypingChunk: Equatable { case text(String), controlKey(CGKeyCode) }

func planTypingChunks(_ text: String, maxUtf16Units: Int = 16) -> [TypingChunk] {
    var chunks: [TypingChunk] = [], cur = "", curUnits = 0
    func flush() { if !cur.isEmpty { chunks.append(.text(cur)); cur = ""; curUnits = 0 } }
    let scalars = Array(text.unicodeScalars)
    var i = 0
    while i < scalars.count {
        let s = scalars[i]
        if s == "\r" || s == "\n" { flush(); chunks.append(.controlKey(36)); i += (s == "\r" && i + 1 < scalars.count && scalars[i + 1] == "\n") ? 2 : 1 }
        else if s == "\t" { flush(); chunks.append(.controlKey(48)); i += 1 }
        else {
            let u = s.utf16.count
            if curUnits + u > maxUtf16Units && !cur.isEmpty { flush() }
            cur.unicodeScalars.append(s); curUnits += u; i += 1
        }
    }
    flush(); return chunks
}

// MARK: - Unified Mouse Spec, Global HID & Pasteboard

struct MouseButtonSpec { let cgButton: CGMouseButton, down: CGEventType, dragged: CGEventType, up: CGEventType, number: Int64 }

func mouseButtonSpec(_ name: String) throws -> MouseButtonSpec {
    switch name.lowercased() {
    case "left": return MouseButtonSpec(cgButton: .left, down: .leftMouseDown, dragged: .leftMouseDragged, up: .leftMouseUp, number: 0)
    case "right": return MouseButtonSpec(cgButton: .right, down: .rightMouseDown, dragged: .rightMouseDragged, up: .rightMouseUp, number: 1)
    case "middle", "center": return MouseButtonSpec(cgButton: .center, down: .otherMouseDown, dragged: .otherMouseDragged, up: .otherMouseUp, number: 2)
    default: throw DriverError("BAD_ARGS", "button must be one of left, right, middle")
    }
}

func postGlobalCGKey(_ code: CGKeyCode, _ flags: CGEventFlags, down: Bool) {
    guard let e = CGEvent(keyboardEventSource: CGEventSource(stateID: .hidSystemState), virtualKey: code, keyDown: down) else { return }
    e.flags = flags; e.post(tap: .cghidEventTap)
}

func postGlobalKeyCombo(_ combo: String, count: Int = 1) throws {
    let parsed = try parseKeyCombo(combo, layout: readCurrentKeyLayout())
    let standalone = modifierKeyAndFlag(combo) != nil, reps = max(1, min(20, count))
    for i in 0..<reps {
        postGlobalCGKey(parsed.keyCode, parsed.flags, down: true); usleep(6_000)
        postGlobalCGKey(parsed.keyCode, standalone ? [] : pidKeyUpFlags(parsed.flags), down: false)
        if i + 1 < reps { usleep(10_000) }
    }
}

func typeGlobalUnicode(_ text: String) {
    guard !text.isEmpty else { return }
    let src = CGEventSource(stateID: .hidSystemState)
    for chunk in planTypingChunks(text) {
        switch chunk {
        case .text(let run):
            let units = Array(run.utf16)
            guard !units.isEmpty else { continue }
            for down in [true, false] {
                guard let ev = CGEvent(keyboardEventSource: src, virtualKey: 0, keyDown: down) else { continue }
                units.withUnsafeBufferPointer { if let b = $0.baseAddress { ev.keyboardSetUnicodeString(stringLength: units.count, unicodeString: b) } }
                ev.flags = []; ev.post(tap: .cghidEventTap)
            }
        case .controlKey(let code):
            postGlobalCGKey(code, [], down: true); usleep(4_000); postGlobalCGKey(code, [], down: false)
        }
    }
}

func postGlobalMouse(_ type: CGEventType, _ p: CGPoint, button: CGMouseButton = .left, clickState: Int64 = 1) {
    guard let e = CGEvent(mouseEventSource: CGEventSource(stateID: .hidSystemState), mouseType: type, mouseCursorPosition: p, mouseButton: button) else { return }
    if [.leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp, .otherMouseDown, .otherMouseUp].contains(type) { e.setIntegerValueField(.mouseEventClickState, value: clickState) }
    e.post(tap: .cghidEventTap)
}

func pasteboardString() -> String? { NSPasteboard.general.string(forType: .string) }

@discardableResult
func setPasteboardString(_ s: String) -> Int {
    let pb = NSPasteboard.general; pb.clearContents(); pb.setString(s, forType: .string); return pb.changeCount
}

func pasteTextPreservingClipboard(_ text: String, note: String) throws -> [String: Any] {
    try requirePostEventAccess("clipboard paste")
    let old = pasteboardString(), count = setPasteboardString(text)
    try postGlobalKeyCombo("cmd+v"); usleep(100_000)
    var restored = false
    if NSPasteboard.general.changeCount == count, let old = old { setPasteboardString(old); restored = true }
    return ["method": "clipboard.paste", "result": ["chars": text.count, "note": note, "clipboard_restored": restored]]
}

// MARK: - Shared AX Text Injection with Readback

struct AXTextSetOutcome { let applied: Bool, method: String, chars: Int, fullReadback: String?, errVal: AXError, errSel: AXError, isSecure: Bool }

func setAXElementText(_ el: AXUIElement, text: String, append: Bool = false) -> AXTextSetOutcome {
    let isSecure = axString(el, kAXSubroleAttribute as CFString) == "AXSecureTextField"
    let valSettable = axIsSettable(el, kAXValueAttribute as CFString)
    let beforeVal: String? = isSecure ? nil : axString(el, kAXValueAttribute as CFString)
    let finalText = (append && !isSecure && beforeVal != nil) ? (beforeVal! + text) : text

    func poll(mode: ReadbackMode, hadBefore: Bool, settable: Bool, textEmpty: Bool) -> (Bool, String?) {
        var lastVal: String? = nil
        for (i, d) in ([0, 8_000, 15_000, 22_000] as [useconds_t]).enumerated() {
            if d > 0 { usleep(d) }
            let (e, raw) = axCopy(el, kAXValueAttribute as CFString)
            lastVal = (e == .success) ? (raw as? String) : nil
            if let full = lastVal { if matchesReadback(full, mode: mode) { return (true, full) } }
            else if i == 0 && shouldAcceptNilReadback(isSecure: isSecure, valSettable: settable, textEmpty: textEmpty, hadBeforeString: hadBefore, afterErr: e) { return (true, nil) }
        }
        return (false, lastVal)
    }

    let errVal: AXError = (!append || (!isSecure && beforeVal != nil)) ? axSet(el, kAXValueAttribute as CFString, finalText as CFString) : .attributeUnsupported
    var fullReadback: String? = nil
    if errVal == .success {
        if isSecure { return AXTextSetOutcome(applied: true, method: "ax.setValue", chars: finalText.count, fullReadback: nil, errVal: errVal, errSel: .success, isSecure: true) }
        let check = poll(mode: append ? .append(expected: finalText, before: beforeVal, suffix: text) : .exact(finalText), hadBefore: beforeVal != nil, settable: valSettable, textEmpty: finalText.isEmpty)
        fullReadback = check.1
        if check.0 { return AXTextSetOutcome(applied: true, method: "ax.setValue", chars: finalText.count, fullReadback: fullReadback, errVal: errVal, errSel: .success, isSecure: false) }
    }

    var errSel: AXError = .failure
    let selSettable = axIsSettable(el, kAXSelectedTextAttribute as CFString)
    if !text.isEmpty || !append {
        let beforeSel: String? = isSecure ? nil : (axString(el, kAXValueAttribute as CFString) ?? beforeVal)
        let totalLen = axInt(el, kAXNumberOfCharactersAttribute as CFString) ?? beforeSel?.utf16.count
        var rangeReady = true
        if !isSecure, let prev = beforeSel, !prev.isEmpty, let len = totalLen {
            let setOk = append ? axSetSelectedRange(el, location: len, length: 0) : axSetSelectedRange(el, location: 0, length: len)
            if let r = axSelectedRange(el) { rangeReady = append ? (r.location == len && r.length == 0) : (r.location == 0 && r.length >= len) }
            else if !append, let curSel = axString(el, kAXSelectedTextAttribute as CFString) { rangeReady = (curSel == prev) }
            else { rangeReady = setOk }
        } else if isSecure, let len = totalLen, len > 0 {
            rangeReady = append ? axSetSelectedRange(el, location: len, length: 0) : axSetSelectedRange(el, location: 0, length: len)
        }
        if rangeReady {
            errSel = axSet(el, kAXSelectedTextAttribute as CFString, text as CFString)
            if errSel == .success {
                if isSecure { return AXTextSetOutcome(applied: true, method: "ax.setSelectedText", chars: text.count, fullReadback: nil, errVal: errVal, errSel: errSel, isSecure: true) }
                let check = poll(mode: selectedTextReadbackMode(append: append, text: text, before: beforeSel), hadBefore: beforeSel != nil, settable: selSettable, textEmpty: text.isEmpty && !append)
                fullReadback = check.1
                if check.0 { return AXTextSetOutcome(applied: true, method: "ax.setSelectedText", chars: text.count, fullReadback: fullReadback, errVal: errVal, errSel: errSel, isSecure: false) }
            }
        } else { errSel = .attributeUnsupported }
    }
    return AXTextSetOutcome(applied: false, method: "ax.setValue", chars: finalText.count, fullReadback: fullReadback, errVal: errVal, errSel: errSel, isSecure: isSecure)
}

func focusedElement(of app: NSRunningApplication) -> (AXUIElement?, AXError) {
    let appEl = axElementApp(app.processIdentifier, timeoutSec: 0.6)
    let (e1, v1) = axCopy(appEl, kAXFocusedUIElementAttribute as CFString)
    if e1 == .success, let el = asAX(v1) { return (el, .success) }
    let (e2, v2) = axCopy(appEl, kAXFocusedWindowAttribute as CFString)
    if e2 == .success, let w = asAX(v2) {
        let (e3, v3) = axCopy(w, kAXFocusedUIElementAttribute as CFString)
        return (e3 == .success ? asAX(v3) : nil, e3)
    }
    return (nil, e1 == .success ? e2 : e1)
}

func foregroundTextSet(_ text: String) throws -> [String: Any] {
    try requireAX("text.set")
    var (app, _) = try resolveApp([:]), (target, firstErr) = focusedElement(of: app)
    if target == nil, let owner = windowOwnerApp()?.app, owner.processIdentifier != app.processIdentifier { app = owner; (target, firstErr) = focusedElement(of: app) }
    let m = LiveAppRegistry.shared.meta(for: app)
    guard let el = target else {
        throw DriverError("AX_NO_FOCUSED_ELEMENT", "no focused text element in \(m.name.isEmpty ? "?" : m.name)", remediation: "focus a text field in the target app first", detail: ["app": m.name, "pid": Int(m.pid), "ax_error": Int(firstErr.rawValue)])
    }
    let role = axString(el, kAXRoleAttribute as CFString) ?? ""
    guard isEditableTextElement(el, role: role) else {
        throw DriverError("AX_NO_TEXT_TARGET", "focused element in \(m.name.isEmpty ? "?" : m.name) is '\(role)' and does not accept injected text", remediation: "focus a text field first", detail: ["role": role, "app": m.name, "pid": Int(m.pid)])
    }
    let info: [String: Any] = ["chars": text.count, "role": role, "app": m.name, "bundle_id": m.bundleId, "pid": Int(m.pid)]
    let out = setAXElementText(el, text: text)
    if out.applied { return ["method": out.method, "result": info] }
    if text.isEmpty { try requirePostEventAccess("text.set"); try postGlobalKeyCombo("cmd+a"); usleep(15_000); try postGlobalKeyCombo("delete"); return ["method": "cgevent.clear", "result": info] }
    var extra = info; extra["ax_setvalue"] = Int(out.errVal.rawValue); extra["ax_selectedtext"] = Int(out.errSel.rawValue)
    return try pasteTextPreservingClipboard(text, note: jsonLine(extra))
}

// MARK: - SkyLight Background Input & Hover Reveal

private var lastPrimedTarget: (pid: pid_t, wid: Int, atUs: UInt64)? = nil
private var lastMovedTarget: (pid: pid_t, wid: Int, x: CGFloat, y: CGFloat, atUs: UInt64)? = nil

func prepareTargetWindow(_ target: BackgroundTarget, forKeyboard: Bool) throws -> Bool {
    guard let wid = target.windowId, wid > 0 else { return false }
    let sl = SkyLightBridge.shared, isXpc = target.remoteXpcPid != nil
    let alreadyWarm = !isXpc && sl.isRecentlyFocused(pid: target.pid, windowId: wid, makeKey: forKeyboard, maxAgeUs: 350_000)
    if isXpc, let hwid = target.hostWindowId, hwid > 0 {
        _ = try? sl.prepareBackgroundWindow(pid: target.hostPid, windowId: hwid, makeKey: forKeyboard, strictKey: false, appActive: target.appActive)
        usleep(forKeyboard ? 15_000 : 10_000)
    }
    let treatActive = !isXpc && target.appActive
    let ok = try sl.prepareBackgroundWindow(pid: target.pid, windowId: wid, makeKey: forKeyboard && !isXpc, strictKey: forKeyboard && target.hasExplicitWindowSelector && !isXpc, appActive: treatActive)
    if !treatActive && !alreadyWarm { usleep(forKeyboard ? 12_000 : 18_000) }
    else if !treatActive && !forKeyboard { usleep(10_000) }
    return ok
}

func withPidModifiers(pid: pid_t, modifiers: [String], attachAuth: Bool = true, body: () throws -> Void) rethrows {
    let (_, keys) = parseModifierFlagsList(modifiers)
    guard !keys.isEmpty else { try body(); return }
    let sl = SkyLightBridge.shared, src = CGEventSource(stateID: .hidSystemState)
    var activeFlags: CGEventFlags = [], pressed: [(CGKeyCode, CGEventFlags)] = []
    for (code, flag) in keys {
        activeFlags.insert(flag)
        if let ev = CGEvent(keyboardEventSource: src, virtualKey: code, keyDown: true) { ev.flags = activeFlags; sl.postToPid(pid, event: ev, attachAuthMessage: attachAuth) }
        pressed.append((code, flag)); usleep(3_000)
    }
    defer {
        for (code, flag) in pressed.reversed() {
            activeFlags.remove(flag)
            if let ev = CGEvent(keyboardEventSource: src, virtualKey: code, keyDown: false) { ev.flags = activeFlags; sl.postToPid(pid, event: ev, attachAuthMessage: attachAuth) }
            usleep(3_000)
        }
    }
    try body()
}

@discardableResult
func stampAndPostMouse(pid: pid_t, windowId: Int?, windowOrigin: CGPoint?, event: CGEvent, phase: Int64, clickState: Int64, buttonNumber: Int64, subtype: Int64, groupId: Int64, flags: CGEventFlags, offScreen: Bool = false) -> String {
    let sl = SkyLightBridge.shared
    sl.setIntegerField(event, 0, phase); sl.setIntegerField(event, 1, clickState); sl.setIntegerField(event, 3, buttonNumber)
    sl.setIntegerField(event, 7, subtype); sl.setIntegerField(event, 40, Int64(pid)); sl.setIntegerField(event, 58, groupId)
    if let wid = windowId, wid > 0 { sl.setIntegerField(event, 51, Int64(wid)); sl.setIntegerField(event, 91, Int64(wid)); sl.setIntegerField(event, 92, Int64(wid)) }
    let loc = offScreen ? (-1.0, -1.0) : clickStampPoint(screen: event.location, windowOrigin: windowOrigin)
    sl.setWindowLocation(event, x: loc.0, y: loc.1); event.flags = flags
    return sl.postToPid(pid, event: event, attachAuthMessage: false)
}

private func postLeftPrimer(src: CGEventSource, target: BackgroundTarget, gid: Int64, flags: CGEventFlags, force: Bool = false) {
    guard let wid = target.windowId, wid > 0 else { return }
    let now = nowMicros()
    if !force, let last = lastPrimedTarget, last.pid == target.pid && last.wid == wid && (now &- last.atUs) < 1_500_000 { return }
    let off = CGPoint(x: -1, y: -1), orig = target.windowBounds?.origin
    guard let pd = CGEvent(mouseEventSource: src, mouseType: .leftMouseDown, mouseCursorPosition: off, mouseButton: .left),
          let pu = CGEvent(mouseEventSource: src, mouseType: .leftMouseUp, mouseCursorPosition: off, mouseButton: .left) else { return }
    stampAndPostMouse(pid: target.pid, windowId: wid, windowOrigin: orig, event: pd, phase: 1, clickState: 1, buttonNumber: 0, subtype: 3, groupId: gid, flags: flags, offScreen: true)
    usleep(1_000)
    stampAndPostMouse(pid: target.pid, windowId: wid, windowOrigin: orig, event: pu, phase: 2, clickState: 1, buttonNumber: 0, subtype: 3, groupId: gid, flags: flags, offScreen: true)
    usleep(force ? 35_000 : 18_000)
    lastPrimedTarget = (target.pid, wid, nowMicros())
}

func performBackgroundClick(target: BackgroundTarget, point: CGPoint, button: String, count: Int, modifiers: [String], sendPrimer: Bool) throws -> [String: Any] {
    try requirePostEventAccess("bg.click")
    let spec = try mouseButtonSpec(button), focusedNoRaise = try prepareTargetWindow(target, forKeyboard: false)
    guard let src = CGEventSource(stateID: .hidSystemState) else { throw DriverError("EVENT_CREATE_FAILED", "CGEventSource creation failed") }
    let (flags, _) = parseModifierFlagsList(modifiers), gid = Int64(DispatchTime.now().uptimeNanoseconds & 0x7FFF_FFFF)
    let winOrigin = target.windowBounds?.origin, clicks = max(1, min(3, count))
    var transport = "skylight"

    try withPidModifiers(pid: target.pid, modifiers: modifiers) {
        if let mv = CGEvent(mouseEventSource: src, mouseType: .mouseMoved, mouseCursorPosition: point, mouseButton: .left) {
            transport = stampAndPostMouse(pid: target.pid, windowId: target.windowId, windowOrigin: winOrigin, event: mv, phase: 2, clickState: 0, buttonNumber: 0, subtype: 3, groupId: gid, flags: flags)
            lastMovedTarget = (target.pid, target.windowId ?? 0, point.x, point.y, nowMicros())
            usleep(4_000)
        }
        if button == "left" && sendPrimer { postLeftPrimer(src: src, target: target, gid: gid, flags: flags) }
        for idx in 1...clicks {
            guard let dn = CGEvent(mouseEventSource: src, mouseType: spec.down, mouseCursorPosition: point, mouseButton: spec.cgButton),
                  let up = CGEvent(mouseEventSource: src, mouseType: spec.up, mouseCursorPosition: point, mouseButton: spec.cgButton) else { throw DriverError("EVENT_CREATE_FAILED", "failed to create mouse click events") }
            transport = stampAndPostMouse(pid: target.pid, windowId: target.windowId, windowOrigin: winOrigin, event: dn, phase: 3, clickState: Int64(idx), buttonNumber: spec.number, subtype: 3, groupId: gid, flags: flags)
            usleep(12_000)
            transport = stampAndPostMouse(pid: target.pid, windowId: target.windowId, windowOrigin: winOrigin, event: up, phase: 3, clickState: Int64(idx), buttonNumber: spec.number, subtype: 3, groupId: gid, flags: flags)
            if idx < clicks { usleep(24_000) }
        }
    }
    let vKind = button == "right" ? "right_click" : (clicks >= 2 ? "double_click" : "click")
    emitVirtualCursorAsync(kind: vKind, x: point.x, y: point.y)
    var res: [String: Any] = ["pid": Int(target.pid), "app": target.appName, "x": cleanCoord(point.x), "y": cleanCoord(point.y), "button": button, "count": clicks, "transport": transport, "focus_without_raise": focusedNoRaise, "background": true, "cursor_moved": false]
    attachTargetMetadata(target, into: &res); return res
}

private var lastRevealedHoverElement: AXUIElement? = nil
private func restorePrevHover(keeping: AXUIElement?) {
    guard let prev = lastRevealedHoverElement else { return }
    if let keep = keeping, CFEqual(prev, keep) { return }
    _ = AXUIElementPerformAction(prev, "AXShowDefaultUI" as CFString); lastRevealedHoverElement = nil
}
private func axSubtreeSize(_ el: AXUIElement, depth: Int) -> Int {
    guard depth > 0, let kids = axCopy(el, kAXChildrenAttribute as CFString).1 as? [AXUIElement] else { return 0 }
    return kids.reduce(0) { $0 + 1 + axSubtreeSize($1, depth: depth - 1) }
}
struct AlternateUIReveal { let revealed: Bool, visible: Bool?, elementsBefore: Int, elementsAfter: Int }

func tryRevealAlternateUI(element: AXUIElement) -> AlternateUIReveal {
    var cur: AXUIElement? = element
    for _ in 0...6 {
        guard let el = cur else { break }
        if axActions(el).contains("AXShowAlternateUI") {
            restorePrevHover(keeping: el)
            let before = axSubtreeSize(el, depth: 4)
            if AXUIElementPerformAction(el, "AXShowAlternateUI" as CFString) == .success {
                lastRevealedHoverElement = el; usleep(100_000)
                return AlternateUIReveal(revealed: true, visible: axBool(el, "AXAlternateUIVisible" as CFString), elementsBefore: before, elementsAfter: axSubtreeSize(el, depth: 4))
            }
            return AlternateUIReveal(revealed: false, visible: nil, elementsBefore: before, elementsAfter: before)
        }
        cur = asAX(axCopy(el, kAXParentAttribute as CFString).1)
    }
    restorePrevHover(keeping: nil)
    return AlternateUIReveal(revealed: false, visible: nil, elementsBefore: 0, elementsAfter: 0)
}

func performBackgroundMove(target: BackgroundTarget, point: CGPoint, revealAlternateUI: Bool, directElement: AXUIElement? = nil) throws -> [String: Any] {
    try requirePostEventAccess("bg.move")
    guard let src = CGEventSource(stateID: .hidSystemState), let mv = CGEvent(mouseEventSource: src, mouseType: .mouseMoved, mouseCursorPosition: point, mouseButton: .left) else {
        throw DriverError("EVENT_CREATE_FAILED", "failed to create mouseMoved event")
    }
    let gid = Int64(DispatchTime.now().uptimeNanoseconds & 0x7FFF_FFFF)
    let transport = stampAndPostMouse(pid: target.pid, windowId: target.windowId, windowOrigin: target.windowBounds?.origin, event: mv, phase: 2, clickState: 0, buttonNumber: 0, subtype: 3, groupId: gid, flags: [])
    lastMovedTarget = (target.pid, target.windowId ?? 0, point.x, point.y, nowMicros())
    emitVirtualCursorAsync(kind: revealAlternateUI ? "hover" : "move", x: point.x, y: point.y)
    var alt = AlternateUIReveal(revealed: false, visible: nil, elementsBefore: 0, elementsAfter: 0)
    if revealAlternateUI {
        if let el = directElement { alt = tryRevealAlternateUI(element: el) }
        else if AXIsProcessTrusted() {
            var hit: AXUIElement?
            if AXUIElementCopyElementAtPosition(axElementApp(target.pid, timeoutSec: 0.3), Float(point.x), Float(point.y), &hit) == .success,
               let el = hit, (target.windowId ?? 0) <= 0 || axWindowIDForElement(el) == target.windowId { alt = tryRevealAlternateUI(element: el) }
            else { restorePrevHover(keeping: nil) }
        }
    }
    var res: [String: Any] = ["pid": Int(target.pid), "app": target.appName, "x": cleanCoord(point.x), "y": cleanCoord(point.y), "transport": transport, "alternate_ui_revealed": alt.revealed, "background": true, "cursor_moved": false]
    if alt.revealed { if let v = alt.visible { res["alternate_ui_visible"] = v }; res["elements_before"] = alt.elementsBefore; res["elements_after"] = alt.elementsAfter }
    attachTargetMetadata(target, into: &res); return res
}

func performBackgroundDrag(target: BackgroundTarget, from: CGPoint, to: CGPoint, button: String, durationMs: Int, stepsArg: Int?, modifiers: [String]) throws -> [String: Any] {
    try requirePostEventAccess("bg.drag")
    let spec = try mouseButtonSpec(button), focusedNoRaise = try prepareTargetWindow(target, forKeyboard: false)
    guard let src = CGEventSource(stateID: .hidSystemState) else { throw DriverError("EVENT_CREATE_FAILED", "CGEventSource creation failed") }
    let (flags, _) = parseModifierFlagsList(modifiers), gid = Int64(DispatchTime.now().uptimeNanoseconds & 0x7FFF_FFFF)
    let winOrigin = target.windowBounds?.origin, dur = max(0, min(2000, durationMs))
    let steps = max(1, min(60, stepsArg ?? max(4, min(24, dur / 16)))), stepDelayUs = UInt32((dur * 1000) / steps)
    var transport = "skylight"

    try withPidModifiers(pid: target.pid, modifiers: modifiers) {
        if let mv = CGEvent(mouseEventSource: src, mouseType: .mouseMoved, mouseCursorPosition: from, mouseButton: .left) {
            transport = stampAndPostMouse(pid: target.pid, windowId: target.windowId, windowOrigin: winOrigin, event: mv, phase: 2, clickState: 0, buttonNumber: 0, subtype: 3, groupId: gid, flags: flags)
            usleep(12_000)
        }
        if button == "left" { postLeftPrimer(src: src, target: target, gid: gid, flags: flags, force: true) }
        guard let dn = CGEvent(mouseEventSource: src, mouseType: spec.down, mouseCursorPosition: from, mouseButton: spec.cgButton) else { throw DriverError("EVENT_CREATE_FAILED", "failed to create drag down event") }
        transport = stampAndPostMouse(pid: target.pid, windowId: target.windowId, windowOrigin: winOrigin, event: dn, phase: 3, clickState: 1, buttonNumber: spec.number, subtype: 0, groupId: gid, flags: flags)
        usleep(24_000)
        for i in 1...steps {
            let t = CGFloat(i) / CGFloat(steps), pt = CGPoint(x: from.x + (to.x - from.x) * t, y: from.y + (to.y - from.y) * t)
            if let dr = CGEvent(mouseEventSource: src, mouseType: spec.dragged, mouseCursorPosition: pt, mouseButton: spec.cgButton) {
                transport = stampAndPostMouse(pid: target.pid, windowId: target.windowId, windowOrigin: winOrigin, event: dr, phase: 3, clickState: 1, buttonNumber: spec.number, subtype: 0, groupId: gid, flags: flags)
            }
            if i == steps { usleep(max(stepDelayUs, 30_000)) } else if stepDelayUs > 0 { usleep(stepDelayUs) }
        }
        guard let up = CGEvent(mouseEventSource: src, mouseType: spec.up, mouseCursorPosition: to, mouseButton: spec.cgButton) else { throw DriverError("EVENT_CREATE_FAILED", "failed to create drag up event") }
        transport = stampAndPostMouse(pid: target.pid, windowId: target.windowId, windowOrigin: winOrigin, event: up, phase: 3, clickState: 1, buttonNumber: spec.number, subtype: 0, groupId: gid, flags: flags)
        usleep(30_000)
    }
    lastMovedTarget = (target.pid, target.windowId ?? 0, to.x, to.y, nowMicros())
    emitVirtualCursorAsync(kind: "drag", x: to.x, y: to.y, fromX: from.x, fromY: from.y, durationMs: dur)
    var res: [String: Any] = ["pid": Int(target.pid), "app": target.appName, "from_x": cleanCoord(from.x), "from_y": cleanCoord(from.y), "to_x": cleanCoord(to.x), "to_y": cleanCoord(to.y), "button": button, "steps": steps, "transport": transport, "focus_without_raise": focusedNoRaise, "background": true, "cursor_moved": false]
    attachTargetMetadata(target, into: &res); return res
}

func performBackgroundScroll(target: BackgroundTarget, point: CGPoint, dy: Int, dx: Int, ticks: Int) throws -> [String: Any] {
    try requirePostEventAccess("bg.scroll")
    guard let src = CGEventSource(stateID: .hidSystemState) else { throw DriverError("EVENT_CREATE_FAILED", "CGEventSource creation failed") }
    let sl = SkyLightBridge.shared, winOrigin = target.windowBounds?.origin, gid = Int64(DispatchTime.now().uptimeNanoseconds & 0x7FFF_FFFF)
    let widVal = target.windowId ?? 0, now = nowMicros()
    let skipMove = lastMovedTarget.map { $0.pid == target.pid && $0.wid == widVal && abs($0.x - point.x) <= 2 && abs($0.y - point.y) <= 2 && (now &- $0.atUs) < 500_000 } ?? false
    if !skipMove, let mv = CGEvent(mouseEventSource: src, mouseType: .mouseMoved, mouseCursorPosition: point, mouseButton: .left) {
        stampAndPostMouse(pid: target.pid, windowId: target.windowId, windowOrigin: winOrigin, event: mv, phase: 2, clickState: 0, buttonNumber: 0, subtype: 3, groupId: gid, flags: [])
        lastMovedTarget = (target.pid, widVal, point.x, point.y, now)
        usleep(4_000)
    }
    let safeTicks = max(1, min(20, ticks)), w1 = Int32(max(-100, min(100, dy))), w2 = Int32(max(-100, min(100, dx)))
    let scrollStamp = scrollStampPoint(screen: point, windowOrigin: winOrigin)
    var transport = "skylight"
    for t in 0..<safeTicks {
        guard let ev = CGEvent(scrollWheelEvent2Source: src, units: .line, wheelCount: 2, wheel1: w1, wheel2: w2, wheel3: 0) else { throw DriverError("EVENT_CREATE_FAILED", "failed to create scrollWheel event") }
        ev.location = point; sl.setWindowLocation(ev, x: scrollStamp.0, y: scrollStamp.1); sl.setIntegerField(ev, 40, Int64(target.pid))
        if let wid = target.windowId, wid > 0 { sl.setIntegerField(ev, 51, Int64(wid)); sl.setIntegerField(ev, 91, Int64(wid)); sl.setIntegerField(ev, 92, Int64(wid)) }
        ev.flags = []; transport = sl.postToPid(target.pid, event: ev, attachAuthMessage: false)
        if t + 1 < safeTicks { usleep(8_000) }
    }
    emitVirtualCursorAsync(kind: "scroll", x: point.x, y: point.y, dx: Double(dx), dy: Double(dy))
    var res: [String: Any] = ["pid": Int(target.pid), "app": target.appName, "x": cleanCoord(point.x), "y": cleanCoord(point.y), "dy": dy, "dx": dx, "ticks": safeTicks, "transport": transport, "background": true, "cursor_moved": false]
    attachTargetMetadata(target, into: &res); return res
}

func performBackgroundKey(target: BackgroundTarget, combo: String, mode: String, count: Int, noAuth: Bool) throws -> [String: Any] {
    try requirePostEventAccess("bg.key")
    let parsed = try parseKeyCombo(combo, layout: readCurrentKeyLayout()), focusedNoRaise = try prepareTargetWindow(target, forKeyboard: true)
    guard let src = CGEventSource(stateID: .hidSystemState) else { throw DriverError("EVENT_CREATE_FAILED", "CGEventSource creation failed") }
    let sl = SkyLightBridge.shared, attachAuth = !noAuth, reps = max(1, min(20, count)), standalone = modifierKeyAndFlag(combo) != nil
    var transport = "skylight"
    for i in 0..<reps {
        if mode == "down" || mode == "press" {
            guard let kd = CGEvent(keyboardEventSource: src, virtualKey: parsed.keyCode, keyDown: true) else { throw DriverError("EVENT_CREATE_FAILED", "failed to create keyDown event") }
            kd.flags = parsed.flags; transport = sl.postToPid(target.pid, event: kd, attachAuthMessage: attachAuth)
            if mode == "press" { usleep(3_000) }
        }
        if mode == "up" || mode == "press" {
            guard let ku = CGEvent(keyboardEventSource: src, virtualKey: parsed.keyCode, keyDown: false) else { throw DriverError("EVENT_CREATE_FAILED", "failed to create keyUp event") }
            ku.flags = standalone ? [] : pidKeyUpFlags(parsed.flags); transport = sl.postToPid(target.pid, event: ku, attachAuthMessage: attachAuth)
        }
        if i + 1 < reps { usleep(5_000) }
    }
    var res: [String: Any] = ["pid": Int(target.pid), "app": target.appName, "combo": combo, "mode": mode, "count": reps, "auth_attached": attachAuth && sl.isAuthAvailable, "transport": transport, "focus_without_raise": focusedNoRaise, "background": true, "cursor_moved": false]
    attachTargetMetadata(target, into: &res); return res
}

func performBackgroundType(target: BackgroundTarget, text: String, delayMs: Int, noAuth: Bool) throws -> [String: Any] {
    try requirePostEventAccess("bg.type")
    let focusedNoRaise = try prepareTargetWindow(target, forKeyboard: true)
    guard let src = CGEventSource(stateID: .hidSystemState) else { throw DriverError("EVENT_CREATE_FAILED", "CGEventSource creation failed") }
    let sl = SkyLightBridge.shared, attachAuth = !noAuth, clampedDelay = max(0, min(200, delayMs))
    var transport = "skylight", chunkCount = 0

    func postPair(_ keyCode: CGKeyCode, _ utf16: [UniChar]?) throws {
        guard let kd = CGEvent(keyboardEventSource: src, virtualKey: keyCode, keyDown: true),
              let ku = CGEvent(keyboardEventSource: src, virtualKey: keyCode, keyDown: false) else { throw DriverError("EVENT_CREATE_FAILED", "failed to create typing keyboard events") }
        if let units = utf16, !units.isEmpty {
            units.withUnsafeBufferPointer { if let b = $0.baseAddress { kd.keyboardSetUnicodeString(stringLength: units.count, unicodeString: b); ku.keyboardSetUnicodeString(stringLength: units.count, unicodeString: b) } }
        }
        kd.flags = []; ku.flags = []
        transport = sl.postToPid(target.pid, event: kd, attachAuthMessage: attachAuth); usleep(1_500)
        transport = sl.postToPid(target.pid, event: ku, attachAuthMessage: attachAuth); usleep(1_500)
    }
    if clampedDelay == 0 {
        let chunks = planTypingChunks(text); chunkCount = chunks.count
        for c in chunks { switch c { case .text(let r): try postPair(0, Array(r.utf16)); case .controlKey(let k): try postPair(k, nil) } }
    } else {
        for ch in text {
            if ch == "\r\n" || ch == "\n" || ch == "\r" { chunkCount += 1; try postPair(36, nil) }
            else if ch == "\t" { chunkCount += 1; try postPair(48, nil) }
            else {
                let s = String(ch), u = Array(s.utf16)
                if u.count <= 16 { chunkCount += 1; try postPair(0, u) }
                else { for sub in planTypingChunks(s) { chunkCount += 1; if case .text(let r) = sub { try postPair(0, Array(r.utf16)) } } }
            }
            usleep(UInt32(clampedDelay * 1000))
        }
    }
    if let last = lastMovedTarget, last.pid == target.pid, last.wid == (target.windowId ?? 0) {
        emitVirtualCursorAsync(kind: "type", x: last.x, y: last.y)
    }
    var res: [String: Any] = ["pid": Int(target.pid), "app": target.appName, "chars": text.count, "chunks": chunkCount, "auth_attached": attachAuth && sl.isAuthAvailable, "transport": transport, "focus_without_raise": focusedNoRaise, "background": true, "cursor_moved": false]
    attachTargetMetadata(target, into: &res); return res
}

func performBackgroundTextSet(_ args: [String: Any]) throws -> [String: Any] {
    try requireAX("bg.text_set")
    guard let text = args["text"] as? String else { throw DriverError("BAD_ARGS", "text is required for bg.text_set") }
    let target = try resolveBackgroundTarget(args)
    _ = try prepareTargetWindow(target, forKeyboard: true)
    guard let fel = asAX(axCopy(axElementApp(target.hostPid, timeoutSec: 0.6), kAXFocusedUIElementAttribute as CFString).1) else {
        throw DriverError("AX_NO_TEXT_TARGET", "no focused UI element in \(target.appName) for background text.set", remediation: "focus or click a text field in the target window first, or use macos_element(set_value)")
    }
    if target.hasExplicitWindowSelector, let wantWid = target.hostWindowId ?? target.windowId, wantWid > 0, let felWid = axWindowIDForElement(fel) {
        let ok = axElementBelongsToWindowOrSheet(fel, targetWid: wantWid) || (target.windowId != nil && felWid == target.windowId!) || (target.remoteXpcPid != nil && SkyLightBridge.shared.windowOwnerPid(windowId: felWid) == target.remoteXpcPid)
        if !ok { throw DriverError("AX_NO_TEXT_TARGET", "focused UI element in \(target.appName) belongs to window \(felWid), not target window \(wantWid)", remediation: "click a text field inside window \(wantWid) first, or use macos_element(set_value)", detail: ["target_window_id": wantWid, "focused_element_window_id": felWid]) }
    }
    let role = axString(fel, kAXRoleAttribute as CFString) ?? ""
    guard isEditableTextElement(fel, role: role) else {
        throw DriverError("AX_NO_TEXT_TARGET", "focused element in \(target.appName) has non-editable role '\(role)' (refusing blind Cmd+A/Delete)", remediation: "click an editable text field first, or use text.type explicitly", detail: ["role": role])
    }
    var res: [String: Any] = ["pid": Int(target.pid), "app": target.appName, "chars": text.count, "applied": true, "background": true, "cursor_moved": false]
    attachTargetMetadata(target, into: &res)
    let out = setAXElementText(fel, text: text)
    if out.applied { return ["method": "bg.\(out.method)", "result": res] }
    _ = try performBackgroundKey(target: target, combo: "cmd+a", mode: "press", count: 1, noAuth: false); usleep(18_000)
    _ = try performBackgroundKey(target: target, combo: "delete", mode: "press", count: 1, noAuth: false)
    if !text.isEmpty { usleep(18_000); _ = try performBackgroundType(target: target, text: text, delayMs: 0, noAuth: false) }
    return ["method": "skylight.bg.text_set", "result": res]
}
