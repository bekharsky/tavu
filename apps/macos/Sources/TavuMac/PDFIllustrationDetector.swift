import CoreGraphics
import Foundation
import Vision

struct DetectedPDFIllustration {
    let box: CGRect
    let data: Data
    let role: PDFMediaRole
}

enum PDFMediaRole { case figure, table, formula, icon }

struct PDFIllustrationDetector {
    func fullPagePlate(in image: CGImage) -> DetectedPDFIllustration? {
        guard let data = PDFImageCodec.jpeg(image, quality: 0.9) else { return nil }
        return .init(box: CGRect(x: 0, y: 0, width: 1, height: 1), data: data, role: .figure)
    }

    func detect(
        in image: CGImage,
        excluding textLines: [OCRLine],
        contentArea: CGRect = CGRect(x: 0.055, y: 0.06, width: 0.89, height: 0.88),
        excludingRegions: [CGRect] = []
    ) -> [DetectedPDFIllustration] {
        guard let pixels = PDFPixelBuffer(image) else { return [] }
        let cell = max(5, image.width / 170)
        let columns = Int(ceil(Double(image.width) / Double(cell)))
        let rows = Int(ceil(Double(image.height) / Double(cell)))
        var occupied = [Bool](repeating: false, count: columns * rows)

        for row in 0..<rows {
            for column in 0..<columns {
                let center = CGPoint(
                    x: (CGFloat(column) + 0.5) / CGFloat(columns),
                    // Pixel-buffer rows run from the visual top, while OCR and
                    // every public layout box use PDF/Vision bottom-left space.
                    y: 1 - (CGFloat(row) + 0.5) / CGFloat(rows)
                )
                guard contentArea.contains(center) else { continue }
                if textLines.contains(where: { expanded($0.box, by: 0.006).contains(center) }) { continue }
                let startX = column * cell, endX = min(image.width, startX + cell)
                let startY = row * cell, endY = min(image.height, startY + cell)
                var dark = 0, samples = 0
                for y in stride(from: startY, to: endY, by: 2) {
                    for x in stride(from: startX, to: endX, by: 2) {
                        samples += 1
                        if pixels.luminance(x: x, y: y) < 226 { dark += 1 }
                    }
                }
                occupied[row * columns + column] = Double(dark) / Double(max(1, samples)) > 0.025
            }
        }

        // Illustrations are clusters of edges and shading. Joining nearby cells
        // reconnects strokes that OCR masks cut through without reconnecting prose.
        occupied = dilated(occupied, columns: columns, rows: rows)
        let components = connectedComponents(occupied, columns: columns, rows: rows)
        let componentBoxes = components.compactMap { component -> CGRect? in
            guard component.count >= 4 else { return nil }
            let xs = component.map { $0 % columns }, ys = component.map { $0 / columns }
            guard let minX = xs.min(), let maxX = xs.max(), let minY = ys.min(), let maxY = ys.max() else { return nil }
            return CGRect(
                x: CGFloat(minX) / CGFloat(columns),
                y: 1 - CGFloat(maxY + 1) / CGFloat(rows),
                width: CGFloat(maxX - minX + 1) / CGFloat(columns),
                height: CGFloat(maxY - minY + 1) / CGFloat(rows)
            )
        }
        let rawBoxes = componentBoxes.compactMap { box -> CGRect? in
            let aspect = max(box.width / max(box.height, 0.0001), box.height / max(box.width, 0.0001))
            let inContent = box.intersection(contentArea).area / max(box.area, 0.000_001)
            let overlapsSemanticTextRegion = excludingRegions.contains {
                box.intersection($0).area / max(box.area, 0.000_001) >= 0.22
                    || $0.contains(CGPoint(x: box.midX, y: box.midY))
            }
            guard box.width >= 0.1, box.height >= 0.06, box.area >= 0.012, box.area < 0.72,
                  aspect < 9, inContent >= 0.94, !overlapsSemanticTextRegion else { return nil }
            let textCoverage = textLines.reduce(CGFloat(0)) { total, line in
                let overlap = box.intersection(line.box)
                return total + (overlap.isNull ? 0 : overlap.area)
            } / max(box.area, 0.000_001)
            let density = inkDensity(pixels, in: box)
            guard density >= 0.025, textCoverage < 0.45 else { return nil }
            return box
        }
        let marginCandidates = marginGraphicCandidates(pixels: pixels, lines: textLines)
        if ProcessInfo.processInfo.environment["TAVU_PDF_ICON_DIAGNOSTICS"] == "1" {
            for box in marginCandidates { print("PDFICONPROBE box=\(box)") }
        }
        let iconBoxes = repeatedCompactGraphics(
            componentBoxes + marginCandidates,
            pixels: pixels, lines: textLines,
            contentArea: contentArea, excludingRegions: excludingRegions,
            preferredBoxes: marginCandidates
        )

        // Empty regions are not evidence of an illustration: on scanned books
        // they are most often page frames, title-page ornament, or paper grain.
        // Only retain connected clusters of actual ink.
        let proposals = merge(rawBoxes)
        let detected = proposals.compactMap { proposal -> DetectedPDFIllustration? in
            let box = stripEdgeText(from: tighten(proposal, pixels: pixels), lines: textLines)
            let padded = expanded(box, x: 0.012, y: 0.014)
            let crop = CGRect(
                x: padded.minX * CGFloat(image.width),
                y: (1 - padded.maxY) * CGFloat(image.height),
                width: padded.width * CGFloat(image.width),
                height: padded.height * CGFloat(image.height)
            ).integral
            guard crop.width >= 100, crop.height >= 100,
                  let image = image.cropping(to: crop),
                  let data = PDFImageCodec.jpeg(image, quality: 0.86) else { return nil }
            return .init(box: padded, data: data, role: mediaRole(image) ?? .figure)
        }
        var unique: [DetectedPDFIllustration] = []
        for candidate in detected.sorted(by: { $0.box.area < $1.box.area }) {
            if !unique.contains(where: { candidate.box.overlapRatio(with: $0.box) > 0.55 || $0.box.overlapRatio(with: candidate.box) > 0.55 }) {
                unique.append(candidate)
            }
        }
        var combined: [CGRect] = []
        for candidate in unique.sorted(by: { $0.box.maxY > $1.box.maxY }) {
            if let index = combined.firstIndex(where: { nearby($0, candidate.box) }) {
                combined[index] = combined[index].union(candidate.box)
            } else { combined.append(candidate.box) }
        }
        let regular = combined.compactMap { box -> DetectedPDFIllustration? in
            let cleaned = stripEdgeText(from: box, lines: textLines)
            let overlapsSemanticTextRegion = excludingRegions.contains {
                cleaned.intersection($0).area / max(cleaned.area, 0.000_001) >= 0.18
                    || $0.contains(CGPoint(x: cleaned.midX, y: cleaned.midY))
            }
            // A page frame can surround a very large blank area and look like an
            // illustration after the whitespace fallback. Real figures have ink
            // inside their bounds; decorative borders concentrate it at the edge.
            guard !overlapsSemanticTextRegion,
                  interiorInkDensity(pixels, in: cleaned) >= 0.008,
                  luminanceDeviation(pixels, in: cleaned) >= 9 else { return nil }
            let crop = CGRect(
                x: cleaned.minX * CGFloat(image.width),
                y: (1 - cleaned.maxY) * CGFloat(image.height),
                width: cleaned.width * CGFloat(image.width),
                height: cleaned.height * CGFloat(image.height)
            ).integral
            guard crop.width >= 100, crop.height >= 100,
                  let cropped = image.cropping(to: crop) else { return nil }
            // Judge the candidate locally. Modern books routinely put photos,
            // diagrams and notation on prose-heavy pages, so page-level prose
            // is not evidence against an illustration. A candidate containing
            // several known long text lines is instead a shaded sidebar or a
            // body-text region and must remain reflowable text.
            let embeddedProse = textLines.filter { line in
                line.text.count >= 16
                    && line.box.width >= 0.16
                    && cleaned.intersection(line.box).area / max(line.box.area, 0.000_001) >= 0.72
            }
            let singleDisplayLineDominates = embeddedProse.count == 1
                && embeddedProse[0].text.split(whereSeparator: \.isWhitespace).count >= 5
                && embeddedProse[0].box.width >= cleaned.width * 0.48
                && inkDensity(pixels, in: cleaned) < 0.20
            guard embeddedProse.count < 2, !singleDisplayLineDominates,
                  !isLikelyDecorativeStrip(cleaned, pixels: pixels, lines: textLines) else { return nil }
            // Keep the full detected region. Saliency is good at locating a
            // subject in a photograph but routinely trims the edges of diagrams,
            // engraved grids, and technical drawings.
            guard let data = PDFImageCodec.jpeg(cropped, quality: 0.86) else { return nil }
            return .init(box: cleaned, data: data, role: mediaRole(cropped) ?? .figure)
        }
        let icons = iconBoxes.compactMap { box -> DetectedPDFIllustration? in
            let padded = expanded(tighten(box, pixels: pixels), x: 0.006, y: 0.006)
            let crop = CGRect(
                x: padded.minX * CGFloat(image.width),
                y: (1 - padded.maxY) * CGFloat(image.height),
                width: padded.width * CGFloat(image.width),
                height: padded.height * CGFloat(image.height)
            ).integral
            guard crop.width >= 48, crop.height >= 48,
                  let cropped = image.cropping(to: crop),
                  let data = PDFImageCodec.jpeg(cropped, quality: 0.90) else { return nil }
            return .init(box: padded, data: data, role: .icon)
        }
        return (regular + icons).sorted { $0.box.maxY > $1.box.maxY }
    }

