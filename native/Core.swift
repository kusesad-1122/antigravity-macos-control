import Foundation
import Darwin
import Cocoa
import ApplicationServices
import CoreGraphics

// MARK: - Engine Identity, Errors, Timing & Cached TCC

let ENGINE_VERSION = "1.0.0"
let ENGINE_STARTED = Date()
let driverExecutablePath: String = Bundle.main.executablePath ?? {
    let a = CommandLine.arguments[0]
    return a.hasPrefix("/") ? a : FileManager.default.currentDirectoryPath + "/" + a
}()

struct DriverError: Error {
    let code: String, message: String, remediation: String?, detail: [String: Any]?
    init(_ code: String, _ message: String, remediation: String? = nil, detail: [String: Any]? = nil) {
        self.code = code; self.message = message; self.remediation = remediation; self.detail = detail
    }
}

@inline(__always) func nowMicros() -> UInt64 { DispatchTime.now().uptimeNanoseconds / 1000 }

@inline(__always) func pumpRunLoop() {
    var spins = 0
    while spins < 8 && CFRunLoopRunInMode(.defaultMode, 0.0, true) == .handledSource { spins += 1 }
}

private final class TCCFlag {
    private var granted = false
    private var checkedUs: UInt64 = 0
    private let probe: () -> Bool
    init(_ probe: @escaping () -> Bool) { self.probe = probe }
    func check(forceRefresh: Bool = false) -> Bool {
        if granted { return true }
        let now = nowMicros()
        if !forceRefresh && checkedUs > 0 && now &- checkedUs < 1_000_000 { return false }
        checkedUs = now
        if probe() { granted = true; return true }
        return false
    }
}

private let tccPost = TCCFlag(CGPreflightPostEventAccess)
private let tccScreen = TCCFlag(CGPreflightScreenCaptureAccess)
private let tccListen = TCCFlag(CGPreflightListenEventAccess)

func cachedPostEventAccess(forceRefresh: Bool = false) -> Bool { tccPost.check(forceRefresh: forceRefresh) }
func cachedScreenCaptureAccess(forceRefresh: Bool = false) -> Bool { tccScreen.check(forceRefresh: forceRefresh) }
func cachedListenEventAccess(forceRefresh: Bool = false) -> Bool { tccListen.check(forceRefresh: forceRefresh) }

// MARK: - Coercion, Geometry, Fast UTF-8 JSON & Plist Helpers

func optDouble(_ v: Any?) -> Double? {
    if let d = v as? Double { return d.isFinite ? d : nil }
    if let i = v as? Int { return Double(i) }
    if let n = v as? NSNumber, CFGetTypeID(n as CFTypeRef) != CFBooleanGetTypeID() {
        let d = n.doubleValue; return d.isFinite ? d : nil
    }
    return nil
}

@inline(__always) func numVal(_ v: Any?, default def: Double = 0) -> Double { optDouble(v) ?? def }

func optInt(_ v: Any?) -> Int? {
    if let i = v as? Int { return i }
    guard let d = optDouble(v), d >= Double(Int.min) && d < Double(Int.max) else { return nil }
    return Int(d)
}

@inline(__always) func intVal(_ v: Any?, default def: Int = 0) -> Int { optInt(v) ?? def }
@inline(__always) func safePid(_ raw: Int) -> pid_t? { raw > 0 && raw <= Int(pid_t.max) ? pid_t(raw) : nil }
@inline(__always) func safeWindowID32(_ raw: Int) -> UInt32? { raw > 0 && raw <= Int(UInt32.max) ? UInt32(raw) : nil }
@inline(__always) func strVal(_ v: Any?) -> String? { (v as? String).flatMap { $0.isEmpty ? nil : $0 } }
@inline(__always) func cleanCoord(_ v: CGFloat) -> Double { (Double(v) * 2.0).rounded() / 2.0 }

func clampedInt(_ d: Double, min lo: Int, max hi: Int) -> Int {
    guard d.isFinite else { return lo }
    return d <= Double(lo) ? lo : (d >= Double(hi) ? hi : Int(d.rounded()))
}

