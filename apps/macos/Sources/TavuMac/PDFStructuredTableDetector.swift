import CoreGraphics
import Foundation

struct PDFStructuredTable {
    let rows: [[String]]
    let hasHeader: Bool
    let box: CGRect
}

/// Converts only high-confidence, regularly aligned OCR grids into semantic
/// HTML tables. Ambiguous layouts remain prose or a table image.
struct PDFStructuredTableDetector {
    func detect(in lines: [OCRLine]) -> [PDFStructuredTable] {
        let visualRows = groupedRows(lines).filter { (2...8).contains($0.count) }
        guard visualRows.count >= 3 else { return [] }
        var output: [PDFStructuredTable] = []
        var start = 0
        while start < visualRows.count {
            var end = start + 1
            while end < visualRows.count,
                  visualRows[end].count == visualRows[start].count,
                  verticalGap(visualRows[end - 1], visualRows[end]) < 0.075 {
                end += 1
            }
            if end - start >= 3, let table = makeTable(Array(visualRows[start..<end])) { output.append(table) }
            start = max(end, start + 1)
        }
        return output
    }

    private func groupedRows(_ lines: [OCRLine]) -> [[OCRLine]] {
        var rows: [[OCRLine]] = []
        for line in lines.sorted(by: { $0.box.midY > $1.box.midY }) {
            if let index = rows.firstIndex(where: { row in
                guard let first = row.first else { return false }
                return abs(first.box.midY - line.box.midY) <= max(first.box.height, line.box.height) * 0.55
            }) { rows[index].append(line) } else { rows.append([line]) }
        }
        return rows.map { $0.sorted { $0.box.minX < $1.box.minX } }
    }

    private func makeTable(_ rows: [[OCRLine]]) -> PDFStructuredTable? {
        let columns = rows[0].count
        for column in 0..<columns {
            let starts = rows.map { $0[column].box.minX }
            guard (starts.max() ?? 1) - (starts.min() ?? 0) <= 0.045 else { return nil }
        }
        for row in rows {
            for index in 1..<row.count {
                guard row[index].box.minX - row[index - 1].box.maxX >= 0.018 else { return nil }
            }
        }
        let cells = rows.flatMap { $0 }
        let box = cells.dropFirst().reduce(cells[0].box) { $0.union($1.box) }
        guard box.width >= 0.35,
              cells.allSatisfy({ $0.text.count <= 70 }),
              Double(cells.map(\.text.count).reduce(0, +)) / Double(cells.count) <= 38 else { return nil }
        let bodyHeight = rows.dropFirst().flatMap { $0 }.map(\.box.height).sorted()
        let medianBodyHeight = bodyHeight[bodyHeight.count / 2]
        let headerHeight = rows[0].map(\.box.height).reduce(0, +) / CGFloat(columns)
        let hasHeader = headerHeight >= medianBodyHeight * 1.12 || rows[0].allSatisfy { looksLikeLabel($0.text) }
        let numericCells = cells.filter { $0.text.range(of: #"\d"#, options: .regularExpression) != nil }.count
        // Parallel columns in an index or table of contents align visually but
        // are independent reading streams, not rows of one data table.
        let navigationCells = cells.filter { cell in
            cell.text.range(
                of: #"(?:,{1}\s*\d{1,4}(?:\s*[-–—,]\s*\d{1,4})*|\.{2,}\s*[ivxlcdm\d]+)\.?\s*$"#,
                options: [.regularExpression, .caseInsensitive]
            ) != nil
        }.count
        guard Double(navigationCells) / Double(cells.count) < 0.34 else { return nil }
        guard columns >= 3 || hasHeader || Double(numericCells) / Double(cells.count) >= 0.25 else { return nil }
        return PDFStructuredTable(
            rows: rows.map { $0.map { $0.text.trimmingCharacters(in: .whitespacesAndNewlines) } },
            hasHeader: hasHeader,
            box: box
        )
    }

    private func verticalGap(_ upper: [OCRLine], _ lower: [OCRLine]) -> CGFloat {
        let upperBottom = upper.map(\.box.minY).min() ?? 0
        let lowerTop = lower.map(\.box.maxY).max() ?? 0
        return max(0, upperBottom - lowerTop)
    }

    private func looksLikeLabel(_ text: String) -> Bool {
        let words = text.split(separator: " ")
        return !words.isEmpty && words.count <= 5 && words.allSatisfy { word in
            word.first?.isUppercase == true || word.allSatisfy { !$0.isLetter || $0.isUppercase }
        }
    }
}