    /// Small meaningful glyphs are easily mistaken for dust when considered in
    /// isolation. A run of similarly sized compact graphics in one margin rail,
    /// each beside ordinary prose, is instead strong page-layout evidence for
    /// semantic icons (warnings, tips, exercises, speakers, and the like).
    /// The rule uses only geometry and repetition, never publisher artwork or
    /// section wording.
    private func repeatedCompactGraphics(
        _ boxes: [CGRect], pixels: PDFPixelBuffer, lines: [OCRLine],
        contentArea: CGRect, excludingRegions: [CGRect], preferredBoxes: [CGRect]
    ) -> [CGRect] {
        let compact = boxes.filter { box in
            let aspect = max(box.width / max(box.height, 0.0001), box.height / max(box.width, 0.0001))
            let inContent = box.intersection(contentArea).area / max(box.area, 0.000_001)
            let overlapsText = lines.contains {
                box.intersection($0.box).area / max(box.area, 0.000_001) >= 0.12
                    || $0.box.contains(CGPoint(x: box.midX, y: box.midY))
            }
            let excluded = excludingRegions.contains {
                box.intersection($0).area / max(box.area, 0.000_001) >= 0.20
            }
            return box.width >= 0.022 && box.width <= 0.13
                && box.height >= 0.025 && box.height <= 0.13
                && box.area >= 0.0008 && box.area < 0.016
                && aspect <= 2.6 && inContent >= 0.90
                && !overlapsText && !excluded
                && inkDensity(pixels, in: box) >= 0.055
                && luminanceDeviation(pixels, in: box) >= 16
        }
        if ProcessInfo.processInfo.environment["TAVU_PDF_ICON_DIAGNOSTICS"] == "1" {
            for box in compact { print("PDFICONCOMPACT preferred=\(preferredBoxes.contains(box)) box=\(box)") }
        }

        var accepted: [CGRect] = []
        for seed in compact {
            let rail = compact.filter { candidate in
                let widthRatio = candidate.width / max(seed.width, 0.0001)
                let heightRatio = candidate.height / max(seed.height, 0.0001)
                let hasNeighbouringProse = lines.contains { line in
                    let verticalOverlap = max(0, min(candidate.maxY, line.box.maxY) - max(candidate.minY, line.box.minY))
                    let horizontalGap = max(0, max(candidate.minX, line.box.minX) - min(candidate.maxX, line.box.maxX))
                    return line.text.count >= 18
                        && verticalOverlap >= min(candidate.height, line.box.height) * 0.25
                        && horizontalGap <= 0.12
                }
                return abs(candidate.midX - seed.midX) <= 0.035
                    && widthRatio >= 0.45 && widthRatio <= 2.2
                    && heightRatio >= 0.45 && heightRatio <= 2.2
                    && hasNeighbouringProse
            }
            let verticalSpan = (rail.map(\.maxY).max() ?? 0) - (rail.map(\.minY).min() ?? 0)
            if rail.count >= 3 && verticalSpan >= 0.16 { accepted.append(contentsOf: rail) }
        }
        if ProcessInfo.processInfo.environment["TAVU_PDF_ICON_DIAGNOSTICS"] == "1" {
            for box in accepted { print("PDFICONACCEPTED preferred=\(preferredBoxes.contains(box)) box=\(box)") }
        }
        var unique: [CGRect] = []
        // Margin probes are deliberately tight around the graphic beside a
        // paragraph. Coarse connected components can overlap the same icon but
        // also absorb a label, a caption above it, or part of the next icon.
        // Prefer the smallest overlapping candidate so repeated callout icons
        // do not become tall composite crops.
        let preferred = { (box: CGRect) in
            preferredBoxes.contains { candidate in
                candidate.intersection(box).area / max(0.000_001, min(candidate.area, box.area)) >= 0.92
            }
        }
        for box in accepted.sorted(by: { lhs, rhs in
            if preferred(lhs) != preferred(rhs) { return preferred(lhs) }
            return lhs.area == rhs.area ? lhs.maxY > rhs.maxY : lhs.area < rhs.area
        }) where !unique.contains(where: { existing in
            let overlap = existing.intersection(box)
            return !overlap.isNull && overlap.area / max(0.000_001, min(existing.area, box.area)) >= 0.55
        }) {
            unique.append(box)
        }
        if ProcessInfo.processInfo.environment["TAVU_PDF_ICON_DIAGNOSTICS"] == "1" {
            for box in unique { print("PDFICONSELECTED preferred=\(preferredBoxes.contains(box)) box=\(box)") }
        }
        return unique.sorted { $0.maxY > $1.maxY }
    }

