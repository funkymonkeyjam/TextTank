// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import TextTankCore
import WebKit

/// Prepares the detached, offline print view. The publication never changes the live Preview.
enum PDFPublicationPage {
    struct Metadata: Decodable {
        let headings: [NavigablePDF.Heading]
        let missingImages: Int

        private enum CodingKeys: String, CodingKey { case headings, missingImages }
        private struct Heading: Decodable {
            let title: String
            let level: Int
        }

        init(from decoder: any Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            headings = try values.decode([Heading].self, forKey: .headings).map {
                NavigablePDF.Heading(title: $0.title, level: $0.level)
            }
            missingImages = try values.decode(Int.self, forKey: .missingImages)
        }
    }

    private enum Failure: LocalizedError {
        case paper
        case table
        case deferredImages
        case layout

        var errorDescription: String? {
            switch self {
            case .paper:
                return Strings.text(
                    "pdf.publish.paper", "Choose a paper size with a larger printable area in Page Setup.")
            case .table:
                return Strings.text(
                    "pdf.publish.table",
                    "A table cannot fit on the selected paper without cutting off content. Try a larger paper size in Page Setup."
                )
            case .deferredImages:
                return Strings.text("pdf.publish.assetsPending", "Some images are still loading. Try publishing again.")
            case .layout:
                return Strings.text("pdf.publish.layout", "The Preview could not be paginated for PDF publishing.")
            }
        }
    }

    private struct Preparation: Decodable {
        let error: String?
        let metadata: Metadata?
    }

    @MainActor static func prepare(
        _ view: WKWebView, markerBase: URL, printInfo: NSPrintInfo
    ) async throws -> Metadata {
        let paper = printInfo.paperSize
        let margins = CGRect(
            x: printInfo.leftMargin, y: printInfo.bottomMargin,
            width: paper.width - printInfo.leftMargin - printInfo.rightMargin,
            height: paper.height - printInfo.topMargin - printInfo.bottomMargin)
        let imageable = printInfo.imageablePageBounds
        let area = imageable.isEmpty ? margins : margins.intersection(imageable)
        let scaling = printInfo.scalingFactor
        // CSS uses 96 pixels per inch. NSPrintInfo reports the physical paper in 72-point inches.
        let width = floor(area.width * 96 / 72 / scaling)
        let height = floor(area.height * 96 / 72 / scaling)
        guard scaling.isFinite, scaling > 0, width.isFinite, height.isFinite, width >= 96, height >= 96 else {
            throw Failure.paper
        }
        try Task.checkCancellation()
        view.setFrameSize(NSSize(width: width, height: height))
        let arguments: [String: Any] = [
            "markerBase": markerBase.absoluteString,
            "namespace": "texttank-pdf-" + UUID().uuidString.lowercased(),
            "pageWidth": width,
            "pageHeight": height,
            "headingLimit": NavigablePDF.maximumHeadings
        ]
        let world = WKContentWorld.world(name: "TextTankPDFPublication")
        let result = try await view.callAsyncJavaScript(
            script, arguments: arguments, in: nil, contentWorld: world)
        try Task.checkCancellation()
        guard let json = result as? String, let data = json.data(using: .utf8),
            let preparation = try? JSONDecoder().decode(Preparation.self, from: data)
        else { throw Failure.layout }
        switch preparation.error {
        case "table": throw Failure.table
        case "assetsPending": throw Failure.deferredImages
        case "limit": throw NavigablePDF.Failure.limit
        case "internalLink": throw NavigablePDF.Failure.internalLink
        case nil:
            guard let metadata = preparation.metadata else { throw Failure.layout }
            return metadata
        default: throw Failure.layout
        }
    }

    private static let script = #"""
        const output = (metadata) => JSON.stringify({metadata});
        const failure = (error) => JSON.stringify({error});

