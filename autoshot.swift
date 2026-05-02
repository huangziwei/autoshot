#!/usr/bin/env swift
// autoshot — capture Kindle pages as numbered PNGs
//
// Build:    swiftc -O autoshot.swift -o autoshot
// Run:      ./autoshot --output ./captures
// Or:       swift autoshot.swift --output ./captures   (slower startup)
//
// Requires macOS 13+ and these permissions granted to the *terminal* (not the
// swift binary): Screen Recording, Accessibility. Restart the terminal after
// granting either — macOS only applies the permission to new processes.

import Foundation
import AppKit
import CryptoKit
import ApplicationServices
import ScreenCaptureKit
import PDFKit

// MARK: - Options

struct Options {
    var outputDir = "./captures"
    var maxPages = 10000
    var advanceKey: UInt16 = 0x7C   // Right Arrow
    var settleMs = 250
    var settleRetries = 24          // 24 × 250ms = 6s budget per page
    var startDelayMs = 3000
    var maxHeight = 1999            // matches betteria's sips threshold (Phase 1)
    var autoCropHeader = true       // scan page 1 for the line below Kindle's title header
    var cropTop = 0                 // pixels (in output coord space, after resize)
    var cropBottom = 0
    var cropLeft = 0
    var cropRight = 0
    var pdf = true
    var pdfPath = ""                // empty → <outputDir>/book.pdf
    var dryRun = false
}

func parseArgs() -> Options {
    var opts = Options()
    var args = Array(CommandLine.arguments.dropFirst())
    func next() -> String? { args.isEmpty ? nil : args.removeFirst() }

    while let arg = next() {
        switch arg {
        case "-o", "--output":         opts.outputDir = next() ?? opts.outputDir
        case "-n", "--max-pages":      opts.maxPages = Int(next() ?? "") ?? opts.maxPages
        case "--settle-ms":            opts.settleMs = Int(next() ?? "") ?? opts.settleMs
        case "--start-delay-ms":       opts.startDelayMs = Int(next() ?? "") ?? opts.startDelayMs
        case "--max-height":           opts.maxHeight = Int(next() ?? "") ?? opts.maxHeight
        case "--no-auto-crop-header":  opts.autoCropHeader = false
        case "--crop-top":             opts.cropTop = Int(next() ?? "") ?? opts.cropTop
        case "--crop-bottom":          opts.cropBottom = Int(next() ?? "") ?? opts.cropBottom
        case "--crop-left":            opts.cropLeft = Int(next() ?? "") ?? opts.cropLeft
        case "--crop-right":           opts.cropRight = Int(next() ?? "") ?? opts.cropRight
        case "--no-pdf":               opts.pdf = false
        case "--pdf-path":             opts.pdfPath = next() ?? opts.pdfPath
        case "--dry-run":              opts.dryRun = true
        case "--key":
            switch next() ?? "" {
            case "right":     opts.advanceKey = 0x7C
            case "left":      opts.advanceKey = 0x7B   // Japanese / RTL books
            case "pagedown":  opts.advanceKey = 0x79
            case "space":     opts.advanceKey = 0x31
            case "down":      opts.advanceKey = 0x7D
            default:
                FileHandle.standardError.write("--key must be right|left|pagedown|space|down\n".data(using: .utf8)!)
                exit(2)
            }
        case "-h", "--help":
            printUsage(); exit(0)
        default:
            FileHandle.standardError.write("unknown arg: \(arg) (use --help)\n".data(using: .utf8)!)
            exit(2)
        }
    }
    return opts
}