func clampedInt32(_ d: Double, min lo: Int32 = Int32.min, max hi: Int32 = Int32.max) -> Int32 {
    guard d.isFinite else { return 0 }
    return d <= Double(lo) ? lo : (d >= Double(hi) ? hi : Int32(d.rounded()))
}

func boolVal(_ v: Any?, default def: Bool = false) -> Bool {
    if let b = v as? Bool { return b }
    if let i = v as? Int { return i != 0 }
    return (v as? NSNumber)?.boolValue ?? def
}

func rectDict(_ r: CGRect) -> [String: Any] { ["x": cleanCoord(r.origin.x), "y": cleanCoord(r.origin.y), "w": cleanCoord(r.size.width), "h": cleanCoord(r.size.height)] }
func centerDict(_ r: CGRect) -> [String: Any] { ["x": cleanCoord(r.midX), "y": cleanCoord(r.midY)] }

func parseRegionArg(_ raw: Any?) throws -> CGRect? {
    guard let raw = raw, !(raw is NSNull) else { return nil }
    guard let dict = raw as? [String: Any], let x = optDouble(dict["x"]), let y = optDouble(dict["y"]),
          let w = optDouble(dict["w"] ?? dict["width"]), let h = optDouble(dict["h"] ?? dict["height"]), w > 0 && h > 0 else {
        throw DriverError("BAD_ARGS", "region must be an object {x, y, w, h} with finite numbers and w > 0, h > 0")
    }
    return CGRect(x: x, y: y, width: w, height: h)
}

private let hexDigits: [UInt8] = Array("0123456789abcdef".utf8)

private func appendJsonString(_ s: String, to out: inout [UInt8]) {
    out.append(0x22)
    for b in s.utf8 {
        switch b {
        case 0x22: out.append(contentsOf: [0x5C, 0x22])
        case 0x5C: out.append(contentsOf: [0x5C, 0x5C])
        case 0x08: out.append(contentsOf: [0x5C, 0x62])
        case 0x0C: out.append(contentsOf: [0x5C, 0x66])
        case 0x0A: out.append(contentsOf: [0x5C, 0x6E])
        case 0x0D: out.append(contentsOf: [0x5C, 0x72])
        case 0x09: out.append(contentsOf: [0x5C, 0x74])
        case 0x00..<0x20: out.append(contentsOf: [0x5C, 0x75, 0x30, 0x30, hexDigits[Int(b >> 4)], hexDigits[Int(b & 0x0F)]])
        default: out.append(b)
        }
    }
    out.append(0x22)
}

private func appendJsonValue(_ v: Any, to out: inout [UInt8]) {
    switch v {
    case is NSNull: out.append(contentsOf: [0x6E, 0x75, 0x6C, 0x6C])
    case let s as String: appendJsonString(s, to: &out)
    case let b as Bool: out.append(contentsOf: b ? [0x74, 0x72, 0x75, 0x65] : [0x66, 0x61, 0x6C, 0x73, 0x65])
    case let i as Int: out.append(contentsOf: String(i).utf8)
    case let d as Double:
        if !d.isFinite { out.append(contentsOf: [0x6E, 0x75, 0x6C, 0x6C]) }
        else if d == d.rounded(.towardZero) && d >= -9007199254740991.0 && d <= 9007199254740991.0 { out.append(contentsOf: String(Int64(d)).utf8) }
        else { out.append(contentsOf: String(d).utf8) }
    case let n as NSNumber:
        if CFGetTypeID(n as CFTypeRef) == CFBooleanGetTypeID() {
            out.append(contentsOf: n.boolValue ? [0x74, 0x72, 0x75, 0x65] : [0x66, 0x61, 0x6C, 0x73, 0x65])
        } else {
            out.append(contentsOf: n.doubleValue.isFinite ? Array(n.stringValue.utf8) : [0x6E, 0x75, 0x6C, 0x6C])
        }
    case let dict as [String: Any]:
        out.append(0x7B)
        var first = true
        for (k, val) in dict {
            if !first { out.append(0x2C) } else { first = false }
            appendJsonString(k, to: &out); out.append(0x3A); appendJsonValue(val, to: &out)
        }
        out.append(0x7D)
    case let arr as [Any]:
        out.append(0x5B)
        for (idx, item) in arr.enumerated() { if idx > 0 { out.append(0x2C) }; appendJsonValue(item, to: &out) }
        out.append(0x5D)
    default: appendJsonString(String(describing: v), to: &out)
    }
}

