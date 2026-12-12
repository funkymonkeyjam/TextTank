// SPDX-License-Identifier: GPL-3.0-or-later
import CoreGraphics
import Darwin
import Foundation
import ImageIO

/// A portable Markdown document. All operations run on a worker. Preparation only
/// inspects metadata. Only a selected local image can reach the decoder.
package struct StandaloneHTML: Sendable {
    package enum Failure: Error, Equatable { case limit, invalid, asset, changed }
    package enum Omission: Error, Equatable { case unsafe, untitled, unsupported, unavailable, tooLarge }
    package static let maximumSourceBytes = 2 * 1024 * 1024
    private static let maximumImageBytes = PreviewLimits.standard.maxResourceBytes
    private static let maximumOutput = SizePolicy.standard.privateOutput

    package struct Asset: Sendable {
        package let id: Int
        package let name: String
        package fileprivate(set) var occurrences: Int
        package let omission: Omission?
        fileprivate let signature: FileSignature?
        package var bytes: Int { Int(signature?.size ?? 0) }
    }

    package struct Page: Sendable {
        package let html: Data
        package let imageBytes: [Int: Int]
        package let stylesheetBytes: Int
        fileprivate let folder: Folder?
        fileprivate let included: [(asset: Asset, digest: String)]

        /// Call after staging the reviewed bytes. Never replace any of those bytes
        /// with a newer version, even when the filename and size match.
        package func revalidate() throws {
            try Task.checkCancellation()
            for (asset, digest) in included {
                let bytes = try StandaloneHTML.read(asset, in: folder)
                guard WorkspaceStore.fingerprint(bytes) == digest else { throw Failure.changed }
            }
            try Task.checkCancellation()
        }
    }

    package let assets: [Asset]
    package let removedLinks: Int
    private let body: [UInt8]
    private let uses: [Use]
    private let folder: Folder?

    private struct Use: Sendable {
        let range: Range<Int>
        let id: Int
        let escapedAlt: String
    }

    /// Local to a single render. Only the Markdown writer can create these tags.
    /// Nested images inside an alt description contribute their plain description
    /// but disappear from the fragment, so they are never inspected on disk.
    final class Links {
        var removed = 0
        private(set) var targets: [[UInt8]] = []

        func image(_ destination: [UInt8], alt: [UInt8]) throws -> [UInt8] {
            guard targets.count < 256 else { throw PreviewStop.outputTooLarge }
            let index = targets.count
            targets.append(destination)
            var tag = Array("<img data-index=\"\(index)\" alt=\"".utf8)
            tag.append(contentsOf: alt)
            tag.append(contentsOf: "\" />".utf8)
            return tag
        }
    }

    package static func prepare(source: Data, documentURL: URL?) throws -> Self {
        try prepare(source: source, documentURL: documentURL) { FileManager.default.homeDirectoryForCurrentUser }
    }

    static func prepare(source: Data, documentURL: URL?, homeDirectory: () -> URL) throws -> Self {
        try Task.checkCancellation()
        guard source.count <= maximumSourceBytes else { throw Failure.limit }
        guard source.withUnsafeBytes(FileCodec.decodeUTF8Content) != nil, !source.contains(0) else {
            throw Failure.invalid
        }
        let links = Links()
        let body: [UInt8]
        switch MarkdownRenderer.portableFragment(source, links: links) {
        case .cancelled: throw CancellationError()
        case .limited: throw Failure.limit
        case .rendered(let fragment):
            guard !fragment.isEmpty else { throw Failure.invalid }
            body = Array(fragment.utf8)
        }

        // Remote or unsupported targets alone must never trigger filesystem inventory.
        var folder: Folder?
        var inspected = false
        func localFolder() -> Folder? {
            if !inspected, let documentURL {
                inspected = true
                folder = try? Folder(documentURL: documentURL, home: homeDirectory())
            }
            return folder
        }
        var assets: [Asset] = []
        var ids: [[UInt8]: Int] = [:]
        var uses: [Use] = []
        var scan = MarkupTokenizer(body, isXML: false, poll: CancellationPoll { Task.isCancelled })
        // Tokenize only the escaped output of the renderer, never user-provided HTML.
        do {
            while let token = try scan.next() {
                guard case .tag(let tag) = token else { throw Failure.invalid }
                guard tag.name == "img" else { continue }
                guard tag.attributes.count == 2, tag.attributes[0].name == "data-index",
                    let index = Int(tag.attributes[0].value), links.targets.indices.contains(index),
                    tag.attributes[1].name == "alt"
                else { throw Failure.invalid }
                let raw = links.targets[index]
                guard raw.count <= 2048 else { throw Failure.limit }
                let id = ids[raw] ?? assets.count
                if id == assets.count {
                    guard id < 64 else { throw Failure.limit }
                    assets.append(inspect(raw, id: id, folder: localFolder, untitled: documentURL == nil))
                    ids[raw] = id
                }
                assets[id].occurrences += 1
                uses.append(Use(range: tag.range, id: id, escapedAlt: tag.attributes[1].value))
            }
        } catch PreviewStop.cancelled { throw CancellationError() }
        try Task.checkCancellation()
        return Self(assets: assets, removedLinks: links.removed, body: body, uses: uses, folder: folder)
    }

    /// The only stylesheet choices are the bundled preview.css and browser defaults.
    /// No document CSS, source URL or executable content is carried over.
    package func render(including selected: Set<Int>, stylesheet: String) throws -> Page {
        try Task.checkCancellation()
        guard selected.allSatisfy({ assets.indices.contains($0) && assets[$0].omission == nil }) else {
            throw Failure.asset
        }
        guard stylesheet.utf8.count <= 64 * 1024,
            !["<", "\\", "url(", "@import", "image-set("].contains(where: { stylesheet.lowercased().contains($0) })
        else { throw Failure.invalid }
        let head = """
            <!doctype html>
            <html><head><meta charset="utf-8">
            <meta http-equiv="Content-Security-Policy" content="default-src 'none'; img-src data:; style-src 'unsafe-inline'; base-uri 'none'; form-action 'none'">
            <meta name="referrer" content="no-referrer">
            <meta name="viewport" content="width=device-width, initial-scale=1">
            <title>Markdown</title>
            <style>\(stylesheet)</style></head><body class="markdown">
            """
        let end = "</body></html>\n"
        var budget = Self.maximumOutput - head.utf8.count - end.utf8.count - body.count
        var pixels = 24_000_000
        var remaining = 24 * 1024 * 1024
        var included: [(Asset, String)] = []
        var imageBytes: [Int: Int] = [:]
        var encoded: [Int: Data] = [:]
        for asset in assets where selected.contains(asset.id) {
            remaining -= asset.bytes
            guard remaining >= 0 else { throw Failure.limit }
            let input = try Self.read(asset, in: folder)
            let png = try autoreleasepool {
                try Self.raster(input, name: asset.name, occurrences: asset.occurrences, remaining: &pixels)
            }
            try Task.checkCancellation()
            // Charge every occurrence, including all base64 padding and tag overhead,
            // before allocating the encoded bytes. The alt text was already charged.
            budget -= (64 + ((png.count + 2) / 3) * 4) * asset.occurrences
            guard budget >= 0 else { throw Failure.limit }
            encoded[asset.id] = png.base64EncodedData()
            imageBytes[asset.id] = png.count
            included.append((asset, WorkspaceStore.fingerprint(input)))
        }
        var output = Data(head.utf8)
        var offset = 0
        for use in uses {
            try Task.checkCancellation()
            output.append(contentsOf: body[offset..<use.range.lowerBound])
            if let image = encoded[use.id] {
                output.append(contentsOf: "<img src=\"data:image/png;base64,".utf8)
                output.append(image)
                output.append(contentsOf: "\" alt=\"".utf8)
                output.append(contentsOf: use.escapedAlt.utf8)
                output.append(contentsOf: "\" />".utf8)
            } else {
                output.append(contentsOf: use.escapedAlt.utf8)
            }
            offset = use.range.upperBound
        }
        output.append(contentsOf: body[offset...])
        output.append(contentsOf: end.utf8)
        try Task.checkCancellation()
        guard output.count <= Self.maximumOutput else { throw Failure.limit }
        return Page(
            html: output, imageBytes: imageBytes, stylesheetBytes: stylesheet.utf8.count,
            folder: folder, included: included)
    }

    private static func inspect(_ raw: [UInt8], id: Int, folder: () -> Folder?, untitled: Bool) -> Asset {
        var name = ""
        do {
            let text = String(decoding: raw, as: UTF8.self)
            let parts = text.split(separator: "/", omittingEmptySubsequences: false)
            guard !text.hasPrefix("~"), parts.count <= 32 else { throw Omission.unsafe }
            var path: [String] = []
            for piece in parts {
                guard !piece.isEmpty, let component = String(piece).removingPercentEncoding,
                    !component.utf8.contains(where: { "/\\:?#%".utf8.contains($0) }),
                    !component.unicodeScalars.contains(where: {
                        CharacterSet.controlCharacters.contains($0) || CharacterSet.newlines.contains($0)
                    }), component != ".."
                else { throw Omission.unsafe }
                if component != "." { path.append(component) }
            }
            guard !path.isEmpty else { throw Omission.unsafe }
            name = path.joined(separator: "/")
            guard ["png", "jpg", "jpeg"].contains((name as NSString).pathExtension.lowercased()) else {
                throw Omission.unsupported
            }
            guard let folder = folder() else { throw untitled ? Omission.untitled : Omission.unavailable }
            let signature = try folder.withImage(name, metadataOnly: true) { _, signature in signature }
            guard signature.size <= maximumImageBytes else { throw Omission.tooLarge }
            return Asset(id: id, name: name, occurrences: 0, omission: nil, signature: signature)
        } catch {
            return Asset(
                id: id, name: name, occurrences: 0, omission: error as? Omission ?? .unavailable, signature: nil)
        }
    }

    fileprivate struct Folder: Sendable {
        private let path: String
        private let device: dev_t
        private let inode: ino_t

        init(documentURL: URL, home: URL) throws {
            guard documentURL.isFileURL, ["", "localhost"].contains((documentURL.host ?? "").lowercased())
            else { throw Omission.unsafe }
            let directory = documentURL.deletingLastPathComponent()
            let path = FileResidency.noFollowPath(directory.path)
            guard path.hasPrefix("/"), path != "/", !path.utf8.contains(0),
                !path.split(separator: "/").contains("..")
            else { throw Omission.unsafe }
            let info = try FileResidency.withoutDownloads {
                let fd = open(path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW_ANY)
                guard fd >= 0 else { throw Omission.unavailable }
                defer { close(fd) }
                let info = try Self.localDirectory(fd)
                // Different case or spelling can still designate the same directory.
                for excluded in ["/", home.path] {
                    var other = stat()
                    guard stat(excluded, &other) == 0 else { throw Omission.unavailable }
                    guard info.st_dev != other.st_dev || info.st_ino != other.st_ino else { throw Omission.unsafe }
                }
                return info
            }
            self.path = path
            device = info.st_dev
            inode = info.st_ino
        }

        private static func localDirectory(_ fd: Int32) throws -> stat {
            var info = stat(), volume = statfs()
            guard fstat(fd, &info) == 0, info.st_flags & UInt32(SF_DATALESS) == 0,
                fstatfs(fd, &volume) == 0, volume.f_flags & UInt32(MNT_LOCAL) != 0
            else { throw Omission.unavailable }
            return info
        }

        func withImage<T>(_ name: String, metadataOnly: Bool, work: (Int32, FileSignature) throws -> T) throws -> T {
            try FileResidency.withoutDownloads {
                let parent = open(path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW_ANY)
                guard parent >= 0 else { throw Omission.unavailable }
                defer { close(parent) }
                let directory = try Self.localDirectory(parent)
                guard directory.st_dev == device, directory.st_ino == inode
                else { throw Omission.unavailable }
                let flags = O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW_ANY
                let fd = openat(parent, name, flags | (metadataOnly ? O_EVTONLY : O_RDONLY))
                guard fd >= 0 else { throw Omission.unavailable }
                defer { close(fd) }
                var before = stat(), after = stat(), volume = statfs()
                guard fstat(fd, &before) == 0, before.st_mode & S_IFMT == S_IFREG, before.st_nlink == 1,
                    before.st_size > 0, before.st_flags & UInt32(SF_DATALESS) == 0,
                    before.st_dev == device, fstatfs(fd, &volume) == 0, volume.f_flags & UInt32(MNT_LOCAL) != 0
                else { throw Omission.unavailable }
                let signature = FileSignature(before)
                let result = try work(fd, signature)
                guard fstat(fd, &after) == 0, FileSignature(after) == signature else { throw Failure.changed }
                return result
            }
        }
    }

    private static func read(_ asset: Asset, in folder: Folder?) throws -> Data {
        try Task.checkCancellation()
        guard let folder else { throw Failure.changed }
        do {
            return try folder.withImage(asset.name, metadataOnly: false) { fd, signature in
                guard signature == asset.signature else { throw Failure.changed }
                let file = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
                guard let data = try file.read(upToCount: asset.bytes + 1), data.count == asset.bytes else {
                    throw Failure.changed
                }
                return data
            }
        } catch { throw Failure.changed }
    }

    /// Re-encode only rendered pixels. Never embed the original container, metadata,
    /// color profile, thumbnail or trailing bytes. Apply EXIF orientation before drawing.
    private static func raster(_ input: Data, name: String, occurrences: Int, remaining: inout Int) throws -> Data {
        let png = (name as NSString).pathExtension.lowercased() == "png"
        guard png ? input.starts(with: [137, 80, 78, 71, 13, 10, 26, 10]) : input.starts(with: [255, 216, 255]),
            let source = CGImageSourceCreateWithData(input as CFData, nil),
            CGImageSourceGetType(source) as String? == (png ? "public.png" : "public.jpeg"),
            CGImageSourceGetCount(source) == 1,
            CGImageSourceGetStatus(source) == .statusComplete,
            let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
            let width = properties[kCGImagePropertyPixelWidth] as? Int,
            let height = properties[kCGImagePropertyPixelHeight] as? Int, width > 0, height > 0,
            width <= 16_384, height <= 16_384
        else { throw Failure.asset }
        remaining -= width * height * occurrences
        guard width * height <= 8_000_000, remaining >= 0 else { throw Failure.limit }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: max(width, height)
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary),
            CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete,
            image.width * image.height == width * height,
            let space = CGColorSpace(name: CGColorSpace.sRGB),
            let canvas = CGContext(
                data: nil, width: image.width, height: image.height, bitsPerComponent: 8,
                bytesPerRow: 0, space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { throw Failure.asset }
        canvas.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        let encoded = NSMutableData()
        guard let normalized = canvas.makeImage(),
            let destination = CGImageDestinationCreateWithData(
                encoded as CFMutableData, "public.png" as CFString, 1, nil)
        else { throw Failure.asset }
        CGImageDestinationAddImage(destination, normalized, nil)
        guard CGImageDestinationFinalize(destination) else { throw Failure.asset }
        return encoded as Data
    }
}
