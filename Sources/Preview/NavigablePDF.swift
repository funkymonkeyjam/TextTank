// SPDX-License-Identifier: GPL-3.0-or-later
import CoreGraphics
import Foundation
import PDFKit
import TextTankCore

/// Adds navigation to a TextTank print job. PDFKit reads WebKit's resolved link destinations;
/// Quartz copies the page artwork and writes the new outline and portable links.
enum NavigablePDF {
    struct Heading: Sendable {
        let title: String
        let level: Int
    }

    enum Failure: LocalizedError {
        case limit
        case printedPages
        case heading
        case internalLink
        case verification

        var errorDescription: String? {
            switch self {
            case .limit:
                return Strings.text("pdf.publish.limit", "This Preview exceeds the PDF publishing limit.")
            case .printedPages:
                return Strings.text("pdf.publish.invalidPrint", "The printed pages could not be read as a PDF.")
            case .heading:
                return Strings.text("pdf.publish.heading", "A heading could not be located in the printed pages.")
            case .internalLink:
                return Strings.text(
                    "pdf.publish.internalLink", "An internal link has no destination in the printed pages.")
            case .verification:
                return Strings.text("pdf.publish.verify", "The PDF could not be verified after adding its navigation.")
            }
        }
    }

    static let maximumInputBytes = 64 * 1024 * 1024
    static let maximumHeadings = 2_048
    private static let maximumOutputBytes = SizePolicy.standard.privateOutput
    static let maximumPages = 2_000
    private static let maximumAnnotations = 24_000
    private static let maximumHeadingBytes = 4_096

    private struct Position: Equatable {
        var page: Int
        var point: CGPoint
    }

    private struct Link {
        enum Target {
            case external(URL)
            case internalPage(name: String, position: Position)
        }

        var bounds: CGRect
        var target: Target
    }

    private struct Navigation {
        var headings: [Int: Position] = [:]
        var links: [[Link]]
        var namedDestinations: [[(name: String, point: CGPoint)]]
    }

    private struct OutlineItem {
        var title: String
        var page: Int
        var area: CGRect
        var children: [OutlineItem]

        var properties: [CFString: Any] {
            var properties: [CFString: Any] = [
                kCGPDFOutlineTitle: title,
                kCGPDFOutlineDestination: page + 1,
                kCGPDFOutlineDestinationRect: area.dictionaryRepresentation
            ]
            if !children.isEmpty {
                properties[kCGPDFOutlineChildren] = children.map(\.properties)
            }
            return properties
        }
    }

    /// Takes only the private temporary print result and marker metadata for this job. The marker
    /// base is unique per job, and the isolated page appends a zero-based heading index to it.
    static func publish(_ printed: Data, headings: [Heading], markerBase: URL, title: String) throws -> Data {
        try Task.checkCancellation()
        guard printed.count <= maximumInputBytes, headings.count <= maximumHeadings,
            headings.allSatisfy({
                (1...6).contains($0.level) && !$0.title.isEmpty && $0.title.utf8.count <= maximumHeadingBytes
            })
        else { throw Failure.limit }
        guard let provider = CGDataProvider(data: printed as CFData),
            let original = CGPDFDocument(provider), !original.isEncrypted, original.numberOfPages > 0,
            let native = PDFDocument(data: printed), native.pageCount == original.numberOfPages
        else { throw Failure.printedPages }
        guard original.numberOfPages <= maximumPages else { throw Failure.limit }
        let navigation = try readNavigation(native, headingCount: headings.count, markerBase: markerBase)
        let pages = try mediaBoxes(original)
        let outline = try makeOutline(headings, positions: navigation.headings, boxes: pages)
        let bytes = try writePDF(original, boxes: pages, navigation: navigation, outline: outline, title: title)
        try verify(bytes, boxes: pages, navigation: navigation, outline: outline)
        return bytes
    }

    private static func readNavigation(_ pdf: PDFDocument, headingCount: Int, markerBase: URL) throws -> Navigation {
        let markerURLs = Dictionary(
            uniqueKeysWithValues: (0..<headingCount).map { (markerBase.appendingPathComponent(String($0)), $0) })
        let markerNamespace = markerBase.absoluteString + "/"
        var navigation = Navigation(
            links: Array(repeating: [], count: pdf.pageCount),
            namedDestinations: Array(repeating: [], count: pdf.pageCount))
        var annotationCount = 0
        for index in 0..<pdf.pageCount {
            try Task.checkCancellation()
            guard let page = pdf.page(at: index) else { throw Failure.printedPages }
            let annotations = page.annotations
            guard annotations.count <= maximumAnnotations - annotationCount else { throw Failure.limit }
            for annotation in annotations where annotation.type == "Link" {
                try Task.checkCancellation()
                let area = annotation.bounds
                guard valid(area) else { throw Failure.printedPages }
                if let url = (annotation.action as? PDFActionURL)?.url {
                    if url.absoluteString.hasPrefix(markerNamespace) {
                        guard let heading = markerURLs[url] else { throw Failure.heading }
                        let position = Position(page: index, point: CGPoint(x: area.minX, y: area.maxY))
                        // Continuation headers may repeat the same marker. Use its first occurrence.
                        if navigation.headings[heading] == nil { navigation.headings[heading] = position }
                    } else if portable(url) {
                        navigation.links[index].append(Link(bounds: area, target: .external(url)))
                    }
                } else if annotation.action is PDFActionGoTo || annotation.destination != nil
                    || annotation.value(forAnnotationKey: .destination) != nil
                {
                    let position = try destination(of: annotation, in: pdf)
                    let name = "texttank-page\(index)-link\(navigation.links[index].count)"
                    navigation.namedDestinations[position.page].append((name, position.point))
                    navigation.links[index].append(
                        Link(bounds: area, target: .internalPage(name: name, position: position)))
                }
            }
            annotationCount += annotations.count
        }
        guard navigation.headings.count == headingCount else { throw Failure.heading }
        return navigation
    }