func jsonBytes(_ obj: Any) -> [UInt8] { var out: [UInt8] = []; out.reserveCapacity(512); appendJsonValue(obj, to: &out); return out }
func jsonLine(_ obj: Any) -> String { String(decoding: jsonBytes(obj), as: UTF8.self) }
func writeJsonLine(_ obj: Any) {
    var bytes = jsonBytes(obj); bytes.append(0x0A)
    bytes.withUnsafeBufferPointer { if let base = $0.baseAddress { _ = fwrite(base, 1, $0.count, stdout) } }
    fflush(stdout)
}

func plistValue(_ raw: String, type: String) -> CFPropertyList? {
    switch type.lowercased() {
    case "int", "integer": return Int(raw).map { NSNumber(value: $0) }
    case "float", "double": return Double(raw).flatMap { $0.isFinite ? NSNumber(value: $0) : nil }
    case "bool", "boolean":
        let t = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return ["1", "true", "yes"].contains(t) ? NSNumber(value: true) : (["0", "false", "no"].contains(t) ? NSNumber(value: false) : nil)
    case "string", "": return raw as CFString
    default: return nil
    }
}

func jsonValue(_ v: CFPropertyList?) -> Any {
    guard let v = v else { return NSNull() }
    if let s = v as? String { return s }
    if let n = v as? NSNumber { return n }
    if let a = v as? [Any] { return a.map { jsonValue($0 as CFPropertyList) } }
    if let d = v as? [String: Any] { return d.mapValues { jsonValue($0 as CFPropertyList) } }
    return String(describing: v)
}

private var execCache: [String: String] = [:]
func findExecutable(_ name: String) -> String? {
    if let cached = execCache[name] { return cached.isEmpty ? nil : cached }
    var dirs = (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":").map(String.init)
    for d in ["/usr/bin", "/bin", "/usr/sbin", "/sbin", "/opt/homebrew/bin", "/usr/local/bin"] where !dirs.contains(d) { dirs.append(d) }
    for dir in dirs where !dir.isEmpty {
        let cand = (dir as NSString).appendingPathComponent(name)
        if FileManager.default.isExecutableFile(atPath: cand) { execCache[name] = cand; return cand }
    }
    execCache[name] = ""; return nil
}

// MARK: - Accessibility Primitives, SPI & Permission Guards

struct AXBox: Hashable {
    let el: AXUIElement
    func hash(into hasher: inout Hasher) { hasher.combine(CFHash(el)) }
    static func == (lhs: AXBox, rhs: AXBox) -> Bool { CFEqual(lhs.el, rhs.el) }
}

typealias AXUIElementGetWindowFn = @convention(c) (AXUIElement, UnsafeMutablePointer<CGWindowID>) -> AXError
let axGetWindowFn: AXUIElementGetWindowFn? = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "_AXUIElementGetWindow").map { unsafeBitCast($0, to: AXUIElementGetWindowFn.self) }

let kAXManualAccessibilityAttr = "AXManualAccessibility" as CFString
let kAXEnhancedUserInterfaceAttr = "AXEnhancedUserInterface" as CFString
let kAXScrollToVisibleAction = "AXScrollToVisible" as CFString
let kAXLabelAttr = "AXLabel" as CFString
let kAXPlaceholderAttr = "AXPlaceholderValue" as CFString
let kAXFullScreenAttr = "AXFullScreen" as CFString
private let AX_FRAME_ATTRS_CF: CFArray = [kAXPositionAttribute as CFString, kAXSizeAttribute as CFString] as CFArray

