import Foundation
import Darwin
import Cocoa
import Carbon
import ApplicationServices
import CoreGraphics

// MARK: - Keyboard Layout & Combo Parsing

func modifierKeyAndFlag(_ raw: String) -> (CGKeyCode, CGEventFlags)? {
    switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
    case "cmd", "command", "super", "meta", "win":
        return (55, .maskCommand)
    case "shift":
        return (56, .maskShift)
    case "opt", "option", "alt":
        return (58, .maskAlternate)
    case "ctrl", "control":
        return (59, .maskControl)
    case "fn":
        return (63, .maskSecondaryFn)
    default:
        return nil
    }
}

func parseModifierFlagsList(_ raw: [String]) -> (flags: CGEventFlags, keys: [(CGKeyCode, CGEventFlags)]) {
    var flags: CGEventFlags = []
    var keys: [(CGKeyCode, CGEventFlags)] = []
    for m in raw {
        guard let (code, flag) = modifierKeyAndFlag(m) else { continue }
        if !keys.contains(where: { $0.0 == code }) {
            flags.insert(flag)
            keys.append((code, flag))
        }
    }
    return (flags, keys)
}

func canonicalKeyName(_ raw: String) -> String {
    let lower = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    if lower.count < 2 { return lower }
    let compact = lower.filter { $0 != " " && $0 != "_" && $0 != "-" }
    switch compact {
    case "pgdn", "pgdown": return "pagedown"
    case "pgup": return "pageup"
    case "arrowleft", "leftarrow": return "left"
    case "arrowright", "rightarrow": return "right"
    case "arrowup", "uparrow": return "up"
    case "arrowdown", "downarrow": return "down"
    case "forwarddelete", "fwddelete", "deleteforward": return "forward_delete"
    case "bksp": return "backspace"
    case "kpenter", "numpadenter": return "enter"
    default: return compact
    }
}

func keyNameToCode(_ raw: String) -> CGKeyCode? {
    switch canonicalKeyName(raw) {
    case "return", "enter": return 36
    case "tab": return 48
    case "space": return 49
    case "delete", "backspace": return 51
    case "escape", "esc": return 53
    case "command", "cmd", "super", "meta", "win": return 55
    case "shift": return 56
    case "capslock": return 57
    case "option", "opt", "alt": return 58
    case "control", "ctrl": return 59
    case "fn": return 63
    case "home": return 115
    case "pageup": return 116
    case "del", "forward_delete": return 117
    case "end": return 119
    case "pagedown": return 121
    case "left": return 123
    case "right": return 124
    case "down": return 125
    case "up": return 126
    case "f1": return 122
    case "f2": return 120
    case "f3": return 99
    case "f4": return 118
    case "f5": return 96
    case "f6": return 97
    case "f7": return 98
    case "f8": return 100
    case "f9": return 101
    case "f10": return 109
    case "f11": return 103
    case "f12": return 111
    case "a": return 0
    case "s": return 1
    case "d": return 2
    case "f": return 3
    case "h": return 4
    case "g": return 5
    case "z": return 6
    case "x": return 7
    case "c": return 8
    case "v": return 9
    case "b": return 11
    case "q": return 12
    case "w": return 13
    case "e": return 14
    case "r": return 15
    case "y": return 16
    case "t": return 17
    case "1": return 18
    case "2": return 19
    case "3": return 20
    case "4": return 21
    case "6": return 22
    case "5": return 23
    case "=": return 24
    case "9": return 25
    case "7": return 26
    case "-": return 27
    case "8": return 28
    case "0": return 29
    case "]": return 30
    case "o": return 31
    case "u": return 32
    case "[": return 33
    case "i": return 34
    case "p": return 35
    case "l": return 37
    case "j": return 38
    case "'": return 39
    case "k": return 40
    case ";": return 41
    case "\\": return 42
    case ",": return 43
    case "/": return 44
    case "n": return 45
    case "m": return 46
    case ".": return 47
    case "`": return 50
    default: return nil
    }
}

struct KeyLayout: Equatable {
    let plain: [(CGKeyCode, Character)]
    let command: [(CGKeyCode, Character)]
    let control: [(CGKeyCode, Character)]

    init(plain: [(CGKeyCode, Character)], command: [(CGKeyCode, Character)], control: [(CGKeyCode, Character)]) {
        // Return and Tab type ^M and ^I with Control held; exclude control-producing named keys from the Control layer.
        let namedCodes = Set(plain.compactMap { (code, ch) -> CGKeyCode? in
            let isCtrl = ch.unicodeScalars.allSatisfy { $0.value < 0x20 || $0.value == 0x7F }
            return isCtrl ? code : nil
        })
        self.plain = plain
        self.command = command
        self.control = control.filter { !namedCodes.contains($0.0) }
    }

    static func == (lhs: KeyLayout, rhs: KeyLayout) -> Bool {
        lhs.plain.count == rhs.plain.count && lhs.command.count == rhs.command.count && lhs.control.count == rhs.control.count
    }
}

func readCurrentKeyLayout() -> KeyLayout? {
    let rawPtr: UnsafeMutableRawPointer? = {
        if let srcRef = TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue(),
           let ptr = TISGetInputSourceProperty(srcRef, kTISPropertyUnicodeKeyLayoutData) {
            return ptr
        }
        if let asciiRef = TISCopyCurrentASCIICapableKeyboardLayoutInputSource()?.takeRetainedValue(),
           let ptr = TISGetInputSourceProperty(asciiRef, kTISPropertyUnicodeKeyLayoutData) {
            return ptr
        }
        return nil
    }()
    guard let rawPtr = rawPtr else { return nil }
    let cfData = unsafeBitCast(rawPtr, to: CFData.self)
    guard let bytes = CFDataGetBytePtr(cfData) else { return nil }
    let layoutPtr = UnsafeRawPointer(bytes).assumingMemoryBound(to: UCKeyboardLayout.self)
    let kbdType = UInt32(LMGetKbdType())

    func translate(keyCode: UInt16, modifierState: UInt32) -> Character? {
        var deadKeyState: UInt32 = 0
        var chars = [UniChar](repeating: 0, count: 4)
        var actualLen = 0
        let status = UCKeyTranslate(
            layoutPtr,
            keyCode,
            UInt16(kUCKeyActionDisplay),
            modifierState,
            kbdType,
            OptionBits(kUCKeyTranslateNoDeadKeysBit),
            &deadKeyState,
            chars.count,
            &actualLen,
            &chars
        )
        guard status == noErr, actualLen == 1, let scalar = UnicodeScalar(chars[0]) else {
            return nil
        }
        return Character(scalar)
    }

    var plain: [(CGKeyCode, Character)] = []
    var command: [(CGKeyCode, Character)] = []
    var control: [(CGKeyCode, Character)] = []
    for code: UInt16 in 0...50 {
        if let ch = translate(keyCode: code, modifierState: 0) {
            plain.append((CGKeyCode(code), ch))
        }
        if let ch = translate(keyCode: code, modifierState: 0x01) { // cmdKey >> 8
            command.append((CGKeyCode(code), ch))
        }
        if let ch = translate(keyCode: code, modifierState: 0x10) { // controlKey >> 8
            control.append((CGKeyCode(code), ch))
        }
    }
    return KeyLayout(plain: plain, command: command, control: control)
}

