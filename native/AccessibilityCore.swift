import Foundation
import Darwin
import Cocoa
import ApplicationServices
import CoreGraphics

// MARK: - Dynamic SPI for exact CGWindowID <-> AXUIElement mapping

typealias AXUIElementGetWindowFn = @convention(c) (AXUIElement, UnsafeMutablePointer<CGWindowID>) -> AXError

let axGetWindowFn: AXUIElementGetWindowFn? = {
    guard let sym = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "_AXUIElementGetWindow") else {
        return nil
    }
    return unsafeBitCast(sym, to: AXUIElementGetWindowFn.self)
}()

func axWindowID(_ win: AXUIElement) -> Int? {
    guard let fn = axGetWindowFn else { return nil }
    var wid: CGWindowID = 0
    let err = fn(win, &wid)
    if err == .success && wid != 0 {
        return Int(wid)
    }
    return nil
}

func axWindowIDForElement(_ el: AXUIElement) -> Int? {
    if let direct = axWindowID(el), direct > 0 {
        return direct
    }
    let (err, val) = axCopy(el, kAXWindowAttribute as CFString)
    if err == .success, let win = asAX(val), let wid = axWindowID(win), wid > 0 {
        return wid
    }
    return nil
}

func axWindowFrameForElement(_ el: AXUIElement) -> CGRect? {
    if let direct = axWindowID(el), direct > 0, let f = axFrame(el) {
        return f
    }
    let (err, val) = axCopy(el, kAXWindowAttribute as CFString)
    if err == .success, let win = asAX(val), let f = axFrame(win) {
        return f
    }
    return nil
}

func axWindowParentID(_ win: AXUIElement, ownWid: Int) -> Int? {
    let (err, val) = axCopy(win, kAXParentAttribute as CFString)
    if err == .success, let parent = asAX(val), let pwid = axWindowID(parent), pwid > 0, pwid != ownWid {
        return pwid
    }
    return nil
}

// MARK: - Window Focus & Sheet Helpers

struct FocusedWindowInfo {
    let wid: Int
    let rootWid: Int?
    let title: String
}

func isWindowFocusedOrSheet(focusedWid: Int?, focusedRootWid: Int?, targetWid: Int) -> Bool {
    guard targetWid > 0 else { return false }
    if let fw = focusedWid, fw == targetWid { return true }
    if let rw = focusedRootWid, rw == targetWid { return true }
    return false
}

func axElementBelongsToWindowOrSheet(_ el: AXUIElement, targetWid: Int, maxHops: Int = 4) -> Bool {
    guard targetWid > 0 else { return false }
    var cur: AXUIElement? = el
    if let direct = axWindowID(el), direct == targetWid { return true }
    let (we, wv) = axCopy(el, kAXWindowAttribute as CFString)
    if we == .success, let win = asAX(wv) {
        cur = win
    }
    for _ in 0..<maxHops {
        guard let node = cur else { break }
        if let wid = axWindowID(node), wid == targetWid { return true }
        let (pe, pv) = axCopy(node, kAXParentAttribute as CFString)
        guard pe == .success, let parent = asAX(pv) else { break }
        cur = parent
    }
    return false
}

func axFocusedWindowInfo(pid: pid_t) -> FocusedWindowInfo? {
    guard AXIsProcessTrusted() else { return nil }
    let appEl = axElementApp(pid, timeoutSec: 0.4)
    let (err, val) = axCopy(appEl, kAXFocusedWindowAttribute as CFString)
    guard err == .success, let fw = asAX(val), let wid = axWindowID(fw), wid > 0 else {
        return nil
    }
    let rootWid = axWindowParentID(fw, ownWid: wid)
    let title = axString(fw, kAXTitleAttribute as CFString) ?? ""
    return FocusedWindowInfo(wid: wid, rootWid: rootWid, title: title)
}