private var enhancedAttempted: [pid_t: TimeInterval] = [:]
private var enhancedEffective: [pid_t: TimeInterval] = [:]
private func pidStamp(_ pid: pid_t) -> TimeInterval { NSRunningApplication(processIdentifier: pid)?.launchDate?.timeIntervalSince1970 ?? -1 }
func isEnhancedAttempted(_ pid: pid_t) -> Bool { enhancedAttempted[pid].map { $0 == pidStamp(pid) } ?? false }
func isEnhancedEffective(_ pid: pid_t) -> Bool { enhancedEffective[pid].map { $0 == pidStamp(pid) } ?? false }
func markEnhancedAttempted(_ pid: pid_t) { if enhancedAttempted.count > 256 { enhancedAttempted.removeAll(keepingCapacity: true) }; enhancedAttempted[pid] = pidStamp(pid) }
func markEnhancedEffective(_ pid: pid_t) { if enhancedEffective.count > 256 { enhancedEffective.removeAll(keepingCapacity: true) }; enhancedEffective[pid] = pidStamp(pid) }

@inline(__always) func axCopy(_ el: AXUIElement, _ attr: CFString) -> (AXError, CFTypeRef?) { var v: CFTypeRef?; return (AXUIElementCopyAttributeValue(el, attr, &v), v) }
@inline(__always) func asAX(_ v: CFTypeRef?) -> AXUIElement? { guard let v = v, CFGetTypeID(v) == AXUIElementGetTypeID() else { return nil }; return unsafeBitCast(v, to: AXUIElement.self) }
@inline(__always) func axString(_ el: AXUIElement, _ attr: CFString) -> String? { let (e, v) = axCopy(el, attr); return e == .success ? (v as? String) : nil }
@inline(__always) func axBool(_ el: AXUIElement, _ attr: CFString) -> Bool? { let (e, v) = axCopy(el, attr); guard e == .success else { return nil }; return (v as? Bool) ?? (v as? NSNumber)?.boolValue }
@inline(__always) func axInt(_ el: AXUIElement, _ attr: CFString) -> Int? { let (e, v) = axCopy(el, attr); return e == .success ? optInt(v) : nil }
@inline(__always) func axSet(_ el: AXUIElement, _ attr: CFString, _ value: CFTypeRef) -> AXError { AXUIElementSetAttributeValue(el, attr, value) }
@inline(__always) func axIsSettable(_ el: AXUIElement, _ attr: CFString) -> Bool { var s: DarwinBoolean = false; return AXUIElementIsAttributeSettable(el, attr, &s) == .success && s.boolValue }
@inline(__always) func axElementPid(_ el: AXUIElement) -> pid_t? { var p: pid_t = 0; return AXUIElementGetPid(el, &p) == .success && p > 0 ? p : nil }
@inline(__always) func axElementApp(_ pid: pid_t, timeoutSec: Float = 0.6) -> AXUIElement { let el = AXUIElementCreateApplication(pid); AXUIElementSetMessagingTimeout(el, timeoutSec); return el }
@inline(__always) func isAXErrorSentinel(_ raw: Any?) -> Bool { guard let raw = raw else { return true }; let cf = raw as CFTypeRef; return CFGetTypeID(cf) == AXValueGetTypeID() && AXValueGetType(unsafeBitCast(cf, to: AXValue.self)) == .axError }

func axWindowID(_ win: AXUIElement) -> Int? {
    guard let fn = axGetWindowFn else { return nil }
    var wid: CGWindowID = 0
    return fn(win, &wid) == .success && wid != 0 ? Int(wid) : nil
}

func axWindowIDForElement(_ el: AXUIElement) -> Int? {
    if let direct = axWindowID(el), direct > 0 { return direct }
    let (e, v) = axCopy(el, kAXWindowAttribute as CFString)
    return e == .success ? asAX(v).flatMap(axWindowID).flatMap { $0 > 0 ? $0 : nil } : nil
}

func axWindowFrameForElement(_ el: AXUIElement) -> CGRect? {
    if let direct = axWindowID(el), direct > 0, let f = axFrame(el) { return f }
    let (e, v) = axCopy(el, kAXWindowAttribute as CFString)
    return e == .success ? asAX(v).flatMap(axFrame) : nil
}

func axWindowParentID(_ win: AXUIElement, ownWid: Int) -> Int? {
    let (e, v) = axCopy(win, kAXParentAttribute as CFString)
    guard e == .success, let parent = asAX(v), let pwid = axWindowID(parent), pwid > 0, pwid != ownWid else { return nil }
    return pwid
}

struct FocusedWindowInfo { let wid: Int; let rootWid: Int?; let title: String }

