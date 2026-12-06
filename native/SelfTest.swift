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

    // Readback exact replace
    check(!matchesReadback("hello world", mode: .exact("hello")), "exact replace rejects unchanged substring")
    check(matchesReadback("hello", mode: .exact("hello")), "exact replace accepts full match")
    check(!matchesReadback("hello", mode: .exact("")), "exact clear rejects non-empty")
    check(matchesReadback("", mode: .exact("")), "exact clear accepts empty")

    // Readback append
    check(matchesReadback("hello world", mode: .append(expected: "hello world", before: "hello", suffix: " world")), "append accepts full match")
    check(!matchesReadback("hello", mode: .append(expected: "hello world", before: "hello", suffix: " world")), "append rejects unchanged value")
    check(!matchesReadback("hello world", mode: .append(expected: "hello worldworld", before: "hello world", suffix: "world")), "append rejects unchanged repeated suffix")
    check(matchesReadback("hello worldworld", mode: .append(expected: "hello worldworld", before: "hello world", suffix: "world")), "append accepts repeated suffix when appended")
    check(matchesReadback("foo bar", mode: .append(expected: " foo bar", before: " foo ", suffix: "bar")), "append accepts normalized prefix when changed with suffix")
    check(matchesReadback("hello", mode: .append(expected: "hello", before: "hello", suffix: "")), "append empty accepts unchanged")
    check(matchesReadback("existing bar", mode: .append(expected: "bar", before: nil, suffix: "bar")), "append without beforeVal accepts suffix")
    check(!matchesReadback("existing baz", mode: .append(expected: "bar", before: nil, suffix: "bar")), "append without beforeVal rejects mismatch")

    // Readback selectedText fallback
    let selReplaceMode = selectedTextReadbackMode(append: false, text: "hello", before: "hello world")
    check(!matchesReadback("hello world", mode: selReplaceMode), "selectedText replace rejects unchanged substring")
    check(!matchesReadback("hello worldhello", mode: selReplaceMode), "selectedText replace rejects unreplaced insertion")
    check(matchesReadback("hello", mode: selReplaceMode), "selectedText replace accepts exact replacement")
    let selClearMode = selectedTextReadbackMode(append: false, text: "", before: "hello")
    check(!matchesReadback("hello", mode: selClearMode), "selectedText clear rejects non-empty")
    check(matchesReadback("", mode: selClearMode), "selectedText clear accepts empty")
    let selAppendMode = selectedTextReadbackMode(append: true, text: "world", before: "hello world")
    check(!matchesReadback("hello world", mode: selAppendMode), "selectedText append rejects unchanged repeated suffix")
    check(matchesReadback("hello worldworld", mode: selAppendMode), "selectedText append accepts actual suffix append")
    let selUnknownBeforeMode = selectedTextReadbackMode(append: true, text: "abc", before: nil)
    check(matchesReadback("xyz abc", mode: selUnknownBeforeMode), "selectedText without beforeVal accepts contains")
    check(!matchesReadback("xyz", mode: selUnknownBeforeMode), "selectedText without beforeVal rejects missing")

    // Enhanced AX auto-enable heuristics
    check(shouldAutoEnableEnhancedAX(disableAuto: false, alreadyEnhanced: false, visitedCount: 8, rowCount: 2, hasEmptyWebArea: false), "bare shell triggers enhanced AX")
    check(!shouldAutoEnableEnhancedAX(disableAuto: false, alreadyEnhanced: false, visitedCount: 60, rowCount: 30, hasEmptyWebArea: false), "populated native window skips enhanced AX")
    check(shouldAutoEnableEnhancedAX(disableAuto: false, alreadyEnhanced: false, visitedCount: 60, rowCount: 30, hasEmptyWebArea: true), "empty AXWebArea with >20 chrome nodes triggers enhanced AX")
    check(!shouldAutoEnableEnhancedAX(disableAuto: false, alreadyEnhanced: true, visitedCount: 60, rowCount: 30, hasEmptyWebArea: true), "already enhanced pid skips re-enabling")
    check(!shouldAutoEnableEnhancedAX(disableAuto: true, alreadyEnhanced: false, visitedCount: 60, rowCount: 30, hasEmptyWebArea: true), "disable_auto_enhanced_ax suppresses trigger")
    check(shouldTryEnhancedUserInterface(hasEmptyWebArea: true, manualAxResult: .attributeUnsupported, rootRole: "AXWindow"), "Chrome empty AXWebArea falls back to AXEnhancedUserInterface")
    check(shouldTryEnhancedUserInterface(hasEmptyWebArea: true, manualAxResult: .success, rootRole: "AXWindow"), "empty AXWebArea also sets AXEnhancedUserInterface")
    check(shouldTryEnhancedUserInterface(hasEmptyWebArea: false, manualAxResult: .attributeUnsupported, rootRole: "AXWindow"), "bare Chrome shell falls back to AXEnhancedUserInterface")
    check(!shouldTryEnhancedUserInterface(hasEmptyWebArea: false, manualAxResult: .attributeUnsupported, rootRole: "AXScrollArea"), "Finder desktop AXScrollArea skips AXEnhancedUserInterface")
    check(isEnhancedAXSetEffective(err: .success, wasSettable: false), "AX success counts as effective")
    check(isEnhancedAXSetEffective(err: .notImplemented, wasSettable: true), "Chrome AXEnhancedUserInterface -25208 when settable counts as effective")
    check(!isEnhancedAXSetEffective(err: .notImplemented, wasSettable: false), "notImplemented when not settable is not effective")
    check(!isEnhancedAXSetEffective(err: .attributeUnsupported, wasSettable: false), "attributeUnsupported is not effective")
    check(didEnhancedAXActuallyHelp(manualAxSucceeded: true, beforeVisited: 5, afterVisited: 5, beforeRows: 2, afterRows: 2, beforeEmptyWebArea: false, afterEmptyWebArea: false), "AXManualAccessibility success counts as enhanced AX helped")
    check(didEnhancedAXActuallyHelp(manualAxSucceeded: false, beforeVisited: 25, afterVisited: 200, beforeRows: 10, afterRows: 80, beforeEmptyWebArea: true, afterEmptyWebArea: false), "AXEnhancedUserInterface revealing Chrome AXWebArea children counts as helped")
    check(!didEnhancedAXActuallyHelp(manualAxSucceeded: false, beforeVisited: 2, afterVisited: 2, beforeRows: 1, afterRows: 1, beforeEmptyWebArea: false, afterEmptyWebArea: false), "native AppKit window with unchanged node count does NOT poison enhanced_ax_used")

    // SkyLight background coordinate stamping & key combo parsing
    check(shouldStampWindowLocalForClick(majorVersion: 27), "macOS 27+ stamps window-local on clicks")
    check(!shouldStampWindowLocalForClick(majorVersion: 26), "macOS 26 stamps screen coords on clicks")
    check(clickStampPoint(screen: CGPoint(x: 564, y: 504), windowOrigin: CGPoint(x: 170, y: 194), majorVersion: 26) == (564.0, 504.0), "clickStampPoint macOS 26 keeps screen point")
    check(clickStampPoint(screen: CGPoint(x: 564, y: 504), windowOrigin: CGPoint(x: 170, y: 194), majorVersion: 27) == (394.0, 310.0), "clickStampPoint macOS 27 computes window-local")
    check(scrollStampPoint(screen: CGPoint(x: 560, y: 388), windowOrigin: CGPoint(x: 260, y: 188)) == (300.0, 200.0), "scrollStampPoint always computes window-local")

    check((try? parseKeyCombo("cmd+shift+s")) == ParsedKeyCombo(keyCode: 1, flags: [.maskCommand, .maskShift]), "parseKeyCombo cmd+shift+s")
    check((try? parseKeyCombo("return")) == ParsedKeyCombo(keyCode: 36, flags: []), "parseKeyCombo return")
    check((try? parseKeyCombo("ArrowLeft")) == ParsedKeyCombo(keyCode: 123, flags: []), "parseKeyCombo ArrowLeft alias")
    check((try? parseKeyCombo("PgDn")) == ParsedKeyCombo(keyCode: 121, flags: []), "parseKeyCombo PgDn alias")
    check((try? parseKeyCombo("cmd++")) == ParsedKeyCombo(keyCode: 24, flags: [.maskCommand, .maskShift]), "parseKeyCombo cmd++")
    check((try? parseKeyCombo("cmd+")) == nil, "parseKeyCombo rejects trailing +")
    check((try? parseKeyCombo("+a")) == nil, "parseKeyCombo rejects leading +")
    check((try? parseKeyCombo("cmd+++")) == nil, "parseKeyCombo rejects triple +++")
    check((try? parseKeyCombo("cmd++a")) == nil, "parseKeyCombo rejects empty middle segment")
    check((try? parseKeyCombo("bogus_key_xyz")) == nil, "parseKeyCombo rejects unknown key")
    check(pidKeyUpFlags([.maskCommand, .maskShift]) == [.maskShift], "pidKeyUpFlags strips Command on key-up")
    check(pidKeyUpFlags([.maskControl, .maskAlternate]) == [.maskControl, .maskAlternate], "pidKeyUpFlags preserves non-Command modifiers")

    // Layout-aware chord resolution (AZERTY, Russian, Control layer excluding Return/Tab)
    let azerty = KeyLayout(
        plain: [(12, "a"), (0, "q"), (6, "w"), (13, "z"), (36, "\r"), (48, "\t")],
        command: [(12, "a"), (0, "q"), (6, "w"), (13, "z")],
        control: [(12, "\u{01}"), (0, "\u{11}"), (36, "\r"), (48, "\t"), (46, "\r")]
    )
    check(chordKeyCode("a", flags: .maskCommand, layout: azerty) == 12, "AZERTY cmd+a maps to US Q keycode 12")
    check(chordKeyCode("q", flags: .maskCommand, layout: azerty) == 0, "AZERTY cmd+q maps to US A keycode 0")
    check(chordKeyCode("m", flags: .maskControl, layout: azerty) == 46, "Control layer skips Return (^M) so ctrl+m uses M keycode 46")
    let russian = KeyLayout(
        plain: [(0, "ф"), (8, "с")],
        command: [(0, "a"), (8, "c")],
        control: [(0, "\u{01}"), (8, "\u{03}")]
    )
    check(chordKeyCode("a", flags: .maskCommand, layout: russian) == 0, "Russian Command layer keeps QWERTY cmd+a keycode 0")
    check(chordKeyCode("c", flags: .maskControl, layout: russian) == 8, "Russian Control layer maps ctrl+c to keycode 8")
    check(readCurrentKeyLayout() != nil, "readCurrentKeyLayout reads host Carbon UCKeyTranslate layout")

    // Editability & readback guards
    check(!isEditableTextRole(role: "AXCheckBox", axEditable: false, selectedTextSettable: false, valueSettable: true, valueIsNumericOrBool: true), "AXCheckBox rejected by editability guard")
    check(!isEditableTextRole(role: "AXSlider", axEditable: false, selectedTextSettable: false, valueSettable: true, valueIsNumericOrBool: true), "AXSlider rejected by editability guard")
    check(!isEditableTextRole(role: "AXWebArea", axEditable: false, selectedTextSettable: false, valueSettable: true, valueIsNumericOrBool: false), "bare non-editable AXWebArea rejected")
    check(isEditableTextRole(role: "AXWebArea", axEditable: true, selectedTextSettable: false, valueSettable: false, valueIsNumericOrBool: false), "editable AXWebArea accepted")
    check(isEditableTextRole(role: "AXTextField", axEditable: false, selectedTextSettable: false, valueSettable: false, valueIsNumericOrBool: false), "AXTextField accepted")
    check(!shouldAcceptNilReadback(isSecure: false, valSettable: false, textEmpty: false, hadBeforeString: false, afterErr: .attributeUnsupported), "unsettable RejectAXField nil readback is NOT treated as applied")
    check(!shouldAcceptNilReadback(isSecure: false, valSettable: true, textEmpty: false, hadBeforeString: false, afterErr: .noValue), "non-empty write with nil readback is NOT treated as applied")
    check(shouldAcceptNilReadback(isSecure: false, valSettable: true, textEmpty: true, hadBeforeString: false, afterErr: .noValue), "empty clear on settable field with noValue readback is accepted")
    check(shouldAcceptNilReadback(isSecure: true, valSettable: false, textEmpty: false, hadBeforeString: false, afterErr: .noValue), "secure field accepts nil readback")
    check(isWindowFocusedOrSheet(focusedWid: 100, focusedRootWid: nil, targetWid: 100), "exact focused window matches")
    check(isWindowFocusedOrSheet(focusedWid: 105, focusedRootWid: 100, targetWid: 100), "attached sheet matches parent target window")
    check(!isWindowFocusedOrSheet(focusedWid: 200, focusedRootWid: nil, targetWid: 100), "sibling window does not match target")

    // Chunked Unicode typing planner
    check(planTypingChunks("") == [], "planTypingChunks empty")
    check(planTypingChunks("hello") == [.text("hello")], "planTypingChunks short ascii")
    check(planTypingChunks("a\tb\nc\r\nd") == [.text("a"), .controlKey(48), .text("b"), .controlKey(36), .text("c"), .controlKey(36), .text("d")], "planTypingChunks splits tab/newline/crlf")
    let astral = String(repeating: "😀", count: 9)
    check(planTypingChunks(astral) == [.text(String(repeating: "😀", count: 8)), .text("😀")], "planTypingChunks respects UTF-16 limit for astral emoji")
    let longChunks = planTypingChunks(String(repeating: "x", count: 40))
    check(longChunks.count == 3, "planTypingChunks splits 40 chars into 3 chunks (16+16+8)")

    // Geometry filter, lazy action IPC heuristics, compact preview & remote XPC checks
    let winRect = CGRect(x: 100, y: 100, width: 800, height: 600)
    let regRect = CGRect(x: 100, y: 100, width: 200, height: 200)
    check(!passesGeometryFilter(frame: CGRect(x: 120, y: 120, width: 80, height: 0), includeZeroSize: false, visibleOnly: false, windowFrame: winRect, region: nil).passed, "h=0 button filtered out by default")
    check(!passesGeometryFilter(frame: CGRect(x: 120, y: 120, width: 0, height: 30), includeZeroSize: false, visibleOnly: false, windowFrame: winRect, region: nil).passed, "w=0 element filtered out by default")
    check(passesGeometryFilter(frame: CGRect(x: 120, y: 120, width: 80, height: 0), includeZeroSize: true, visibleOnly: false, windowFrame: winRect, region: nil).passed, "includeZeroSize=true allows h=0 element")
    check(passesGeometryFilter(frame: nil, includeZeroSize: false, visibleOnly: false, windowFrame: winRect, region: nil).passed, "nil frame kept when not visibleOnly/region")
    check(!passesGeometryFilter(frame: nil, includeZeroSize: false, visibleOnly: true, windowFrame: winRect, region: nil).passed, "nil frame excluded when visibleOnly=true")
    check(!passesGeometryFilter(frame: CGRect(x: 120, y: 950, width: 80, height: 30), includeZeroSize: false, visibleOnly: true, windowFrame: winRect, region: nil).passed, "offscreen element below window excluded when visibleOnly=true")
    check(passesGeometryFilter(frame: CGRect(x: 120, y: 950, width: 80, height: 30), includeZeroSize: false, visibleOnly: false, windowFrame: winRect, region: nil).passed, "offscreen non-zero element kept when visibleOnly=false")
    check(passesGeometryFilter(frame: CGRect(x: 250, y: 150, width: 80, height: 30), includeZeroSize: false, visibleOnly: true, windowFrame: winRect, region: CGRect(x: 200, y: 100, width: 100, height: 100)).passed, "partially overlapping element passes region filter")
    check(!passesGeometryFilter(frame: CGRect(x: 500, y: 500, width: 80, height: 30), includeZeroSize: false, visibleOnly: false, windowFrame: winRect, region: regRect).passed, "element outside region excluded")

    check(!shouldFetchActionsForElement(role: "AXButton", isKnownInteractive: true, editable: false, hasText: true, hasVisibleArea: true, interactiveOnly: true, compact: false, filterMatched: false), "lazy actions skips non-matching AXButton")
    check(!shouldFetchActionsForElement(role: "AXGroup", isKnownInteractive: false, editable: false, hasText: false, hasVisibleArea: true, interactiveOnly: true, compact: false, filterMatched: true), "lazy actions skips empty AXGroup container")
    check(!shouldFetchActionsForElement(role: "AXButton", isKnownInteractive: true, editable: false, hasText: true, hasVisibleArea: true, interactiveOnly: true, compact: true, filterMatched: true), "lazy actions skips known interactive AXButton in compact mode")
    check(shouldFetchActionsForElement(role: "AXGroup", isKnownInteractive: false, editable: false, hasText: true, hasVisibleArea: true, interactiveOnly: true, compact: true, filterMatched: true), "lazy actions still checks clickable AXGroup with text under interactiveOnly")
    check(shouldFetchActionsForElement(role: "AXButton", isKnownInteractive: true, editable: false, hasText: true, hasVisibleArea: true, interactiveOnly: false, compact: false, filterMatched: true), "full mode fetches actions on matched kept AXButton")

    check(isRemoteXPCService(bundleId: "com.apple.appkit.xpc.openAndSavePanelService"), "detects openAndSavePanelService XPC bundle id")
    check(isRemoteXPCService(bundleId: "", processName: "Open and Save Panel Service (Antigravity)"), "detects Open and Save Panel Service process name")
    check(!isRemoteXPCService(bundleId: "com.google.antigravity", processName: "Antigravity"), "does not flag regular app as remote XPC")
    check(truncatePreview("abcdef", maxLen: 4) == "abcd…", "truncatePreview truncates with ellipsis")
    check(truncatePreview("abcd", maxLen: 4) == "abcd", "truncatePreview preserves exact fit")
    check(shouldSkipEmptyContainer(role: "AXOutline", hasText: false, hasExplicitFilter: false), "unfiltered walk skips empty AXOutline container")
    check(!shouldSkipEmptyContainer(role: "AXOutline", hasText: false, hasExplicitFilter: true), "explicit role/query filter preserves empty AXOutline container")
    check(!shouldSkipEmptyContainer(role: "AXGroup", hasText: false, hasExplicitFilter: true), "explicit query matching identifier preserves AXGroup container")
    check(INTERACTIVE_ROLES.contains("AXMenuBarItem"), "AXMenuBarItem recognized as interactive")
    check(isClickableCandidateRole("AXHeading", hasText: true), "AXHeading with text is clickable candidate")

    // Unified system control helpers (CFPreferences coercion, region validation, native batch dispatch)
    check((plistValue("42", type: "int") as? NSNumber)?.intValue == 42, "plistValue parses int")
    check(plistValue("not_an_int", type: "int") == nil, "plistValue rejects bad int")
    check((plistValue("3.5", type: "float") as? NSNumber)?.doubleValue == 3.5, "plistValue parses float")
    check(plistValue("nan", type: "float") == nil, "plistValue rejects NaN float")
    check((plistValue("true", type: "bool") as? NSNumber)?.boolValue == true, "plistValue parses true bool")
    check((plistValue("0", type: "bool") as? NSNumber)?.boolValue == false, "plistValue parses 0 bool")
    check(plistValue("maybe", type: "bool") == nil, "plistValue rejects invalid bool")
    check((plistValue("hello", type: "string") as? String) == "hello", "plistValue preserves string")
    check(plistValue("x", type: "bogus") == nil, "plistValue rejects unknown type")

    check((try? parseRegionArg(["x": 10, "y": 20, "w": 300, "h": 200])) == CGRect(x: 10, y: 20, width: 300, height: 200), "parseRegionArg accepts valid rect")
    check((try? parseRegionArg(["x": 10, "y": 20, "w": 0, "h": 200])) == nil, "parseRegionArg rejects zero width")
    check((try? parseRegionArg("bad")) == nil, "parseRegionArg rejects non-object")

    // Safe numeric overflow guards (no fatal Swift integer traps on huge JSON numbers)
    check(optInt(1e30) == nil, "optInt rejects overflowing Double")
    check(optInt(-1e30) == nil, "optInt rejects underflowing Double")
    check(optInt(42.0) == 42, "optInt accepts finite Double in Int range")
    check(clampedInt(1e30, min: 0, max: 5000) == 5000, "clampedInt clamps huge positive Double")
    check(clampedInt(-1e30, min: -100, max: 100) == -100, "clampedInt clamps huge negative Double")
    check(clampedInt32(1e15, min: -1000, max: 1000) == 1000, "clampedInt32 clamps overflowing Double")
    check(clampedInt32(-1e15, min: -1000, max: 1000) == -1000, "clampedInt32 clamps negative overflowing Double")
    check(safePid(0) == nil && safePid(-1) == nil && safePid(Int(Int32.max) + 10) == nil, "safePid rejects out-of-range pid")
    check(safePid(1234) == 1234, "safePid accepts valid pid")
    check(safeWindowID32(0) == nil && safeWindowID32(Int(UInt32.max) + 1) == nil, "safeWindowID32 rejects out-of-range window_id")
    check(safeWindowID32(42) == 42, "safeWindowID32 accepts valid window_id")

    // Native batch dispatch & nested batch guard
    let batchOk = handleRequest(["cmd": "batch", "args": ["ops": [["cmd": "ping", "args": [:]], ["cmd": "version", "args": [:]]]]])
    check((batchOk["ok"] as? Bool) == true, "native batch executes ping+version")
    let nestedBatch = handleRequest(["cmd": "batch", "args": ["ops": [["cmd": "batch", "args": ["ops": []]]]]])
    check((nestedBatch["ok"] as? Bool) == false, "native batch rejects nested batch")

    if failures.isEmpty {
        print(jsonLine(["ok": true, "self_test": "passed", "checks": checks]))
        exit(0)
    } else {
        print(jsonLine(["ok": false, "self_test": "failed", "failures": failures]))
        exit(1)
    }
}