func axHasFocusedElement(pid: pid_t) -> Bool {
    guard AXIsProcessTrusted() else { return false }
    let appEl = axElementApp(pid, timeoutSec: 0.3)
    let (err, val) = axCopy(appEl, kAXFocusedUIElementAttribute as CFString)
    return err == .success && asAX(val) != nil
}

func axSetFocusedWindow(pid: pid_t, windowId: Int) -> Bool {
    guard AXIsProcessTrusted(), windowId > 0 else { return false }
    let appEl = axElementApp(pid, timeoutSec: 0.5)
    let (err, val) = axCopy(appEl, kAXWindowsAttribute as CFString)
    guard err == .success, let wins = val as? [AXUIElement] else { return false }
    for w in wins {
        if axWindowID(w) == windowId {
            let e1 = AXUIElementSetAttributeValue(appEl, kAXFocusedWindowAttribute as CFString, w)
            let e2 = AXUIElementSetAttributeValue(w, kAXMainAttribute as CFString, kCFBooleanTrue)
            return e1 == .success || e2 == .success
        }
    }
    return false
}

// MARK: - Accessibility Constants & Attribute Primitives

let kAXManualAccessibilityAttr = "AXManualAccessibility" as CFString
let kAXEnhancedUserInterfaceAttr = "AXEnhancedUserInterface" as CFString
let kAXScrollToVisibleAction = "AXScrollToVisible" as CFString
let kAXLabelAttr = "AXLabel" as CFString
let kAXPlaceholderAttr = "AXPlaceholderValue" as CFString
let kAXFullScreenAttr = "AXFullScreen" as CFString

var enhancedAttemptedPids = Set<pid_t>()
var enhancedEffectivePids = Set<pid_t>()

func axCopy(_ el: AXUIElement, _ attr: CFString) -> (AXError, CFTypeRef?) {
    var v: CFTypeRef?
    let err = AXUIElementCopyAttributeValue(el, attr, &v)
    return (err, v)
}

func asAX(_ v: CFTypeRef?) -> AXUIElement? {
    guard let v = v else { return nil }
    if CFGetTypeID(v) == AXUIElementGetTypeID() {
        return unsafeBitCast(v, to: AXUIElement.self)
    }
    return nil
}

func axString(_ el: AXUIElement, _ attr: CFString) -> String? {
    let (err, v) = axCopy(el, attr)
    guard err == .success, let s = v as? String else { return nil }
    return s
}

func axBool(_ el: AXUIElement, _ attr: CFString) -> Bool? {
    let (err, v) = axCopy(el, attr)
    guard err == .success else { return nil }
    if let b = v as? Bool { return b }
    if let n = v as? NSNumber { return n.boolValue }
    return nil
}

func axInt(_ el: AXUIElement, _ attr: CFString) -> Int? {
    let (err, v) = axCopy(el, attr)
    guard err == .success else { return nil }
    return optInt(v)
}

func axSet(_ el: AXUIElement, _ attr: CFString, _ value: CFTypeRef) -> AXError {
    AXUIElementSetAttributeValue(el, attr, value)
}

func axIsSettable(_ el: AXUIElement, _ attr: CFString) -> Bool {
    var settable: DarwinBoolean = false
    let err = AXUIElementIsAttributeSettable(el, attr, &settable)
    return err == .success && settable.boolValue
}

func axElementPid(_ el: AXUIElement) -> pid_t? {
    var pid: pid_t = 0
    return AXUIElementGetPid(el, &pid) == .success && pid > 0 ? pid : nil
}

func axSelectedRange(_ el: AXUIElement) -> CFRange? {
    let (err, v) = axCopy(el, kAXSelectedTextRangeAttribute as CFString)
    guard err == .success, let raw = v else { return nil }
    let cf = raw as CFTypeRef
    guard CFGetTypeID(cf) == AXValueGetTypeID() else { return nil }
    var r = CFRange(location: 0, length: 0)
    guard AXValueGetValue(unsafeBitCast(cf, to: AXValue.self), .cfRange, &r) else { return nil }
    return r
}

