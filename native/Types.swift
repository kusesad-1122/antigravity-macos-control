import Foundation
import Darwin
import Cocoa
import ApplicationServices
import CoreGraphics

// MARK: - Engine Identity

let ENGINE_VERSION = "1.0.0"
let ENGINE_STARTED = Date()

let driverExecutablePath: String = {
    if let p = Bundle.main.executablePath { return p }
    let a = CommandLine.arguments[0]
    if a.hasPrefix("/") { return a }
    return FileManager.default.currentDirectoryPath + "/" + a
}()

// MARK: - Errors

struct DriverError: Error {
    let code: String
    let message: String
    let remediation: String?
    let detail: [String: Any]?

    init(_ code: String, _ message: String, remediation: String? = nil, detail: [String: Any]? = nil) {
        self.code = code
        self.message = message
        self.remediation = remediation
        self.detail = detail
    }
}

// MARK: - Timing & RunLoop

func nowMicros() -> UInt64 {
    DispatchTime.now().uptimeNanoseconds / 1000
}

/// Briefly pump the main CFRunLoop so NSWorkspace.shared.runningApplications and
/// frontmostApplication stay live without requiring an active GUI event loop.
func pumpRunLoop() {
    let deadline = Date().addingTimeInterval(0.005)
    while Date() < deadline {
        if CFRunLoopRunInMode(.defaultMode, 0.001, true) != .handledSource {
            break
        }
    }
}

// MARK: - Value Coercion & Geometry Helpers

func numVal(_ v: Any?, default def: Double = 0) -> Double {
    if let d = v as? Double, d.isFinite { return d }
    if let i = v as? Int { return Double(i) }
    if let n = v as? NSNumber {
        let cf = n as CFTypeRef
        if CFGetTypeID(cf) == CFBooleanGetTypeID() { return def }
        let d = n.doubleValue
        if d.isFinite { return d }
    }
    return def
}

func optDouble(_ v: Any?) -> Double? {
    if let d = v as? Double, d.isFinite { return d }
    if let i = v as? Int { return Double(i) }
    if let n = v as? NSNumber {
        let cf = n as CFTypeRef
        if CFGetTypeID(cf) == CFBooleanGetTypeID() { return nil }
        let d = n.doubleValue
        if d.isFinite { return d }
    }
    return nil
}

func optInt(_ v: Any?) -> Int? {
    if let i = v as? Int { return i }
    if let d = v as? Double, d.isFinite {
        guard d >= Double(Int.min) && d < Double(Int.max) else { return nil }
        return Int(d)
    }
    if let n = v as? NSNumber {
        let cf = n as CFTypeRef
        if CFGetTypeID(cf) == CFBooleanGetTypeID() { return nil }
        let d = n.doubleValue
        if d.isFinite && d >= Double(Int.min) && d < Double(Int.max) {
            return Int(d)
        }
    }
    return nil
}

func clampedInt(_ d: Double, min minVal: Int, max maxVal: Int) -> Int {
    guard d.isFinite else { return minVal }
    if d <= Double(minVal) { return minVal }
    if d >= Double(maxVal) { return maxVal }
    return Int(d.rounded())
}

func clampedInt32(_ d: Double, min minVal: Int32 = Int32.min, max maxVal: Int32 = Int32.max) -> Int32 {
    guard d.isFinite else { return 0 }
    if d <= Double(minVal) { return minVal }
    if d >= Double(maxVal) { return maxVal }
    return Int32(d.rounded())
}

func safePid(_ raw: Int) -> pid_t? {
    guard raw > 0 && raw <= Int(pid_t.max) else { return nil }
    return pid_t(raw)
}

func safeWindowID32(_ raw: Int) -> UInt32? {
    guard raw > 0 && raw <= Int(UInt32.max) else { return nil }
    return UInt32(raw)
}

func intVal(_ v: Any?, default def: Int = 0) -> Int {
    optInt(v) ?? def
}

func boolVal(_ v: Any?, default def: Bool = false) -> Bool {
    if let b = v as? Bool { return b }
    if let i = v as? Int { return i != 0 }
    if let n = v as? NSNumber { return n.boolValue }
    return def
}