func isWindowFocusedOrSheet(focusedWid: Int?, focusedRootWid: Int?, targetWid: Int) -> Bool {
    targetWid > 0 && (focusedWid == targetWid || focusedRootWid == targetWid)
}

func axElementBelongsToWindowOrSheet(_ el: AXUIElement, targetWid: Int, maxHops: Int = 4) -> Bool {
    guard targetWid > 0 else { return false }
    if axWindowID(el) == targetWid { return true }
    var cur: AXUIElement? = asAX(axCopy(el, kAXWindowAttribute as CFString).1) ?? el
    for _ in 0..<maxHops {
        guard let node = cur else { break }
        if axWindowID(node) == targetWid { return true }
        cur = asAX(axCopy(node, kAXParentAttribute as CFString).1)
    }
    return false
}

func axFocusedWindowInfo(pid: pid_t) -> FocusedWindowInfo? {
    guard AXIsProcessTrusted(), let fw = asAX(axCopy(axElementApp(pid, timeoutSec: 0.4), kAXFocusedWindowAttribute as CFString).1),
          let wid = axWindowID(fw), wid > 0 else { return nil }
    return FocusedWindowInfo(wid: wid, rootWid: axWindowParentID(fw, ownWid: wid), title: axString(fw, kAXTitleAttribute as CFString) ?? "")
}

func axHasFocusedElement(pid: pid_t) -> Bool {
    AXIsProcessTrusted() && asAX(axCopy(axElementApp(pid, timeoutSec: 0.3), kAXFocusedUIElementAttribute as CFString).1) != nil
}

func axSetFocusedWindow(pid: pid_t, windowId: Int) -> Bool {
    guard AXIsProcessTrusted(), windowId > 0 else { return false }
    let appEl = axElementApp(pid, timeoutSec: 0.5)
    guard let wins = axCopy(appEl, kAXWindowsAttribute as CFString).1 as? [AXUIElement],
          let w = wins.first(where: { axWindowID($0) == windowId }) else { return false }
    return axSet(appEl, kAXFocusedWindowAttribute as CFString, w) == .success || axSet(w, kAXMainAttribute as CFString, kCFBooleanTrue) == .success
}

func axSelectedRange(_ el: AXUIElement) -> CFRange? {
    let (e, v) = axCopy(el, kAXSelectedTextRangeAttribute as CFString)
    guard e == .success, let raw = v, CFGetTypeID(raw) == AXValueGetTypeID() else { return nil }
    var r = CFRange(location: 0, length: 0)
    return AXValueGetValue(unsafeBitCast(raw, to: AXValue.self), .cfRange, &r) ? r : nil
}

func axSetSelectedRange(_ el: AXUIElement, location: Int, length: Int) -> Bool {
    var r = CFRange(location: max(0, location), length: max(0, length))
    return AXValueCreate(.cfRange, &r).map { axSet(el, kAXSelectedTextRangeAttribute as CFString, $0) == .success } ?? false
}

func extractPoint(_ raw: Any?) -> CGPoint? {
    guard let raw = raw else { return nil }
    let cf = raw as CFTypeRef
    guard CFGetTypeID(cf) == AXValueGetTypeID() else { return nil }
    var p = CGPoint.zero
    return AXValueGetValue(unsafeBitCast(cf, to: AXValue.self), .cgPoint, &p) ? p : nil
}

func extractSize(_ raw: Any?) -> CGSize? {
    guard let raw = raw else { return nil }
    let cf = raw as CFTypeRef
    guard CFGetTypeID(cf) == AXValueGetTypeID() else { return nil }
    var s = CGSize.zero
    return AXValueGetValue(unsafeBitCast(cf, to: AXValue.self), .cgSize, &s) ? s : nil
}

func axFrame(_ el: AXUIElement) -> CGRect? {
    var values: CFArray?
    guard AXUIElementCopyMultipleAttributeValues(el, AX_FRAME_ATTRS_CF, [], &values) == .success,
          let cfArr = values, CFArrayGetCount(cfArr) == 2,
          let p0 = CFArrayGetValueAtIndex(cfArr, 0), let p1 = CFArrayGetValueAtIndex(cfArr, 1),
          let p = extractPoint(Unmanaged<CFTypeRef>.fromOpaque(p0).takeUnretainedValue()),
          let s = extractSize(Unmanaged<CFTypeRef>.fromOpaque(p1).takeUnretainedValue()) else { return nil }
    return CGRect(origin: p, size: s)
}