    /// Probe the narrow gutter beside paragraph starts. Vector or pale-coloured
    /// icons can be too sparse to form a component in the coarse page grid, but
    /// their local contrast is still clear in a small raster window. Repetition
    /// is validated separately, so an isolated ornament is not promoted.
    private func marginGraphicCandidates(pixels: PDFPixelBuffer, lines: [OCRLine]) -> [CGRect] {
        let ordered = lines.sorted { $0.box.midY > $1.box.midY }
        let paragraphStarts = ordered.enumerated().compactMap { index, line -> OCRLine? in
            let text = line.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard text.count >= 18, line.box.minX >= 0.16 else { return nil }
            let previous = index > 0 ? ordered[index - 1] : nil
            let startsParagraph = previous == nil
                || (previous!.box.minY - line.box.maxY) >= 0.014
                || abs(previous!.box.minX - line.box.minX) >= 0.045
            return startsParagraph ? line : nil
        }

        var result: [CGRect] = []
        for line in paragraphStarts {
            // Search a generous vertical neighbourhood, then select one local
            // connected graphic nearest the paragraph anchor. Cropping the
            // whole neighbourhood used to join a label, the bottom of the icon
            // above, and the top of the icon below into one composite image.
            let upper = min(0.94, line.box.midY + 0.075)
            let lower = max(0.06, line.box.midY - 0.075)
            let search = CGRect(
                x: max(0.055, line.box.minX - 0.145),
                y: lower,
                width: min(0.13, line.box.minX - max(0.055, line.box.minX - 0.145) - 0.010),
                height: upper - lower
            )
            guard search.width >= 0.05 else { continue }
            guard let candidate = compactGraphic(in: search, near: line.box.midY, pixels: pixels) else { continue }
            guard candidate.width >= 0.022, candidate.height >= 0.025,
                  inkDensity(pixels, in: candidate) >= 0.035,
                  luminanceDeviation(pixels, in: candidate) >= 12 else { continue }
            result.append(candidate)
        }
        return result
    }

