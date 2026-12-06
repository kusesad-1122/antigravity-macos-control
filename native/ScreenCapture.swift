import Foundation
import Darwin
import Cocoa
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

// MARK: - Opt-In Screenshot Capture

func captureImage(
    windowId: Int?,
    displayIndex: Int?,
    maxWidth: Int,
    format: String,
    quality: Double
) throws -> [String: Any] {
    if !CGPreflightScreenCaptureAccess() {
        throw DriverError(
            "SCREEN_RECORDING_PERMISSION_MISSING",
            "Screen Recording permission is required for screenshot capture",
            remediation: "Grant Screen Recording permission in System Settings → Privacy & Security → Screen & System Audio Recording, then retry. For fast control without screenshots, omit include_screenshot."
        )
    }

    let tmpDir = NSTemporaryDirectory()
    let rawPath = (tmpDir as NSString).appendingPathComponent("ag-macos-cap-\(getpid())-\(UUID().uuidString).png")
    defer { try? FileManager.default.removeItem(atPath: rawPath) }

    var scArgs = ["-x"]
    if let wid = windowId, wid > 0 {
        scArgs += ["-o", "-l", String(wid)]
    } else if let disp = displayIndex, disp > 0 {
        scArgs += ["-D", String(disp)]
    } else {
        scArgs += ["-m"]
    }
    scArgs.append(rawPath)

    let proc = Process()
    proc.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
    proc.arguments = scArgs
    let errPipe = Pipe()
    proc.standardError = errPipe
    proc.standardOutput = FileHandle.nullDevice
    do {
        try proc.run()
    } catch {
        throw DriverError("CAPTURE_FAILED", "failed to launch screencapture: \(error)")
    }
    var errData = Data()
    let errGroup = DispatchGroup()
    errGroup.enter()
    DispatchQueue.global(qos: .utility).async {
        errData = errPipe.fileHandleForReading.readDataToEndOfFile()
        errGroup.leave()
    }
    let capDeadline = Date().addingTimeInterval(10.0)
    while proc.isRunning {
        if Date() > capDeadline {
            proc.terminate()
            usleep(50_000)
            if proc.isRunning { kill(proc.processIdentifier, SIGKILL) }
            _ = errGroup.wait(timeout: .now() + 0.5)
            throw DriverError("CAPTURE_FAILED", "screencapture timed out after 10s")
        }
        usleep(5_000)
    }
    proc.waitUntilExit()
    _ = errGroup.wait(timeout: .now() + 1.0)
    guard proc.terminationStatus == 0, FileManager.default.fileExists(atPath: rawPath) else {
        let errStr = String(data: errData, encoding: .utf8) ?? ""
        throw DriverError(
            "CAPTURE_FAILED",
            errStr.isEmpty ? "screencapture exited \(proc.terminationStatus)" : errStr.trimmingCharacters(in: .whitespacesAndNewlines)
        )
    }

    guard let src = CGImageSourceCreateWithURL(URL(fileURLWithPath: rawPath) as CFURL, nil),
          let cgImg = CGImageSourceCreateImageAtIndex(src, 0, nil) else {
        throw DriverError("CAPTURE_DECODE_FAILED", "could not decode captured screenshot")
    }

    let origW = cgImg.width
    let origH = cgImg.height
    var outImg = cgImg
    var finalW = origW
    var finalH = origH

    if maxWidth > 0 && origW > maxWidth {
        let ratio = Double(maxWidth) / Double(origW)
        finalW = maxWidth
        finalH = max(1, Int((Double(origH) * ratio).rounded()))
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        if let ctx = CGContext(
            data: nil,
            width: finalW,
            height: finalH,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) {
            ctx.interpolationQuality = .high
            ctx.draw(cgImg, in: CGRect(x: 0, y: 0, width: finalW, height: finalH))
            if let scaled = ctx.makeImage() {
                outImg = scaled
            }
        }
    }

    let useJpeg = format.lowercased() == "jpeg" || format.lowercased() == "jpg"
    let uti: CFString = useJpeg ? UTType.jpeg.identifier as CFString : UTType.png.identifier as CFString
    let outData = NSMutableData()
    guard let dest = CGImageDestinationCreateWithData(outData, uti, 1, nil) else {
        throw DriverError("CAPTURE_ENCODE_FAILED", "failed to create image encoder")
    }
    let props: CFDictionary? = useJpeg
        ? [kCGImageDestinationLossyCompressionQuality: max(0.3, min(1.0, quality))] as CFDictionary
        : nil
    CGImageDestinationAddImage(dest, outImg, props)
    guard CGImageDestinationFinalize(dest) else {
        throw DriverError("CAPTURE_ENCODE_FAILED", "failed to finalize encoded screenshot")
    }

    let data = outData as Data
    return [
        "mime_type": useJpeg ? "image/jpeg" : "image/png",
        "data_base64": data.base64EncodedString(),
        "bytes": data.count,
        "width": finalW,
        "height": finalH,
        "original_width": origW,
        "original_height": origH
    ]
}

func handleCaptureCommand(_ args: [String: Any]) throws -> [String: Any] {
    let maxW = max(320, min(2560, intVal(args["max_width"], default: 1280)))
    let fmt = strVal(args["format"]) ?? "jpeg"
    let quality = numVal(args["quality"], default: 0.8)
    let displayIndex = optInt(args["display"])

    var targetWid: Int? = optInt(args["window_id"])
    var logicalBounds: CGRect? = nil
    let wantsWindowTarget = targetWid != nil
        || optInt(args["pid"]) != nil
        || strVal(args["bundle_id"]) != nil
        || strVal(args["app"]) != nil
        || strVal(args["window_title"]) != nil
        || optInt(args["window_index"]) != nil

    if targetWid == nil && wantsWindowTarget {
        try requireAX("capture")
        let (app, reqWid) = try resolveApp(args)
        let appEl = axElementApp(app.processIdentifier, timeoutSec: 0.6)
        let (win, wid, _) = try resolveWindow(
            appEl: appEl,
            windowId: reqWid,
            windowIndex: optInt(args["window_index"]),
            windowTitle: strVal(args["window_title"])
        )
        guard let resolvedWid = wid, resolvedWid > 0 else {
            throw DriverError(
                "WINDOW_NOT_FOUND",
                "resolved target window has no capturable CGWindowID",
                remediation: "target a standard application window or omit app/window filters to capture a display"
            )
        }
        targetWid = resolvedWid
        logicalBounds = axFrame(win)
    } else if let wid = targetWid {
        guard let owner = windowOwnerApp(windowId: wid) else {
            throw DriverError("WINDOW_NOT_FOUND", "no window with window_id \(wid)")
        }
        logicalBounds = owner.bounds
    } else {
        logicalBounds = try displayBoundsFor(index: displayIndex)
    }

    var cap = try captureImage(windowId: targetWid, displayIndex: displayIndex, maxWidth: maxW, format: fmt, quality: quality)
    if let wid = targetWid { cap["window_id"] = wid }
    if let lb = logicalBounds { cap["logical_bounds"] = rectDict(lb) }
    return ["method": targetWid != nil ? "screencapture.window" : "screencapture.display", "result": cap]
}