func axActions(_ el: AXUIElement) -> [String] {
    var names: CFArray?
    return AXUIElementCopyActionNames(el, &names) == .success ? ((names as? [String]) ?? []) : []
}

func formatValuePreview(_ raw: Any?, maxLen: Int = 140) -> String? {
    guard let raw = raw else { return nil }
    let cf = raw as CFTypeRef
    if CFGetTypeID(cf) == AXValueGetTypeID() { return nil }
    if let s = raw as? String { return s.isEmpty ? nil : (s.count <= maxLen ? s : String(s.prefix(maxLen)) + "…") }
    if let n = raw as? NSNumber { return CFGetTypeID(cf) == CFBooleanGetTypeID() ? (n.boolValue ? "true" : "false") : n.stringValue }
    return nil
}

func requireAX(_ op: String) throws {
    if AXIsProcessTrusted() { return }
    throw DriverError("AX_PERMISSION_MISSING", "\(op) requires Accessibility permission for the native macOS control driver", remediation: "Grant Accessibility permission in System Settings → Privacy & Security → Accessibility to your host app (Antigravity / Terminal) or \(driverExecutablePath), then retry.", detail: ["binary": driverExecutablePath, "ax_trusted": false, "event_post_access": cachedPostEventAccess()])
}

func requirePostEventAccess(_ op: String) throws {
    if AXIsProcessTrusted() || cachedPostEventAccess() { return }
    throw DriverError("EVENT_POST_PERMISSION_MISSING", "\(op) requires Accessibility / PostEvent permission to post synthetic input", remediation: "Grant Accessibility permission in System Settings → Privacy & Security → Accessibility to your host app (Antigravity / Terminal) or \(driverExecutablePath), then retry.", detail: ["binary": driverExecutablePath, "ax_trusted": false, "post_event_access": false])
}

func axError(_ op: String, _ e: AXError) -> DriverError {
    let code: String = e == .apiDisabled ? "AX_PERMISSION_MISSING" : e == .cannotComplete ? "AX_CANNOT_COMPLETE" : e == .notImplemented ? "AX_NOT_IMPLEMENTED" : ([.attributeUnsupported, .invalidUIElement, .illegalArgument].contains(e) ? "AX_UNSUPPORTED" : "AX_ERROR")
    return DriverError(code, "\(op) failed: AXError \(e.rawValue)", remediation: code == "AX_PERMISSION_MISSING" ? "Grant Accessibility permission in System Settings → Privacy & Security → Accessibility to your host app or \(driverExecutablePath)" : nil)
}

// MARK: - Role Sets, Editability, Readback & Enhanced AX Heuristics

let INTERACTIVE_ROLES: Set<String> = ["AXButton", "AXTextField", "AXTextArea", "AXSearchField", "AXComboBox", "AXCheckBox", "AXRadioButton", "AXPopUpButton", "AXMenuButton", "AXLink", "AXTab", "AXSlider", "AXIncrementor", "AXSwitch", "AXDisclosureTriangle", "AXMenuItem", "AXMenuBarItem", "AXColorWell", "AXSegmentedControl", "AXTextView", "AXDateField"]
let EDITABLE_ROLES: Set<String> = ["AXTextField", "AXTextArea", "AXSearchField", "AXComboBox", "AXTextView", "AXDateField"]
let NON_TEXT_VALUE_ROLES: Set<String> = ["AXCheckBox", "AXRadioButton", "AXSwitch", "AXSlider", "AXScrollBar", "AXPopUpButton", "AXMenuButton", "AXButton", "AXDisclosureTriangle", "AXColorWell", "AXIncrementor", "AXSegmentedControl", "AXTab", "AXProgressIndicator", "AXBusyIndicator", "AXLevelIndicator"]
let ACTIONABLE_AX_ACTIONS: Set<String> = ["AXPress", "AXConfirm", "AXShowMenu", "AXIncrement", "AXDecrement", "AXPick", "AXCancel", "AXOpen"]
let CONTAINER_ROLES_TO_SKIP_IF_EMPTY: Set<String> = ["AXGroup", "AXGenericElement", "AXScrollArea", "AXSplitGroup", "AXLayoutArea", "AXLayoutItem", "AXList", "AXOutline", "AXTable", "AXToolbar", "AXTabGroup", "AXWebArea", "AXSection", "AXDiv", "AXUnknown", "AXRow", "AXColumn", "AXCell"]
let LEAF_ROLES: Set<String> = ["AXStaticText", "AXImage", "AXScrollBar", "AXSlider", "AXCheckBox", "AXRadioButton", "AXIncrementor", "AXProgressIndicator", "AXBusyIndicator", "AXSplitter"]