func printUsage() {
    print("""
    autoshot — capture Kindle pages as numbered PNGs

    USAGE:
      autoshot [options]

    OPTIONS:
      -o, --output DIR        output directory (default: ./captures)
      -n, --max-pages N       safety limit (default: 10000)
      --key KEY               advance key: right|left|pagedown|space|down (default: right)
                              use 'left' for Japanese / right-to-left books
      --settle-ms MS          ms between settle-check captures (default: 250)
      --start-delay-ms MS     pause before first capture (default: 3000)
      --max-height PX         downsample so output height ≤ PX (default: 1999, 0 to disable)
      --no-auto-crop-header   disable auto-detect of the horizontal line below
                              Kindle's book-title header (default: enabled)
      --crop-top PX           manual top crop, overrides auto-detect (default: 0)
      --crop-bottom PX        pixels to crop from the bottom (default: 0)
      --crop-left PX          pixels to crop from the left (default: 0)
      --crop-right PX         pixels to crop from the right (default: 0)
      --no-pdf                skip merging the captured PNGs into a PDF
      --pdf-path PATH         PDF output path (default: <outputDir>/book.pdf)
      --dry-run               capture page 1 only, then exit
      -h, --help              show this help

    Open Kindle to the first page of the book before running. Move the mouse off
    the Kindle window so the toolbar/chrome auto-hides during the start delay.
    Stops automatically when two consecutive captures are identical (end of book).
    """)
}

// MARK: - Logging

func log(_ msg: String) {
    FileHandle.standardError.write("[autoshot] \(msg)\n".data(using: .utf8)!)
}

func die(_ msg: String, code: Int32 = 1) -> Never {
    log("error: \(msg)")
    exit(code)
}

// MARK: - Permissions