func axSetSelectedRange(_ el: AXUIElement, location: Int, length: Int) -> Bool {
    var r = CFRange(location: max(0, location), length: max(0, length))
    guard let axVal = AXValueCreate(.cfRange, &r) else { return false }
    return AXUIElementSetAttributeValue(el, kAXSelectedTextRangeAttribute as CFString, axVal) == .success
}

func extractPoint(_ raw: Any?) -> CGPoint? {
    guard let raw = raw else { return nil }
    let cf = raw as CFTypeRef
    guard CFGetTypeID(cf) == AXValueGetTypeID() else { return nil }
    var p = CGPoint.zero
    guard AXValueGetValue(unsafeBitCast(cf, to: AXValue.self), .cgPoint, &p) else { return nil }
    return p
}

func extractSize(_ raw: Any?) -> CGSize? {
    guard let raw = raw else { return nil }
    let cf = raw as CFTypeRef
    guard CFGetTypeID(cf) == AXValueGetTypeID() else { return nil }
    var s = CGSize.zero
    guard AXValueGetValue(unsafeBitCast(cf, to: AXValue.self), .cgSize, &s) else { return nil }
    return s
}

func axPoint(_ el: AXUIElement) -> CGPoint? {
    let (err, v) = axCopy(el, kAXPositionAttribute as CFString)
    guard err == .success else { return nil }
    return extractPoint(v)
}

func axSize(_ el: AXUIElement) -> CGSize? {
    let (err, v) = axCopy(el, kAXSizeAttribute as CFString)
    guard err == .success else { return nil }
    return extractSize(v)
}

func axFrame(_ el: AXUIElement) -> CGRect? {
    let attrs: CFArray = [kAXPositionAttribute as CFString, kAXSizeAttribute as CFString] as CFArray
    var values: CFArray?
    let err = AXUIElementCopyMultipleAttributeValues(el, attrs, [], &values)
    guard err == .success, let arr = values as? [Any], arr.count == 2 else { return nil }
    guard let p = extractPoint(arr[0]), let s = extractSize(arr[1]) else { return nil }
    return CGRect(origin: p, size: s)
}

func axActions(_ el: AXUIElement) -> [String] {
    var names: CFArray?
    let err = AXUIElementCopyActionNames(el, &names)
    guard err == .success, let arr = names as? [String] else { return [] }
    return arr
}

func formatValuePreview(_ raw: Any?, maxLen: Int = 140) -> String? {
    guard let raw = raw else { return nil }
    let cf = raw as CFTypeRef
    if CFGetTypeID(cf) == AXValueGetTypeID() { return nil }
    if let s = raw as? String {
        if s.isEmpty { return nil }
        if s.count <= maxLen { return s }
        return String(s.prefix(maxLen)) + "…"
    }
    if let n = raw as? NSNumber {
        if CFGetTypeID(cf) == CFBooleanGetTypeID() {
            return n.boolValue ? "true" : "false"
        }
        return n.stringValue
    }
    return nil
}

func isAXErrorSentinel(_ raw: Any?) -> Bool {
    guard let raw = raw else { return true }
    let cf = raw as CFTypeRef
    if CFGetTypeID(cf) == AXValueGetTypeID() {
        let axVal = unsafeBitCast(cf, to: AXValue.self)
        return AXValueGetType(axVal) == .axError
    }
    return false
}

func axElementApp(_ pid: pid_t, timeoutSec: Float = 0.6) -> AXUIElement {
    let el = AXUIElementCreateApplication(pid)
    AXUIElementSetMessagingTimeout(el, timeoutSec)
    return el
}

// MARK: - Permission Guards & Error Mapping