    /// Finds one compact connected ink component inside a margin probe. This
    /// deliberately works below the page detector's coarse grid: outlined or
    /// pale-coloured icons often contain little dark ink, while their captions
    /// consist of several shallow letter components. Geometry therefore keeps
    /// the near-square artwork and rejects the neighbouring label without any
    /// knowledge of a publisher's icon names or colours.
    private func compactGraphic(in search: CGRect, near anchorY: CGFloat, pixels: PDFPixelBuffer) -> CGRect? {
        let bounds = pixelBounds(for: search, pixels: pixels)
        let cell = max(2, min(5, pixels.width / 420))
        let columns = max(1, Int(ceil(Double(bounds.maxX - bounds.minX) / Double(cell))))
        let rows = max(1, Int(ceil(Double(bounds.maxY - bounds.minY) / Double(cell))))
        var occupied = [Bool](repeating: false, count: columns * rows)

        for row in 0..<rows {
            for column in 0..<columns {
                let startX = bounds.minX + column * cell
                let endX = min(bounds.maxX, startX + cell)
                let startY = bounds.minY + row * cell
                let endY = min(bounds.maxY, startY + cell)
                var ink = 0, samples = 0
                for y in startY..<endY {
                    for x in startX..<endX {
                        samples += 1
                        if pixels.luminance(x: x, y: y) < 225 { ink += 1 }
                    }
                }
                occupied[row * columns + column] = Double(ink) / Double(max(1, samples)) >= 0.035
            }
        }

        // A single dilation reconnects anti-aliased outlines without merging a
        // shallow word below the artwork into the graphic itself.
        occupied = dilated(occupied, columns: columns, rows: rows)
        let candidates = connectedComponents(occupied, columns: columns, rows: rows).compactMap { component -> CGRect? in
            guard component.count >= 5 else { return nil }
            let xs = component.map { $0 % columns }, ys = component.map { $0 / columns }
            guard let minX = xs.min(), let maxX = xs.max(), let minY = ys.min(), let maxY = ys.max() else { return nil }
            let left = bounds.minX + minX * cell
            let right = min(bounds.maxX, bounds.minX + (maxX + 1) * cell)
            let top = bounds.minY + minY * cell
            let bottom = min(bounds.maxY, bounds.minY + (maxY + 1) * cell)
            let box = CGRect(
                x: CGFloat(left) / CGFloat(pixels.width),
                y: 1 - CGFloat(bottom) / CGFloat(pixels.height),
                width: CGFloat(right - left) / CGFloat(pixels.width),
                height: CGFloat(bottom - top) / CGFloat(pixels.height)
            )
            let aspect = max(box.width / max(box.height, 0.0001), box.height / max(box.width, 0.0001))
            guard box.width >= 0.018, box.width <= 0.12,
                  box.height >= 0.018, box.height <= 0.12,
                  box.area >= 0.00045, aspect <= 2.25 else { return nil }
            return box
        }

        let anchored = candidates.filter { abs($0.midY - anchorY) <= 0.048 }
        guard let artwork = anchored.max(by: { lhs, rhs in
            func score(_ box: CGRect) -> CGFloat {
                let aspect = max(box.width / max(box.height, 0.0001), box.height / max(box.width, 0.0001))
                let proximity = max(0.15, 1 - abs(box.midY - anchorY) / 0.055)
                return box.area * proximity / aspect
            }
            return score(lhs) < score(rhs)
        }) else { return nil }

        // Icon labels are commonly outlined text directly below the artwork.
        // Preserve that small caption, but stop before the next compact graphic
        // so two vertically stacked callouts can never be joined again.
        let nextArtworkBelow = candidates
            .filter { $0.maxY < artwork.minY && abs($0.midX - artwork.midX) <= 0.035 }
            .max(by: { $0.maxY < $1.maxY })
        let labelFloor = max(
            search.minY,
            artwork.minY - 0.032,
            nextArtworkBelow.map(\.maxY) ?? search.minY
        )
        let labelledSearch = CGRect(
            x: max(search.minX, artwork.minX - 0.012),
            y: labelFloor,
            width: min(search.maxX, artwork.maxX + 0.012) - max(search.minX, artwork.minX - 0.012),
            height: artwork.maxY - labelFloor
        )
        let labelled = tighten(labelledSearch, pixels: pixels)
        let labelledAspect = max(
            labelled.width / max(labelled.height, 0.0001),
            labelled.height / max(labelled.width, 0.0001)
        )
        return labelledAspect <= 2.6 ? labelled : artwork
    }