func ensurePermissions() {
    if !CGPreflightScreenCaptureAccess() {
        log("Screen Recording permission required.")
        log("System Settings → Privacy & Security → Screen Recording → enable for your terminal.")
        log("Then quit AND restart the terminal — macOS only applies it to new processes.")
        _ = CGRequestScreenCaptureAccess()
        exit(1)
    }
    if !AXIsProcessTrusted() {
        log("Accessibility permission required (for sending page-advance keystrokes).")
        log("System Settings → Privacy & Security → Accessibility → enable for your terminal.")
        let opts = ["AXTrustedCheckOptionPrompt": true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(opts)
        exit(1)
    }
}

// MARK: - Window selection

struct KindleWindow {
    let id: CGWindowID
    let pid: pid_t
    let name: String
    let area: CGFloat
}

func findKindleWindow() -> KindleWindow? {
    // Drop .optionOnScreenOnly — it excludes windows on other Spaces, and
    // fullscreen Kindle lives in its own Space.
    let opts: CGWindowListOption = [.excludeDesktopElements]
    guard let infos = CGWindowListCopyWindowInfo(opts, kCGNullWindowID) as? [[String: Any]] else {
        return nil
    }
    var best: KindleWindow? = nil
    for info in infos {
        guard let owner = info[kCGWindowOwnerName as String] as? String, owner == "Kindle",
              let id    = info[kCGWindowNumber    as String] as? CGWindowID,
              let pid   = info[kCGWindowOwnerPID  as String] as? pid_t,
              let bDict = info[kCGWindowBounds    as String] as? [String: Any],
              let bounds = CGRect(dictionaryRepresentation: bDict as CFDictionary)
        else { continue }
        if bounds.width < 300 || bounds.height < 300 { continue }   // skip tooltips, etc.
        let name = info[kCGWindowName as String] as? String ?? ""
        let area = bounds.width * bounds.height
        if best == nil || area > best!.area {
            best = KindleWindow(id: id, pid: pid, name: name, area: area)
        }
    }
    return best
}

// MARK: - Activate & key

func activate(pid: pid_t) {
    NSRunningApplication(processIdentifier: pid)?.activate()
}

func sendKey(_ keyCode: UInt16) {
    let src = CGEventSource(stateID: .hidSystemState)
    CGEvent(keyboardEventSource: src, virtualKey: keyCode, keyDown: true)?.post(tap: .cghidEventTap)
    CGEvent(keyboardEventSource: src, virtualKey: keyCode, keyDown: false)?.post(tap: .cghidEventTap)
}

// MARK: - Capture (ScreenCaptureKit)

// `screencapture -l <id>` is unreliable on macOS 15+ — it can return success
// with a near-empty PNG. ScreenCaptureKit has clearer error semantics and
// works across Spaces (needed for fullscreen Kindle).

final class CaptureContext {
    let filter: SCContentFilter
    let config: SCStreamConfiguration
    init(filter: SCContentFilter, config: SCStreamConfiguration) {
        self.filter = filter
        self.config = config
    }
}

func buildCaptureContext(windowID: CGWindowID, maxHeight: Int) -> CaptureContext? {
    let sem = DispatchSemaphore(value: 0)
    var ctx: CaptureContext? = nil
    var capturedError: Error? = nil
    Task {
        defer { sem.signal() }
        do {
            // onScreenWindowsOnly: false — include fullscreen windows in other Spaces
            let content = try await SCShareableContent.excludingDesktopWindows(
                false, onScreenWindowsOnly: false
            )
            guard let window = content.windows.first(where: { $0.windowID == windowID }) else {
                capturedError = NSError(
                    domain: "autoshot", code: 1,
                    userInfo: [NSLocalizedDescriptionKey: "window \(windowID) not in SCShareableContent"]
                )
                return
            }
            let filter = SCContentFilter(desktopIndependentWindow: window)
            let config = SCStreamConfiguration()
            let scale = NSScreen.main?.backingScaleFactor ?? 2.0
            var w = Int(window.frame.width * scale)
            var h = Int(window.frame.height * scale)
            if maxHeight > 0 && h > maxHeight {
                let ratio = Double(maxHeight) / Double(h)
                w = Int((Double(w) * ratio).rounded())
                h = maxHeight
            }
            config.width = max(w, 1)
            config.height = max(h, 1)
            config.showsCursor = false
            config.capturesAudio = false
            ctx = CaptureContext(filter: filter, config: config)
        } catch {
            capturedError = error
        }
    }
    sem.wait()
    if let e = capturedError {
        log("ScreenCaptureKit setup failed: \(e.localizedDescription)")
    }
    return ctx
}

func captureImage(_ ctx: CaptureContext) -> CGImage? {
    let sem = DispatchSemaphore(value: 0)
    var image: CGImage? = nil
    var capturedError: Error? = nil
    Task {
        defer { sem.signal() }
        do {
            image = try await SCScreenshotManager.captureImage(
                contentFilter: ctx.filter, configuration: ctx.config
            )
        } catch {
            capturedError = error
        }
    }
    sem.wait()
    if let e = capturedError {
        log("captureImage failed: \(e.localizedDescription)")
    }
    return image
}

func pngData(from image: CGImage) -> Data? {
    let mutable = NSMutableData()
    guard let dest = CGImageDestinationCreateWithData(mutable, "public.png" as CFString, 1, nil) else {
        return nil
    }
    CGImageDestinationAddImage(dest, image, nil)
    guard CGImageDestinationFinalize(dest) else { return nil }
    return mutable as Data
}

func sha256(of data: Data) -> String {
    SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
}

// MARK: - Header-line auto-detect

func renderRGBA(_ image: CGImage) -> (Data, Int)? {
    let w = image.width
    let h = image.height
    let bpr = w * 4
    var data = Data(count: w * h * 4)
    let cs = CGColorSpaceCreateDeviceRGB()
    let bi = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
    let ok = data.withUnsafeMutableBytes { (ptr: UnsafeMutableRawBufferPointer) -> Bool in
        guard let ctx = CGContext(
            data: ptr.baseAddress, width: w, height: h,
            bitsPerComponent: 8, bytesPerRow: bpr,
            space: cs, bitmapInfo: bi
        ) else { return false }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        return true
    }
    return ok ? (data, bpr) : nil
}

// Scan the top 30% of the image for horizontal "lines": rows whose sampled
// pixels are uniformly mid-gray (clearly not white, clearly not solid dark,
// very low variance across the row). Return the y-index just past the lowest
// such line, or nil if no line is found.
func detectHeaderEnd(_ image: CGImage) -> Int? {
    let w = image.width
    let h = image.height
    let scanLimit = h * 30 / 100
    guard let (data, bpr) = renderRGBA(image) else { return nil }

    return data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) -> Int? in
        guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return nil }

        let sampleStride = max(1, w / 100)
        var lastLineY: Int? = nil
        for y in 0..<scanLimit {
            var sumLum = 0, minLum = 255, maxLum = 0, n = 0
            var x = 0
            while x < w {
                let i = y * bpr + x * 4
                let lum = (Int(base[i]) + Int(base[i + 1]) + Int(base[i + 2])) / 3
                sumLum += lum
                if lum < minLum { minLum = lum }
                if lum > maxLum { maxLum = lum }
                n += 1
                x += sampleStride
            }
            let avg = sumLum / max(1, n)
            let range = maxLum - minLum
            // "Line": uniform color (range < 30) that's clearly grey, not white
            // (avg < 230) and not in the dark macOS-titlebar band (avg > 120).
            if avg > 120 && avg < 230 && range < 30 {
                lastLineY = y
            }
        }
        return lastLineY.map { $0 + 1 }
    }
}

