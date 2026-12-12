// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
@testable import TextTankCore

enum TableReviewChecks {
    static func run(_ check: (Bool, String) -> Void) throws {
        func parse(_ text: String, _ separator: Character = ",", limits: PreviewLimits = .standard) throws
            -> DelimitedTable
        {
            guard case .parsed(let table) = DelimitedTable.parse(text, delimiter: separator, limits: limits)
            else { throw TableReview.Failure.incomplete }
            return table
        }
        func fails<T>(_ failure: TableReview.Failure, _ label: String, _ operation: () throws -> T) throws {
            do {
                _ = try operation()
                check(false, label)
            } catch let error as TableReview.Failure {
                check(error == failure, label)
            }
        }

        let tooLong = try parse(String(repeating: "x", count: 65537))
        try fails(.limit, "Reject oversized cells even when hidden") {
            try TableReview.build(tooLong, filter: "z", header: false, sorts: [])
        }
        let source = "ID,When,Detail,Input\r\n007,01/02/2026,\"a\r\nb\", =1+2\nBeta,2017-04-05,ok\n,Notes,just text,\n"
        let table = try parse(source)
        let view = try TableReview.build(table, filter: "", header: true, sorts: [])
        check(view.rows == [0, 1, 2, 3] && view.hiddenCount == 0, "No filter preserves every source row")
        check(
            view.riskCount == 5 && view.riskCounts == [.date: 2, .leadingZero: 2, .formula: 1, .multiline: 1],
            "Spreadsheet warnings count cells once and each reason separately")
        check(
            view.samples.first?.value == "007" && view.samples.first?.row == 1 && view.samples.first?.column == 0,
            "Samples refer to the source cell")
        let plain = try view.export(table, literal: false)
        let plainTable = try parse(plain, "\t")
        check(
            plainTable.rows == table.rows && plainTable.cellCount(inRow: 2) == 3,
            "TSV keeps ragged rows, empty trailing fields and embedded CRLF")
        let literal = try parse(view.export(table, literal: true), "\t")
        check(
            literal.row(1) == ["'007", "'01/02/2026", "'a\r\nb", "' =1+2"] && literal.row(3) == table.row(3),
            "Literal TSV prefixes only warned cells, exactly once")
        for useLiteral in [false, true] {
            let projected = (0..<table.columnCount).map {
                TableReview.exportValue(table.cell(row: 1, column: $0), literal: useLiteral)
            }
            check(
                projected == (useLiteral ? literal : plainTable).row(1),
                "Preview cell values match decoded TSV in literal mode \(useLiteral)")
        }
        let sample = try parse("a,\"x\"\"\u{301}\tb\",\u{feff}@foo\n\n\n")
        let sampled = try TableReview.build(sample, filter: "", header: false, sorts: [])
        let recovered = try parse(sampled.export(sample, literal: false), "\t")
        check(
            recovered.rows == sample.rows && sampled.riskCounts[.formula] == 1,
            "Combining accents beside quotes, tabs, BOM prefix and single empty records survive export")
        let filtered = try TableReview.build(table, filter: "bETA", header: true, sorts: [])
        check(
            filtered.rows == [0, 2] && filtered.hiddenCount == 2 && filtered.riskCount == 1,
            "Filter across cells keeps a pinned header and excludes hidden risks")
        let visible = try filtered.export(table, literal: false)
        check(visible == "ID\tWhen\tDetail\tInput\nBeta\t2017-04-05\tok", "Only visible records are exported")
        let none = try TableReview.build(table, filter: "missing", header: false, sorts: [])
        check(
            none.rows.isEmpty && none.hiddenCount == table.rowCount && none.riskCount == 0,
            "A filter without matches never falls back to all records")
        let first = TableReview.Sort(column: 0, numeric: true, descending: false)
        let second = TableReview.Sort(column: 1, numeric: false, descending: true)
        let numbers = try parse(
            "n,key\n2,A\n02,z\n+2.0,a\n-0.100,b\n-.2,d\n-0,x\n.005,y\n10,c\n,empty\ncat,f\n9007199254740993,B\n9007199254740992,B"
        )
        let ordered = try TableReview.build(numbers, filter: "", header: true, sorts: [first, second])
        check(
            ordered.rows == [0, 5, 4, 6, 7, 2, 1, 3, 8, 12, 11, 10, 9],
            "Numeric order preserves precise integers, fractions, equal keys, non-numbers and blanks")
        let reversed = try TableReview.build(
            numbers, filter: "", header: true,
            sorts: [.init(column: 0, numeric: true, descending: true)])
        check(
            reversed.rows == [0, 11, 12, 8, 1, 2, 3, 7, 6, 4, 5, 10, 9],
            "Descending numeric order keeps non-numbers and empty fields last")
        let csv = "\u{feff}n,v\r\n20,\"東京, X\"\n3,\"q\r\nr\"\r3,b"
        let csvTable = try parse(csv)
        let sorted = try TableReview.build(csvTable, filter: "", header: true, sorts: [first, second])
        let changed = try sorted.sortedSource(Data(csv.utf8), table: csvTable)
        check(
            changed.utf8.elementsEqual("\u{feff}n,v\r\n3,\"q\r\nr\"\n3,b\r20,\"東京, X\"".utf8),
            "Sort moves unmodified CSV records and retains BOM, mixed terminators and final EOF")
        let tsv = "id\tvalue\n3\t😀\n2\t\"a\tb\"\n"
        let parsedTSV = try parse(tsv, "\t")
        let sortedTSV = try TableReview.build(parsedTSV, filter: "", header: true, sorts: [first])
        var slice = Data([42])
        slice.append(contentsOf: tsv.utf8)
        let moved = try sortedTSV.sortedSource(slice.dropFirst(), table: parsedTSV)
        check(moved == "id\tvalue\n2\t\"a\tb\"\n3\t😀\n", "TSV Data slices preserve embedded tabs and final newline")
        let filteredSort = try TableReview.build(csvTable, filter: "3", header: true, sorts: [first])
        try fails(.unsafeRewrite, "Reject applying a partial projection") {
            try filteredSort.sortedSource(Data(csv.utf8), table: csvTable)
        }
        try fails(.stale, "Reject identical-width source changes before applying") {
            try sorted.sortedSource(Data(csv.replacingOccurrences(of: "20", with: "21").utf8), table: csvTable)
        }
        try fails(.stale, "Reject an unrelated export snapshot") { try sorted.export(table, literal: true) }
        let blank = try parse("\nA")
        let blankView = try TableReview.build(blank, filter: "", header: false, sorts: [first])
        try fails(.unsafeRewrite, "Never drop an empty record moved to an unterminated final line") {
            try blankView.sortedSource(Data("\nA".utf8), table: blank)
        }
        try fails(.invalidSort, "Reject repeated sort columns") {
            try TableReview.build(table, filter: "", header: true, sorts: [first, first])
        }
        try fails(.invalidSort, "Reject negative column indices") {
            try TableReview.build(
                table, filter: "", header: true, sorts: [.init(column: -1, numeric: false, descending: false)])
        }
        try fails(.incomplete, "Reject invalid CSV quoting") {
            try TableReview.build(parse("\"abc"), filter: "", header: false, sorts: [])
        }
        var limits = PreviewLimits.standard
        limits.delimitedMaxRows = 1
        try fails(.incomplete, "Reject truncated previews before export") {
            try TableReview.build(parse(source, limits: limits), filter: "", header: true, sorts: [])
        }
        try fails(.limit, "Bound filters by UTF-16 length") {
            try TableReview.build(table, filter: String(repeating: "🙂", count: 129), header: false, sorts: [])
        }
    }
}