        // Use print media rules while measuring the static page. Changing CSSOM media lists
        // keeps file-relative addresses bound to their existing offline style sheet.
        function setPaperMedia(media) {
            const rules = Array.from(media, rule => {
                const query = rule.trim();
                if (/^(only\s+)?screen\b/i.test(query)) return 'not all';
                return query.replace(/^(only\s+)?print\b/i, 'all');
            });
            if (rules.length) media.mediaText = rules.join(', ');
        }

        const visitedStyles = new Set();
        function usePaperStyles(sheetOrRules) {
            if (!sheetOrRules || visitedStyles.has(sheetOrRules)) return;
            visitedStyles.add(sheetOrRules);
            if (sheetOrRules.media) setPaperMedia(sheetOrRules.media);
            try {
                for (const rule of sheetOrRules.cssRules || []) {
                    if (rule instanceof CSSPageRule) {
                        // Use the document’s Page Setup; CSS may otherwise replace the margins
                        // after we have measured the rows in the selected printer’s content area.
                        for (const key of Array.from(rule.style)) {
                            if (key === 'size' || key.startsWith('margin')) rule.style.removeProperty(key);
                        }
                    }
                    if (rule.styleSheet) usePaperStyles(rule.styleSheet);
                    if (rule.media || rule.cssRules) usePaperStyles(rule);
                }
            } catch {
                // WebKit can deny CSSOM access to a sheet. Its normal print CSS stays active.
            }
        }
        for (const sheet of document.styleSheets) usePaperStyles(sheet);

        const root = document.documentElement;
        const markerClass = namespace + '-marker';
        const tableClass = namespace + '-table';
        const partClass = namespace + '-part';
        root.classList.add(namespace);
        const stylesheet = document.createElement('style');
        stylesheet.textContent = `
            html.${namespace} { color-scheme: light; background: white; }
            .${namespace} body { margin: 0; max-inline-size: ${pageWidth}px; }
            .${namespace} table.${tableClass} { overflow: visible; }
            .${namespace} img { max-inline-size: 100%; max-block-size: ${pageHeight - 12}px; }
            .${namespace} a.${markerClass} {
                display: inline !important; font-size: 1px !important; line-height: 1 !important;
                color: transparent !important; background: none !important; text-decoration: none !important;
                padding: 0 !important; margin: 0 !important; border: 0 !important;
            }
            .${namespace} a.${markerClass}::before, .${namespace} a.${markerClass}::after {
                content: none !important;
            }
            @page { size: auto !important; }
            @media print {
                .${namespace} table.${tableClass} { break-inside: avoid !important; }
                .${namespace} .${partClass} { break-before: page !important; }
            }
        `;
        document.head.append(stylesheet);

        // Lazy HTML images can otherwise remain unrequested in the offscreen page. The custom
        // scheme handler, content rules and CSP remain in force when WebKit decodes them.
        const images = [...document.images].filter(img =>
            img.currentSrc || img.getAttribute('src') || img.getAttribute('srcset') || img.closest('picture')
        );
        if (images.length > 2_048) return failure('limit');
        for (const image of images) image.loading = 'eager';
        let timer;
        const imageResult = await Promise.race([
            Promise.allSettled(images.map(image => image.decode())),
            new Promise(resolve => { timer = setTimeout(() => resolve(null), 8_000); }),
        ]);
        clearTimeout(timer);
        if (!imageResult) return failure('assetsPending');
        const missingImages = imageResult.filter(result => result.status === 'rejected').length;

        function isVisible(element) {
            return element.getClientRects().length > 0 && getComputedStyle(element).visibility === 'visible';
        }