// MARK: - Crop

func crop(_ image: CGImage, top: Int, bottom: Int, left: Int, right: Int) -> CGImage {
    if top == 0 && bottom == 0 && left == 0 && right == 0 { return image }
    let w = image.width
    let h = image.height
    let x = max(0, left)
    let y = max(0, top)
    let cropW = max(1, w - x - max(0, right))
    let cropH = max(1, h - y - max(0, bottom))
    if x + cropW > w || y + cropH > h { return image }   // crop too aggressive
    return image.cropping(to: CGRect(x: x, y: y, width: cropW, height: cropH)) ?? image
}

// MARK: - PDF assembly

func writePDF(from pngFiles: [URL], to output: URL) -> Bool {
    let document = PDFDocument()
    var i = 0
    for url in pngFiles {
        guard let image = NSImage(contentsOf: url) else {
            log("PDF: skipping unreadable \(url.lastPathComponent)")
            continue
        }
        guard let page = PDFPage(image: image) else {
            log("PDF: failed to create page for \(url.lastPathComponent)")
            continue
        }
        document.insert(page, at: i)
        i += 1
    }
    if i == 0 { return false }
    return document.write(to: output)
}

// MARK: - Main

let opts = parseArgs()
ensurePermissions()

guard let win = findKindleWindow() else {
    die("no Kindle window found. Open the Kindle app to a book, then retry.")
}
log("found Kindle window id=\(win.id) name=\"\(win.name)\" (\(Int(win.area)) px²)")

do {
    try FileManager.default.createDirectory(atPath: opts.outputDir, withIntermediateDirectories: true)
} catch {
    die("could not create output dir \(opts.outputDir): \(error)")
}

activate(pid: win.pid)
log("activated Kindle; waiting \(opts.startDelayMs)ms (move the mouse off Kindle so its chrome fades out)")
usleep(UInt32(opts.startDelayMs) * 1000)

guard let ctx = buildCaptureContext(windowID: win.id, maxHeight: opts.maxHeight) else {
    die("could not build capture context — is Screen Recording permission granted to your terminal?")
}
log("capture size: \(ctx.config.width)×\(ctx.config.height) px")

// Effective top crop. May be updated after page-1 detection. Other crop edges
// come straight from opts.
var effectiveCropTop = opts.cropTop

func processedPNG(from raw: CGImage) -> (Data, String, Int, Int)? {
    let img = crop(raw, top: effectiveCropTop, bottom: opts.cropBottom,
                        left: opts.cropLeft, right: opts.cropRight)
    guard let data = pngData(from: img) else { return nil }
    return (data, sha256(of: data), img.width, img.height)
}