    private static func portable(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(), url.user == nil, url.password == nil else { return false }
        switch scheme {
        case "http", "https":
            return url.host()?.isEmpty == false
        case "mailto":
            return !url.absoluteString.dropFirst("mailto:".count).isEmpty
        default:
            return false
        }
    }

    private static func destination(of annotation: PDFAnnotation, in pdf: PDFDocument) throws -> Position {
        guard let destination = (annotation.action as? PDFActionGoTo)?.destination ?? annotation.destination,
            let target = destination.page
        else { throw Failure.internalLink }
        let page = pdf.index(for: target)
        guard (0..<pdf.pageCount).contains(page), pointIsUsable(destination.point)
        else { throw Failure.internalLink }
        return Position(page: page, point: destination.point)
    }

    private static func pointIsUsable(_ point: CGPoint) -> Bool {
        // PDFKit can use a finite maximum-float sentinel when no position is present.
        abs(point.x) <= 1_000_000 && abs(point.y) <= 1_000_000
    }

    private static func valid(_ rect: CGRect) -> Bool {
        !rect.isEmpty && pointIsUsable(rect.origin) && pointIsUsable(CGPoint(x: rect.maxX, y: rect.maxY))
    }

    private static func mediaBoxes(_ original: CGPDFDocument) throws -> [CGRect] {
        try (1...original.numberOfPages).map { index in
            try Task.checkCancellation()
            guard let page = original.page(at: index), page.rotationAngle == 0 else { throw Failure.printedPages }
            let media = page.getBoxRect(.mediaBox)
            guard valid(media), page.getBoxRect(.cropBox) == media else { throw Failure.printedPages }
            return media
        }
    }

    private static func makeOutline(_ headings: [Heading], positions: [Int: Position], boxes: [CGRect]) throws
        -> [OutlineItem]
    {
        var next = 0
        func children(atOrBelow minimumLevel: Int) throws -> [OutlineItem] {
            var items: [OutlineItem] = []
            while headings.indices.contains(next) && headings[next].level >= minimumLevel {
                try Task.checkCancellation()
                let index = next
                let heading = headings[index]
                next += 1
                guard let position = positions[index] else { throw Failure.heading }
                let media = boxes[position.page]
                // The marker can sit on the heading's text baseline. Include the line above it.
                let top = min(media.maxY, max(media.minY + 1, position.point.y + 24))
                let visible = CGRect(x: media.minX, y: media.minY, width: media.width, height: top - media.minY)
                items.append(
                    OutlineItem(
                        title: heading.title, page: position.page, area: visible,
                        children: try children(atOrBelow: heading.level + 1)))
            }
            return items
        }
        return try children(atOrBelow: 1)
    }

    private static func writePDF(
        _ original: CGPDFDocument, boxes: [CGRect], navigation: Navigation, outline: [OutlineItem], title: String
    ) throws -> Data {
        let sink = Output()
        var callbacks = CGDataConsumerCallbacks(
            putBytes: { info, buffer, count in
                guard let info else { return 0 }
                let sink = Unmanaged<Output>.fromOpaque(info).takeUnretainedValue()
                return sink.append(buffer, count: count)
            },
            releaseConsumer: nil)
        guard let consumer = CGDataConsumer(info: Unmanaged.passUnretained(sink).toOpaque(), cbks: &callbacks),
            let context = CGContext(consumer: consumer, mediaBox: nil, [kCGPDFContextTitle: title] as CFDictionary)
        else { throw Failure.verification }
        try withExtendedLifetime(sink) {
            defer { context.closePDF() }
            for (index, media) in boxes.enumerated() {
                try Task.checkCancellation()
                guard let page = original.page(at: index + 1) else { throw Failure.printedPages }
                let boxData = withUnsafeBytes(of: media) { Data($0) }
                context.beginPDFPage([kCGPDFContextMediaBox: boxData] as CFDictionary)
                context.drawPDFPage(page)
                for target in navigation.namedDestinations[index] {
                    context.addDestination(target.name as CFString, at: target.point)
                }
                for link in navigation.links[index] {
                    switch link.target {
                    case .external(let url): context.setURL(url as CFURL, for: link.bounds)
                    case .internalPage(let name, _): context.setDestination(name as CFString, for: link.bounds)
                    }
                }
                context.endPDFPage()
                guard !sink.exceeded else { throw Failure.limit }
            }
            if !outline.isEmpty {
                CGPDFContextSetOutline(context, [kCGPDFOutlineChildren: outline.map(\.properties)] as CFDictionary)
            }
        }
        guard !sink.exceeded else { throw Failure.limit }
        return sink.bytes
    }

