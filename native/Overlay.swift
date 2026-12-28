import Foundation
import Cocoa
import CoreGraphics
import QuartzCore

// MARK: - Pure Overlay Geometry & Styling Helpers (Headless-Testable)

struct OverlayPulseSpec: Equatable {
    let center: CGPoint
    let radius: CGFloat
    let durationMs: Int
    let colorHex: String
    let label: String?
}

struct VirtualCursorSpec: Equatable {
    let kind: String // move | hover | click | double_click | right_click | drag | scroll | type | hide
    let point: CGPoint
    let fromPoint: CGPoint?
    let dx: Double
    let dy: Double
    let durationMs: Int
    let idleMs: Int
    let colorHex: String
    let label: String?
}

let VIRTUAL_CURSOR_KINDS: Set<String> = ["move", "hover", "click", "double_click", "right_click", "drag", "scroll", "type", "hide", "status"]

func parseVirtualCursorEnabledEnv(_ raw: String?) -> Bool {
    guard let v = raw?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !v.isEmpty else { return true }
    return !["0", "false", "off", "no", "disabled"].contains(v)
}

func quartzToAppKitRect(center: CGPoint, size: CGSize, primaryHeight: CGFloat) -> CGRect {
    let x = center.x - size.width * 0.5
    let y = primaryHeight - center.y - size.height * 0.5
    return CGRect(x: x, y: y, width: size.width, height: size.height)
}

func quartzTipToAppKitOrigin(tip: CGPoint, winSize: CGSize, tipOffsetFromTopLeft: CGPoint, primaryHeight: CGFloat) -> CGRect {
    let topLeftQuartzX = tip.x - tipOffsetFromTopLeft.x
    let topLeftQuartzY = tip.y - tipOffsetFromTopLeft.y
    let appKitY = primaryHeight - topLeftQuartzY - winSize.height
    return CGRect(x: topLeftQuartzX, y: appKitY, width: winSize.width, height: winSize.height)
}

func clampOverlayGlideMs(from: CGPoint?, to: CGPoint, requestedMs: Int = 0) -> Int {
    if requestedMs > 0 { return max(50, min(600, requestedMs)) }
    guard let f = from else { return 80 }
    let dist = hypot(Double(to.x - f.x), Double(to.y - f.y))
    if dist < 4 { return 40 }
    return max(70, min(220, Int((60.0 + dist * 0.14).rounded())))
}

func defaultCursorColorHex(kind: String) -> String {
    switch kind {
    case "right_click": return "#F59E0B"
    case "drag": return "#38BDF8"
    case "scroll": return "#0EA5E9"
    case "type": return "#8B5CF6"
    case "hover", "move": return "#10B981"
    default: return "#10B981"
    }
}

func scrollDirectionGlyph(dx: Double, dy: Double) -> String {
    if abs(dy) >= abs(dx) { return dy >= 0 ? "↑" : "↓" }
    return dx >= 0 ? "→" : "←"
}

func parseHexColor(_ raw: String?) -> (r: CGFloat, g: CGFloat, b: CGFloat, a: CGFloat) {
    let fallback: (CGFloat, CGFloat, CGFloat, CGFloat) = (0.06, 0.73, 0.51, 0.92) // emerald
    guard var s = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty else { return fallback }
    if s.hasPrefix("#") { s.removeFirst() }
    guard s.count == 6 || s.count == 8, let val = UInt64(s, radix: 16) else { return fallback }
    if s.count == 6 {
        return (CGFloat((val >> 16) & 0xFF) / 255.0, CGFloat((val >> 8) & 0xFF) / 255.0, CGFloat(val & 0xFF) / 255.0, 0.94)
    }
    return (CGFloat((val >> 24) & 0xFF) / 255.0, CGFloat((val >> 16) & 0xFF) / 255.0, CGFloat((val >> 8) & 0xFF) / 255.0, CGFloat(val & 0xFF) / 255.0)
}

func clampOverlayPulseSpec(x: Double, y: Double, radius: Double = 22, durationMs: Int = 280, color: String? = nil, label: String? = nil) -> OverlayPulseSpec {
    let r = CGFloat(max(8.0, min(120.0, radius.isFinite ? radius : 22.0)))
    let dur = max(80, min(1500, durationMs))
    let trimmedLabel = label?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    let cleanLabel: String? = trimmedLabel.isEmpty ? nil : String(trimmedLabel.prefix(40))
    let trimmedColor = color?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    let cleanColor = trimmedColor.isEmpty ? "#10B981" : trimmedColor
    return OverlayPulseSpec(center: CGPoint(x: x, y: y), radius: r, durationMs: dur, colorHex: cleanColor, label: cleanLabel)
}