/// Resolve the virtual key code for a chord on the active keyboard layout,
/// ensuring shortcuts like `cmd+a` on AZERTY/QWERTZ/Dvorak/Russian press the layout's matching keycap.
func chordKeyCode(_ key: String, flags: CGEventFlags, layout: KeyLayout?) -> CGKeyCode? {
    let us = keyNameToCode(key)
    let name = canonicalKeyName(key)
    guard name.count == 1, let firstCh = name.first, let layout = layout else {
        return us
    }
    if firstCh.isWhitespace || firstCh.unicodeScalars.allSatisfy({ $0.value < 0x20 || $0.value == 0x7F }) {
        return us
    }
    let wantLower = String(firstCh).lowercased()
    let keys: [(CGKeyCode, Character)]
    var ctrlTarget: Character? = nil
    if flags.contains(.maskCommand) {
        keys = layout.command
    } else if flags.contains(.maskControl) {
        if let ascii = wantLower.first?.asciiValue, ascii >= 97 && ascii <= 122 {
            ctrlTarget = Character(UnicodeScalar(ascii & 0x1F))
        }
        keys = layout.control
    } else {
        keys = layout.plain
    }
    let matches: [CGKeyCode] = keys.compactMap { (code, typed) in
        if String(typed).lowercased() == wantLower { return code }
        if let ct = ctrlTarget, typed == ct { return code }
        return nil
    }
    if let usCode = us, matches.contains(usCode) {
        return usCode
    }
    if let keycap = matches.first(where: { code in
        layout.plain.contains(where: { $0.0 == code && String($0.1).lowercased() == wantLower })
    }) {
        return keycap
    }
    return matches.first ?? us
}

struct ParsedKeyCombo: Equatable {
    let keyCode: CGKeyCode
    let flags: CGEventFlags
}