func strVal(_ v: Any?) -> String? {
    if let s = v as? String, !s.isEmpty { return s }
    return nil
}

func cleanCoord(_ v: CGFloat) -> Double {
    (Double(v) * 2.0).rounded() / 2.0
}

func rectDict(_ r: CGRect) -> [String: Any] {
    [
        "x": cleanCoord(r.origin.x),
        "y": cleanCoord(r.origin.y),
        "w": cleanCoord(r.size.width),
        "h": cleanCoord(r.size.height)
    ]
}

func centerDict(_ r: CGRect) -> [String: Any] {
    [
        "x": cleanCoord(r.midX),
        "y": cleanCoord(r.midY)
    ]
}

func parseRegionArg(_ raw: Any?) throws -> CGRect? {
    guard let raw = raw, !(raw is NSNull) else { return nil }
    guard let dict = raw as? [String: Any],
          let x = optDouble(dict["x"]),
          let y = optDouble(dict["y"]),
          let w = optDouble(dict["w"] ?? dict["width"]),
          let h = optDouble(dict["h"] ?? dict["height"]),
          w > 0 && h > 0 else {
        throw DriverError("BAD_ARGS", "region must be an object {x, y, w, h} with finite numbers and w > 0, h > 0")
    }
    return CGRect(x: x, y: y, width: w, height: h)
}

// MARK: - JSON & Plist Serialization

func jsonLine(_ obj: Any) -> String {
    guard let data = try? JSONSerialization.data(withJSONObject: obj, options: [.withoutEscapingSlashes]),
          let s = String(data: data, encoding: .utf8) else {
        return "{\"ok\":false,\"error\":{\"code\":\"ENCODE_ERROR\",\"message\":\"failed to encode JSON\"}}"
    }
    return s
}

func plistValue(_ raw: String, type: String) -> CFPropertyList? {
    switch type.lowercased() {
    case "int", "integer":
        guard let n = Int(raw) else { return nil }
        return NSNumber(value: n)
    case "float", "double":
        guard let d = Double(raw), d.isFinite else { return nil }
        return NSNumber(value: d)
    case "bool", "boolean":
        let t = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard ["1", "0", "true", "false", "yes", "no"].contains(t) else { return nil }
        return NSNumber(value: ["1", "true", "yes"].contains(t))
    case "string", "":
        return raw as CFString
    default:
        return nil
    }
}

func jsonValue(_ v: CFPropertyList?) -> Any {
    guard let v = v else { return NSNull() }
    if let s = v as? String { return s }
    if let n = v as? NSNumber { return n }
    if let a = v as? [Any] { return a.map { jsonValue($0 as CFPropertyList) } }
    if let d = v as? [String: Any] {
        var out: [String: Any] = [:]
        for (k, val) in d {
            out[k] = jsonValue(val as CFPropertyList)
        }
        return out
    }
    return String(describing: v)
}

// MARK: - System Executable Lookup

func findExecutable(_ name: String) -> String? {
    let envPath = ProcessInfo.processInfo.environment["PATH"] ?? ""
    var dirs = envPath.split(separator: ":").map(String.init)
    for standard in ["/usr/bin", "/bin", "/usr/sbin", "/sbin", "/opt/homebrew/bin", "/usr/local/bin"] {
        if !dirs.contains(standard) { dirs.append(standard) }
    }
    let fm = FileManager.default
    for dir in dirs where !dir.isEmpty {
        let candidate = (dir as NSString).appendingPathComponent(name)
        if fm.isExecutableFile(atPath: candidate) {
            return candidate
        }
    }
    return nil
}

// MARK: - Hashable AXUIElement Wrapper

struct AXBox: Hashable {
    let el: AXUIElement
    func hash(into hasher: inout Hasher) {
        hasher.combine(CFHash(el))
    }
    static func == (lhs: AXBox, rhs: AXBox) -> Bool {
        CFEqual(lhs.el, rhs.el)
    }
}