func clampVirtualCursorSpec(kind: String, x: Double, y: Double, fromX: Double? = nil, fromY: Double? = nil, dx: Double = 0, dy: Double = 0, durationMs: Int = 0, idleMs: Int = 2500, color: String? = nil, label: String? = nil) -> VirtualCursorSpec {
    let cleanKind = VIRTUAL_CURSOR_KINDS.contains(kind) ? kind : "move"
    let fromPt: CGPoint? = (fromX != nil && fromY != nil) ? CGPoint(x: fromX!, y: fromY!) : nil
    let trimmedColor = color?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    let cleanColor = trimmedColor.isEmpty ? defaultCursorColorHex(kind: cleanKind) : trimmedColor
    let trimmedLabel = label?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    let cleanLabel: String? = trimmedLabel.isEmpty ? nil : String(trimmedLabel.prefix(24))
    let safeIdle = max(400, min(15000, idleMs))
    let safeDur = max(0, min(600, durationMs))
    return VirtualCursorSpec(
        kind: cleanKind,
        point: CGPoint(x: x, y: y),
        fromPoint: fromPt,
        dx: dx.isFinite ? dx : 0,
        dy: dy.isFinite ? dy : 0,
        durationMs: safeDur,
        idleMs: safeIdle,
        colorHex: cleanColor,
        label: cleanLabel
    )
}

// MARK: - Non-Activating Click-Through Overlay Panels

private final class IndicatorPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

private func primaryScreenHeightCached() -> CGFloat {
    if let primary = NSScreen.screens.first(where: { abs($0.frame.origin.x) < 0.5 && abs($0.frame.origin.y) < 0.5 }) {
        return primary.frame.height
    }
    return NSScreen.screens.first?.frame.height ?? 900
}

private func makePassthroughPanel(size: CGSize, levelOffset: Int = 1) -> IndicatorPanel {
    let p = IndicatorPanel(
        contentRect: CGRect(origin: .zero, size: size),
        styleMask: [.borderless, .nonactivatingPanel],
        backing: .buffered,
        defer: false
    )
    p.isOpaque = false
    p.backgroundColor = .clear
    p.hasShadow = false
    p.ignoresMouseEvents = true
    p.level = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + levelOffset)
    p.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenAuxiliary]
    p.hidesOnDeactivate = false
    p.isReleasedWhenClosed = false
    return p
}

// MARK: - Persistent Smooth Virtual Cursor Controller

private let virtualCursorStateLock = NSLock()
private var virtualCursorEnabledFlag: Bool = parseVirtualCursorEnabledEnv(ProcessInfo.processInfo.environment["ANTIGRAVITY_MACOS_VIRTUAL_CURSOR"])

func isVirtualCursorEnabled() -> Bool {
    virtualCursorStateLock.lock()
    defer { virtualCursorStateLock.unlock() }
    return virtualCursorEnabledFlag
}

func setVirtualCursorEnabled(_ enabled: Bool) {
    virtualCursorStateLock.lock()
    virtualCursorEnabledFlag = enabled
    virtualCursorStateLock.unlock()
    if !enabled {
        DispatchQueue.main.async { VirtualCursorController.shared.hideNow() }
    }
}

final class VirtualCursorController {
    static let shared = VirtualCursorController()

    private let panelSize = CGSize(width: 148, height: 108)
    private let tipOffset = CGPoint(x: 42, y: 42) // leaves room for click ripple around the arrow tip

    private var panel: IndicatorPanel?
    private var rippleLayer: CAShapeLayer?
    private var arrowContainer: CALayer?
    private var arrowLayer: CAShapeLayer?
    private var badgeDotLayer: CAShapeLayer?
    private var pillLabel: NSTextField?
    private var lastTip: CGPoint?
    private var visible = false
    private var generation: UInt64 = 0
    private var animTimer: DispatchSourceTimer?
    private var lastActionKind = ""

    private init() {}

