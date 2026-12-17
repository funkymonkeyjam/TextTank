// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import CoreText
import ImageIO
import PDFKit
@testable import TextTankRuntime

@MainActor enum ScreenshotRecognitionChecks {
    private typealias Failure = ScreenshotRecognition.Failure
    private typealias Line = ScreenshotReading.Line

    static func run(root: URL) throws {
        try reviewLimits()
        try scanLimits()
        let folder = root.appendingPathComponent("screenshot-recognition", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appendingPathComponent("sample.png")
        let pixels = try fixture()
        let png = try encode(pixels)
        try png.write(to: url)
        let jpeg = try encode(pixels, rotated: true)
        let rotated = try ScreenshotRecognition.decode(jpeg)
        check(rotated.width == pixels.height && rotated.height == pixels.width, "076 JPEG orientation swaps axes")
        rejects("076 truncated PNG refused", expecting: Failure.invalidImage) {
            _ = try ScreenshotRecognition.decode(png.dropLast())
        }
        rejects("076 more than one image refused", expecting: Failure.invalidImage) {
            _ = try ScreenshotRecognition.decode(try encode(pixels, frames: 2))
        }
        rejects("076 canceled work does not publish", where: { $0 is CancellationError }) {
            _ = try read(url, cancel: true)
        }
        let link = folder.appendingPathComponent("link.png")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: url)
        rejects("076 symbolic link refused", expecting: Failure.unavailable) { _ = try read(link) }
        rejects("076 remote host refused", expecting: Failure.unavailable) {
            _ = try read(try requireValue(URL(string: "file://example.invalid/example.png"), "synthetic remote URL"))
        }
        let invalid = folder.appendingPathComponent("invalid.png")
        try Data("This is plain text.".utf8).write(to: invalid)
        rejects("076 extension alone cannot admit text", expecting: Failure.invalidImage) { _ = try read(invalid) }
        let oversized = try FileHandle(forWritingTo: invalid)
        try oversized.truncate(atOffset: 16 * 1024 * 1024 + 1)
        try oversized.close()
        rejects("076 file above 16 MiB refused", expecting: Failure.imageLimit) { _ = try read(invalid) }

        // Exercise the real local model. Do not pin machine-dependent punctuation, scores or timings.
        let start = ProcessInfo.processInfo.systemUptime
        let result = try read(url, firstRecognition: true)
        print("076 recognition mode", result.usedFastRecognition ? "fast" : "accurate")
        print("TIMING_MS 076_recognition", (ProcessInfo.processInfo.systemUptime - start) * 1000)
        check(
            result.lines.contains(where: { $0.text.uppercased().contains("HELLO") }),
            "076 Vision reads large synthetic text")
        let unit = CGRect(x: 0, y: 0, width: 1, height: 1)
        check(
            !result.lines.isEmpty
                && result.lines.allSatisfy {
                    !$0.bounds.isEmpty && unit.contains($0.bounds) && (0...1).contains($0.confidence)
                }, "076 all observed lines have normalized bounds and scores")
        let original = try Data(contentsOf: url)
        check(
            result.image.width == pixels.width && result.image.height == pixels.height
                && original == png, "076 oriented review dimensions and source bytes preserved")
    }

    private static func read(_ url: URL, cancel: Bool = false, firstRecognition: Bool = false) throws
        -> ScreenshotReading
    {
        var result: Result<ScreenshotReading, Error>?
        let task = Task { @MainActor in
            do { result = .success(try await ScreenshotRecognition.read(url)) } catch { result = .failure(error) }
        }
        if cancel { task.cancel() }
        defer { task.cancel() }
        // Initial model preparation in a fresh test home can dominate the first request.
        try require(
            spinUntil(timeout: firstRecognition ? 90 : 45, "076 recognition result") { result != nil },
            "076 recognition completed")
        return try requireValue(result, "076 result").get()
    }