func requireAX(_ op: String) throws {
    if AXIsProcessTrusted() { return }
    throw DriverError(
        "AX_PERMISSION_MISSING",
        "\(op) requires Accessibility permission for the native macOS control driver",
        remediation: "Grant Accessibility permission in System Settings → Privacy & Security → Accessibility to your host app (Antigravity / Terminal) or \(driverExecutablePath), then retry.",
        detail: [
            "binary": driverExecutablePath,
            "ax_trusted": false,
            "event_post_access": CGPreflightPostEventAccess()
        ]
    )
}

func requirePostEventAccess(_ op: String) throws {
    if CGPreflightPostEventAccess() || AXIsProcessTrusted() { return }
    throw DriverError(
        "EVENT_POST_PERMISSION_MISSING",
        "\(op) requires Accessibility / PostEvent permission to post synthetic input",
        remediation: "Grant Accessibility permission in System Settings → Privacy & Security → Accessibility to your host app (Antigravity / Terminal) or \(driverExecutablePath), then retry.",
        detail: [
            "binary": driverExecutablePath,
            "ax_trusted": AXIsProcessTrusted(),
            "post_event_access": false
        ]
    )
}

func axError(_ op: String, _ e: AXError) -> DriverError {
    let code: String
    switch e {
    case .apiDisabled: code = "AX_PERMISSION_MISSING"
    case .cannotComplete: code = "AX_CANNOT_COMPLETE"
    case .notImplemented: code = "AX_NOT_IMPLEMENTED"
    case .attributeUnsupported, .invalidUIElement, .illegalArgument: code = "AX_UNSUPPORTED"
    default: code = "AX_ERROR"
    }
    return DriverError(
        code,
        "\(op) failed: AXError \(e.rawValue)",
        remediation: code == "AX_PERMISSION_MISSING"
            ? "Grant Accessibility permission in System Settings → Privacy & Security → Accessibility to your host app or \(driverExecutablePath)"
            : nil
    )
}

// MARK: - Editability, Readback & Enhanced AX Heuristics

let INTERACTIVE_ROLES: Set<String> = [
    "AXButton", "AXTextField", "AXTextArea", "AXSearchField", "AXComboBox",
    "AXCheckBox", "AXRadioButton", "AXPopUpButton", "AXMenuButton", "AXLink",
    "AXTab", "AXSlider", "AXIncrementor", "AXSwitch", "AXDisclosureTriangle",
    "AXMenuItem", "AXMenuBarItem", "AXColorWell", "AXSegmentedControl", "AXTextView", "AXDateField"
]

let EDITABLE_ROLES: Set<String> = [
    "AXTextField", "AXTextArea", "AXSearchField", "AXComboBox", "AXTextView", "AXDateField"
]

let NON_TEXT_VALUE_ROLES: Set<String> = [
    "AXCheckBox", "AXRadioButton", "AXSwitch", "AXSlider", "AXScrollBar",
    "AXPopUpButton", "AXMenuButton", "AXButton", "AXDisclosureTriangle",
    "AXColorWell", "AXIncrementor", "AXSegmentedControl", "AXTab",
    "AXProgressIndicator", "AXBusyIndicator", "AXLevelIndicator"
]

let ACTIONABLE_AX_ACTIONS: Set<String> = [
    "AXPress", "AXConfirm", "AXShowMenu", "AXIncrement", "AXDecrement", "AXPick", "AXCancel", "AXOpen"
]

let CONTAINER_ROLES_TO_SKIP_IF_EMPTY: Set<String> = [
    "AXGroup", "AXGenericElement", "AXScrollArea", "AXSplitGroup", "AXLayoutArea",
    "AXLayoutItem", "AXList", "AXOutline", "AXTable", "AXToolbar", "AXTabGroup",
    "AXWebArea", "AXSection", "AXDiv", "AXUnknown", "AXRow", "AXColumn", "AXCell"
]

func isEditableTextRole(
    role: String,
    axEditable: Bool,
    selectedTextSettable: Bool,
    valueSettable: Bool,
    valueIsNumericOrBool: Bool
) -> Bool {
    if NON_TEXT_VALUE_ROLES.contains(role) { return false }
    if EDITABLE_ROLES.contains(role) { return true }
    if axEditable || selectedTextSettable { return true }
    if role == "AXWebArea" { return false }
    return valueSettable && !valueIsNumericOrBool
}