    func statusDict() -> [String: Any] {
        var d: [String: Any] = ["enabled": isVirtualCursorEnabled(), "visible": visible]
        if let p = lastTip { d["x"] = cleanCoord(p.x); d["y"] = cleanCoord(p.y) }
        if !lastActionKind.isEmpty { d["last_kind"] = lastActionKind }
        return d
    }

    private func ensurePanel() -> IndicatorPanel? {
        guard !NSScreen.screens.isEmpty else { return nil }
        if let existing = panel { return existing }

        let p = makePassthroughPanel(size: panelSize, levelOffset: 2)
        let host = NSView(frame: CGRect(origin: .zero, size: panelSize))
        host.wantsLayer = true
        host.layer?.backgroundColor = NSColor.clear.cgColor

        // Tip position in AppKit bottom-left coordinates inside host view.
        let tipAK = CGPoint(x: tipOffset.x, y: panelSize.height - tipOffset.y)

        let ripple = CAShapeLayer()
        ripple.fillColor = NSColor.clear.cgColor
        ripple.lineWidth = 2.4
        ripple.opacity = 0
        host.layer?.addSublayer(ripple)

        // Arrow container anchored at tipAK so scaling dips smoothly from the tip.
        let container = CALayer()
        container.anchorPoint = CGPoint(x: 0.0, y: 1.0)
        container.position = tipAK
        container.bounds = CGRect(x: 0, y: 0, width: 28, height: 32)
        container.shadowColor = NSColor.black.cgColor
        container.shadowOpacity = 0.36
        container.shadowRadius = 4.0
        container.shadowOffset = CGSize(width: 0, height: -1.5)

        // Crisp macOS-style vector pointer arrow (tip at top-left (0, 32) in AppKit layer space).
        let arrow = CAShapeLayer()
        let path = CGMutablePath()
        path.move(to: CGPoint(x: 0.5, y: 31.5))
        path.addLine(to: CGPoint(x: 0.5, y: 10.2))
        path.addLine(to: CGPoint(x: 5.8, y: 15.0))
        path.addLine(to: CGPoint(x: 9.7, y: 7.4))
        path.addLine(to: CGPoint(x: 13.0, y: 9.0))
        path.addLine(to: CGPoint(x: 9.2, y: 16.5))
        path.addLine(to: CGPoint(x: 15.8, y: 16.7))
        path.closeSubpath()
        arrow.path = path
        arrow.fillColor = NSColor(srgbRed: 0.06, green: 0.09, blue: 0.16, alpha: 0.96).cgColor
        arrow.strokeColor = NSColor.white.cgColor
        arrow.lineWidth = 1.65
        arrow.lineJoin = .round
        container.addSublayer(arrow)

        // Compact colored agent indicator dot riding beside the arrow tail.
        let dot = CAShapeLayer()
        dot.path = CGPath(ellipseIn: CGRect(x: 12.5, y: 5.5, width: 6.5, height: 6.5), transform: nil)
        dot.fillColor = NSColor(srgbRed: 0.06, green: 0.73, blue: 0.51, alpha: 0.98).cgColor
        dot.strokeColor = NSColor.white.cgColor
        dot.lineWidth = 1.2
        container.addSublayer(dot)

        host.layer?.addSublayer(container)

        let lbl = NSTextField(labelWithString: "")
        lbl.font = NSFont.systemFont(ofSize: 10.5, weight: .semibold)
        lbl.textColor = .white
        lbl.backgroundColor = NSColor(srgbRed: 0.06, green: 0.09, blue: 0.16, alpha: 0.84)
        lbl.drawsBackground = true
        lbl.isBezeled = false
        lbl.isEditable = false
        lbl.isSelectable = false
        lbl.wantsLayer = true
        lbl.layer?.cornerRadius = 5
        lbl.layer?.masksToBounds = true
        lbl.alignment = .center
        lbl.isHidden = true
        host.addSubview(lbl)

        p.contentView = host
        p.alphaValue = 0
        self.panel = p
        self.rippleLayer = ripple
        self.arrowContainer = container
        self.arrowLayer = arrow
        self.badgeDotLayer = dot
        self.pillLabel = lbl
        return p
    }

    private func cancelGlideTimer() {
        animTimer?.cancel()
        animTimer = nil
    }

    private func positionPanel(atTip tip: CGPoint, primaryH: CGFloat) {
        guard let p = panel else { return }
        let frame = quartzTipToAppKitOrigin(tip: tip, winSize: panelSize, tipOffsetFromTopLeft: tipOffset, primaryHeight: primaryH)
        p.setFrame(frame, display: false)
    }