    /// Wide, shallow title bands and "in this chapter" furniture often contain
    /// enough ink to resemble diagrams. Treat them as typography when OCR text
    /// occupies the strip, or as decoration when they are an almost two-tone
    /// header band. A nearby conventional caption protects real labelled figures.
    private func isLikelyDecorativeStrip(_ box: CGRect, pixels: PDFPixelBuffer, lines: [OCRLine]) -> Bool {
        let aspect = box.width / max(box.height, 0.000_001)
        guard aspect >= 2.8, box.height <= 0.23, !hasNearbyFigureCaption(box, lines: lines) else { return false }
        let embedded = lines.filter { line in
            line.text.trimmingCharacters(in: .whitespacesAndNewlines).count >= 3
                && box.intersection(line.box).area / max(line.box.area, 0.000_001) >= 0.62
        }
        let textArea = embedded.reduce(CGFloat(0)) { total, line in
            let overlap = box.intersection(line.box)
            return total + (overlap.isNull ? 0 : overlap.area)
        } / max(box.area, 0.000_001)
        if !embedded.isEmpty && (embedded.count >= 2 || textArea >= 0.014) { return true }

        // A solid masthead or rule with a logo is overwhelmingly near-black and
        // near-paper. Restrict this branch to the upper page and substantial ink
        // so uncaptioned line drawings and music notation remain available.
        return box.midY >= 0.68
            && inkDensity(pixels, in: box) >= 0.28
            && extremeToneCoverage(pixels, in: box) >= 0.86
    }