        const ids = new Set([...document.querySelectorAll('[id]')].map(element => element.id));
        for (const anchor of document.querySelectorAll('a[name]')) ids.add(anchor.name);
        const suffixes = new Map();
        const segmenter = new Intl.Segmenter(undefined, {granularity: 'grapheme'});
        function slug(text) {
            let stem = '';
            for (const {segment} of segmenter.segment(text.toLowerCase())) {
                if (/^\s+$/u.test(segment)) stem += '-';
                else if (/^[\p{L}\p{N}_-]/u.test(segment)) stem += segment;
            }
            const base = stem || 'section';
            let fragment = base;
            let suffix = suffixes.get(base) || 1;
            while (ids.has(fragment)) fragment = base + '-' + suffix++;
            suffixes.set(base, suffix);
            ids.add(fragment);
            return fragment;
        }

        function headingTitle(node) {
            if (node.nodeType === Node.TEXT_NODE) return node.data;
            if (node instanceof HTMLImageElement) return node.alt;
            if (node instanceof HTMLBRElement) return ' ';
            return Array.from(node.childNodes, headingTitle).join('');
        }

        const headings = [];
        const isMarkdown = document.body.classList.contains('markdown');
        for (const heading of document.querySelectorAll('h1,h2,h3,h4,h5,h6')) {
            const title = headingTitle(heading).replace(/\s+/gu, ' ').trim();
            if (isMarkdown && !heading.id) heading.id = slug(title);
            if (!title || !isVisible(heading)) continue;
            if (headings.length === headingLimit) return failure('limit');
            const marker = document.createElement('a');
            marker.className = markerClass;
            marker.href = markerBase + '/' + headings.length;
            marker.setAttribute('aria-hidden', 'true');
            marker.textContent = '\u00a0';
            heading.append(marker);
            headings.push({title, level: Number(heading.tagName.slice(1))});
        }

        // Give WebKit an explicit same-document destination. Existing IDs and legacy named
        // anchors keep their meaning. Links to other local files are never made portable here.
        const page = new URL(document.URL);
        page.hash = '';
        const namedAnchors = new Map();
        for (const anchor of document.querySelectorAll('a[name]')) {
            if (!namedAnchors.has(anchor.name)) namedAnchors.set(anchor.name, anchor);
        }
        for (const anchor of document.querySelectorAll('a[href]')) {
            if (!URL.canParse(anchor.href, page)) continue;
            const target = new URL(anchor.href, page);
            const hasFragment = target.href.includes('#');
            const fragment = target.hash.slice(1);
            target.hash = '';
            if (!hasFragment || target.href !== page.href || !isVisible(anchor)) continue;
            let name = fragment;
            try { name = decodeURIComponent(fragment); } catch {}
            if (!name || (name.toLowerCase() === 'top' && !ids.has(name))) {
                if (!root.id) root.id = namespace + '-top';
                name = root.id;
            } else if (!document.getElementById(name) && !namedAnchors.has(name)) {
                return failure('internalLink');
            }
            anchor.setAttribute('href', '#' + encodeURIComponent(name));
        }

        function withoutDuplicateTargets(element) {
            element.removeAttribute('id');
            element.removeAttribute('name');
            for (const child of element.querySelectorAll('[id],a[name]')) {
                child.removeAttribute('id');
                if (child.tagName === 'A') child.removeAttribute('name');
            }
            return element;
        }

        function canBreakBeforeTable(table) {
            for (let parent = table.parentElement; parent; parent = parent.parentElement) {
                const style = getComputedStyle(parent);
                if (/flex|grid/.test(style.display) || /absolute|fixed/.test(style.position))
                    return false;
            }
            return true;
        }