    private func glide(from startTip: CGPoint, to endTip: CGPoint, durationMs: Int, primaryH: CGFloat, onArrive: (() -> Void)? = nil) {
        cancelGlideTimer()
        let dist = hypot(Double(endTip.x - startTip.x), Double(endTip.y - startTip.y))
        if durationMs <= 16 || dist < 2.0 {
            positionPanel(atTip: endTip, primaryH: primaryH)
            lastTip = endTip
            onArrive?()
            return
        }
        let gen = generation
        let startNs = DispatchTime.now().uptimeNanoseconds
        let totalNs = UInt64(durationMs) * 1_000_000
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now(), repeating: .milliseconds(8), leeway: .milliseconds(2))
        timer.setEventHandler { [weak self] in
            guard let self = self, self.generation == gen else { timer.cancel(); return }
            let elapsed = DispatchTime.now().uptimeNanoseconds &- startNs
            let rawT = min(1.0, Double(elapsed) / Double(totalNs))
            let eased = 1.0 - pow(1.0 - rawT, 3.0) // crisp cubic ease-out
            let cur = CGPoint(
                x: startTip.x + (endTip.x - startTip.x) * CGFloat(eased),
                y: startTip.y + (endTip.y - startTip.y) * CGFloat(eased)
            )
            self.positionPanel(atTip: cur, primaryH: primaryH)
            self.lastTip = cur
            if rawT >= 1.0 {
                self.cancelGlideTimer()
                self.lastTip = endTip
                onArrive?()
            }
        }
        self.animTimer = timer
        timer.resume()
    }

    private func playActionFX(_ spec: VirtualCursorSpec) {
        guard let ripple = rippleLayer, let container = arrowContainer, let dot = badgeDotLayer, let lbl = pillLabel else { return }
        let tipAK = CGPoint(x: tipOffset.x, y: panelSize.height - tipOffset.y)
        let rgba = parseHexColor(spec.colorHex)
        let accent = NSColor(srgbRed: rgba.r, green: rgba.g, blue: rgba.b, alpha: rgba.a).cgColor
        let fillTint = NSColor(srgbRed: rgba.r, green: rgba.g, blue: rgba.b, alpha: 0.16).cgColor

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        dot.fillColor = accent
        ripple.removeAllAnimations()
        container.removeAllAnimations()

        if let text = spec.label {
            lbl.stringValue = " \(text) "
            lbl.sizeToFit()
            let lw = min(84, lbl.frame.width + 6)
            let lh = max(17, lbl.frame.height + 2)
            lbl.frame = CGRect(x: tipOffset.x + 16, y: tipAK.y - 34, width: lw, height: lh)
            lbl.isHidden = false
        } else if spec.kind == "scroll" && (abs(spec.dx) > 0 || abs(spec.dy) > 0) {
            lbl.stringValue = " \(scrollDirectionGlyph(dx: spec.dx, dy: spec.dy)) "
            lbl.sizeToFit()
            lbl.frame = CGRect(x: tipOffset.x + 18, y: tipAK.y - 30, width: max(20, lbl.frame.width + 4), height: 17)
            lbl.isHidden = false
        } else {
            lbl.isHidden = true
        }
        CATransaction.commit()

        let isClick = (spec.kind == "click" || spec.kind == "double_click" || spec.kind == "right_click")
        if isClick || spec.kind == "type" {
            let maxR: CGFloat = (spec.kind == "double_click") ? 28.0 : (spec.kind == "type" ? 16.0 : 22.0)
            let startR: CGFloat = 3.5
            let p0 = CGPath(ellipseIn: CGRect(x: tipAK.x - startR, y: tipAK.y - startR, width: startR * 2, height: startR * 2), transform: nil)
            let p1 = CGPath(ellipseIn: CGRect(x: tipAK.x - maxR, y: tipAK.y - maxR, width: maxR * 2, height: maxR * 2), transform: nil)
            ripple.strokeColor = accent
            ripple.fillColor = fillTint
            let timing = CAMediaTimingFunction(name: .easeOut)
            let pa = CABasicAnimation(keyPath: "path"); pa.fromValue = p0; pa.toValue = p1; pa.duration = (spec.kind == "type") ? 0.24 : 0.28; pa.timingFunction = timing
            let oa = CABasicAnimation(keyPath: "opacity"); oa.fromValue = 0.95; oa.toValue = 0.0; oa.duration = pa.duration; oa.timingFunction = timing
            if spec.kind == "double_click" { pa.repeatCount = 2; oa.repeatCount = 2; pa.duration = 0.17; oa.duration = 0.17 }
            ripple.add(pa, forKey: "ripplePath")
            ripple.add(oa, forKey: "rippleFade")

            if isClick {
                let dip = CAKeyframeAnimation(keyPath: "transform.scale")
                dip.values = [1.0, 0.80, 1.04, 1.0]
                dip.keyTimes = [0.0, 0.3, 0.72, 1.0]
                dip.duration = 0.18
                container.add(dip, forKey: "clickDip")
            }
        } else if spec.kind == "scroll" {
            let nudge = CAKeyframeAnimation(keyPath: "transform.translation.y")
            let dir: CGFloat = spec.dy >= 0 ? 4.5 : -4.5
            nudge.values = [0.0, dir, 0.0]
            nudge.duration = 0.18
            container.add(nudge, forKey: "scrollNudge")
        }
    }

    func hideNow() {
        cancelGlideTimer()
        generation &+= 1
        visible = false
        panel?.orderOut(nil)
    }

    func perform(_ spec: VirtualCursorSpec) {
        if spec.kind == "hide" { hideNow(); return }
        guard isVirtualCursorEnabled(), let p = ensurePanel() else { return }
        generation &+= 1
        let gen = generation
        lastActionKind = spec.kind
        let primaryH = primaryScreenHeightCached()

        let startTip: CGPoint
        if let explicit = spec.fromPoint {
            startTip = explicit
            positionPanel(atTip: explicit, primaryH: primaryH)
        } else if visible, let prev = lastTip {
            startTip = prev
        } else {
            // Subtle local slide-in when waking up from idle so it never jumps across the whole display.
            startTip = CGPoint(x: spec.point.x + 14, y: spec.point.y + 18)
            positionPanel(atTip: startTip, primaryH: primaryH)
        }

        if !visible {
            p.alphaValue = 1.0
            p.orderFrontRegardless()
            visible = true
        } else if p.alphaValue < 0.99 {
            p.alphaValue = 1.0
            p.orderFrontRegardless()
        }

        let moveMs = (spec.kind == "drag")
            ? max(120, min(420, spec.durationMs > 0 ? spec.durationMs : 180))
            : clampOverlayGlideMs(from: startTip, to: spec.point, requestedMs: spec.durationMs)

        glide(from: startTip, to: spec.point, durationMs: moveMs, primaryH: primaryH) { [weak self] in
            guard let self = self, self.generation == gen else { return }
            self.playActionFX(spec)
        }
        // Trigger immediate click/scroll feedback if already very close to target.
        if hypot(Double(spec.point.x - startTip.x), Double(spec.point.y - startTip.y)) < 6.0 {
            playActionFX(spec)
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(spec.idleMs + moveMs)) { [weak self] in
            guard let self = self, self.generation == gen else { return }
            self.visible = false
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = 0.22
                self.panel?.animator().alphaValue = 0.0
            }, completionHandler: { [weak self] in
                guard let self = self, self.generation == gen else { return }
                self.panel?.orderOut(nil)
                self.pillLabel?.isHidden = true
            })
        }
    }
}

