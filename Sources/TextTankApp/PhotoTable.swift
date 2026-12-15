// SPDX-License-Identifier: GPL-3.0-or-later
import CoreGraphics
import Foundation
import TextTankCore
import Vision
import os

/// Vision owns layout recognition. A missing cell stays in its original column.
/// DS-90, 97, 100, 107. No numeric conversion or guessed whitespace delimiters.
struct PhotoTable: Sendable {
    struct Cell: Sendable {
        let original: String
        let uncertain: Bool
        var correction: String?
        var value: String { correction ?? original }
    }
    enum Failure: LocalizedError {
        case structure, text
        var errorDescription: String? {
            switch self {
            case .structure:
                Strings.text(
                    "photoTable.structure",
                    "Choose a clear photo of one table with 2–12 columns, 2–40 rows and no merged cells.")
            case .text:
                Strings.text(
                    "photoTable.invalid",
                    "Use one line per cell without tabs. Keep each cell within 1,024 bytes and the table within 64 KiB."
                )
            }
        }
    }
    let image: CGImage
    var rows: [[Cell]]
    private static let busy = OSAllocatedUnfairLock(initialState: false)

    @concurrent static func read(_ url: URL) async throws -> Self {
        try Task.checkCancellation()
        guard
            busy.withLock({ active in
                guard !active else { return false }
                active = true
                return true
            })
        else { throw ScreenshotRecognition.Failure.busy }
        defer { busy.withLock { $0 = false } }
        let image = try autoreleasepool { try ScreenshotRecognition.decode(ScreenshotRecognition.load(url)) }
        try Task.checkCancellation()
        var request = RecognizeDocumentsRequest()
        request.textRecognitionOptions.useLanguageCorrection = false
        request.textRecognitionOptions.automaticallyDetectLanguage = true
        request.barcodeDetectionOptions.enabled = false
        let documents: [DocumentObservation]
        do { documents = try await request.perform(on: image) } catch {
            throw ScreenshotRecognition.Failure.recognition
        }
        try Task.checkCancellation()
        guard documents.count == 1, let tables = documents.first?.document.tables, tables.count == 1,
            let table = tables.first
        else { throw Failure.structure }
        return try extract(image, height: table.rows.count, width: table.columns.count) { r, c in
            guard let cell = table.cell(row: r, col: c) else { return nil }
            guard cell.rowRange == r...r, cell.columnRange == c...c else { throw Failure.structure }
            let text = cell.content.text
            let confidence = text.lines.compactMap { $0.topCandidates(1).first?.confidence }.min() ?? 0
            return (text.transcript, confidence)
        }
    }

    static func extract(_ image: CGImage, height: Int, width: Int, cell: (Int, Int) throws -> (String, Float)?) throws
        -> Self
    {
        guard (2...40).contains(height), (2...12).contains(width) else { throw Failure.structure }
        var total = 0
        let rows = try (0..<height).map { r in
            try (0..<width).map { c in
                try Task.checkCancellation()
                let (value, confidence) = try cell(r, c) ?? ("", 0)
                try validate(value)
                total += value.utf8.count + 1
                guard total <= ScreenshotRecognition.maximumTextBytes else { throw Failure.text }
                let suspect =
                    value.trimmingCharacters(in: .whitespaces).isEmpty || !(0.9...1).contains(confidence)
                    || value.contains(where: { $0.isNumber })
                return Cell(original: value, uncertain: suspect)
            }
        }
        return Self(image: image, rows: rows)
    }

    static func validate(_ text: String) throws {
        guard text.utf8.count <= 1024,
            text.rangeOfCharacter(from: CharacterSet.controlCharacters.union(.newlines)) == nil
        else { throw Failure.text }
    }

    mutating func correct(row: Int, column: Int, value: String) throws {
        try Self.validate(value)
        let current = rows.reduce(0) { sum, row in sum + row.reduce(0) { $0 + $1.value.utf8.count + 1 } }
        guard current - rows[row][column].value.utf8.count + value.utf8.count <= ScreenshotRecognition.maximumTextBytes
        else { throw Failure.text }
        rows[row][column].correction = value
    }

    func output(markdown: Bool, header: Bool, newline: String) throws -> String {
        var total = 0
        let lines = try rows.map { row in
            try row.map { cell in
                let value = cell.value
                try Self.validate(value)
                total += value.utf8.count + 1
                guard total <= ScreenshotRecognition.maximumTextBytes else { throw Failure.text }
                // TSV quoting is byte-oriented, including quotes in composed characters.
                guard value.utf8.contains(34) else { return value }
                var field: [UInt8] = [34]
                for byte in value.utf8 {
                    if byte == 34 { field.append(byte) }
                    field.append(byte)
                }
                field.append(34)
                return String(decoding: field, as: UTF8.self)
            }.joined(separator: "\t")
        }
        if !markdown {
            let result = lines.joined(separator: newline)
            guard result.utf8.count <= ScreenshotRecognition.maximumTextBytes else { throw Failure.text }
            return result
        }
        guard
            let result = DelimitedTable.markdownTable(
                from: lines.joined(separator: "\n"), newline: newline, firstRowIsHeader: header),
            result.utf8.count <= ScreenshotRecognition.maximumTextBytes
        else { throw Failure.text }
        return result
    }
}