    private func hasNearbyFigureCaption(_ box: CGRect, lines: [OCRLine]) -> Bool {
        lines.contains { line in
            let text = line.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard text.range(
                of: #"^(?:fig(?:ure)?\.?|illustration|table|chart|photo|diagram|plate|рис(?:унок)?\.?|таблица|иллюстрация)\s*[\divxlcdm-]*\s*[:.]?"#,
                options: [.regularExpression, .caseInsensitive]
            ) != nil else { return false }
            let horizontal = max(0, min(box.maxX, line.box.maxX) - max(box.minX, line.box.minX))
            let vertical = max(0, max(box.minY, line.box.minY) - min(box.maxY, line.box.maxY))
            return horizontal >= min(box.width, line.box.width) * 0.25 && vertical <= 0.10
        }
    }

    private func extremeToneCoverage(_ pixels: PDFPixelBuffer, in box: CGRect) -> Double {
        let bounds = pixelBounds(for: box, pixels: pixels)
        var extreme = 0, samples = 0
        for y in stride(from: bounds.minY, to: bounds.maxY, by: 5) {
            for x in stride(from: bounds.minX, to: bounds.maxX, by: 5) {
                let value = pixels.luminance(x: x, y: y)
                samples += 1
                if value <= 45 || value >= 245 { extreme += 1 }
            }
        }
        return Double(extreme) / Double(max(1, samples))
    }

    /// Vision's saliency requests provide a useful final trim after the page-level
    /// detector has found an illustration. Attention preserves large diagrams and
    /// maps; objectness is better at excluding page numbers and nearby prose.
    /// The conservative area checks make this an optional refinement rather than
    /// another source of false-positive crops.
    private func refineCrop(_ image: CGImage) -> (CGImage, CGRect)? {
        let attention = VNGenerateAttentionBasedSaliencyImageRequest()
        let objectness = VNGenerateObjectnessBasedSaliencyImageRequest()
        do {
            try VNImageRequestHandler(cgImage: image).perform([attention, objectness])
        } catch { return nil }

        let attentionBox = saliencyUnion(attention.results)
        let objectBox = saliencyUnion(objectness.results)
        let selected: CGRect
        switch (attentionBox, objectBox) {
        case let (attention?, object?) where object.area >= attention.area * 0.65:
            selected = object
        case let (attention?, _):
            selected = attention
        case let (_, object?):
            selected = object
        default:
            return nil
        }

        // Tiny selections are usually a face, logo, or page number rather than the
        // whole illustration. Likewise, avoid shaving a couple of pixels from an
        // already clean crop.
        guard selected.area >= 0.18, selected.width >= 0.35, selected.height >= 0.25 else { return nil }
        let padded = expanded(selected, x: 0.035, y: 0.035)
        guard padded.area < 0.94 else { return nil }
        let pixelBox = CGRect(
            x: padded.minX * CGFloat(image.width),
            y: (1 - padded.maxY) * CGFloat(image.height),
            width: padded.width * CGFloat(image.width),
            height: padded.height * CGFloat(image.height)
        ).integral
        guard pixelBox.width >= 100, pixelBox.height >= 100,
              let cropped = image.cropping(to: pixelBox) else { return nil }
        return (cropped, padded)
    }

    private func saliencyUnion(_ observations: [VNSaliencyImageObservation]?) -> CGRect? {
        let boxes = observations?.flatMap { $0.salientObjects ?? [] }.map(\.boundingBox) ?? []
        guard let first = boxes.first else { return nil }
        return boxes.dropFirst().reduce(first) { $0.union($1) }
    }