/// Non-blocking fire-and-forget virtual cursor dispatch (0ms added latency on action hot path).
func emitVirtualCursorAsync(kind: String, x: CGFloat, y: CGFloat, fromX: CGFloat? = nil, fromY: CGFloat? = nil, dx: Double = 0, dy: Double = 0, durationMs: Int = 0, label: String? = nil) {
    guard isVirtualCursorEnabled() else { return }
    let spec = clampVirtualCursorSpec(
        kind: kind, x: Double(x), y: Double(y),
        fromX: fromX.map(Double.init), fromY: fromY.map(Double.init),
        dx: dx, dy: dy, durationMs: durationMs, label: label
    )
    DispatchQueue.main.async {
        VirtualCursorController.shared.perform(spec)
    }
}

// MARK: - Optional Click-Through Pulse Ring HUD (Backwards-Compatible)

final class PulseOverlayController {
    static let shared = PulseOverlayController()

    private var panel: IndicatorPanel?
    private var ringLayer: CAShapeLayer?
    private var dotLayer: CAShapeLayer?
    private var labelField: NSTextField?
    private var generation: UInt64 = 0

    private init() {}

    private func ensurePanel() -> IndicatorPanel? {
        guard !NSScreen.screens.isEmpty else { return nil }
        if let existing = panel { return existing }
        let p = makePassthroughPanel(size: CGSize(width: 120, height: 120), levelOffset: 1)

        let host = NSView(frame: CGRect(x: 0, y: 0, width: 120, height: 120))
        host.wantsLayer = true
        host.layer?.backgroundColor = NSColor.clear.cgColor

        let ring = CAShapeLayer()
        ring.fillColor = NSColor.clear.cgColor
        ring.lineWidth = 2.5
        host.layer?.addSublayer(ring)

        let dot = CAShapeLayer()
        host.layer?.addSublayer(dot)

        let lbl = NSTextField(labelWithString: "")
        lbl.font = NSFont.systemFont(ofSize: 11, weight: .semibold)
        lbl.textColor = .white
        lbl.backgroundColor = NSColor.black.withAlphaComponent(0.72)
        lbl.drawsBackground = true
        lbl.isBezeled = false
        lbl.isEditable = false
        lbl.isSelectable = false
        lbl.wantsLayer = true
        lbl.layer?.cornerRadius = 5
        lbl.layer?.masksToBounds = true
        lbl.alignment = .center
        lbl.isHidden = true
        host.addSubview(lbl)

        p.contentView = host
        self.panel = p
        self.ringLayer = ring
        self.dotLayer = dot
        self.labelField = lbl
        return p
    }