        const tables = [...document.querySelectorAll('table')].filter(isVisible);
        // Leave room for native WebKit's pagination rounding and the table's block margins.
        const usableHeight = pageHeight - 44;
        const fitsHorizontally = table => {
            const bounds = table.getBoundingClientRect();
            return bounds.left >= -1 && bounds.right <= pageWidth + 1 && table.scrollWidth <= table.clientWidth + 1;
        };
        let measuredParts = 0;
        for (const table of tables) {
            table.classList.add(tableClass);
            const bounds = table.getBoundingClientRect();
            if (!fitsHorizontally(table)) return failure('table');
            if (bounds.height <= usableHeight) continue;

            // A table that fits on one page stays together. Split a long table only if a
            // boundary between its body rows preserves the original cell hierarchy.
            if (!canBreakBeforeTable(table) || table.parentElement.closest('table') || table.querySelector('table') ||
                table.querySelector('td[rowspan]:not([rowspan="1"]), th[rowspan]:not([rowspan="1"])') ||
                [...table.children].filter(child => child.tagName === 'THEAD').length > 1) return failure('table');

            const rows = [...table.tBodies].flatMap(body =>
                [...body.rows].map(row => ({row, body, height: row.getBoundingClientRect().height}))
            );
            const first = rows[0]?.row;
            if (!rows.length) return failure('table');
            const implicitHeader = !table.tHead && first.cells.length > 0 &&
                [...first.cells].every(cell => cell.tagName === 'TH');
            const bodyHeight = rows.reduce((total, entry) => total + entry.height, 0);
            // Reserve captions, headers, footers, borders and cell spacing. The caption and
            // footer themselves survive only in their original first and final parts.
            const furniture = Math.max(0, bounds.height - bodyHeight) + (implicitHeader ? rows[0].height : 0);
            if (implicitHeader) table.createTHead().append(rows.shift().row);
            const capacity = usableHeight - furniture;
            if (!rows.length || capacity <= 0) return failure('table');

            const previous = table.previousElementSibling;
            const heading = previous && /^H[1-6]$/.test(previous.tagName) && isVisible(previous) ? previous : null;
            const headingSpace = heading ? bounds.top - heading.getBoundingClientRect().top : 0;
            const firstPageInset = headingSpace + 56;
            const includeHeading = heading && rows[0].height + firstPageInset <= capacity;
            const parts = [[]];
            let height = includeHeading ? firstPageInset : 0;
            for (const entry of rows) {
                if (entry.height > capacity) return failure('table');
                if (parts[parts.length - 1].length && height + entry.height > capacity) {
                    parts.push([]);
                    height = 0;
                }
                parts[parts.length - 1].push(entry);
                height += entry.height;
            }
            measuredParts += parts.length;
            if (measuredParts > 2_000) return failure('limit');

            const originalBodies = [...table.tBodies];
            const originalParent = table.parentNode;
            const nextSibling = table.nextSibling;
            const footer = table.tFoot;
            if (includeHeading) {
                const section = document.createElement('div');
                section.className = partClass;
                heading.before(section);
                section.append(heading, table);
            } else {
                table.classList.add(partClass);
            }
            for (const [index, entries] of parts.entries()) {
                if (index === 0) continue;
                const continuation = withoutDuplicateTargets(table.cloneNode(false));
                continuation.classList.add(partClass);
                for (const group of [...table.children].filter(child => child.tagName === 'COLGROUP')) {
                    continuation.append(withoutDuplicateTargets(group.cloneNode(true)));
                }
                if (table.tHead) continuation.append(withoutDuplicateTargets(table.tHead.cloneNode(true)));
                const bodies = new Map();
                for (const entry of entries) {
                    if (!bodies.has(entry.body)) {
                        const body = withoutDuplicateTargets(entry.body.cloneNode(false));
                        continuation.append(body);
                        bodies.set(entry.body, body);
                    }
                    bodies.get(entry.body).append(entry.row);
                }
                if (footer && index === parts.length - 1) continuation.append(footer);
                originalParent.insertBefore(continuation, nextSibling);
                if (continuation.getBoundingClientRect().height > usableHeight || !fitsHorizontally(continuation))
                    return failure('table');
            }
            // Keep empty original bodies with IDs because they can be internal-link targets.
            for (const body of originalBodies) {
                if (!body.rows.length && !body.id) body.remove();
            }
            if (table.getBoundingClientRect().height > usableHeight || !fitsHorizontally(table)) return failure('table');
        }

        return output({headings, missingImages});
        """#
}