    private func stripEdgeText(from box: CGRect, lines: [OCRLine]) -> CGRect {
        var lower = box.minY, upper = box.maxY
        let edge = min(0.055, box.height * 0.16)
        for line in lines where line.text.trimmingCharacters(in: .whitespacesAndNewlines).count >= 12 {
            let horizontal = max(0, min(box.maxX, line.box.maxX) - max(box.minX, line.box.minX))
            guard horizontal >= min(line.box.width, box.width) * 0.45 else { continue }
            if line.box.midY >= box.maxY - edge { upper = min(upper, line.box.minY - 0.006) }
            if line.box.midY <= box.minY + edge { lower = max(lower, line.box.maxY + 0.006) }
        }
        guard upper - lower >= 0.07 else { return box }
        return CGRect(x: box.minX, y: lower, width: box.width, height: upper - lower)
    }

    private func whitespaceBands(_ lines: [OCRLine]) -> [CGRect] {
        let intervals = lines.filter { $0.box.width >= 0.3 }
            .map { (max(0.03, $0.box.minY - 0.012), min(0.97, $0.box.maxY + 0.012)) }
            .sorted { $0.0 < $1.0 }
        var merged: [(CGFloat, CGFloat)] = []
        for interval in intervals {
            if let last = merged.last, interval.0 <= last.1 + 0.01 {
                merged[merged.count - 1].1 = max(last.1, interval.1)
            } else { merged.append(interval) }
        }
        var result: [CGRect] = [], cursor: CGFloat = 0.04
        for interval in merged {
            if interval.0 - cursor >= 0.12 { result.append(CGRect(x: 0.04, y: cursor, width: 0.92, height: interval.0 - cursor)) }
            cursor = max(cursor, interval.1)
        }
        if 0.96 - cursor >= 0.12 { result.append(CGRect(x: 0.04, y: cursor, width: 0.92, height: 0.96 - cursor)) }
        return result
    }

    private func tighten(_ box: CGRect, pixels: PDFPixelBuffer) -> CGRect {
        let bounds = pixelBounds(for: box, pixels: pixels)
        let startX = bounds.minX, endX = bounds.maxX
        let startY = bounds.minY, endY = bounds.maxY
        var minX = endX, minY = endY, maxX = startX, maxY = startY
        for y in stride(from: startY, to: endY, by: 3) {
            for x in stride(from: startX, to: endX, by: 3) where pixels.luminance(x: x, y: y) < 235 {
                minX = min(minX, x); minY = min(minY, y); maxX = max(maxX, x); maxY = max(maxY, y)
            }
        }
        guard maxX > minX, maxY > minY else { return box }
        return CGRect(
            x: CGFloat(minX) / CGFloat(pixels.width),
            y: 1 - CGFloat(maxY) / CGFloat(pixels.height),
            width: CGFloat(maxX - minX) / CGFloat(pixels.width), height: CGFloat(maxY - minY) / CGFloat(pixels.height)
        )
    }

    private func mediaRole(_ image: CGImage) -> PDFMediaRole? {
        let request = VNClassifyImageRequest()
        do {
            try VNImageRequestHandler(cgImage: image).perform([request])
            for result in request.results ?? [] where result.confidence >= 0.22 {
                let label = result.identifier.lowercased()
                if ["formula", "equation", "mathematical"].contains(where: label.contains) { return .formula }
                if ["table", "chart", "graph"].contains(where: label.contains) { return .table }
                if ["art", "illustrations", "drawing", "sketch", "map", "diagram"].contains(label) { return .figure }
            }
            return nil
        } catch { return nil }
    }

    private func inkDensity(_ pixels: PDFPixelBuffer, in box: CGRect) -> Double {
        let bounds = pixelBounds(for: box, pixels: pixels)
        let startX = bounds.minX, endX = bounds.maxX
        let startY = bounds.minY, endY = bounds.maxY
        var ink = 0, samples = 0
        for y in stride(from: startY, to: endY, by: 4) {
            for x in stride(from: startX, to: endX, by: 4) {
                samples += 1
                if pixels.luminance(x: x, y: y) < 225 { ink += 1 }
            }
        }
        return Double(ink) / Double(max(1, samples))
    }

    private func interiorInkDensity(_ pixels: PDFPixelBuffer, in box: CGRect) -> Double {
        let insetX = min(box.width * 0.12, 0.08)
        let insetY = min(box.height * 0.12, 0.08)
        let interior = box.insetBy(dx: insetX, dy: insetY)
        guard interior.width > 0.04, interior.height > 0.04 else { return 0 }
        return inkDensity(pixels, in: interior)
    }