func captureSettled() -> (CGImage, Data, String, Int, Int)? {
    var last: (CGImage, Data, String, Int, Int)? = nil
    for attempt in 0..<opts.settleRetries {
        guard let raw = captureImage(ctx) else {
            log("capture failed (attempt \(attempt + 1))")
            return nil
        }
        guard let cur = processedPNG(from: raw) else {
            log("PNG encode failed (attempt \(attempt + 1))")
            return nil
        }
        let entry = (raw, cur.0, cur.1, cur.2, cur.3)
        if let prev = last, prev.2 == entry.2 { return entry }
        last = entry
        usleep(UInt32(opts.settleMs) * 1000)
    }
    log("warning: page didn't fully settle in \(opts.settleRetries * opts.settleMs)ms; using last frame")
    return last
}

func commitPage(_ num: Int, data: Data) -> String {
    let path = "\(opts.outputDir)/" + String(format: "page_%04d.png", num)
    do {
        try data.write(to: URL(fileURLWithPath: path))
    } catch {
        die("could not write page \(num) to \(path): \(error)")
    }
    return path
}

// Page 1
guard let (firstRaw, firstDataInitial, firstHashInitial, firstWInitial, firstHInitial) = captureSettled() else {
    die("failed to capture first page")
}

var firstData = firstDataInitial
var firstHash = firstHashInitial
var firstW = firstWInitial
var firstH = firstHInitial

if opts.autoCropHeader && opts.cropTop == 0 {
    if let detected = detectHeaderEnd(firstRaw) {
        effectiveCropTop = detected
        log("auto-detected header line at y=\(detected); cropping above it")
        if let re = processedPNG(from: firstRaw) {
            firstData = re.0
            firstHash = re.1
            firstW = re.2
            firstH = re.3
        }
    } else {
        log("auto-crop: no header line found in top 30%; not cropping (use --crop-top to set manually)")
    }
}

let firstPath = commitPage(1, data: firstData)
log("page 0001 → \(firstPath) (\(firstW)×\(firstH) px)")

if opts.dryRun {
    log("dry-run complete")
    exit(0)
}

var lastHash = firstHash
var pageNum = 2

while pageNum <= opts.maxPages {
    if NSWorkspace.shared.frontmostApplication?.processIdentifier != win.pid {
        log("Kindle lost focus; reactivating")
        activate(pid: win.pid)
        usleep(300_000)
    }
    sendKey(opts.advanceKey)
    guard let (_, data, h, _, _) = captureSettled() else {
        log("capture failed at page \(pageNum); stopping")
        break
    }
    if h == lastHash {
        log("end of book detected after page \(pageNum - 1)")
        break
    }
    let path = commitPage(pageNum, data: data)
    log("page \(String(format: "%04d", pageNum)) → \(path)")
    lastHash = h
    pageNum += 1
}

if pageNum > opts.maxPages {
    log("hit --max-pages limit (\(opts.maxPages)); stopping")
}

let captured = pageNum - 1
log("done — captured \(captured) pages to \(opts.outputDir)")

if opts.pdf && captured > 0 {
    let dirURL = URL(fileURLWithPath: opts.outputDir)
    let pngURLs = ((try? FileManager.default.contentsOfDirectory(
        at: dirURL, includingPropertiesForKeys: nil
    )) ?? [])
        .filter { $0.lastPathComponent.hasPrefix("page_") && $0.pathExtension == "png" }
        .sorted { $0.lastPathComponent < $1.lastPathComponent }

    let pdfPath = opts.pdfPath.isEmpty ? "\(opts.outputDir)/book.pdf" : opts.pdfPath
    let pdfURL = URL(fileURLWithPath: pdfPath)
    log("merging \(pngURLs.count) pages → \(pdfPath)")
    if writePDF(from: pngURLs, to: pdfURL) {
        let size = (try? FileManager.default.attributesOfItem(atPath: pdfPath)[.size] as? Int) ?? 0
        log("PDF written (\(size / 1024 / 1024) MB)")
    } else {
        log("PDF write failed")
    }
}