func isEditableTextElement(_ el: AXUIElement, role: String) -> Bool {
    if NON_TEXT_VALUE_ROLES.contains(role) { return false }
    if EDITABLE_ROLES.contains(role) { return true }
    if axBool(el, "AXEditable" as CFString) == true { return true }
    if axIsSettable(el, kAXSelectedTextAttribute as CFString) { return true }
    if role == "AXWebArea" { return false }
    let valSet = axIsSettable(el, kAXValueAttribute as CFString)
    if !valSet { return false }
    let (err, raw) = axCopy(el, kAXValueAttribute as CFString)
    let isNumOrBool = (err == .success && raw is NSNumber)
    return !isNumOrBool
}

func shouldAcceptNilReadback(
    isSecure: Bool,
    valSettable: Bool,
    textEmpty: Bool,
    hadBeforeString: Bool,
    afterErr: AXError
) -> Bool {
    if isSecure { return true }
    if hadBeforeString { return false }
    if !valSettable { return false }
    if afterErr == .attributeUnsupported || afterErr == .notImplemented { return false }
    return textEmpty
}

enum ReadbackMode {
    case exact(String)
    case append(expected: String, before: String?, suffix: String)
    case selectedText(inserted: String, before: String?, expectEmpty: Bool)
}

func matchesReadback(_ full: String, mode: ReadbackMode) -> Bool {
    switch mode {
    case .exact(let expected):
        return full == expected
    case .append(let expected, let before, let suffix):
        if full == expected { return true }
        if suffix.isEmpty { return false }
        if let prev = before {
            return full != prev && full.hasSuffix(suffix)
        }
        return full.hasSuffix(suffix)
    case .selectedText(let inserted, let before, let expectEmpty):
        if expectEmpty { return full.isEmpty }
        if inserted.isEmpty { return false }
        if let prev = before {
            return full != prev && full.contains(inserted)
        }
        return full.contains(inserted)
    }
}

func selectedTextReadbackMode(append: Bool, text: String, before: String?) -> ReadbackMode {
    if !append {
        return .exact(text)
    }
    if let prev = before {
        return .append(expected: prev + text, before: prev, suffix: text)
    }
    return .selectedText(inserted: text, before: nil, expectEmpty: false)
}

func shouldAutoEnableEnhancedAX(
    disableAuto: Bool,
    alreadyEnhanced: Bool,
    visitedCount: Int,
    rowCount: Int,
    hasEmptyWebArea: Bool
) -> Bool {
    if disableAuto || alreadyEnhanced { return false }
    return (visitedCount <= 20 && rowCount <= 4) || hasEmptyWebArea
}

func shouldTryEnhancedUserInterface(hasEmptyWebArea: Bool, manualAxResult: AXError, rootRole: String) -> Bool {
    if hasEmptyWebArea { return true }
    return manualAxResult != .success && rootRole != "AXScrollArea"
}

func isEnhancedAXSetEffective(err: AXError, wasSettable: Bool) -> Bool {
    // Chromium & AppKit report AXEnhancedUserInterface as settable, execute the setter
    // (enabling the web AX tree), yet may return .notImplemented (-25208).
    return err == .success || (err == .notImplemented && wasSettable)
}

func didEnhancedAXActuallyHelp(
    manualAxSucceeded: Bool,
    beforeVisited: Int,
    afterVisited: Int,
    beforeRows: Int,
    afterRows: Int,
    beforeEmptyWebArea: Bool,
    afterEmptyWebArea: Bool
) -> Bool {
    if manualAxSucceeded { return true }
    if afterVisited > beforeVisited || afterRows > beforeRows { return true }
    if beforeEmptyWebArea && !afterEmptyWebArea { return true }
    return false
}