    func pulse(_ spec: OverlayPulseSpec) {
        guard let p = ensurePanel(), let host = p.contentView, let ring = ringLayer, let dot = dotLayer, let lbl = labelField else { return }

        generation &+= 1
        let gen = generation
        let pad: CGFloat = 18
        let ringExtent = spec.radius * 2 + pad * 2
        let extraRight: CGFloat = (spec.label != nil) ? 140 : 0
        let winSize = CGSize(width: ringExtent + extraRight, height: max(ringExtent, 44))
        let adjustedCenter = CGPoint(x: spec.center.x + extraRight * 0.5, y: spec.center.y)
        let winFrame = quartzToAppKitRect(center: adjustedCenter, size: winSize, primaryHeight: primaryScreenHeightCached())
        p.setFrame(winFrame, display: false)
        host.frame = CGRect(origin: .zero, size: winSize)

        let localCenter = CGPoint(x: ringExtent * 0.5, y: winSize.height * 0.5)
        let rgba = parseHexColor(spec.colorHex)
        let strokeColor = NSColor(srgbRed: rgba.r, green: rgba.g, blue: rgba.b, alpha: rgba.a).cgColor
        let fillColor = NSColor(srgbRed: rgba.r, green: rgba.g, blue: rgba.b, alpha: rgba.a * 0.16).cgColor
        let duration = Double(spec.durationMs) / 1000.0

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        ring.removeAllAnimations()
        dot.removeAllAnimations()

        let startR = max(4.0, spec.radius * 0.38)
        let endR = spec.radius
        let startPath = CGPath(ellipseIn: CGRect(x: localCenter.x - startR, y: localCenter.y - startR, width: startR * 2, height: startR * 2), transform: nil)
        let endPath = CGPath(ellipseIn: CGRect(x: localCenter.x - endR, y: localCenter.y - endR, width: endR * 2, height: endR * 2), transform: nil)
        ring.strokeColor = strokeColor
        ring.fillColor = fillColor
        ring.path = endPath
        ring.opacity = 0

        let dotR: CGFloat = 3.5
        dot.fillColor = strokeColor
        dot.path = CGPath(ellipseIn: CGRect(x: localCenter.x - dotR, y: localCenter.y - dotR, width: dotR * 2, height: dotR * 2), transform: nil)
        dot.opacity = 0

        if let text = spec.label {
            lbl.stringValue = " \(text) "
            lbl.sizeToFit()
            let lw = min(extraRight - 8, lbl.frame.width + 6)
            let lh = max(18, lbl.frame.height + 2)
            lbl.frame = CGRect(x: ringExtent - pad * 0.5, y: localCenter.y - lh * 0.5, width: lw, height: lh)
            lbl.alphaValue = 0.96
            lbl.isHidden = false
        } else {
            lbl.isHidden = true
        }
        CATransaction.commit()

        let timing = CAMediaTimingFunction(name: .easeOut)
        let pathAnim = CABasicAnimation(keyPath: "path")
        pathAnim.fromValue = startPath; pathAnim.toValue = endPath; pathAnim.duration = duration; pathAnim.timingFunction = timing
        let fadeAnim = CABasicAnimation(keyPath: "opacity")
        fadeAnim.fromValue = 0.95; fadeAnim.toValue = 0.0; fadeAnim.duration = duration; fadeAnim.timingFunction = timing
        let dotFade = CABasicAnimation(keyPath: "opacity")
        dotFade.fromValue = 1.0; dotFade.toValue = 0.0; dotFade.duration = duration; dotFade.timingFunction = timing

        ring.add(pathAnim, forKey: "pulsePath")
        ring.add(fadeAnim, forKey: "pulseFade")
        dot.add(dotFade, forKey: "dotFade")
        p.orderFrontRegardless()

        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(spec.durationMs + 20)) { [weak self] in
            guard let self = self, self.generation == gen else { return }
            self.panel?.orderOut(nil)
        }
    }
}

