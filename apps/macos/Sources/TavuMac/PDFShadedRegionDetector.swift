import CoreGraphics
import Foundation

/// Finds semantic sidebars from a broad, nearly uniform non-paper background
/// enclosing several OCR lines. No publisher colours, labels, or vocabulary are
/// involved, so the same rule works for boxes in unrelated books.
struct PDFShadedRegionDetector {
    func detect(in image: CGImage, lines: [OCRLine]) -> [CGRect] {
        guard let pixels = PDFPixelBuffer(image) else { return [] }
        let columns = 48, rows = 64
        var pageSamples: [UInt8] = []
        let pageStep = max(4, min(image.width, image.height) / 90)
        for y in stride(from: 0, to: image.height, by: pageStep) {
            for x in stride(from: 0, to: image.width, by: pageStep) {
                pageSamples.append(pixels.luminance(x: x, y: y))
            }
        }
        pageSamples.sort()
        let paper = Double(pageSamples.isEmpty ? 255 : pageSamples[Int(Double(pageSamples.count - 1) * 0.88)])
        var shaded = [Bool](repeating: false, count: columns * rows)
        for row in 0..<rows {
            for column in 0..<columns {
                let x0 = column * image.width / columns
                let x1 = max(x0 + 1, (column + 1) * image.width / columns)
                let y0 = row * image.height / rows
                let y1 = max(y0 + 1, (row + 1) * image.height / rows)
                var medium = 0, dark = 0, samples = 0, total = 0
                let step = max(2, min(x1 - x0, y1 - y0) / 5)
                for y in stride(from: y0, to: y1, by: step) {
                    for x in stride(from: x0, to: x1, by: step) {
                        let value = pixels.luminance(x: x, y: y)
                        samples += 1
                        total += Int(value)
                        if value >= 165 && value <= 244 { medium += 1 }
                        if value < 145 { dark += 1 }
                    }
                }
                let count = Double(max(1, samples))
                let mean = Double(total) / count
                shaded[row * columns + column] = mean <= paper - 14
                    && Double(medium) / count >= 0.62
                    && Double(dark) / count < 0.20
            }
        }

        var seen = [Bool](repeating: false, count: shaded.count)
        var boxes: [CGRect] = []
        for origin in shaded.indices where shaded[origin] && !seen[origin] {
            var queue = [origin], cursor = 0, cells: [Int] = []
            seen[origin] = true
            while cursor < queue.count {
                let index = queue[cursor]; cursor += 1; cells.append(index)
                let x = index % columns, y = index / columns
                for (nx, ny) in [(x - 1, y), (x + 1, y), (x, y - 1), (x, y + 1)]
                    where nx >= 0 && nx < columns && ny >= 0 && ny < rows {
                    let next = ny * columns + nx
                    if shaded[next] && !seen[next] { seen[next] = true; queue.append(next) }
                }
            }
            guard cells.count >= 10 else { continue }
            let xs = cells.map { $0 % columns }, ys = cells.map { $0 / columns }
            guard let minX = xs.min(), let maxX = xs.max(), let minY = ys.min(), let maxY = ys.max() else { continue }
            boxes.append(CGRect(
                x: CGFloat(minX) / CGFloat(columns),
                // Bitmap rows run from the visual top while PDF/Vision boxes
                // use a bottom-left origin.
                y: 1 - CGFloat(maxY + 1) / CGFloat(rows),
                width: CGFloat(maxX - minX + 1) / CGFloat(columns),
                height: CGFloat(maxY - minY + 1) / CGFloat(rows)
            ))
        }

        var merged: [CGRect] = []
        for box in boxes.sorted(by: { $0.maxY > $1.maxY }) {
            if let index = merged.firstIndex(where: { candidate in
                let overlap = max(0, min(candidate.maxX, box.maxX) - max(candidate.minX, box.minX))
                    / max(0.000_001, min(candidate.width, box.width))
                let gap = max(0, max(candidate.minY, box.minY) - min(candidate.maxY, box.maxY))
                return overlap >= 0.72 && gap <= 0.035
            }) {
                merged[index] = merged[index].union(box)
            } else { merged.append(box) }
        }

        return merged.compactMap { raw in
            let box = raw.insetBy(dx: -0.008, dy: -0.008).intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
            let enclosed = lines.filter { box.insetBy(dx: -0.01, dy: -0.01).contains(CGPoint(x: $0.box.midX, y: $0.box.midY)) }
            let inside = backgroundLuminance(in: box, pixels: pixels, image: image)
            let outside = surroundingLuminance(of: box, pixels: pixels, image: image)
            guard box.width >= 0.24, box.height >= 0.07, box.area >= 0.025,
                  enclosed.count >= 2,
                  enclosed.contains(where: { $0.text.count >= 16 }),
                  outside - inside >= 12 else { return nil }
            return box
        }
    }

    private func surroundingLuminance(of box: CGRect, pixels: PDFPixelBuffer, image: CGImage) -> Double {
        let gap: CGFloat = 0.008, width: CGFloat = 0.028
        let strips = [
            CGRect(x: box.minX, y: box.maxY + gap, width: box.width, height: width),
            CGRect(x: box.minX, y: box.minY - gap - width, width: box.width, height: width),
            CGRect(x: box.minX - gap - width, y: box.minY, width: width, height: box.height),
            CGRect(x: box.maxX + gap, y: box.minY, width: width, height: box.height),
        ].map { $0.intersection(CGRect(x: 0, y: 0, width: 1, height: 1)) }
            .filter { !$0.isNull && $0.area > 0.001 }
        let values = strips.map { backgroundLuminance(in: $0, pixels: pixels, image: image) }
        return values.isEmpty ? 255 : values.reduce(0, +) / Double(values.count)
    }

    /// A high percentile estimates the paper/background colour while ignoring
    /// dark glyph strokes inside the sampled area.
    private func backgroundLuminance(in box: CGRect, pixels: PDFPixelBuffer, image: CGImage) -> Double {
        let pixelBox = CGRect(
            x: box.minX * CGFloat(image.width),
            y: (1 - box.maxY) * CGFloat(image.height),
            width: box.width * CGFloat(image.width),
            height: box.height * CGFloat(image.height)
        ).integral.intersection(CGRect(x: 0, y: 0, width: CGFloat(image.width), height: CGFloat(image.height)))
        guard !pixelBox.isNull else { return 255 }
        let step = max(3, Int(min(pixelBox.width, pixelBox.height)) / 35)
        var values: [UInt8] = []
        for y in stride(from: Int(pixelBox.minY), to: Int(pixelBox.maxY), by: step) {
            for x in stride(from: Int(pixelBox.minX), to: Int(pixelBox.maxX), by: step) {
                values.append(pixels.luminance(x: x, y: y))
            }
        }
        values.sort()
        return Double(values.isEmpty ? 255 : values[Int(Double(values.count - 1) * 0.70)])
    }
}