    private static func reviewLimits() throws {
        try ScreenshotRecognition.validateDimensions(width: 8192, height: 1)
        try ScreenshotRecognition.validateDimensions(width: 4000, height: 4000)
        rejects("076 dimension bound before decode", expecting: Failure.imageLimit) {
            try ScreenshotRecognition.validateDimensions(width: 8193, height: 1)
        }
        rejects("076 pixel bound before decode", expecting: Failure.imageLimit) {
            try ScreenshotRecognition.validateDimensions(width: 4000, height: 4001)
        }
        rejects("076 reject dimensions before multiplication overflows", expecting: Failure.imageLimit) {
            try ScreenshotRecognition.validateDimensions(width: .max, height: .max)
        }
        func line(_ text: String, y: CGFloat = 0.1, score: Float = 0.5) -> Line {
            Line(text: text, bounds: CGRect(x: -0.01, y: y, width: 0.55, height: 0.1), confidence: score)
        }
        let high = line("e\u{301} 你好", y: 0.75)
        let low = line("مرحبا")
        let ordered = try ScreenshotRecognition.ordered([low, high])
        check(
            ordered.map(\.text.utf8).joined().elementsEqual((high.text + low.text).utf8)
                && ordered.allSatisfy { $0.bounds.minX == 0 }, "076 top first, crop clipped, mixed scripts exact")
        let exact = String(repeating: "🙂", count: 16_383) + "a"
        check(
            try ScreenshotRecognition.ordered([line(exact), line("é")]).count == 2,
            "076 64 KiB UTF-8 including LF allowed")
        rejects("076 one UTF-8 byte over with LF refused", expecting: Failure.textLimit) {
            _ = try ScreenshotRecognition.ordered([line(exact), line("éa")])
        }
        let full = Array(repeating: low, count: 256)
        check(try ScreenshotRecognition.ordered(full).count == 256, "076 256 lines allowed")
        rejects("076 257 lines refused without truncation", expecting: Failure.textLimit) {
            _ = try ScreenshotRecognition.ordered(full + [low])
        }
        rejects("076 empty recognition refused", expecting: Failure.noText) {
            _ = try ScreenshotRecognition.ordered([])
        }
        rejects("076 invalid confidence refused", expecting: Failure.recognition) {
            _ = try ScreenshotRecognition.ordered([line("X", score: .nan)])
        }
        rejects("076 off-image crop refused", expecting: Failure.recognition) {
            _ = try ScreenshotRecognition.ordered([line("X", y: 4)])
        }
        rejects("076 embedded line breaks cannot bypass limit", expecting: Failure.recognition) {
            _ = try ScreenshotRecognition.ordered([line("X\rY")])
        }
    }

    private static func fixture() throws -> CGImage {
        let context = try requireValue(
            CGContext(
                data: nil, width: 960, height: 240, bitsPerComponent: 8,
                bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue), "076 bitmap")
        context.setFillColor(CGColor(gray: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 960, height: 240))
        context.textPosition = CGPoint(x: 40, y: 92)
        let phrase = NSAttributedString(
            string: "HELLO WORLD",
            attributes: [
                .font: NSFont.systemFont(ofSize: 100, weight: .bold), .foregroundColor: NSColor.black
            ])
        CTLineDraw(CTLineCreateWithAttributedString(phrase), context)
        return try requireValue(context.makeImage(), "076 screenshot pixels")
    }

    private static func encode(_ image: CGImage, rotated: Bool = false, frames: Int = 1) throws -> Data {
        let data = NSMutableData()
        let destination = try requireValue(
            CGImageDestinationCreateWithData(data, (rotated ? "public.jpeg" : "public.png") as CFString, frames, nil),
            "076 image destination")
        var metadata: [CFString: Any] = [:]
        if rotated { metadata[kCGImagePropertyOrientation] = 6 }
        if frames > 1 { metadata[kCGImagePropertyPNGDictionary] = [kCGImagePropertyAPNGDelayTime: 0.1] }
        for _ in 0..<frames { CGImageDestinationAddImage(destination, image, metadata as CFDictionary) }
        try require(CGImageDestinationFinalize(destination), "076 encode fixture")
        return data as Data
    }