    private func luminanceDeviation(_ pixels: PDFPixelBuffer, in box: CGRect) -> Double {
        let bounds = pixelBounds(for: box, pixels: pixels)
        let startX = bounds.minX, endX = bounds.maxX
        let startY = bounds.minY, endY = bounds.maxY
        var values: [Double] = []
        for y in stride(from: startY, to: endY, by: 5) {
            for x in stride(from: startX, to: endX, by: 5) {
                values.append(Double(pixels.luminance(x: x, y: y)))
            }
        }
        guard !values.isEmpty else { return 0 }
        let mean = values.reduce(0, +) / Double(values.count)
        let variance = values.reduce(0) { $0 + ($1 - mean) * ($1 - mean) } / Double(values.count)
        return sqrt(variance)
    }

    private func pixelBounds(for box: CGRect, pixels: PDFPixelBuffer) -> (minX: Int, maxX: Int, minY: Int, maxY: Int) {
        (
            max(0, Int(box.minX * CGFloat(pixels.width))),
            min(pixels.width, Int(ceil(box.maxX * CGFloat(pixels.width)))),
            max(0, Int((1 - box.maxY) * CGFloat(pixels.height))),
            min(pixels.height, Int(ceil((1 - box.minY) * CGFloat(pixels.height))))
        )
    }

    private func expanded(_ box: CGRect, by amount: CGFloat) -> CGRect { expanded(box, x: amount, y: amount) }

    private func expanded(_ box: CGRect, x: CGFloat, y: CGFloat) -> CGRect {
        CGRect(
            x: max(0, box.minX - x), y: max(0, box.minY - y),
            width: min(1, box.maxX + x) - max(0, box.minX - x),
            height: min(1, box.maxY + y) - max(0, box.minY - y)
        )
    }

    private func dilated(_ source: [Bool], columns: Int, rows: Int) -> [Bool] {
        var output = source
        for row in 0..<rows where row > 0 && row < rows - 1 {
            for column in 0..<columns where column > 0 && column < columns - 1 {
                guard !source[row * columns + column] else { continue }
                var neighbors = 0
                for y in (row - 1)...(row + 1) {
                    for x in (column - 1)...(column + 1) where source[y * columns + x] { neighbors += 1 }
                }
                if neighbors >= 2 { output[row * columns + column] = true }
            }
        }
        return output
    }

    private func connectedComponents(_ source: [Bool], columns: Int, rows: Int) -> [[Int]] {
        var visited = [Bool](repeating: false, count: source.count)
        var output: [[Int]] = []
        for start in source.indices where source[start] && !visited[start] {
            visited[start] = true
            var queue = [start], cursor = 0, component: [Int] = []
            while cursor < queue.count {
                let index = queue[cursor]; cursor += 1; component.append(index)
                let x = index % columns, y = index / columns
                for nextY in max(0, y - 1)...min(rows - 1, y + 1) {
                    for nextX in max(0, x - 1)...min(columns - 1, x + 1) {
                        let next = nextY * columns + nextX
                        if source[next] && !visited[next] { visited[next] = true; queue.append(next) }
                    }
                }
            }
            output.append(component)
        }
        return output
    }

    private func merge(_ boxes: [CGRect]) -> [CGRect] {
        var result: [CGRect] = []
        for box in boxes.sorted(by: { $0.maxY > $1.maxY }) {
            if let index = result.firstIndex(where: { nearby($0, box) }) {
                result[index] = result[index].union(box)
            } else { result.append(box) }
        }
        return result.filter { candidate in
            !result.contains { other in other != candidate && other.contains(candidate) && other.area > candidate.area * 1.2 }
        }
    }

    private func nearby(_ lhs: CGRect, _ rhs: CGRect) -> Bool {
        if lhs.intersects(rhs) { return true }
        let verticalGap = max(0, max(lhs.minY, rhs.minY) - min(lhs.maxY, rhs.maxY))
        let horizontalOverlap = max(0, min(lhs.maxX, rhs.maxX) - max(lhs.minX, rhs.minX))
        return verticalGap < 0.035 && horizontalOverlap > min(lhs.width, rhs.width) * 0.3
    }
}