func parseKeyCombo(_ combo: String, layout: KeyLayout? = nil) throws -> ParsedKeyCombo {
    let trimmed = combo.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else {
        throw DriverError("BAD_ARGS", "combo is required")
    }
    if trimmed == "+" || trimmed.lowercased() == "plus" {
        return ParsedKeyCombo(keyCode: chordKeyCode("=", flags: .maskShift, layout: layout) ?? 24, flags: .maskShift)
    }
    if trimmed.hasPrefix("+") || (trimmed.hasSuffix("+") && !trimmed.hasSuffix("++")) {
        throw DriverError("BAD_ARGS", "invalid key combo '\(combo)'")
    }

    var parts: [String] = []
    if trimmed.hasSuffix("++") {
        let prefix = String(trimmed.dropLast(2))
        guard !prefix.isEmpty && !prefix.hasSuffix("+") else {
            throw DriverError("BAD_ARGS", "invalid key combo '\(combo)'")
        }
        parts = prefix.split(separator: "+", omittingEmptySubsequences: false).map(String.init)
        parts.append("+")
    } else {
        parts = trimmed.split(separator: "+", omittingEmptySubsequences: false).map(String.init)
    }
    guard !parts.isEmpty, !parts.contains(where: { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) else {
        throw DriverError("BAD_ARGS", "invalid key combo '\(combo)'")
    }

    var flags: CGEventFlags = []
    if parts.count == 1 {
        let only = parts[0]
        if let (modCode, modFlag) = modifierKeyAndFlag(only) {
            return ParsedKeyCombo(keyCode: modCode, flags: modFlag)
        }
        guard let code = chordKeyCode(only, flags: [], layout: layout) else {
            throw DriverError("BAD_ARGS", "unknown key name '\(only)' in combo '\(combo)'")
        }
        return ParsedKeyCombo(keyCode: code, flags: [])
    }

    for mod in parts.dropLast() {
        guard let (_, modFlag) = modifierKeyAndFlag(mod) else {
            throw DriverError("BAD_ARGS", "unknown modifier '\(mod)' in combo '\(combo)'")
        }
        flags.insert(modFlag)
    }
    let keyPart = parts.last!
    if keyPart == "+" || keyPart.lowercased() == "plus" {
        flags.insert(.maskShift)
        return ParsedKeyCombo(keyCode: chordKeyCode("=", flags: flags, layout: layout) ?? 24, flags: flags)
    }
    guard let code = chordKeyCode(keyPart, flags: flags, layout: layout) else {
        throw DriverError("BAD_ARGS", "unknown key name '\(keyPart)' in combo '\(combo)'")
    }
    return ParsedKeyCombo(keyCode: code, flags: flags)
}

/// Omit Command on key-up so Mac Catalyst / AppKit apps never latch Command.
func pidKeyUpFlags(_ flags: CGEventFlags) -> CGEventFlags {
    return flags.subtracting(.maskCommand)
}

enum TypingChunk: Equatable {
    case text(String)
    case controlKey(CGKeyCode)
}

/// Split text into <= 16 UTF-16 code unit runs (under CGEventKeyboardSetUnicodeString's 20-unit cap),
/// keeping `\n`, `\r`, and `\t` as real Return (36) / Tab (48) virtual key presses and normalizing `\r\n`.
func planTypingChunks(_ text: String, maxUtf16Units: Int = 16) -> [TypingChunk] {
    var chunks: [TypingChunk] = []
    var current = ""
    var currentUnits = 0

    func flushCurrent() {
        if !current.isEmpty {
            chunks.append(.text(current))
            current = ""
            currentUnits = 0
        }
    }

    let scalars = Array(text.unicodeScalars)
    var i = 0
    while i < scalars.count {
        let s = scalars[i]
        if s == "\r" {
            flushCurrent()
            chunks.append(.controlKey(36))
            if i + 1 < scalars.count && scalars[i + 1] == "\n" {
                i += 2
            } else {
                i += 1
            }
            continue
        }
        if s == "\n" {
            flushCurrent()
            chunks.append(.controlKey(36))
            i += 1
            continue
        }
        if s == "\t" {
            flushCurrent()
            chunks.append(.controlKey(48))
            i += 1
            continue
        }
        let u = s.utf16.count
        if currentUnits + u > maxUtf16Units && !current.isEmpty {
            flushCurrent()
        }
        current.unicodeScalars.append(s)
        currentUnits += u
        i += 1
    }
    flushCurrent()
    return chunks
}

// MARK: - Foreground Global HID Synthesis

func postGlobalCGKey(_ code: CGKeyCode, _ flags: CGEventFlags, down: Bool) {
    let src = CGEventSource(stateID: .hidSystemState)
    guard let e = CGEvent(keyboardEventSource: src, virtualKey: code, keyDown: down) else { return }
    e.flags = flags
    e.post(tap: .cghidEventTap)
}

func postGlobalKeyCombo(_ combo: String, count: Int = 1) throws {
    let parsed = try parseKeyCombo(combo, layout: readCurrentKeyLayout())
    let isStandaloneMod = modifierKeyAndFlag(combo) != nil
    let repeats = max(1, min(20, count))
    for i in 0..<repeats {
        postGlobalCGKey(parsed.keyCode, parsed.flags, down: true)
        usleep(8_000)
        postGlobalCGKey(parsed.keyCode, isStandaloneMod ? [] : pidKeyUpFlags(parsed.flags), down: false)
        if i + 1 < repeats { usleep(12_000) }
    }
}

/// Global HID typing with explicit zeroed `e.flags = []` so prior Command/Shift combos
/// can never bleed into typed characters, and `\n`/`\r`/`\t` emit real Return/Tab keys.
func typeGlobalUnicode(_ text: String) {
    guard !text.isEmpty else { return }
    let src = CGEventSource(stateID: .hidSystemState)
    let chunks = planTypingChunks(text)
    for chunk in chunks {
        switch chunk {
        case .text(let run):
            let units = Array(run.utf16)
            guard let down = CGEvent(keyboardEventSource: src, virtualKey: 0, keyDown: true) else { break }
            units.withUnsafeBufferPointer { buf in
                down.keyboardSetUnicodeString(stringLength: units.count, unicodeString: buf.baseAddress!)
            }
            down.flags = []
            down.post(tap: .cghidEventTap)
            if let up = CGEvent(keyboardEventSource: src, virtualKey: 0, keyDown: false) {
                units.withUnsafeBufferPointer { buf in
                    up.keyboardSetUnicodeString(stringLength: units.count, unicodeString: buf.baseAddress!)
                }
                up.flags = []
                up.post(tap: .cghidEventTap)
            }
        case .controlKey(let code):
            postGlobalCGKey(code, [], down: true)
            usleep(6_000)
            postGlobalCGKey(code, [], down: false)
        }
    }
}

func cgMouseButton(_ name: String) -> CGMouseButton {
    switch name.lowercased() {
    case "right": return .right
    case "middle", "center": return .center
    default: return .left
    }
}

func cgMouseTypes(_ button: CGMouseButton) -> (down: CGEventType, up: CGEventType, dragged: CGEventType) {
    switch button {
    case .right: return (.rightMouseDown, .rightMouseUp, .rightMouseDragged)
    case .center: return (.otherMouseDown, .otherMouseUp, .otherMouseDragged)
    default: return (.leftMouseDown, .leftMouseUp, .leftMouseDragged)
    }
}

func postGlobalMouse(_ type: CGEventType, _ p: CGPoint, button: CGMouseButton = .left, clickState: Int64 = 1) {
    let src = CGEventSource(stateID: .hidSystemState)
    guard let e = CGEvent(mouseEventSource: src, mouseType: type, mouseCursorPosition: p, mouseButton: button) else { return }
    if type == .leftMouseDown || type == .leftMouseUp || type == .rightMouseDown ||
        type == .rightMouseUp || type == .otherMouseDown || type == .otherMouseUp {
        e.setIntegerValueField(.mouseEventClickState, value: clickState)
    }
    e.post(tap: .cghidEventTap)
}

// MARK: - Pasteboard & Foreground text.set

func pasteboardString() -> String? {
    NSPasteboard.general.string(forType: .string)
}

@discardableResult
func setPasteboardString(_ s: String) -> Int {
    let pb = NSPasteboard.general
    pb.clearContents()
    pb.setString(s, forType: .string)
    return pb.changeCount
}

func pasteTextPreservingClipboard(_ text: String, note: String) throws -> [String: Any] {
    try requirePostEventAccess("clipboard paste")
    let old = pasteboardString()
    let count = setPasteboardString(text)
    try postGlobalKeyCombo("cmd+v")
    usleep(120_000)
    let current = NSPasteboard.general.changeCount
    var restored = false
    if current == count, let old = old {
        setPasteboardString(old)
        restored = true
    }
    return [
        "method": "clipboard.paste",
        "result": ["chars": text.count, "note": note, "clipboard_restored": restored]
    ]
}

func focusedElement(of app: NSRunningApplication) -> (AXUIElement?, AXError) {
    let appEl = axElementApp(app.processIdentifier, timeoutSec: 0.6)
    let (e1, v1) = axCopy(appEl, kAXFocusedUIElementAttribute as CFString)
    if e1 == .success, let el = asAX(v1) { return (el, .success) }
    let (e2, v2) = axCopy(appEl, kAXFocusedWindowAttribute as CFString)
    if e2 == .success, let win = asAX(v2) {
        let (e3, v3) = axCopy(win, kAXFocusedUIElementAttribute as CFString)
        if e3 == .success, let el = asAX(v3) { return (el, .success) }
        return (nil, e3)
    }
    return (nil, e1 == .success ? e2 : e1)
}

func foregroundTextSet(_ text: String) throws -> [String: Any] {
    try requireAX("text.set")
    var (app, _) = try resolveApp([:])
    var (target, firstError) = focusedElement(of: app)
    if target == nil, let owner = windowOwnerApp()?.app, owner.processIdentifier != app.processIdentifier {
        app = owner
        (target, firstError) = focusedElement(of: app)
    }
    guard let el = target else {
        throw DriverError(
            "AX_NO_FOCUSED_ELEMENT",
            "no focused text element in \(app.localizedName ?? "?")",
            remediation: "focus a text field in the target app first",
            detail: [
                "app": app.localizedName ?? "",
                "pid": Int(app.processIdentifier),
                "ax_error": Int(firstError.rawValue)
            ]
        )
    }

    let role = axString(el, kAXRoleAttribute as CFString) ?? ""
    let isSecure = (axString(el, kAXSubroleAttribute as CFString) ?? "") == "AXSecureTextField"
    let editable = isEditableTextElement(el, role: role)
    let info: [String: Any] = [
        "chars": text.count,
        "role": role,
        "app": app.localizedName ?? "",
        "bundle_id": app.bundleIdentifier ?? "",
        "pid": Int(app.processIdentifier)
    ]

    guard editable else {
        throw DriverError(
            "AX_NO_TEXT_TARGET",
            "focused element in \(app.localizedName ?? "?") is '\(role)' and does not accept injected text",
            remediation: "focus a text field first",
            detail: ["role": role, "app": app.localizedName ?? "", "pid": Int(app.processIdentifier)]
        )
    }

    let valSettable = axIsSettable(el, kAXValueAttribute as CFString)
    let beforeVal: String? = isSecure ? nil : axString(el, kAXValueAttribute as CFString)
    let eValue = axSet(el, kAXValueAttribute as CFString, text as CFString)
    if eValue == .success {
        var stuck = isSecure
        if !stuck {
            for i in 0..<4 {
                let (rbErr, raw) = axCopy(el, kAXValueAttribute as CFString)
                if rbErr == .success, let rb = raw as? String {
                    if matchesReadback(rb, mode: .exact(text)) { stuck = true; break }
                } else if i == 0 && shouldAcceptNilReadback(
                    isSecure: isSecure,
                    valSettable: valSettable,
                    textEmpty: text.isEmpty,
                    hadBeforeString: beforeVal != nil,
                    afterErr: rbErr
                ) {
                    stuck = true; break
                }
                if i < 3 { usleep(15_000) }
            }
        }
        if stuck {
            return ["method": "ax.setValue", "result": info]
        }
    }

    if let prev = beforeVal, !prev.isEmpty {
        let len = axInt(el, kAXNumberOfCharactersAttribute as CFString) ?? prev.utf16.count
        _ = axSetSelectedRange(el, location: 0, length: len)
    }
    let eSel = axSet(el, kAXSelectedTextAttribute as CFString, text as CFString)
    if eSel == .success {
        var stuck = isSecure
        if !stuck {
            for i in 0..<4 {
                let (rbErr, raw) = axCopy(el, kAXValueAttribute as CFString)
                if rbErr == .success, let rb = raw as? String {
                    if matchesReadback(rb, mode: .exact(text)) { stuck = true; break }
                }
                if i < 3 { usleep(15_000) }
            }
        }
        if stuck {
            return ["method": "ax.setSelectedText", "result": info]
        }
    }

    if text.isEmpty {
        try requirePostEventAccess("text.set")
        try postGlobalKeyCombo("cmd+a")
        usleep(20_000)
        try postGlobalKeyCombo("delete")
        return ["method": "cgevent.clear", "result": info]
    }
    var extra = info
    extra["ax_setvalue"] = Int(eValue.rawValue)
    extra["ax_selectedtext"] = Int(eSel.rawValue)
    return try pasteTextPreservingClipboard(text, note: jsonLine(extra))
}

// MARK: - SkyLight Background Input Primitives

func withPidModifiers(pid: pid_t, modifiers: [String], attachAuth: Bool = true, body: () throws -> Void) rethrows {
    let (_, keys) = parseModifierFlagsList(modifiers)
    guard !keys.isEmpty else {
        try body()
        return
    }
    let sl = SkyLightBridge.shared
    let src = CGEventSource(stateID: .hidSystemState)
    var activeFlags: CGEventFlags = []
    var pressed: [(CGKeyCode, CGEventFlags)] = []
    for (code, flag) in keys {
        activeFlags.insert(flag)
        if let ev = CGEvent(keyboardEventSource: src, virtualKey: code, keyDown: true) {
            ev.flags = activeFlags
            sl.postToPid(pid, event: ev, attachAuthMessage: attachAuth)
        }
        pressed.append((code, flag))
        usleep(8_000)
    }
    defer {
        for (code, flag) in pressed.reversed() {
            activeFlags.remove(flag)
            if let ev = CGEvent(keyboardEventSource: src, virtualKey: code, keyDown: false) {
                ev.flags = activeFlags
                sl.postToPid(pid, event: ev, attachAuthMessage: attachAuth)
            }
            usleep(8_000)
        }
    }
    try body()
}

func stampAndPostMouse(
    pid: pid_t,
    windowId: Int?,
    windowOrigin: CGPoint?,
    event: CGEvent,
    phase: Int64,
    clickState: Int64,
    buttonNumber: Int64,
    subtype: Int64,
    groupId: Int64,
    flags: CGEventFlags,
    offScreen: Bool = false
) -> String {
    let sl = SkyLightBridge.shared
    sl.setIntegerField(event, 0, phase)
    sl.setIntegerField(event, 1, clickState)
    sl.setIntegerField(event, 3, buttonNumber)
    sl.setIntegerField(event, 7, subtype)
    sl.setIntegerField(event, 40, Int64(pid))
    if let wid = windowId, wid > 0 {
        sl.setIntegerField(event, 51, Int64(wid))
        sl.setIntegerField(event, 91, Int64(wid))
        sl.setIntegerField(event, 92, Int64(wid))
    }
    sl.setIntegerField(event, 58, groupId)
    if offScreen {
        sl.setWindowLocation(event, x: -1.0, y: -1.0)
    } else {
        let loc = clickStampPoint(screen: event.location, windowOrigin: windowOrigin)
        sl.setWindowLocation(event, x: loc.0, y: loc.1)
    }
    event.flags = flags
    return sl.postToPid(pid, event: event, attachAuthMessage: false)
}

func performBackgroundClick(
    target: BackgroundTarget,
    point: CGPoint,
    button: String,
    count: Int,
    modifiers: [String],
    sendPrimer: Bool
) throws -> [String: Any] {
    try requirePostEventAccess("bg.click")
    let sl = SkyLightBridge.shared
    var focusedNoRaise = false
    if let wid = target.windowId, wid > 0 {
        let isRemoteXpc = target.remoteXpcPid != nil
        if isRemoteXpc, let hostWid = target.hostWindowId, hostWid > 0 {
            _ = try? sl.prepareBackgroundWindow(pid: target.hostPid, windowId: hostWid, makeKey: false, strictKey: false, appActive: target.appActive)
            usleep(25_000)
        }
        let treatActive = !isRemoteXpc && target.appActive
        focusedNoRaise = try sl.prepareBackgroundWindow(pid: target.pid, windowId: wid, makeKey: false, strictKey: false, appActive: treatActive)
        if !treatActive {
            usleep(40_000)
        }
    }

    guard let src = CGEventSource(stateID: .hidSystemState) else {
        throw DriverError("EVENT_CREATE_FAILED", "CGEventSource creation failed")
    }
    let (flags, _) = parseModifierFlagsList(modifiers)
    let gid = Int64(DispatchTime.now().uptimeNanoseconds & 0x7FFF_FFFF)
    let winOrigin = target.windowBounds?.origin
    let clicks = max(1, min(3, count))

    let cgBtn: CGMouseButton
    let downType: CGEventType
    let upType: CGEventType
    let btnNum: Int64
    switch button {
    case "right":
        cgBtn = .right; downType = .rightMouseDown; upType = .rightMouseUp; btnNum = 1
    case "middle":
        cgBtn = .center; downType = .otherMouseDown; upType = .otherMouseUp; btnNum = 2
    default:
        cgBtn = .left; downType = .leftMouseDown; upType = .leftMouseUp; btnNum = 0
    }

    var transport = "skylight"
    try withPidModifiers(pid: target.pid, modifiers: modifiers) {
        if let mv = CGEvent(mouseEventSource: src, mouseType: .mouseMoved, mouseCursorPosition: point, mouseButton: .left) {
            transport = stampAndPostMouse(
                pid: target.pid, windowId: target.windowId, windowOrigin: winOrigin,
                event: mv, phase: 2, clickState: 0, buttonNumber: 0, subtype: 3, groupId: gid, flags: flags
            )
            usleep(15_000)
        }

        if button == "left" && sendPrimer && (target.windowId ?? 0) > 0 {
            let offPt = CGPoint(x: -1, y: -1)
            if let pd = CGEvent(mouseEventSource: src, mouseType: .leftMouseDown, mouseCursorPosition: offPt, mouseButton: .left),
               let pu = CGEvent(mouseEventSource: src, mouseType: .leftMouseUp, mouseCursorPosition: offPt, mouseButton: .left) {
                _ = stampAndPostMouse(
                    pid: target.pid, windowId: target.windowId, windowOrigin: winOrigin,
                    event: pd, phase: 1, clickState: 1, buttonNumber: 0, subtype: 3, groupId: gid, flags: flags, offScreen: true
                )
                usleep(1_000)
                _ = stampAndPostMouse(
                    pid: target.pid, windowId: target.windowId, windowOrigin: winOrigin,
                    event: pu, phase: 2, clickState: 1, buttonNumber: 0, subtype: 3, groupId: gid, flags: flags, offScreen: true
                )
                usleep(60_000)
            }
        }

        for idx in 1...clicks {
            guard let dn = CGEvent(mouseEventSource: src, mouseType: downType, mouseCursorPosition: point, mouseButton: cgBtn),
                  let up = CGEvent(mouseEventSource: src, mouseType: upType, mouseCursorPosition: point, mouseButton: cgBtn) else {
                throw DriverError("EVENT_CREATE_FAILED", "failed to create mouse click events")
            }
            transport = stampAndPostMouse(
                pid: target.pid, windowId: target.windowId, windowOrigin: winOrigin,
                event: dn, phase: 3, clickState: Int64(idx), buttonNumber: btnNum, subtype: 3, groupId: gid, flags: flags
            )
            usleep(28_000)
            transport = stampAndPostMouse(
                pid: target.pid, windowId: target.windowId, windowOrigin: winOrigin,
                event: up, phase: 3, clickState: Int64(idx), buttonNumber: btnNum, subtype: 3, groupId: gid, flags: flags
            )
            if idx < clicks {
                usleep(55_000)
            }
        }
    }

    var res: [String: Any] = [
        "pid": Int(target.pid),
        "app": target.appName,
        "x": cleanCoord(point.x),
        "y": cleanCoord(point.y),
        "button": button,
        "count": clicks,
        "transport": transport,
        "focus_without_raise": focusedNoRaise,
        "background": true,
        "cursor_moved": false
    ]
    attachTargetMetadata(target, into: &res)
    return res
}

// MARK: - Background Hover & AXShowAlternateUI Reveal

private var lastRevealedHoverElement: AXUIElement? = nil

private func restorePreviousHoverUI(keeping: AXUIElement?) {
    guard let prev = lastRevealedHoverElement else { return }
    if let keep = keeping, CFEqual(prev, keep) { return }
    _ = AXUIElementPerformAction(prev, "AXShowDefaultUI" as CFString)
    lastRevealedHoverElement = nil
}

struct AlternateUIReveal {
    let revealed: Bool
    let visible: Bool?
    let elementsBefore: Int
    let elementsAfter: Int
}

private func axSubtreeSize(_ el: AXUIElement, depth: Int) -> Int {
    guard depth > 0 else { return 0 }
    let (err, val) = axCopy(el, kAXChildrenAttribute as CFString)
    guard err == .success, let children = val as? [AXUIElement] else { return 0 }
    var total = 0
    for c in children {
        total += 1 + axSubtreeSize(c, depth: depth - 1)
    }
    return total
}

func tryRevealAlternateUI(element: AXUIElement) -> AlternateUIReveal {
    var cur: AXUIElement? = element
    for _ in 0...6 {
        guard let el = cur else { break }
        if axActions(el).contains("AXShowAlternateUI") {
            restorePreviousHoverUI(keeping: el)
            let before = axSubtreeSize(el, depth: 4)
            if AXUIElementPerformAction(el, "AXShowAlternateUI" as CFString) == .success {
                lastRevealedHoverElement = el
                usleep(120_000)
                let visible = axBool(el, "AXAlternateUIVisible" as CFString)
                let after = axSubtreeSize(el, depth: 4)
                return AlternateUIReveal(revealed: true, visible: visible, elementsBefore: before, elementsAfter: after)
            }
            return AlternateUIReveal(revealed: false, visible: nil, elementsBefore: before, elementsAfter: before)
        }
        let (err, parentVal) = axCopy(el, kAXParentAttribute as CFString)
        cur = (err == .success) ? asAX(parentVal) : nil
    }
    restorePreviousHoverUI(keeping: nil)
    return AlternateUIReveal(revealed: false, visible: nil, elementsBefore: 0, elementsAfter: 0)
}

func tryRevealAlternateUIAt(pid: pid_t, windowId: Int?, point: CGPoint) -> AlternateUIReveal {
    guard AXIsProcessTrusted() else {
        return AlternateUIReveal(revealed: false, visible: nil, elementsBefore: 0, elementsAfter: 0)
    }
    let appEl = axElementApp(pid, timeoutSec: 0.3)
    var hit: AXUIElement?
    let err = AXUIElementCopyElementAtPosition(appEl, Float(point.x), Float(point.y), &hit)
    guard err == .success, let el = hit else {
        restorePreviousHoverUI(keeping: nil)
        return AlternateUIReveal(revealed: false, visible: nil, elementsBefore: 0, elementsAfter: 0)
    }
    if let wantWid = windowId, wantWid > 0 {
        guard let hitWid = axWindowIDForElement(el), hitWid == wantWid else {
            restorePreviousHoverUI(keeping: nil)
            return AlternateUIReveal(revealed: false, visible: nil, elementsBefore: 0, elementsAfter: 0)
        }
    }
    return tryRevealAlternateUI(element: el)
}

func performBackgroundMove(target: BackgroundTarget, point: CGPoint, revealAlternateUI: Bool, directElement: AXUIElement? = nil) throws -> [String: Any] {
    try requirePostEventAccess("bg.move")
    guard let src = CGEventSource(stateID: .hidSystemState),
          let mv = CGEvent(mouseEventSource: src, mouseType: .mouseMoved, mouseCursorPosition: point, mouseButton: .left) else {
        throw DriverError("EVENT_CREATE_FAILED", "failed to create mouseMoved event")
    }
    let gid = Int64(DispatchTime.now().uptimeNanoseconds & 0x7FFF_FFFF)
    let transport = stampAndPostMouse(
        pid: target.pid, windowId: target.windowId, windowOrigin: target.windowBounds?.origin,
        event: mv, phase: 2, clickState: 0, buttonNumber: 0, subtype: 3, groupId: gid, flags: []
    )
    var altReveal = AlternateUIReveal(revealed: false, visible: nil, elementsBefore: 0, elementsAfter: 0)
    if revealAlternateUI {
        if let el = directElement {
            altReveal = tryRevealAlternateUI(element: el)
        } else {
            altReveal = tryRevealAlternateUIAt(pid: target.pid, windowId: target.windowId, point: point)
        }
    }
    var res: [String: Any] = [
        "pid": Int(target.pid),
        "app": target.appName,
        "x": cleanCoord(point.x),
        "y": cleanCoord(point.y),
        "transport": transport,
        "alternate_ui_revealed": altReveal.revealed,
        "background": true,
        "cursor_moved": false
    ]
    if altReveal.revealed {
        if let vis = altReveal.visible { res["alternate_ui_visible"] = vis }
        res["elements_before"] = altReveal.elementsBefore
        res["elements_after"] = altReveal.elementsAfter
    }
    attachTargetMetadata(target, into: &res)
    return res
}

func performBackgroundDrag(
    target: BackgroundTarget,
    from: CGPoint,
    to: CGPoint,
    button: String,
    durationMs: Int,
    stepsArg: Int?,
    modifiers: [String]
) throws -> [String: Any] {
    try requirePostEventAccess("bg.drag")
    let sl = SkyLightBridge.shared
    var focusedNoRaise = false
    if let wid = target.windowId, wid > 0 {
        let isRemoteXpc = target.remoteXpcPid != nil
        if isRemoteXpc, let hostWid = target.hostWindowId, hostWid > 0 {
            _ = try? sl.prepareBackgroundWindow(pid: target.hostPid, windowId: hostWid, makeKey: false, strictKey: false, appActive: target.appActive)
            usleep(25_000)
        }
        let treatActive = !isRemoteXpc && target.appActive
        focusedNoRaise = try sl.prepareBackgroundWindow(pid: target.pid, windowId: wid, makeKey: false, strictKey: false, appActive: treatActive)
        if !treatActive {
            usleep(40_000)
        }
    }

    guard let src = CGEventSource(stateID: .hidSystemState) else {
        throw DriverError("EVENT_CREATE_FAILED", "CGEventSource creation failed")
    }
    let (flags, _) = parseModifierFlagsList(modifiers)
    let gid = Int64(DispatchTime.now().uptimeNanoseconds & 0x7FFF_FFFF)
    let winOrigin = target.windowBounds?.origin
    let clampedDur = max(0, min(2000, durationMs))
    let steps = max(1, min(60, stepsArg ?? max(4, min(24, clampedDur / 16))))
    let stepDelayUs = UInt32((clampedDur * 1000) / steps)

    let cgBtn: CGMouseButton
    let downType: CGEventType
    let dragType: CGEventType
    let upType: CGEventType
    let btnNum: Int64
    switch button {
    case "right":
        cgBtn = .right; downType = .rightMouseDown; dragType = .rightMouseDragged; upType = .rightMouseUp; btnNum = 1
    case "middle":
        cgBtn = .center; downType = .otherMouseDown; dragType = .otherMouseDragged; upType = .otherMouseUp; btnNum = 2
    default:
        cgBtn = .left; downType = .leftMouseDown; dragType = .leftMouseDragged; upType = .leftMouseUp; btnNum = 0
    }

    var transport = "skylight"
    try withPidModifiers(pid: target.pid, modifiers: modifiers) {
        if let mv = CGEvent(mouseEventSource: src, mouseType: .mouseMoved, mouseCursorPosition: from, mouseButton: .left) {
            transport = stampAndPostMouse(
                pid: target.pid, windowId: target.windowId, windowOrigin: winOrigin,
                event: mv, phase: 2, clickState: 0, buttonNumber: 0, subtype: 3, groupId: gid, flags: flags
            )
            usleep(15_000)
        }
        if button == "left" && (target.windowId ?? 0) > 0 {
            let offPt = CGPoint(x: -1, y: -1)
            if let pd = CGEvent(mouseEventSource: src, mouseType: .leftMouseDown, mouseCursorPosition: offPt, mouseButton: .left),
               let pu = CGEvent(mouseEventSource: src, mouseType: .leftMouseUp, mouseCursorPosition: offPt, mouseButton: .left) {
                _ = stampAndPostMouse(
                    pid: target.pid, windowId: target.windowId, windowOrigin: winOrigin,
                    event: pd, phase: 1, clickState: 1, buttonNumber: 0, subtype: 3, groupId: gid, flags: flags, offScreen: true
                )
                usleep(1_000)
                _ = stampAndPostMouse(
                    pid: target.pid, windowId: target.windowId, windowOrigin: winOrigin,
                    event: pu, phase: 2, clickState: 1, buttonNumber: 0, subtype: 3, groupId: gid, flags: flags, offScreen: true
                )
                usleep(60_000)
            }
        }
        guard let dn = CGEvent(mouseEventSource: src, mouseType: downType, mouseCursorPosition: from, mouseButton: cgBtn) else {
            throw DriverError("EVENT_CREATE_FAILED", "failed to create drag down event")
        }
        transport = stampAndPostMouse(
            pid: target.pid, windowId: target.windowId, windowOrigin: winOrigin,
            event: dn, phase: 3, clickState: 1, buttonNumber: btnNum, subtype: 0, groupId: gid, flags: flags
        )
        usleep(30_000)

        for i in 1...steps {
            let t = CGFloat(i) / CGFloat(steps)
            let pt = CGPoint(x: from.x + (to.x - from.x) * t, y: from.y + (to.y - from.y) * t)
            if let dr = CGEvent(mouseEventSource: src, mouseType: dragType, mouseCursorPosition: pt, mouseButton: cgBtn) {
                transport = stampAndPostMouse(
                    pid: target.pid, windowId: target.windowId, windowOrigin: winOrigin,
                    event: dr, phase: 3, clickState: 1, buttonNumber: btnNum, subtype: 0, groupId: gid, flags: flags
                )
            }
            if i == steps {
                usleep(max(stepDelayUs, 40_000))
            } else if stepDelayUs > 0 {
                usleep(stepDelayUs)
            }
        }

        guard let up = CGEvent(mouseEventSource: src, mouseType: upType, mouseCursorPosition: to, mouseButton: cgBtn) else {
            throw DriverError("EVENT_CREATE_FAILED", "failed to create drag up event")
        }
        transport = stampAndPostMouse(
            pid: target.pid, windowId: target.windowId, windowOrigin: winOrigin,
            event: up, phase: 3, clickState: 1, buttonNumber: btnNum, subtype: 0, groupId: gid, flags: flags
        )
        usleep(40_000)
    }

    var res: [String: Any] = [
        "pid": Int(target.pid),
        "app": target.appName,
        "from_x": cleanCoord(from.x),
        "from_y": cleanCoord(from.y),
        "to_x": cleanCoord(to.x),
        "to_y": cleanCoord(to.y),
        "button": button,
        "steps": steps,
        "transport": transport,
        "focus_without_raise": focusedNoRaise,
        "background": true,
        "cursor_moved": false
    ]
    attachTargetMetadata(target, into: &res)
    return res
}

func performBackgroundScroll(
    target: BackgroundTarget,
    point: CGPoint,
    dy: Int,
    dx: Int,
    ticks: Int
) throws -> [String: Any] {
    try requirePostEventAccess("bg.scroll")
    guard let src = CGEventSource(stateID: .hidSystemState) else {
        throw DriverError("EVENT_CREATE_FAILED", "CGEventSource creation failed")
    }
    let sl = SkyLightBridge.shared
    let winOrigin = target.windowBounds?.origin
    let gid = Int64(DispatchTime.now().uptimeNanoseconds & 0x7FFF_FFFF)

    if let mv = CGEvent(mouseEventSource: src, mouseType: .mouseMoved, mouseCursorPosition: point, mouseButton: .left) {
        _ = stampAndPostMouse(
            pid: target.pid, windowId: target.windowId, windowOrigin: winOrigin,
            event: mv, phase: 2, clickState: 0, buttonNumber: 0, subtype: 3, groupId: gid, flags: []
        )
        usleep(15_000)
    }

    let safeTicks = max(1, min(20, ticks))
    let w1 = Int32(max(-100, min(100, dy)))
    let w2 = Int32(max(-100, min(100, dx)))
    let scrollStamp = scrollStampPoint(screen: point, windowOrigin: winOrigin)
    var transport = "skylight"

    for t in 0..<safeTicks {
        guard let ev = CGEvent(scrollWheelEvent2Source: src, units: .line, wheelCount: 2, wheel1: w1, wheel2: w2, wheel3: 0) else {
            throw DriverError("EVENT_CREATE_FAILED", "failed to create scrollWheel event")
        }
        ev.location = point
        sl.setWindowLocation(ev, x: scrollStamp.0, y: scrollStamp.1)
        sl.setIntegerField(ev, 40, Int64(target.pid))
        if let wid = target.windowId, wid > 0 {
            sl.setIntegerField(ev, 51, Int64(wid))
            sl.setIntegerField(ev, 91, Int64(wid))
            sl.setIntegerField(ev, 92, Int64(wid))
        }
        ev.flags = []
        transport = sl.postToPid(target.pid, event: ev, attachAuthMessage: false)
        if t + 1 < safeTicks {
            usleep(25_000)
        }
    }

    var res: [String: Any] = [
        "pid": Int(target.pid),
        "app": target.appName,
        "x": cleanCoord(point.x),
        "y": cleanCoord(point.y),
        "dy": dy,
        "dx": dx,
        "ticks": safeTicks,
        "transport": transport,
        "background": true,
        "cursor_moved": false
    ]
    attachTargetMetadata(target, into: &res)
    return res
}

func performBackgroundKey(
    target: BackgroundTarget,
    combo: String,
    mode: String,
    count: Int,
    noAuth: Bool
) throws -> [String: Any] {
    try requirePostEventAccess("bg.key")
    let parsed = try parseKeyCombo(combo, layout: readCurrentKeyLayout())
    let sl = SkyLightBridge.shared
    var focusedNoRaise = false
    if let wid = target.windowId, wid > 0 {
        let isRemoteXpc = target.remoteXpcPid != nil
        if isRemoteXpc, let hostWid = target.hostWindowId, hostWid > 0 {
            _ = try? sl.prepareBackgroundWindow(
                pid: target.hostPid,
                windowId: hostWid,
                makeKey: true,
                strictKey: false,
                appActive: target.appActive
            )
            usleep(40_000)
        }
        focusedNoRaise = try sl.prepareBackgroundWindow(
            pid: target.pid,
            windowId: wid,
            makeKey: !isRemoteXpc,
            strictKey: target.hasExplicitWindowSelector && !isRemoteXpc,
            appActive: !isRemoteXpc && target.appActive
        )
        if isRemoteXpc || !target.appActive {
            usleep(35_000)
        }
    }
    guard let src = CGEventSource(stateID: .hidSystemState) else {
        throw DriverError("EVENT_CREATE_FAILED", "CGEventSource creation failed")
    }
    let attachAuth = !noAuth
    let repeats = max(1, min(20, count))
    var transport = "skylight"

    let isStandaloneModifier = modifierKeyAndFlag(combo) != nil
    for i in 0..<repeats {
        if mode == "down" || mode == "press" {
            guard let kd = CGEvent(keyboardEventSource: src, virtualKey: parsed.keyCode, keyDown: true) else {
                throw DriverError("EVENT_CREATE_FAILED", "failed to create keyDown event")
            }
            kd.flags = parsed.flags
            transport = sl.postToPid(target.pid, event: kd, attachAuthMessage: attachAuth)
            if mode == "press" {
                usleep(8_000)
            }
        }
        if mode == "up" || mode == "press" {
            guard let ku = CGEvent(keyboardEventSource: src, virtualKey: parsed.keyCode, keyDown: false) else {
                throw DriverError("EVENT_CREATE_FAILED", "failed to create keyUp event")
            }
            ku.flags = isStandaloneModifier ? [] : pidKeyUpFlags(parsed.flags)
            transport = sl.postToPid(target.pid, event: ku, attachAuthMessage: attachAuth)
        }
        if i + 1 < repeats {
            usleep(12_000)
        }
    }

    var res: [String: Any] = [
        "pid": Int(target.pid),
        "app": target.appName,
        "combo": combo,
        "mode": mode,
        "count": repeats,
        "auth_attached": attachAuth && sl.isAuthAvailable,
        "transport": transport,
        "focus_without_raise": focusedNoRaise,
        "background": true,
        "cursor_moved": false
    ]
    attachTargetMetadata(target, into: &res)
    return res
}

func performBackgroundType(
    target: BackgroundTarget,
    text: String,
    delayMs: Int,
    noAuth: Bool
) throws -> [String: Any] {
    try requirePostEventAccess("bg.type")
    let sl = SkyLightBridge.shared
    var focusedNoRaise = false
    if let wid = target.windowId, wid > 0 {
        let isRemoteXpc = target.remoteXpcPid != nil
        if isRemoteXpc, let hostWid = target.hostWindowId, hostWid > 0 {
            _ = try? sl.prepareBackgroundWindow(
                pid: target.hostPid,
                windowId: hostWid,
                makeKey: true,
                strictKey: false,
                appActive: target.appActive
            )
            usleep(40_000)
        }
        focusedNoRaise = try sl.prepareBackgroundWindow(
            pid: target.pid,
            windowId: wid,
            makeKey: !isRemoteXpc,
            strictKey: target.hasExplicitWindowSelector && !isRemoteXpc,
            appActive: !isRemoteXpc && target.appActive
        )
        if isRemoteXpc || !target.appActive {
            usleep(35_000)
        }
    }
    guard let src = CGEventSource(stateID: .hidSystemState) else {
        throw DriverError("EVENT_CREATE_FAILED", "CGEventSource creation failed")
    }
    let attachAuth = !noAuth
    let clampedDelayMs = max(0, min(200, delayMs))
    var transport = "skylight"
    var chunkCount = 0

    func postKeyPair(keyCode: CGKeyCode, utf16: [UniChar]?) throws {
        guard let kd = CGEvent(keyboardEventSource: src, virtualKey: keyCode, keyDown: true),
              let ku = CGEvent(keyboardEventSource: src, virtualKey: keyCode, keyDown: false) else {
            throw DriverError("EVENT_CREATE_FAILED", "failed to create typing keyboard events")
        }
        if var buf = utf16 {
            kd.keyboardSetUnicodeString(stringLength: buf.count, unicodeString: &buf)
            ku.keyboardSetUnicodeString(stringLength: buf.count, unicodeString: &buf)
        }
        kd.flags = []
        ku.flags = []
        transport = sl.postToPid(target.pid, event: kd, attachAuthMessage: attachAuth)
        usleep(8_000)
        transport = sl.postToPid(target.pid, event: ku, attachAuthMessage: attachAuth)
        usleep(8_000)
    }

    if clampedDelayMs == 0 {
        let chunks = planTypingChunks(text)
        chunkCount = chunks.count
        for chunk in chunks {
            switch chunk {
            case .text(let run):
                try postKeyPair(keyCode: 0, utf16: Array(run.utf16))
            case .controlKey(let code):
                try postKeyPair(keyCode: code, utf16: nil)
            }
        }
    } else {
        for ch in text {
            if ch == "\r\n" || ch == "\n" || ch == "\r" {
                chunkCount += 1
                try postKeyPair(keyCode: 36, utf16: nil)
            } else if ch == "\t" {
                chunkCount += 1
                try postKeyPair(keyCode: 48, utf16: nil)
            } else {
                let s = String(ch)
                let units = Array(s.utf16)
                if units.count <= 16 {
                    chunkCount += 1
                    try postKeyPair(keyCode: 0, utf16: units)
                } else {
                    for sub in planTypingChunks(s) {
                        chunkCount += 1
                        if case .text(let run) = sub {
                            try postKeyPair(keyCode: 0, utf16: Array(run.utf16))
                        }
                    }
                }
            }
            usleep(UInt32(clampedDelayMs * 1000))
        }
    }

    var res: [String: Any] = [
        "pid": Int(target.pid),
        "app": target.appName,
        "chars": text.count,
        "chunks": chunkCount,
        "auth_attached": attachAuth && sl.isAuthAvailable,
        "transport": transport,
        "focus_without_raise": focusedNoRaise,
        "background": true,
        "cursor_moved": false
    ]
    attachTargetMetadata(target, into: &res)
    return res
}

func performBackgroundTextSet(_ args: [String: Any]) throws -> [String: Any] {
    try requireAX("bg.text_set")
    guard let text = args["text"] as? String else {
        throw DriverError("BAD_ARGS", "text is required for bg.text_set")
    }
    let target = try resolveBackgroundTarget(args, hitTestPoint: nil, requireWindow: false)
    let isRemoteXpc = target.remoteXpcPid != nil
    if let wid = target.windowId, wid > 0 {
        if isRemoteXpc, let hostWid = target.hostWindowId, hostWid > 0 {
            _ = try? SkyLightBridge.shared.prepareBackgroundWindow(
                pid: target.hostPid,
                windowId: hostWid,
                makeKey: true,
                strictKey: false,
                appActive: target.appActive
            )
            usleep(40_000)
        }
        _ = try SkyLightBridge.shared.prepareBackgroundWindow(
            pid: target.pid,
            windowId: wid,
            makeKey: !isRemoteXpc,
            strictKey: target.hasExplicitWindowSelector && !isRemoteXpc,
            appActive: !isRemoteXpc && target.appActive
        )
        if isRemoteXpc || !target.appActive { usleep(30_000) }
    }
    let appEl = axElementApp(target.hostPid, timeoutSec: 0.6)
    let (fe, fv) = axCopy(appEl, kAXFocusedUIElementAttribute as CFString)
    guard fe == .success, let fel = asAX(fv) else {
        throw DriverError(
            "AX_NO_TEXT_TARGET",
            "no focused UI element in \(target.appName) for background text.set",
            remediation: "focus or click a text field in the target window first, or use macos_element(set_value)"
        )
    }
    if target.hasExplicitWindowSelector, let wantWid = target.hostWindowId ?? target.windowId, wantWid > 0 {
        if let felWid = axWindowIDForElement(fel) {
            let matchesHost = axElementBelongsToWindowOrSheet(fel, targetWid: wantWid)
            let matchesDelivery = (target.windowId != nil && felWid == target.windowId!)
            let matchesRemoteXpcOwner = (target.remoteXpcPid != nil && SkyLightBridge.shared.windowOwnerPid(windowId: felWid) == target.remoteXpcPid)
            if !matchesHost && !matchesDelivery && !matchesRemoteXpcOwner {
                throw DriverError(
                    "AX_NO_TEXT_TARGET",
                    "focused UI element in \(target.appName) belongs to window \(felWid), not target window \(wantWid)",
                    remediation: "click a text field inside window \(wantWid) first, or use macos_element(set_value)",
                    detail: ["target_window_id": wantWid, "focused_element_window_id": felWid]
                )
            }
        }
    }
    let role = axString(fel, kAXRoleAttribute as CFString) ?? ""
    let isSecure = (axString(fel, kAXSubroleAttribute as CFString) ?? "") == "AXSecureTextField"
    guard isEditableTextElement(fel, role: role) else {
        throw DriverError(
            "AX_NO_TEXT_TARGET",
            "focused element in \(target.appName) has non-editable role '\(role)' (refusing blind Cmd+A/Delete)",
            remediation: "click an editable text field first, or use text.type explicitly",
            detail: ["role": role]
        )
    }

    let valSettable = axIsSettable(fel, kAXValueAttribute as CFString)
    let beforeVal: String? = isSecure ? nil : axString(fel, kAXValueAttribute as CFString)
    let errVal = AXUIElementSetAttributeValue(fel, kAXValueAttribute as CFString, text as CFString)
    if errVal == .success {
        var stuck = isSecure
        if !stuck {
            for i in 0..<3 {
                let (rbErr, raw) = axCopy(fel, kAXValueAttribute as CFString)
                if rbErr == .success, let rb = raw as? String {
                    if rb == text { stuck = true; break }
                } else if i == 0 && shouldAcceptNilReadback(
                    isSecure: isSecure,
                    valSettable: valSettable,
                    textEmpty: text.isEmpty,
                    hadBeforeString: beforeVal != nil,
                    afterErr: rbErr
                ) {
                    stuck = true; break
                }
                if i < 2 { usleep(15_000) }
            }
        }
        if stuck {
            var res: [String: Any] = [
                "pid": Int(target.pid),
                "app": target.appName,
                "chars": text.count,
                "applied": true,
                "background": true,
                "cursor_moved": false
            ]
            attachTargetMetadata(target, into: &res)
            return ["method": "bg.ax.setValue", "result": res]
        }
    }

    _ = try performBackgroundKey(target: target, combo: "cmd+a", mode: "press", count: 1, noAuth: false)
    usleep(20_000)
    _ = try performBackgroundKey(target: target, combo: "delete", mode: "press", count: 1, noAuth: false)
    if !text.isEmpty {
        usleep(20_000)
        _ = try performBackgroundType(target: target, text: text, delayMs: 0, noAuth: false)
    }
    var res: [String: Any] = [
        "pid": Int(target.pid),
        "app": target.appName,
        "chars": text.count,
        "applied": true,
        "background": true,
        "cursor_moved": false
    ]
    attachTargetMetadata(target, into: &res)
    return ["method": "skylight.bg.text_set", "result": res]
}