    // Synthetic one-page scan. Keep the rotated PDF metadata separate from the raster's orientation.
    static func scanFixture(pages: Int = 1, rotation: Int = 0, repeatDraw: Bool = false, overlay: Bool = false) throws
        -> Data
    {
        let contextImage = try requireValue(
            CGContext(
                data: nil, width: 960, height: 240, bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue),
            "077 marker context")
        contextImage.draw(try fixture(), in: CGRect(x: 0, y: 0, width: 960, height: 240))
        contextImage.setFillColor(red: 0, green: 0, blue: 0, alpha: 1)
        contextImage.fill(CGRect(x: 0, y: 0, width: 48, height: 48))
        let pixels = try requireValue(contextImage.makeImage(), "077 asymmetric raster")
        let data = NSMutableData()
        let consumer = try requireValue(CGDataConsumer(data: data), "077 PDF consumer")
        var rect = CGRect(x: 0, y: 0, width: 480, height: 120)
        let context = try requireValue(CGContext(consumer: consumer, mediaBox: &rect, nil), "077 PDF context")
        for _ in 0..<pages {
            context.beginPDFPage(nil)
            context.draw(pixels, in: rect)
            if repeatDraw { context.draw(pixels, in: rect) }
            if overlay { context.fill(CGRect(x: 10, y: 0, width: 4, height: 6)) }
            context.endPDFPage()
        }
        context.closePDF()
        if rotation == 0 { return data as Data }
        let pdf = try requireValue(PDFDocument(data: data as Data), "077 PDF fixture")
        let page = try requireValue(pdf.page(at: 0), "077 fixture page")
        page.rotation = rotation
        return try requireValue(pdf.dataRepresentation(), "077 rotated fixture")
    }

    private static func scanLimits() throws {
        let page = try scanFixture()
        let pixels = try ScanPage.render(page)
        check(pixels.width == 1440 && pixels.height == 360, "077 single page rendered at bounded size")
        let rotated = try ScanPage.render(scanFixture(rotation: 90))
        check(rotated.width == 360 && rotated.height == 1440, "077 rotation swaps page axes")
        for (angle, corner) in [(0, 3), (90, 0), (180, 1), (270, 2)] {
            let image = try ScanPage.render(scanFixture(rotation: angle))
            let bitmap = NSBitmapImageRep(cgImage: image)
            let x = image.width - 10, y = image.height - 10
            let dark = [(10, 10), (x, 10), (x, y), (10, y)].enumerated().compactMap { index, point -> Int? in
                guard let color = bitmap.colorAt(x: point.0, y: point.1)?.usingColorSpace(.deviceRGB) else {
                    return nil
                }
                return color.redComponent < 0.2 ? index : nil
            }
            check(dark == [corner], "077 marker follows clockwise rotation \(angle) observed \(dark)")
        }
        rejects("077 repeated PDF image draw refused", expecting: ScanPage.Failure.invalid) {
            _ = try ScanPage.render(scanFixture(repeatDraw: true))
        }
        rejects("077 unsupported PDF vector overlay refused", expecting: ScanPage.Failure.invalid) {
            _ = try ScanPage.render(scanFixture(overlay: true))
        }
        rejects("077 no silent truncation of a two-page scan", expecting: ScanPage.Failure.invalid) {
            _ = try ScanPage.render(scanFixture(pages: 2))
        }
        rejects("077 malformed data rejected", expecting: ScanPage.Failure.invalid) {
            _ = try ScanPage.render(Data("%PDF-broken".utf8))
        }
        rejects("077 PDF input budget", expecting: ScanPage.Failure.invalid) {
            _ = try ScanPage.render(page + Data(count: ScreenshotRecognition.maximumBytes))
        }
    }
}