    private final class Output {
        private(set) var bytes = Data()
        private(set) var exceeded = false

        func append(_ buffer: UnsafeRawPointer, count: Int) -> Int {
            guard !exceeded, count <= NavigablePDF.maximumOutputBytes - bytes.count else {
                exceeded = true
                return 0
            }
            bytes.append(buffer.assumingMemoryBound(to: UInt8.self), count: count)
            return count
        }
    }

    private static func verify(_ bytes: Data, boxes: [CGRect], navigation: Navigation, outline: [OutlineItem]) throws {
        guard let pdf = PDFDocument(data: bytes), pdf.pageCount == boxes.count else { throw Failure.verification }
        try verifyOutline(pdf.outlineRoot, items: outline, in: pdf)
        for index in 0..<pdf.pageCount {
            try Task.checkCancellation()
            guard let page = pdf.page(at: index), close(page.bounds(for: .mediaBox), boxes[index])
            else { throw Failure.verification }
            try verifyLinks(page.annotations, expected: navigation.links[index], in: pdf)
        }
    }

    private static func verifyOutline(_ actual: PDFOutline?, items: [OutlineItem], in pdf: PDFDocument) throws {
        guard (actual?.numberOfChildren ?? 0) == items.count else { throw Failure.verification }
        for (index, item) in items.enumerated() {
            try Task.checkCancellation()
            guard let child = actual?.child(at: index), child.label == item.title,
                let page = child.destination?.page, pdf.index(for: page) == item.page
            else { throw Failure.verification }
            try verifyOutline(child, items: item.children, in: pdf)
        }
    }

    private struct LinkLocation {
        let identifier: String
        let bounds: CGRect
        let point: CGPoint

        var coordinates: (CGFloat, CGFloat, CGFloat, CGFloat, CGFloat, CGFloat) {
            (bounds.minY, bounds.minX, bounds.maxY, bounds.maxX, point.y, point.x)
        }

        static func precedes(_ lhs: LinkLocation, _ rhs: LinkLocation) -> Bool {
            if lhs.identifier != rhs.identifier { return lhs.identifier < rhs.identifier }
            return lhs.coordinates < rhs.coordinates
        }

        static func external(_ url: URL, bounds: CGRect) -> Self {
            Self(identifier: url.absoluteString, bounds: bounds, point: .zero)
        }

        static func internalPage(_ position: Position, bounds: CGRect) -> Self {
            Self(identifier: String(position.page), bounds: bounds, point: position.point)
        }
    }

    private static func verifyLinks(_ annotations: [PDFAnnotation], expected: [Link], in pdf: PDFDocument) throws {
        guard annotations.count == expected.count else { throw Failure.verification }
        // Quartz can reorder annotations. Compare by target and geometry without quadratic scans.
        let readBack: [LinkLocation] = try annotations.map { annotation in
            try Task.checkCancellation()
            guard annotation.type == "Link", valid(annotation.bounds) else { throw Failure.verification }
            if let url = (annotation.action as? PDFActionURL)?.url {
                return .external(url, bounds: annotation.bounds)
            }
            return try .internalPage(destination(of: annotation, in: pdf), bounds: annotation.bounds)
        }.sorted(by: LinkLocation.precedes)
        let planned: [LinkLocation] = expected.map { link in
            switch link.target {
            case .external(let url): return .external(url, bounds: link.bounds)
            case .internalPage(_, let target): return .internalPage(target, bounds: link.bounds)
            }
        }.sorted(by: LinkLocation.precedes)
        for (actual, expected) in zip(readBack, planned) {
            try Task.checkCancellation()
            guard actual.identifier == expected.identifier, close(actual.bounds, expected.bounds),
                close(actual.point.x, expected.point.x), close(actual.point.y, expected.point.y)
            else { throw Failure.verification }
        }
    }

    private static func close(_ lhs: CGRect, _ rhs: CGRect) -> Bool {
        close(lhs.minX, rhs.minX) && close(lhs.minY, rhs.minY) && close(lhs.maxX, rhs.maxX) && close(lhs.maxY, rhs.maxY)
    }

    private static func close(_ lhs: CGFloat, _ rhs: CGFloat) -> Bool {
        abs(lhs - rhs) < 0.05
    }
}