func isEditableTextRole(role: String, axEditable: Bool, selectedTextSettable: Bool, valueSettable: Bool, valueIsNumericOrBool: Bool) -> Bool {
    if NON_TEXT_VALUE_ROLES.contains(role) { return false }
    if EDITABLE_ROLES.contains(role) || axEditable || selectedTextSettable { return true }
    return role != "AXWebArea" && valueSettable && !valueIsNumericOrBool
}

func isEditableTextElement(_ el: AXUIElement, role: String) -> Bool {
    if NON_TEXT_VALUE_ROLES.contains(role) { return false }
    if EDITABLE_ROLES.contains(role) || axBool(el, "AXEditable" as CFString) == true || axIsSettable(el, kAXSelectedTextAttribute as CFString) { return true }
    guard role != "AXWebArea" && axIsSettable(el, kAXValueAttribute as CFString) else { return false }
    let (e, raw) = axCopy(el, kAXValueAttribute as CFString)
    return !(e == .success && raw is NSNumber)
}

func shouldAcceptNilReadback(isSecure: Bool, valSettable: Bool, textEmpty: Bool, hadBeforeString: Bool, afterErr: AXError) -> Bool {
    isSecure || (!hadBeforeString && valSettable && afterErr != .attributeUnsupported && afterErr != .notImplemented && textEmpty)
}

enum ReadbackMode {
    case exact(String)
    case append(expected: String, before: String?, suffix: String)
    case selectedText(inserted: String, before: String?, expectEmpty: Bool)
}

func matchesReadback(_ full: String, mode: ReadbackMode) -> Bool {
    switch mode {
    case .exact(let expected): return full == expected
    case .append(let expected, let before, let suffix):
        return full == expected || (!suffix.isEmpty && (before.map { full != $0 && full.hasSuffix(suffix) } ?? full.hasSuffix(suffix)))
    case .selectedText(let inserted, let before, let expectEmpty):
        return expectEmpty ? full.isEmpty : (!inserted.isEmpty && (before.map { full != $0 && full.contains(inserted) } ?? full.contains(inserted)))
    }
}

func selectedTextReadbackMode(append: Bool, text: String, before: String?) -> ReadbackMode {
    !append ? .exact(text) : (before.map { .append(expected: $0 + text, before: $0, suffix: text) } ?? .selectedText(inserted: text, before: nil, expectEmpty: false))
}

func shouldAutoEnableEnhancedAX(disableAuto: Bool, alreadyEnhanced: Bool, visitedCount: Int, rowCount: Int, hasEmptyWebArea: Bool) -> Bool {
    !disableAuto && !alreadyEnhanced && ((visitedCount <= 20 && rowCount <= 4) || hasEmptyWebArea)
}

func shouldTryEnhancedUserInterface(hasEmptyWebArea: Bool, manualAxResult: AXError, rootRole: String) -> Bool {
    hasEmptyWebArea || (manualAxResult != .success && rootRole != "AXScrollArea")
}

func isEnhancedAXSetEffective(err: AXError, wasSettable: Bool) -> Bool { err == .success || (err == .notImplemented && wasSettable) }

func didEnhancedAXActuallyHelp(manualAxSucceeded: Bool, beforeVisited: Int, afterVisited: Int, beforeRows: Int, afterRows: Int, beforeEmptyWebArea: Bool, afterEmptyWebArea: Bool) -> Bool {
    manualAxSucceeded || afterVisited > beforeVisited || afterRows > beforeRows || (beforeEmptyWebArea && !afterEmptyWebArea)
}
