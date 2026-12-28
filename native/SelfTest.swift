import Foundation
import Darwin
import Cocoa
import CoreGraphics

// MARK: - Native Self-Tests (zero TCC required, safe for headless CI)

func runSelfTests() -> Never {
    var failures: [String] = []
    var checks = 0
    func check(_ cond: Bool, _ label: String) {
        checks += 1
        if !cond { failures.append(label) }
    }

    // Readback exact replace & append
    check(!matchesReadback("hello world", mode: .exact("hello")), "exact replace rejects unchanged substring")
    check(matchesReadback("hello", mode: .exact("hello")), "exact replace accepts full match")
    check(!matchesReadback("hello", mode: .exact("")), "exact clear rejects non-empty")
    check(matchesReadback("", mode: .exact("")), "exact clear accepts empty")
    check(matchesReadback("hello world", mode: .append(expected: "hello world", before: "hello", suffix: " world")), "append accepts full match")
    check(!matchesReadback("hello", mode: .append(expected: "hello world", before: "hello", suffix: " world")), "append rejects unchanged value")
    check(!matchesReadback("hello world", mode: .append(expected: "hello worldworld", before: "hello world", suffix: "world")), "append rejects unchanged repeated suffix")
    check(matchesReadback("hello worldworld", mode: .append(expected: "hello worldworld", before: "hello world", suffix: "world")), "append accepts repeated suffix")
    check(matchesReadback("foo bar", mode: .append(expected: " foo bar", before: " foo ", suffix: "bar")), "append accepts normalized prefix")
    check(matchesReadback("hello", mode: .append(expected: "hello", before: "hello", suffix: "")), "append empty accepts unchanged")
    check(matchesReadback("existing bar", mode: .append(expected: "bar", before: nil, suffix: "bar")), "append without beforeVal accepts suffix")
    check(!matchesReadback("existing baz", mode: .append(expected: "bar", before: nil, suffix: "bar")), "append without beforeVal rejects mismatch")

    // Readback selectedText fallback
    let selReplace = selectedTextReadbackMode(append: false, text: "hello", before: "hello world")
    check(!matchesReadback("hello world", mode: selReplace), "selectedText replace rejects unchanged substring")
    check(!matchesReadback("hello worldhello", mode: selReplace), "selectedText replace rejects unreplaced insertion")
    check(matchesReadback("hello", mode: selReplace), "selectedText replace accepts exact replacement")
    let selClear = selectedTextReadbackMode(append: false, text: "", before: "hello")
    check(!matchesReadback("hello", mode: selClear), "selectedText clear rejects non-empty")
    check(matchesReadback("", mode: selClear), "selectedText clear accepts empty")
    let selAppend = selectedTextReadbackMode(append: true, text: "world", before: "hello world")
    check(!matchesReadback("hello world", mode: selAppend), "selectedText append rejects unchanged repeated suffix")
    check(matchesReadback("hello worldworld", mode: selAppend), "selectedText append accepts suffix append")
    let selUnknown = selectedTextReadbackMode(append: true, text: "abc", before: nil)
    check(matchesReadback("xyz abc", mode: selUnknown), "selectedText without beforeVal accepts contains")
    check(!matchesReadback("xyz", mode: selUnknown), "selectedText without beforeVal rejects missing")

    // Enhanced AX auto-enable heuristics
    check(shouldAutoEnableEnhancedAX(disableAuto: false, alreadyEnhanced: false, visitedCount: 8, rowCount: 2, hasEmptyWebArea: false), "bare shell triggers enhanced AX")
    check(!shouldAutoEnableEnhancedAX(disableAuto: false, alreadyEnhanced: false, visitedCount: 60, rowCount: 30, hasEmptyWebArea: false), "populated native window skips enhanced AX")
    check(shouldAutoEnableEnhancedAX(disableAuto: false, alreadyEnhanced: false, visitedCount: 60, rowCount: 30, hasEmptyWebArea: true), "empty AXWebArea triggers enhanced AX")
    check(!shouldAutoEnableEnhancedAX(disableAuto: false, alreadyEnhanced: true, visitedCount: 60, rowCount: 30, hasEmptyWebArea: true), "already enhanced pid skips")
    check(!shouldAutoEnableEnhancedAX(disableAuto: true, alreadyEnhanced: false, visitedCount: 60, rowCount: 30, hasEmptyWebArea: true), "disable_auto_enhanced_ax suppresses")
    check(shouldTryEnhancedUserInterface(hasEmptyWebArea: true, manualAxResult: .attributeUnsupported, rootRole: "AXWindow"), "Chrome empty AXWebArea tries AXEnhancedUserInterface")
    check(shouldTryEnhancedUserInterface(hasEmptyWebArea: true, manualAxResult: .success, rootRole: "AXWindow"), "empty AXWebArea also sets AXEnhancedUserInterface")
    check(shouldTryEnhancedUserInterface(hasEmptyWebArea: false, manualAxResult: .attributeUnsupported, rootRole: "AXWindow"), "bare Chrome shell falls back to AXEnhancedUserInterface")
    check(!shouldTryEnhancedUserInterface(hasEmptyWebArea: false, manualAxResult: .attributeUnsupported, rootRole: "AXScrollArea"), "Finder desktop AXScrollArea skips AXEnhancedUserInterface")
    check(isEnhancedAXSetEffective(err: .success, wasSettable: false), "AX success counts as effective")
    check(isEnhancedAXSetEffective(err: .notImplemented, wasSettable: true), "notImplemented when settable counts as effective")
    check(!isEnhancedAXSetEffective(err: .notImplemented, wasSettable: false), "notImplemented when unsettable is not effective")
    check(!isEnhancedAXSetEffective(err: .attributeUnsupported, wasSettable: false), "attributeUnsupported is not effective")
    check(didEnhancedAXActuallyHelp(manualAxSucceeded: true, beforeVisited: 5, afterVisited: 5, beforeRows: 2, afterRows: 2, beforeEmptyWebArea: false, afterEmptyWebArea: false), "manualAxSucceeded counts as helped")
    check(didEnhancedAXActuallyHelp(manualAxSucceeded: false, beforeVisited: 25, afterVisited: 200, beforeRows: 10, afterRows: 80, beforeEmptyWebArea: true, afterEmptyWebArea: false), "AXEnhancedUserInterface revealing children counts as helped")
    check(!didEnhancedAXActuallyHelp(manualAxSucceeded: false, beforeVisited: 2, afterVisited: 2, beforeRows: 1, afterRows: 1, beforeEmptyWebArea: false, afterEmptyWebArea: false), "unchanged native window does NOT poison enhanced_ax_used")

    // SkyLight stamping & key combo parsing
    check(shouldStampWindowLocalForClick(majorVersion: 27), "macOS 27+ stamps window-local")
    check(!shouldStampWindowLocalForClick(majorVersion: 26), "macOS 26 stamps screen coords")
    check(clickStampPoint(screen: CGPoint(x: 564, y: 504), windowOrigin: CGPoint(x: 170, y: 194), majorVersion: 26) == (564.0, 504.0), "clickStampPoint macOS 26")
    check(clickStampPoint(screen: CGPoint(x: 564, y: 504), windowOrigin: CGPoint(x: 170, y: 194), majorVersion: 27) == (394.0, 310.0), "clickStampPoint macOS 27")
    check(scrollStampPoint(screen: CGPoint(x: 560, y: 388), windowOrigin: CGPoint(x: 260, y: 188)) == (300.0, 200.0), "scrollStampPoint window-local")

    check((try? parseKeyCombo("cmd+shift+s")) == ParsedKeyCombo(keyCode: 1, flags: [.maskCommand, .maskShift]), "parseKeyCombo cmd+shift+s")
    check((try? parseKeyCombo("cmd+shift")) == ParsedKeyCombo(keyCode: 56, flags: [.maskCommand, .maskShift]), "parseKeyCombo cmd+shift preserves both modifier flags")
    check((try? parseKeyCombo("return")) == ParsedKeyCombo(keyCode: 36, flags: []), "parseKeyCombo return")
    check((try? parseKeyCombo("ArrowLeft")) == ParsedKeyCombo(keyCode: 123, flags: []), "parseKeyCombo ArrowLeft")
    check((try? parseKeyCombo("PgDn")) == ParsedKeyCombo(keyCode: 121, flags: []), "parseKeyCombo PgDn")
    check((try? parseKeyCombo("cmd++")) == ParsedKeyCombo(keyCode: 24, flags: [.maskCommand, .maskShift]), "parseKeyCombo cmd++")
    check((try? parseKeyCombo("cmd+")) == nil, "parseKeyCombo rejects trailing +")
    check((try? parseKeyCombo("+a")) == nil, "parseKeyCombo rejects leading +")
    check((try? parseKeyCombo("cmd+++")) == nil, "parseKeyCombo rejects triple +++")
    check((try? parseKeyCombo("cmd++a")) == nil, "parseKeyCombo rejects empty middle segment")
    check((try? parseKeyCombo("bogus_key_xyz")) == nil, "parseKeyCombo rejects unknown key")
    check(pidKeyUpFlags([.maskCommand, .maskShift]) == [.maskShift], "pidKeyUpFlags strips Command")
    check(pidKeyUpFlags([.maskControl, .maskAlternate]) == [.maskControl, .maskAlternate], "pidKeyUpFlags preserves non-Command")

    // Layout-aware chord resolution & content-aware KeyLayout.==
    let azerty = KeyLayout(plain: [(12, "a"), (0, "q"), (6, "w"), (13, "z"), (36, "\r"), (48, "\t")], command: [(12, "a"), (0, "q"), (6, "w"), (13, "z")], control: [(12, "\u{01}"), (0, "\u{11}"), (36, "\r"), (48, "\t"), (46, "\r")])
    let qwertySameLen = KeyLayout(plain: [(0, "a"), (12, "q"), (13, "w"), (6, "z"), (36, "\r"), (48, "\t")], command: [(0, "a"), (12, "q"), (13, "w"), (6, "z")], control: [(0, "\u{01}"), (12, "\u{11}"), (36, "\r"), (48, "\t"), (46, "\r")])
    check(azerty != qwertySameLen, "KeyLayout.== compares contents, not just array counts")
    check(chordKeyCode("a", flags: .maskCommand, layout: azerty) == 12, "AZERTY cmd+a -> keycode 12")
    check(chordKeyCode("q", flags: .maskCommand, layout: azerty) == 0, "AZERTY cmd+q -> keycode 0")
    check(chordKeyCode("m", flags: .maskControl, layout: azerty) == 46, "Control layer skips Return (^M)")
    let russian = KeyLayout(plain: [(0, "ф"), (8, "с")], command: [(0, "a"), (8, "c")], control: [(0, "\u{01}"), (8, "\u{03}")])
    check(chordKeyCode("a", flags: .maskCommand, layout: russian) == 0, "Russian Command layer keeps QWERTY cmd+a")
    check(chordKeyCode("c", flags: .maskControl, layout: russian) == 8, "Russian Control layer maps ctrl+c")
    check(readCurrentKeyLayout() != nil, "readCurrentKeyLayout reads host layout")

    // Editability & readback guards
    check(!isEditableTextRole(role: "AXCheckBox", axEditable: false, selectedTextSettable: false, valueSettable: true, valueIsNumericOrBool: true), "AXCheckBox rejected")
    check(!isEditableTextRole(role: "AXSlider", axEditable: false, selectedTextSettable: false, valueSettable: true, valueIsNumericOrBool: true), "AXSlider rejected")
    check(!isEditableTextRole(role: "AXWebArea", axEditable: false, selectedTextSettable: false, valueSettable: true, valueIsNumericOrBool: false), "bare AXWebArea rejected")
    check(isEditableTextRole(role: "AXWebArea", axEditable: true, selectedTextSettable: false, valueSettable: false, valueIsNumericOrBool: false), "editable AXWebArea accepted")
    check(isEditableTextRole(role: "AXTextField", axEditable: false, selectedTextSettable: false, valueSettable: false, valueIsNumericOrBool: false), "AXTextField accepted")
    check(!shouldAcceptNilReadback(isSecure: false, valSettable: false, textEmpty: false, hadBeforeString: false, afterErr: .attributeUnsupported), "unsettable nil readback rejected")
    check(!shouldAcceptNilReadback(isSecure: false, valSettable: true, textEmpty: false, hadBeforeString: false, afterErr: .noValue), "non-empty nil readback rejected")
    check(shouldAcceptNilReadback(isSecure: false, valSettable: true, textEmpty: true, hadBeforeString: false, afterErr: .noValue), "empty clear nil readback accepted")
    check(shouldAcceptNilReadback(isSecure: true, valSettable: false, textEmpty: false, hadBeforeString: false, afterErr: .noValue), "secure field nil readback accepted")
    check(isWindowFocusedOrSheet(focusedWid: 100, focusedRootWid: nil, targetWid: 100), "exact focused window matches")
    check(isWindowFocusedOrSheet(focusedWid: 105, focusedRootWid: 100, targetWid: 100), "attached sheet matches")
    check(!isWindowFocusedOrSheet(focusedWid: 200, focusedRootWid: nil, targetWid: 100), "sibling window does not match")

    // Typing chunks
    check(planTypingChunks("") == [], "planTypingChunks empty")
    check(planTypingChunks("hello") == [.text("hello")], "planTypingChunks short ascii")
    check(planTypingChunks("a\tb\nc\r\nd") == [.text("a"), .controlKey(48), .text("b"), .controlKey(36), .text("c"), .controlKey(36), .text("d")], "planTypingChunks splits tab/newline/crlf")
    check(planTypingChunks(String(repeating: "😀", count: 9)) == [.text(String(repeating: "😀", count: 8)), .text("😀")], "planTypingChunks UTF-16 limit for astral emoji")
    check(planTypingChunks(String(repeating: "x", count: 40)).count == 3, "planTypingChunks 40 chars -> 3 chunks")

    // Geometry, lazy actions, compact preview, remote XPC
    let winRect = CGRect(x: 100, y: 100, width: 800, height: 600)
    let regRect = CGRect(x: 100, y: 100, width: 200, height: 200)
    check(!passesGeometryFilter(frame: CGRect(x: 120, y: 120, width: 80, height: 0), includeZeroSize: false, visibleOnly: false, windowFrame: winRect, region: nil).passed, "h=0 filtered")
    check(!passesGeometryFilter(frame: CGRect(x: 120, y: 120, width: 0, height: 30), includeZeroSize: false, visibleOnly: false, windowFrame: winRect, region: nil).passed, "w=0 filtered")
    check(passesGeometryFilter(frame: CGRect(x: 120, y: 120, width: 80, height: 0), includeZeroSize: true, visibleOnly: false, windowFrame: winRect, region: nil).passed, "includeZeroSize allows h=0")
    check(passesGeometryFilter(frame: nil, includeZeroSize: false, visibleOnly: false, windowFrame: winRect, region: nil).passed, "nil frame kept by default")
    check(!passesGeometryFilter(frame: nil, includeZeroSize: false, visibleOnly: true, windowFrame: winRect, region: nil).passed, "nil frame excluded when visibleOnly")
    check(!passesGeometryFilter(frame: CGRect(x: 120, y: 950, width: 80, height: 30), includeZeroSize: false, visibleOnly: true, windowFrame: winRect, region: nil).passed, "offscreen excluded when visibleOnly")
    check(passesGeometryFilter(frame: CGRect(x: 120, y: 950, width: 80, height: 30), includeZeroSize: false, visibleOnly: false, windowFrame: winRect, region: nil).passed, "offscreen kept when !visibleOnly")
    check(passesGeometryFilter(frame: CGRect(x: 250, y: 150, width: 80, height: 30), includeZeroSize: false, visibleOnly: true, windowFrame: winRect, region: CGRect(x: 200, y: 100, width: 100, height: 100)).passed, "partial overlap passes region")
    check(!passesGeometryFilter(frame: CGRect(x: 500, y: 500, width: 80, height: 30), includeZeroSize: false, visibleOnly: false, windowFrame: winRect, region: regRect).passed, "outside region excluded")

    check(!shouldFetchActionsForElement(role: "AXButton", isKnownInteractive: true, editable: false, hasText: true, hasVisibleArea: true, interactiveOnly: true, compact: false, filterMatched: false), "lazy actions skips non-matching")
    check(!shouldFetchActionsForElement(role: "AXGroup", isKnownInteractive: false, editable: false, hasText: false, hasVisibleArea: true, interactiveOnly: true, compact: false, filterMatched: true), "lazy actions skips empty group")
    check(!shouldFetchActionsForElement(role: "AXButton", isKnownInteractive: true, editable: false, hasText: true, hasVisibleArea: true, interactiveOnly: true, compact: true, filterMatched: true), "lazy actions skips compact known button")
    check(shouldFetchActionsForElement(role: "AXGroup", isKnownInteractive: false, editable: false, hasText: true, hasVisibleArea: true, interactiveOnly: true, compact: true, filterMatched: true), "lazy actions checks clickable group")
    check(shouldFetchActionsForElement(role: "AXButton", isKnownInteractive: true, editable: false, hasText: true, hasVisibleArea: true, interactiveOnly: false, compact: false, filterMatched: true), "full mode fetches button actions")

    check(isRemoteXPCService(bundleId: "com.apple.appkit.xpc.openAndSavePanelService"), "detects openAndSavePanelService")
    check(isRemoteXPCService(bundleId: "", processName: "Open and Save Panel Service (Antigravity)"), "detects localized XPC name")
    check(!isRemoteXPCService(bundleId: "com.google.antigravity", processName: "Antigravity"), "regular app not XPC")
    check(truncatePreview("abcdef", maxLen: 4) == "abcd…", "truncatePreview truncates")
    check(truncatePreview("abcd", maxLen: 4) == "abcd", "truncatePreview exact fit")
    check(shouldSkipEmptyContainer(role: "AXOutline", hasText: false, hasExplicitFilter: false), "unfiltered skips empty AXOutline")
    check(!shouldSkipEmptyContainer(role: "AXOutline", hasText: false, hasExplicitFilter: true), "explicit filter preserves AXOutline")
    check(!shouldSkipEmptyContainer(role: "AXGroup", hasText: false, hasExplicitFilter: true), "explicit filter preserves AXGroup")
    check(INTERACTIVE_ROLES.contains("AXMenuBarItem"), "AXMenuBarItem interactive")
    check(isClickableCandidateRole("AXHeading", hasText: true), "AXHeading clickable")
    check(LEAF_ROLES.contains("AXStaticText") && !LEAF_ROLES.contains("AXButton"), "LEAF_ROLES excludes AXButton")

    // Plist, region, overflow guards, fast JSON emitter
    check((plistValue("42", type: "int") as? NSNumber)?.intValue == 42, "plistValue int")
    check(plistValue("not_an_int", type: "int") == nil, "plistValue bad int")
    check((plistValue("3.5", type: "float") as? NSNumber)?.doubleValue == 3.5, "plistValue float")
    check(plistValue("nan", type: "float") == nil, "plistValue NaN")
    check((plistValue("true", type: "bool") as? NSNumber)?.boolValue == true, "plistValue true")
    check((plistValue("0", type: "bool") as? NSNumber)?.boolValue == false, "plistValue 0")
    check(plistValue("maybe", type: "bool") == nil, "plistValue bad bool")
    check((plistValue("hello", type: "string") as? String) == "hello", "plistValue string")
    check(plistValue("x", type: "bogus") == nil, "plistValue bogus")

    check((try? parseRegionArg(["x": 10, "y": 20, "w": 300, "h": 200])) == CGRect(x: 10, y: 20, width: 300, height: 200), "parseRegionArg valid")
    check((try? parseRegionArg(["x": 10, "y": 20, "w": 0, "h": 200])) == nil, "parseRegionArg zero w")
    check((try? parseRegionArg("bad")) == nil, "parseRegionArg non-object")

    check(optInt(1e30) == nil && optInt(-1e30) == nil && optInt(42.0) == 42, "optInt overflow guards")
    check(clampedInt(1e30, min: 0, max: 5000) == 5000 && clampedInt(-1e30, min: -100, max: 100) == -100, "clampedInt bounds")
    check(clampedInt32(1e15, min: -1000, max: 1000) == 1000 && clampedInt32(-1e15, min: -1000, max: 1000) == -1000, "clampedInt32 bounds")
    check(safePid(0) == nil && safePid(-1) == nil && safePid(Int(Int32.max) + 10) == nil && safePid(1234) == 1234, "safePid bounds")
    check(safeWindowID32(0) == nil && safeWindowID32(Int(UInt32.max) + 1) == nil && safeWindowID32(42) == 42, "safeWindowID32 bounds")

    // Fast UTF-8 JSON emitter round-trip verification (control chars, quotes, NSNumber bool, NaN, unicode)
    let jsonTestObj: [String: Any] = [
        "str": "a\"b\\c\n\t\u{01}你好😀/path",
        "bTrue": true, "bFalse": false, "nsBool": NSNumber(value: true),
        "int": 42, "dbl": 3.5, "nan": Double.nan, "nilVal": NSNull(), "arr": [1, "x", false]
    ]
    let encoded = jsonLine(jsonTestObj)
    let reparsed = (try? JSONSerialization.jsonObject(with: Data(encoded.utf8))) as? [String: Any]
    check(reparsed?["str"] as? String == "a\"b\\c\n\t\u{01}你好😀/path", "fast JSON escapes strings & preserves unicode/slashes")
    check(reparsed?["bTrue"] as? Bool == true && reparsed?["bFalse"] as? Bool == false, "fast JSON encodes Swift Bool")
    check(reparsed?["nsBool"] as? Bool == true, "fast JSON encodes NSNumber Bool as boolean")
    check(reparsed?["int"] as? Int == 42 && reparsed?["dbl"] as? Double == 3.5, "fast JSON encodes numbers")
    check(reparsed?["nan"] is NSNull && reparsed?["nilVal"] is NSNull, "fast JSON encodes NaN/NSNull as null")

    // Native batch dispatch & nested batch guard
    let batchOk = handleRequest(["cmd": "batch", "args": ["ops": [["cmd": "ping", "args": [:]], ["cmd": "version", "args": [:]]]]])
    check((batchOk["ok"] as? Bool) == true, "native batch executes ping+version")
    let nestedBatch = handleRequest(["cmd": "batch", "args": ["ops": [["cmd": "batch", "args": ["ops": []]]]]])
    check((nestedBatch["ok"] as? Bool) == false, "native batch rejects nested batch")

    // Optional pulse overlay pure geometry & color helpers
    let appKitRect = quartzToAppKitRect(center: CGPoint(x: 200, y: 100), size: CGSize(width: 80, height: 80), primaryHeight: 900)
    check(appKitRect == CGRect(x: 160, y: 760, width: 80, height: 80), "quartzToAppKitRect flips Y around primary height")
    let hex6 = parseHexColor("#FF8000")
    check(abs(hex6.r - 1.0) < 0.01 && abs(hex6.g - 0.502) < 0.01 && abs(hex6.b) < 0.01, "parseHexColor decodes 6-digit hex")
    let hexBad = parseHexColor("not-a-color")
    check(abs(hexBad.g - 0.73) < 0.01, "parseHexColor falls back cleanly on invalid input")
    let clampedSpec = clampOverlayPulseSpec(x: 50, y: 60, radius: 500, durationMs: 9999, color: "", label: String(repeating: "a", count: 60))
    check(clampedSpec.radius == 120 && clampedSpec.durationMs == 1500 && clampedSpec.colorHex == "#10B981" && clampedSpec.label?.count == 40, "clampOverlayPulseSpec bounds radius/duration/label")
    let badOverlay = handleRequest(["cmd": "overlay.pulse", "args": [:]])
    check((badOverlay["ok"] as? Bool) == false && (badOverlay["error"] as? [String: Any])?["code"] as? String == "BAD_ARGS", "overlay.pulse rejects missing coordinates")

    // Virtual cursor pure helpers & command guards
    check(parseVirtualCursorEnabledEnv(nil) == true && parseVirtualCursorEnabledEnv("1") == true && parseVirtualCursorEnabledEnv("0") == false && parseVirtualCursorEnabledEnv("off") == false, "parseVirtualCursorEnabledEnv parses env toggles")
    let tipRect = quartzTipToAppKitOrigin(tip: CGPoint(x: 200, y: 100), winSize: CGSize(width: 148, height: 108), tipOffsetFromTopLeft: CGPoint(x: 42, y: 42), primaryHeight: 900)
    check(tipRect == CGRect(x: 158, y: 734, width: 148, height: 108), "quartzTipToAppKitOrigin anchors arrow tip accurately")
    check(clampOverlayGlideMs(from: CGPoint(x: 0, y: 0), to: CGPoint(x: 1, y: 1)) == 40, "clampOverlayGlideMs tiny distance")
    check(clampOverlayGlideMs(from: CGPoint(x: 0, y: 0), to: CGPoint(x: 2000, y: 2000)) == 220, "clampOverlayGlideMs caps long distance")
    check(scrollDirectionGlyph(dx: 0, dy: -5) == "↓" && scrollDirectionGlyph(dx: 0, dy: 5) == "↑" && scrollDirectionGlyph(dx: 5, dy: 1) == "→" && scrollDirectionGlyph(dx: -5, dy: 0) == "←", "scrollDirectionGlyph maps directions")
    let curSpec = clampVirtualCursorSpec(kind: "right_click", x: 10, y: 20, idleMs: 50, label: String(repeating: "z", count: 40))
    check(curSpec.colorHex == "#F59E0B" && curSpec.idleMs == 400 && curSpec.label?.count == 24, "clampVirtualCursorSpec clamps color/idle/label")
    let badCur = handleRequest(["cmd": "overlay.cursor", "args": ["mode": "click"]])
    check((badCur["ok"] as? Bool) == false && (badCur["error"] as? [String: Any])?["code"] as? String == "BAD_ARGS", "overlay.cursor rejects missing coordinates")
    let curStatus = handleRequest(["cmd": "overlay.cursor", "args": ["mode": "status"]])
    check((curStatus["ok"] as? Bool) == true && (curStatus["result"] as? [String: Any])?["enabled"] is Bool, "overlay.cursor status succeeds")
    let cfgOff = handleRequest(["cmd": "overlay.config", "args": ["virtual_cursor": false]])
    check((cfgOff["ok"] as? Bool) == true && (cfgOff["result"] as? [String: Any])?["enabled"] as? Bool == false, "overlay.config disables virtual_cursor")
    _ = handleRequest(["cmd": "overlay.config", "args": ["virtual_cursor": true]])

    // Locator parsing & scoring pure helpers
    let parsedLoc = try? parseLocatorSpec(["role": "AXButton", "title": "发送", "depth": 31])
    check(parsedLoc != nil && parsedLoc?.roleLower == "axbutton" && parsedLoc?.titleLower == "发送" && parsedLoc?.depthHint == 31, "parseLocatorSpec parses object locator")
    let parsedStrLoc = try? parseLocatorSpec("Search")
    check(parsedStrLoc?.queryLower == "search", "parseLocatorSpec parses shorthand string query")
    check((try? parseLocatorSpec([:])) == nil, "parseLocatorSpec rejects empty object")
    let sendNode = BatchedNode(role: "AXButton", subrole: nil, title: "发送", desc: nil, label: nil, placeholder: nil, identifier: nil, valuePreview: nil, enabled: true, focused: false, frame: CGRect(x: 10, y: 20, width: 30, height: 28), children: [])
    let altNode = BatchedNode(role: "AXButton", subrole: nil, title: "发送给他人", desc: nil, label: nil, placeholder: nil, identifier: nil, valuePreview: nil, enabled: true, focused: false, frame: CGRect(x: 10, y: 20, width: 30, height: 28), children: [])
    let cancelNode = BatchedNode(role: "AXButton", subrole: nil, title: "取消", desc: nil, label: nil, placeholder: nil, identifier: "CancelButton", valuePreview: nil, enabled: true, focused: false, frame: CGRect(x: 10, y: 20, width: 30, height: 28), children: [])
    if let loc = parsedLoc {
        check(scoreLocatorMatch(node: sendNode, depth: 31, spec: loc) > scoreLocatorMatch(node: altNode, depth: 31, spec: loc), "exact title locator outranks substring")
        check(scoreLocatorMatch(node: cancelNode, depth: 31, spec: loc) == 0, "mismatched title returns 0")
    }
    if let idLoc = try? parseLocatorSpec(["role": "AXButton", "identifier": "CancelButton"]) {
        check(scoreLocatorMatch(node: cancelNode, depth: 2, spec: idLoc) >= 120, "exact identifier match reaches short-circuit score")
    }

    if failures.isEmpty {
        writeJsonLine(["ok": true, "self_test": "passed", "checks": checks])
        exit(0)
    } else {
        writeJsonLine(["ok": false, "self_test": "failed", "failures": failures])
        exit(1)
    }
}
