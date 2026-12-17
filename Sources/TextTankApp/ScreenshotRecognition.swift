// SPDX-License-Identifier: GPL-3.0-or-later
import CoreGraphics
import Darwin
import Foundation
import ImageIO
import TextTankCore
import Vision
import os

/// Crop and text refer to the same oriented pixels. The confidence is for a whole candidate.
struct ScreenshotReading: Sendable {
    struct Line: Sendable {
        let text: String
        let bounds: CGRect // Vision unit coordinates, origin at lower left.
        let confidence: Float
    }
    let image: CGImage
    let lines: [Line]
    var usedFastRecognition = false
}

enum ScreenshotRecognition {
    static let maximumBytes = 16 * 1024 * 1024
    static let maximumDimension = 8192
    static let maximumPixels = 16_000_000
    static let maximumLines = 256
    static let maximumTextBytes = 64 * 1024

    enum Failure: LocalizedError, Equatable {
        case busy, unavailable, changed, invalidImage, imageLimit, recognition, noText, textLimit

        var errorDescription: String? {
            switch self {
            case .busy:
                Strings.text("screenshot.error.busy", "Text recognition is still finishing. Try again in a moment.")
            case .unavailable:
                Strings.text(
                    "screenshot.error.unavailable", "Choose a readable image downloaded to this Mac, without links.")
            case .changed:
                Strings.text("screenshot.error.changed", "The image changed while it was being read. Choose it again.")
            case .invalidImage:
                Strings.text("screenshot.error.invalid", "Choose an intact, single-frame PNG or JPEG image.")
            case .imageLimit:
                Strings.text(
                    "screenshot.error.size",
                    "Choose an image up to 16 MiB and 16 megapixels, with each side at most 8,192 pixels.")
            case .recognition:
                Strings.text(
                    "screenshot.error.recognition", "This Mac couldn’t read the text. Try a smaller, clearer image.")
            case .noText:
                Strings.text(
                    "screenshot.error.empty", "No text was recognized. Try a clearer image. Language support varies.")
            case .textLimit:
                Strings.text(
                    "screenshot.error.text", "The result exceeds 256 lines or 64 KiB of text. Choose a smaller crop.")
            }
        }
    }

    // A canceled framework call may still own its pixels. Never queue more full-size decodes behind it.
    private static let busy = OSAllocatedUnfairLock(initialState: false)

    @concurrent static func read(_ url: URL) async throws -> ScreenshotReading {
        try await recognize { try decode(load(url)) }
    }

    @concurrent static func readScan(_ data: Data) async throws -> ScreenshotReading {
        try await recognize { try ScanPage.render(data) }
    }

    private static func recognize(_ produce: @Sendable () throws -> CGImage) async throws -> ScreenshotReading {
        try Task.checkCancellation()
        guard
            busy.withLock({ inUse in
                guard !inUse else { return false }
                inUse = true
                return true
            })
        else { throw Failure.busy }
        defer { busy.withLock { $0 = false } }
        do {
            let image = try autoreleasepool { try produce() }
            try Task.checkCancellation()
            // Some Macs can perform fast recognition but fail to run the accurate
            // model. Retry only a framework execution error, never an empty or
            // over-limit reading. Each request has its own cancellation handler.
            for level in [VNRequestTextRecognitionLevel.accurate, .fast] {
                try Task.checkCancellation()
                let job = Recognition(level)
                do {
                    let result = try await withTaskCancellationHandler {
                        try autoreleasepool { try job.perform(image) }
                    } onCancel: {
                        job.cancel()
                    }
                    try Task.checkCancellation()
                    return result
                } catch is ExecutionFailure {
                    try Task.checkCancellation()
                }
            }
            throw Failure.recognition
        } catch {
            try Task.checkCancellation()
            if error is ScanPage.Failure { throw error }
            throw error as? Failure ?? Failure.unavailable
        }
    }

    private struct ExecutionFailure: Error {}

    /// Only cancel() crosses threads. Configure, perform and read the request on the worker.
    private final class Recognition: @unchecked Sendable {
        private let request = VNRecognizeTextRequest()

        init(_ level: VNRequestTextRecognitionLevel) {
            request.recognitionLevel = level
            request.automaticallyDetectsLanguage = true
            request.usesLanguageCorrection = false
        }

        func cancel() { request.cancel() }

        func perform(_ image: CGImage) throws -> ScreenshotReading {
            try Task.checkCancellation()
            do {
                try VNImageRequestHandler(cgImage: image, options: [:]).perform([request])
            } catch { throw ExecutionFailure() }
            try Task.checkCancellation()
            let results = request.results ?? []
            guard results.count <= maximumLines else { throw Failure.textLimit }
            let lines = try results.map { observation in
                try Task.checkCancellation()
                guard let best = observation.topCandidates(1).first else { throw Failure.recognition }
                return ScreenshotReading.Line(
                    text: best.string, bounds: observation.boundingBox, confidence: best.confidence)
            }
            return ScreenshotReading(
                image: image, lines: try ordered(lines), usedFastRecognition: request.recognitionLevel == .fast)
        }
    }