func handleOverlayPulse(_ args: [String: Any]) throws -> [String: Any] {
    guard let x = optDouble(args["x"]), let y = optDouble(args["y"]) else {
        throw DriverError("BAD_ARGS", "x and y are required for overlay.pulse")
    }
    let spec = clampOverlayPulseSpec(
        x: x, y: y,
        radius: optDouble(args["radius"]) ?? 22,
        durationMs: intVal(args["duration_ms"], default: 280),
        color: strVal(args["color"]),
        label: strVal(args["label"])
    )
    DispatchQueue.main.async { PulseOverlayController.shared.pulse(spec) }
    var res: [String: Any] = ["x": spec.center.x, "y": spec.center.y, "radius": Double(spec.radius), "duration_ms": spec.durationMs, "color": spec.colorHex, "shown": true]
    if let lbl = spec.label { res["label"] = lbl }
    return ["method": "overlay.pulse", "result": res]
}

func handleOverlayCursor(_ args: [String: Any]) throws -> [String: Any] {
    let mode = (strVal(args["mode"]) ?? "move").lowercased()
    guard VIRTUAL_CURSOR_KINDS.contains(mode) else {
        throw DriverError("BAD_ARGS", "mode must be one of \(VIRTUAL_CURSOR_KINDS.sorted().joined(separator: ", "))")
    }
    if mode == "status" {
        return ["method": "overlay.cursor", "result": VirtualCursorController.shared.statusDict()]
    }
    if mode == "hide" {
        DispatchQueue.main.async { VirtualCursorController.shared.hideNow() }
        return ["method": "overlay.cursor", "result": ["mode": "hide", "hidden": true, "enabled": isVirtualCursorEnabled()]]
    }
    guard let x = optDouble(args["x"]), let y = optDouble(args["y"]) else {
        throw DriverError("BAD_ARGS", "x and y are required for overlay.cursor mode '\(mode)'")
    }
    let spec = clampVirtualCursorSpec(
        kind: mode, x: x, y: y,
        fromX: optDouble(args["from_x"]), fromY: optDouble(args["from_y"]),
        dx: optDouble(args["dx"]) ?? 0, dy: optDouble(args["dy"]) ?? 0,
        durationMs: intVal(args["duration_ms"], default: 0),
        idleMs: intVal(args["idle_ms"], default: 2500),
        color: strVal(args["color"]),
        label: strVal(args["label"])
    )
    DispatchQueue.main.async { VirtualCursorController.shared.perform(spec) }
    var res: [String: Any] = ["mode": spec.kind, "x": spec.point.x, "y": spec.point.y, "color": spec.colorHex, "idle_ms": spec.idleMs, "enabled": isVirtualCursorEnabled(), "shown": isVirtualCursorEnabled()]
    if let lbl = spec.label { res["label"] = lbl }
    return ["method": "overlay.cursor", "result": res]
}

func handleOverlayConfig(_ args: [String: Any]) -> [String: Any] {
    if let vc = args["virtual_cursor"] as? Bool { setVirtualCursorEnabled(vc) }
    else if let n = args["virtual_cursor"] as? NSNumber { setVirtualCursorEnabled(n.boolValue) }
    return ["method": "overlay.config", "result": VirtualCursorController.shared.statusDict()]
}