    /// A consistent top-to-bottom review order for screenshots. Never infer columns or tables.
    static func ordered(_ lines: [ScreenshotReading.Line]) throws -> [ScreenshotReading.Line] {
        guard !lines.isEmpty else { throw Failure.noText }
        guard lines.count <= maximumLines else { throw Failure.textLimit }
        var remaining = maximumTextBytes - (lines.count - 1)
        let unit = CGRect(x: 0, y: 0, width: 1, height: 1)
        return try lines.map { line -> ScreenshotReading.Line in
            guard line.text.utf8.count <= remaining else { throw Failure.textLimit }
            remaining -= line.text.utf8.count
            let box = line.bounds
            guard box.origin.x.isFinite, box.origin.y.isFinite, box.width.isFinite, box.height.isFinite,
                box.width > 0, box.height > 0, (0...1).contains(line.confidence),
                !line.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                !line.text.utf8.contains(0), line.text.rangeOfCharacter(from: .newlines) == nil
            else { throw Failure.recognition }
            let crop = unit.intersection(box)
            guard !crop.isEmpty else { throw Failure.recognition }
            return .init(text: line.text, bounds: crop, confidence: line.confidence)
        }.sorted {
            if $0.bounds.midY == $1.bounds.midY { return $0.bounds.minX < $1.bounds.minX }
            return $0.bounds.midY > $1.bounds.midY
        }
    }

    /// DS-97. Suppress materialization throughout the synchronous read. Check the descriptor and
    /// name again and compare actual bytes for recent writes on filesystems with coarse timestamps.
    static func load(_ url: URL) throws -> Data {
        try WorkspaceStore.validateLocalURL(url)
        let path = FileResidency.noFollowPath(url.path)
        guard FileResidency.onLocalMount(path) else { throw Failure.unavailable }
        return try FileResidency.withoutDownloads {
            let descriptor = open(path, O_RDONLY | O_NONBLOCK | O_NOFOLLOW_ANY | O_CLOEXEC)
            guard descriptor >= 0 else { throw Failure.unavailable }
            defer { close(descriptor) }
            var info = stat(), volume = statfs()
            guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1,
                info.st_flags & UInt32(SF_DATALESS) == 0, fstatfs(descriptor, &volume) == 0,
                volume.f_flags & UInt32(MNT_LOCAL) != 0
            else { throw Failure.unavailable }
            guard info.st_size > 0 else { throw Failure.invalidImage }
            guard info.st_size <= maximumBytes else { throw Failure.imageLimit }
            try FileResidency.requireLocal(url)
            let identity = FileSignature(info)
            let verify = !identity.isSettled(at: WorkspaceStore.currentSecond())
            let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: false)
            let length = Int(info.st_size)
            var bytes = Data()
            bytes.reserveCapacity(length)
            for pass in 0..<(verify ? 2 : 1) {
                if pass == 1 { try file.seek(toOffset: 0) }
                var offset = 0
                while offset < length {
                    try Task.checkCancellation()
                    guard let block = try file.read(upToCount: min(length - offset, 64 * 1024)), !block.isEmpty
                    else { throw Failure.changed }
                    if pass == 0 {
                        bytes.append(block)
                    } else if !bytes[offset..<(offset + block.count)].elementsEqual(block) {
                        throw Failure.changed
                    }
                    offset += block.count
                }
            }
            let current = open(path, O_EVTONLY | O_NONBLOCK | O_NOFOLLOW_ANY | O_CLOEXEC)
            guard current >= 0 else { throw Failure.changed }
            defer { close(current) }
            guard fstat(descriptor, &info) == 0, FileSignature(info) == identity,
                fstat(current, &info) == 0, FileSignature(info) == identity
            else { throw Failure.changed }
            return bytes
        }
    }

    static func validateDimensions(width: Int, height: Int) throws {
        guard width > 0, height > 0, width <= maximumDimension, height <= maximumDimension,
            width * height <= maximumPixels
        else { throw Failure.imageLimit }
    }

    static func decode(_ data: Data) throws -> CGImage {
        try Task.checkCancellation()
        let png = data.starts(with: [137, 80, 78, 71, 13, 10, 26, 10])
        guard data.count <= maximumBytes,
            png
                ? data.suffix(12).elementsEqual([0, 0, 0, 0, 73, 69, 78, 68, 174, 66, 96, 130])
                : data.starts(with: [255, 216, 255]) && data.suffix(2).elementsEqual([255, 217]),
            let source = CGImageSourceCreateWithData(data as CFData, nil),
            CGImageSourceGetType(source) as String? == (png ? "public.png" : "public.jpeg"),
            CGImageSourceGetCount(source) == 1, CGImageSourceGetStatus(source) == .statusComplete,
            let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
            let width = properties[kCGImagePropertyPixelWidth] as? Int,
            let height = properties[kCGImagePropertyPixelHeight] as? Int
        else { throw Failure.invalidImage }
        try validateDimensions(width: width, height: height)
        let orientation = properties[kCGImagePropertyOrientation] as? Int ?? 1
        guard (1...8).contains(orientation) else { throw Failure.invalidImage }
        try Task.checkCancellation()
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: max(width, height),
            kCGImageSourceShouldCacheImmediately: true
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary),
            CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete,
            image.width == (orientation >= 5 ? height : width), image.height == (orientation >= 5 ? width : height)
        else { throw Failure.invalidImage }
        return image
    }
}
