import SwiftUI

struct BookCompletion: Equatable, Sendable {
    static let gatheringDuration = 0.86
    static let duration = gatheringDuration + 0.82
    let startedAt: Date
    let reducedMotion: Bool

    var presentationDelay: TimeInterval { (reducedMotion ? 0 : Self.duration) + 0.12 }
}

struct BindingMotion {
    struct Leaf {
        let id: Int
        let phase: Double
        let opacity: Double

        var right: Bool { !id.isMultiple(of: 2) }
        var plate: Int { BindingMotion.plate(for: id) }
    }

    static let count = 6
    static let interval = 1.10
    static let flightDuration = Double(count) * interval
    private let time: Double
    private let finishing: Double?
    private let still: Bool

    init(startedAt: Date, date: Date, completion: BookCompletion?, settled: Bool, reduceMotion: Bool) {
        still = reduceMotion || completion?.reducedMotion == true
        time = max(0, (completion?.startedAt ?? date).timeIntervalSince(startedAt)) / Self.interval
        finishing = completion.map { [still] in
            still || settled ? BookCompletion.duration : max(0, date.timeIntervalSince($0.startedAt))
        }
    }

    var wind: Double { still ? 0 : 1 - ease((finishing ?? 0) / 0.68) }
    var rotation: Double { (time + (finishing ?? 0) / Self.interval) / Double(Self.count) }

    private var afterLanding: Double { (finishing ?? 0) - BookCompletion.gatheringDuration }

    var focus: Double {
        guard !still else { return 1 }
        // Coast just past the final framing, then settle back by about a point.
        let t = min(1, max(0, afterLanding / 0.76))
        return 1.018 * ease(t / 0.79) - 0.018 * ease((t - 0.79) / 0.21)
    }

    var ribbon: Double { ease((afterLanding - 0.04) / 0.77) }

    // One continuous clock drives both the spiral and the ink on the spread.
    // On completion only the nearest pair settles. Let the higher sheets drift away.
    private var position: Double {
        guard !still else { return 0 }
        guard let finishing else { return time }
        let duration = BookCompletion.gatheringDuration
        let t = min(1, finishing / duration)
        let end = floor(time) + 2
        if t >= 1 { return end }
        // Preserve the normal angular speed at both ends of the final sweep.
        let travel = duration / Self.interval
        return time + travel * t + (end - time - travel) * ease(t)
    }

    private static func plate(for id: Int) -> Int {
        let right = !id.isMultiple(of: 2)
        let order = [0, 1, 2, 3, 0, 2]
        return order[(id / 2 + (right ? 2 : 0)) % order.count] + (right ? 4 : 0)
    }

    func plate(right: Bool) -> Int {
        let last = Int(position) + 1
        let lastIsRight = !last.isMultiple(of: 2)
        return Self.plate(for: lastIsRight == right ? last : last - 1)
    }

    var leaves: [Leaf] {
        guard !still, (finishing ?? 0) < BookCompletion.gatheringDuration else { return [] }
        let clock = position
        let first = Int(time) + 2
        return (first..<(first + Self.count)).compactMap { id in
            let drifting = finishing != nil && id >= first + 2
            let progress = drifting ? time + (finishing ?? 0) / Self.interval : clock
            let phase = 1 - (Double(id - 1) - progress) / Double(Self.count)
            guard phase < 1 else { return nil }
            let opacity = ease(phase / 0.068) * (drifting ? wind : 1)
            return opacity > 0 ? Leaf(id: id, phase: phase, opacity: opacity) : nil
        }
    }
}

private func ease(_ t: Double) -> Double {
    let x = min(1, max(0, t))
    return x * x * (3 - 2 * x)
}

struct BookBinding: View {
    let startedAt: Date
    let paused: Bool
    let completion: BookCompletion?
    let settled: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 60,
                                paused: paused || settled || reduceMotion || completion?.reducedMotion == true)) { timeline in
            let motion = BindingMotion(startedAt: startedAt, date: timeline.date, completion: completion,
                                       settled: settled, reduceMotion: reduceMotion)
            Canvas { context, size in
                context.withCGContext { cg in
                    BindingIllustration(cg: cg).draw(size: size, motion: motion)
                }
            }
        }
        .transaction { $0.animation = nil }
    }
}

// Local paper coordinates have Y up and Z toward the reader.
private enum BindingCamera {
    static let elevation = 24.0 * Double.pi / 180
    static let sine = sin(elevation), cosine = cos(elevation)

    static func scale(_ point: SIMD3<Double>) -> Double {
        let distance = 810.0
        return distance / (distance - cosine * point.z - sine * point.y)
    }

    static func project(_ point: SIMD3<Double>) -> CGPoint {
        let k = scale(point)
        return CGPoint(x: k * point.x, y: 109 + k * (sine * point.z - cosine * point.y))
    }
}

private struct Spiral {
    let point: CGPoint
    let angle: Double

    static let angularRate = 2 * Double.pi * 2.16

    static func angle(at t: Double) -> Double {
        2 * .pi * 0.348 + angularRate * t
    }

    init(_ t: Double) {
        angle = Self.angle(at: t)
        let radius = 184 * pow(max(0, 1 - t / 0.93), 1.28) + 10
        // At crossings in screen space, lift the incoming edge of one turn
        // and lower the outgoing edge of the next. Ease out above the gutter.
        let bank = 4.7 * sin(2 * angle) * (1 - ease((t - 0.65) / 0.16))
        let perspective = 0.041 * radius * sin(angle) * (1 - ease((t - 0.32) / 0.10))
        let y = 17 + 86 * t + bank + perspective
        point = CGPoint(x: radius * cos(angle), y: y)
    }
}

struct VortexPage {
    let paper: PaperSurface
    let transform: CGAffineTransform
    let phase: Double
    let plate: Int
    let opacity: Double

    init(_ leaf: BindingMotion.Leaf) {
        phase = leaf.phase
        plate = leaf.plate
        opacity = leaf.opacity
        // Run the takeoff backwards. The same instant drives the geometry,
        // printing and shadow on both sides of the contact frame.
        let elapsed = (1 - leaf.phase) * BindingMotion.flightDuration
        // Integrate an exponential spin-down so the page loses momentum over
        // several frames. Blend back into the orbit well above the spread.
        let damping = 0.105
        let delay = -damping * expm1(-elapsed / damping) * (1 - ease((elapsed - 0.35) / 1.25))
        let launch = PageLaunch(elapsed: elapsed - delay, id: leaf.id)
        paper = launch.paper
        transform = launch.transform
    }
}

private struct PageLaunch {
    let paper: PaperSurface
    let transform: CGAffineTransform

    init(elapsed s: Double, id: Int) {
        let side = id.isMultiple(of: 2) ? -1.0 : 1.0
        let seed = Double(id % 12) * .pi / 6
        let progress = s / BindingMotion.flightDuration
        let orbit = Spiral(1 - progress)
        let join = ease(s / 1.14)
        let shrink = ease(s / 0.96)

        // Start on the printed page with nonzero angular velocity. Air drag
        // relaxes the fast initial spin to a steady turn in the upper funnel.
        let turns = 0.61 * s + 0.62 * (1 - exp(-s / 0.68))
        let yaw = -side * (2 * .pi * turns + 0.16 * sin(seed * 5) * join)
        let curl = sin(orbit.angle * 1.42 + seed * 7)
        paper = PaperSurface(departure: s, yaw: yaw, curl: curl)

        // Keep the pivot on the printed centre as the leaf lifts off its half
        // of the spread. Then let the air carry its centre into the spiral.
        let contact = BindingIllustration.focusTransform(0)
        let centre = BindingIllustration.pagePivot.applying(contact)
        let turn = -progress * Spiral.angularRate
        let x = side * centre.x * cos(turn)
        let y = centre.y - 23 * (1 - exp(-s / 0.34)) + side * 2 * sin(turn)
        let size = 0.155 + 0.25 * progress + 0.026 * sin(orbit.angle)
        let scale = BindingIllustration.bookScale * (1 - shrink + size * shrink)
        transform = CGAffineTransform(translationX: x + (orbit.point.x - x) * join,
                                      y: y + (orbit.point.y - y) * join)
            .scaledBy(x: side * scale, y: scale)
            .rotated(by: paper.frameAngle)
            .translatedBy(x: -paper.pivot.x, y: -paper.pivot.y)
    }
}

struct PaperSurface {
    static let divisions = 28
    static let width = 64.0, height = 92.0
    let head: [SIMD3<Double>]
    let foot: [SIMD3<Double>]
    let top: [CGPoint]
    let bottom: [CGPoint]
    let shade: [Double]

    let frameAngle: Double
    let pivot: CGPoint

    // The local width and length axes rotate together in the XZ plane.
    // Only the crosswise bend lifts the paper out of that plane.
    init(departure: Double = 0, yaw: Double = 0, curl: Double = 0, layer: Double = 0) {
        let across = SIMD3(cos(yaw), 0, sin(yaw))
        let down = SIMD3(-sin(yaw), 0, cos(yaw))
        let centre = SIMD3(Self.width / 2, 10 - layer * 8, Self.height / 2 - 9)
        let n = Self.divisions
        func angle(_ u: Double) -> Double {
            let rest = (0.77 * exp(-6 * u) + 0.28 * cos(.pi * u)) * (1 - layer)
            let bend = 0.172 * cos(.pi * u + curl * 0.62)
            // The spine settles first. The unsupported edge follows with a slight flex.
            let release = ease(departure / (0.102 - 0.035 * u))
            return rest + (bend - rest) * release
        }
        var offsets = [SIMD3<Double>.zero]
        var shade = [Double]()
        for i in 0...n {
            let u = Double(i) / Double(n)
            if i > 0 {
                let a = angle(u - 0.5 / Double(n))
                let tangent = across * cos(a) + SIMD3(0, sin(a), 0)
                offsets.append(offsets[i - 1] + tangent * (Self.width / Double(n)))
            }
            let fold = exp(-10 * u) * (1 - ease(departure / 0.102))
            let a = angle(u)
            let light = cos(a) * sin(BindingCamera.elevation + 0.32) + sin(a) * (0.14 * across.x - 0.62 * across.z)
            shade.append(0.31 * fold + 0.21 * (1 - light))
        }
        let origin = centre - down * (Self.height / 2) - across * (Self.width / 2)
        let head = offsets.map { origin + $0 }
        let foot = head.map { $0 + down * Self.height }
        self.head = head
        self.foot = foot
        self.shade = shade

        // Sample the projected page with its long edges nearly vertical so each
        // scanline crosses the strips in order, even during a half turn.
        let rotation = atan2(-down.x, BindingCamera.sine * down.z)
        frameAngle = rotation
        let local = CGAffineTransform(rotationAngle: -rotation)
        pivot = BindingCamera.project(centre).applying(local)
        top = head.map { BindingCamera.project($0).applying(local) }
        bottom = foot.map { BindingCamera.project($0).applying(local) }
    }

    var outline: CGPath {
        let path = CGMutablePath()
        path.addLines(between: top + bottom.reversed())
        path.closeSubpath()
        return path
    }
}

private func color(_ rgb: Int, _ alpha: Double = 1) -> CGColor {
    CGColor(red: Double(rgb >> 16) / 255, green: Double((rgb >> 8) & 255) / 255,
            blue: Double(rgb & 255) / 255, alpha: alpha)
}

// Typeset each miniature once. No user book text enters the illustration.
private enum Printing {
    typealias Pixel = SIMD4<UInt8>
    private static let plateWidth = 300, plateHeight = 432
    private static let plates = (0..<8).map { makePlate($0) }

    private static func makePlate(_ index: Int) -> [Pixel] {
        let width = plateWidth, height = plateHeight
        let paper = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                              bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                              bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        func result() -> [Pixel] {
            let buffer = paper.data!.assumingMemoryBound(to: Pixel.self)
            return Array(UnsafeBufferPointer(start: buffer, count: width * height))
        }
        let right = index >= 4
        let ink = color(right ? 0x28384a : 0x283a32)
        // Warm rag paper with a subtle, fixed tooth. The fibres move with the ink.
        let pixels = paper.data!.assumingMemoryBound(to: UInt8.self)
        var seed = UInt32(index + 1)
        for i in 0..<(width * height) {
            seed = 1664525 &* seed &+ 1013904223
            let grain = Int(seed >> 28) - 8 + (seed & 127 == 0 ? 16 : 0)
            pixels[i * 4] = UInt8(246 - grain)
            pixels[i * 4 + 1] = UInt8(238 - grain)
            pixels[i * 4 + 2] = UInt8(218 - grain)
        }

        func type(_ text: String, x: Double, y: Double, size: Double,
                  font: String = "Baskerville", centred: Bool = false, justify: Double? = nil) {
            let attributes: [NSAttributedString.Key: Any] = [
                .font: CTFontCreateWithName(font as CFString, size, nil),
                .foregroundColor: ink
            ]
            var line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: attributes))
            if let justify, let justified = CTLineCreateJustifiedLine(line, 1, justify) { line = justified }
            let inset = centred ? CTLineGetTypographicBounds(line, nil, nil, nil) / 2 : 0
            paper.textPosition = CGPoint(x: x - inset, y: y)
            CTLineDraw(line, paper)
        }

        let variant = index % 4
        let roman = ["I", "II", "III", "IV"][variant]
        type(variant == 3 ? "❦" : roman, x: 150, y: 373, size: 23, centred: true)
        paper.setStrokeColor(ink)
        paper.setLineWidth(1)
        paper.move(to: CGPoint(x: 110, y: 357))
        paper.addLine(to: CGPoint(x: 190, y: 357))
        paper.strokePath()
        type(String(12 + variant * 2 + (right ? 1 : 0)), x: 150, y: 20, size: 13, centred: true)

        if variant == 3 {
            engraving(paper, ink: ink, right: right)
            return result()
        }
        let text = right
            ? "At first light the little boat slipped away from the shore. Beyond the reeds the water lay still and clear. The old lighthouse was just visible through the mist. A single gull followed in the wake of the boat and then turned towards the islands. Far out on the lake a bell rang twice. From the other side of the water came a faint reply. The boy at the oars stopped to listen. When he looked up again the mist had lifted and a narrow strip of land rose above the waves."
            : "Aamun ensi valossa pieni vene irtosi rannasta. Kaislikon takana vesi oli tyyni ja kirkas. Vanha majakka erottui juuri ja juuri sumun läpi. Yksi lokki seurasi venettä hetken ja kääntyi sitten kohti saaria. Kaukana järvellä kello soi kahdesti. Veden toiselta puolelta kuului hiljainen vastaus. Poika lakkasi soutamasta ja jäi kuuntelemaan. Kun hän taas nosti katseensa, sumu oli hälvennyt ja aaltojen yläpuolella näkyi kapea kaistale maata."
        let words = (text + " " + text).split(separator: " ")
        var cursor = [0, 12, 31][variant]
        let initial = String(words[cursor].prefix(1)).uppercased()
        type(initial, x: 34, y: 285, size: 64)
        for row in 0..<18 {
            let inset = row < 3 ? 54 : (row == 9 ? 15 : 0)
            let limit = (row == 8 || row == 17 ? 23 : 36) - inset / 6
            var line = ""
            while line.count < limit - 4 {
                if !line.isEmpty { line += " " }
                line += row == 0 && line.isEmpty ? words[cursor].dropFirst() : words[cursor]
                cursor += 1
            }
            type(line, x: 35 + Double(inset), y: 321 - Double(row) * 15, size: 13,
                 justify: Double(limit * 6))
        }
        return result()
    }

    struct Projection {
        let image: CGImage
        let bounds: CGRect
    }

    // Filter the type once before sampling the smaller airborne leaves.
    // Otherwise the hairlines shimmer as the sheet rolls through subpixels.
    private static let miniatures = plates.map { plate -> [Pixel] in
        let width = plateWidth / 4, height = plateHeight / 4
        var reduced = [Pixel]()
        reduced.reserveCapacity(width * height)
        for y in 0..<height {
            for x in 0..<width {
                var sum = SIMD4<UInt16>.zero
                for j in 0..<4 {
                    let p = (4 * y + j) * plateWidth + 4 * x
                    for i in 0..<4 { sum &+= SIMD4<UInt16>(truncatingIfNeeded: plate[p + i]) }
                }
                reduced.append(Pixel(truncatingIfNeeded: sum &>> 4))
            }
        }
        return reduced
    }


    // Invert the ruled surface one scanline at a time. Adjacent columns
    // share their sample positions, so no seams open when the paper bends.
    static func project(_ sheet: PaperSurface, index: Int, scale: Int = 3) -> Projection {
        let plate = scale == 1 ? miniatures[index] : plates[index]
        let plateWidth = Self.plateWidth / (scale == 1 ? 4 : 1)
        let plateHeight = Self.plateHeight / (scale == 1 ? 4 : 1)
        let box = sheet.outline.boundingBox.integral
        let width = Int(box.width) * scale, height = Int(box.height) * scale
        let bitmap = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                               bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                               bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        let pixels = bitmap.data!.assumingMemoryBound(to: Pixel.self)
        let n = PaperSurface.divisions
        let dx = Double(plateWidth - 1) / Double(n)
        let inverseScale = 1 / Double(scale)
        let headScale = sheet.head.map(BindingCamera.scale)
        let footScale = sheet.foot.map(BindingCamera.scale)
        plate.withUnsafeBufferPointer { source in
            for row in 0..<height {
                let y = box.minY + (Double(row) + 0.5) * inverseScale
                var start = 0
                var previousX = 0.0, previousV = 0.0, previousScale = 0.0
                for i in 0...n {
                    let a = sheet.top[i], b = sheet.bottom[i]
                    let v = (y - a.y) / (b.y - a.y)
                    let x = (a.x + (b.x - a.x) * v - box.minX) * Double(scale)
                    // Interpolate texture coordinates divided by depth in both directions.
                    let k = headScale[i] + v * (footScale[i] - headScale[i])
                    let weightedV = v * footScale[i]
                    defer { previousX = x; previousV = weightedV; previousScale = k }
                    guard i > 0 else { continue }
                    let end = i == n ? width : min(width, Int(x.rounded()))
                    guard end > start else { continue }
                    let step = 1 / max(0.001, x - previousX)
                    for col in start..<end {
                        let f = min(1, max(0, (Double(col) + 0.5 - previousX) * step))
                        let depth = 1 / (previousScale + f * (k - previousScale))
                        let fraction = f * k * depth
                        let u = Double(i - 1) + fraction
                        let sx = (index < 4 ? Double(n) - u : u) * dx
                        let sy = min(1, max(0, (previousV + f * (weightedV - previousV)) * depth)) * Double(plateHeight - 1)
                        let ix = min(plateWidth - 2, Int(sx)), iy = min(plateHeight - 2, Int(sy))
                        let p = iy * plateWidth + ix
                        let fx = Float(sx - Double(ix)), fy = Float(sy - Double(iy))
                        let upper = SIMD4<Float>(source[p]) * (1 - fx) + SIMD4<Float>(source[p + 1]) * fx
                        let lower = SIMD4<Float>(source[p + plateWidth]) * (1 - fx) + SIMD4<Float>(source[p + plateWidth + 1]) * fx
                        let shadow = Float(sheet.shade[i - 1] + fraction * (sheet.shade[i] - sheet.shade[i - 1]))
                        let ink = upper * (1 - fy) + lower * fy
                        pixels[row * width + col] = Pixel(ink * (1 - shadow) + SIMD4<Float>(54, 37, 22, 0) * shadow)
                    }
                    start = end
                }
            }
        }
        return Projection(image: bitmap.makeImage()!, bounds: box)
    }

    // A small engraved sprig on each facing frontispiece.
    private static func engraving(_ cg: CGContext, ink: CGColor, right: Bool) {
        cg.setStrokeColor(ink)
        cg.setFillColor(ink)
        cg.setLineWidth(1.7)
        func stem(_ t: Double) -> CGPoint {
            CGPoint(x: 110 + 70 * t + 17 * sin(t * 5), y: 97 + t * 214)
        }
        let branch = CGMutablePath()
        branch.addLines(between: (0...60).map { stem(Double($0) / 60) })
        cg.addPath(branch)
        cg.strokePath()
        for i in 0..<11 {
            let side: Double = i.isMultiple(of: 2) ? -1 : 1
            let p = stem(Double(i + 1) / 13)
            let length = 0.65 + 0.35 * sin(Double(i) * 0.45)
            cg.saveGState()
            cg.translateBy(x: p.x, y: p.y)
            cg.scaleBy(x: side * length, y: length)
            cg.rotate(by: 0.08 * Double(i))
            let leaf = CGMutablePath()
            leaf.move(to: .zero)
            leaf.addQuadCurve(to: CGPoint(x: 88, y: 32), control: CGPoint(x: 40, y: right ? 50 : 64))
            leaf.addQuadCurve(to: .zero, control: CGPoint(x: 40, y: right ? 3 : -12))
            cg.addPath(leaf)
            cg.fillPath()
            cg.saveGState()
            cg.addPath(leaf)
            cg.clip()
            cg.setStrokeColor(color(0xf4ecd5, 0.6))
            cg.setLineWidth(1.25)
            for x in stride(from: 4.0, through: 84.0, by: 4) {
                cg.move(to: CGPoint(x: x, y: x * 0.36))
                cg.addLine(to: CGPoint(x: x + 24, y: x * 0.36 + 25))
                cg.move(to: CGPoint(x: x, y: x * 0.36))
                cg.addLine(to: CGPoint(x: x + 22, y: x * 0.36 - 10))
            }
            cg.strokePath()
            cg.restoreGState()
            cg.setStrokeColor(color(0xece2c9))
            cg.move(to: .zero)
            cg.addLine(to: CGPoint(x: 80, y: 29))
            cg.strokePath()
            cg.restoreGState()
        }
    }
}

struct BindingIllustration {
    let cg: CGContext
    private let bitmap: Bool

    init(cg: CGContext, bitmap: Bool = false) {
        self.cg = cg
        self.bitmap = bitmap
    }

    static let bookScale = 1.20
    private static let spread = PaperSurface()
    static let pagePivot = spread.pivot
    private static let gutterCentreY = (spread.top[0].y + spread.bottom[0].y) / 2

    // Bake the stationary paper, binding and type at Retina resolution.
    private static let pages = (0..<8).map { plate -> Printing.Projection in
        let bounds = CGRect(x: -16, y: 58, width: 110, height: 110)
        let canvas = CGContext(data: nil, width: Int(bounds.width) * 3, height: Int(bounds.height) * 3,
                               bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                               bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        canvas.scaleBy(x: 3, y: -3)
        canvas.translateBy(x: -bounds.minX, y: -bounds.maxY)
        canvas.setLineJoin(.round)
        let painter = BindingIllustration(cg: canvas, bitmap: true)
        painter.volume(cover: 0x704132)
        painter.page(spread, projection: Printing.project(spread, index: plate))
        return .init(image: canvas.makeImage()!, bounds: bounds)
    }

    private func drawCurrent(_ motion: BindingMotion) {
        guard motion.wind > 0 else { return }
        cg.saveGState()
        defer { cg.restoreGState() }
        cg.setAlpha(motion.wind)
        let clock = motion.rotation
        let cycle = clock * 2 * .pi
        // Taper both ends of each strand and vary the spacing as the air turns.
        func strand(_ t: Double, _ angle: Double, _ bias: Double) -> CGPoint {
            let u = (t + 0.1) / 1.02
            let a = Spiral.angle(at: t) + angle
            let radius = (178 + bias) * pow(max(0, 1 - u), 1.44) + 10
            return CGPoint(x: radius * cos(a), y: 17 + 84 * u + radius * 0.086 * sin(a) + 0.13 * bias)
        }
        for i in 0..<10 {
            let seed = Double(i)
            let angle = seed * 2.4 + 1.68 * cycle + 0.30 * sin(cycle + seed)
            let offset = 10 * sin(seed * 9 + cycle)
            let start = -0.082 + 0.046 * cos(seed * 8 + cycle)
            let width = i.isMultiple(of: 4) ? 2.1 : 0.61
            var upper = [CGPoint](), lower = [CGPoint]()
            for j in 0...210 {
                let v = Double(j) / 210
                let t = start + (0.92 - start) * v
                let p = strand(t, angle, offset)
                let dy = width * sin(.pi * v) * (0.67 + 0.33 * cos(15 * v + seed))
                upper.append(CGPoint(x: p.x, y: p.y - dy))
                lower.append(CGPoint(x: p.x, y: p.y + dy))
            }
            let path = CGMutablePath()
            path.addLines(between: upper + lower.reversed())
            path.closeSubpath()
            let ink = [0x458366, 0xc89243, 0x72937c, 0xfdf6dc][i % 4]
            fill(path, color(ink, width > 1 ? 0.068 : 0.39))
        }
        for i in 0..<62 {
            let seed = Double(i)
            let phase = (clock + seed * 0.618).truncatingRemainder(dividingBy: 1)
            let weight = ease(phase * 9) * ease((1 - phase) * 7)
            let p = strand(phase - 0.10, seed * 5, 28 * sin(seed * 7))
            let ink = i.isMultiple(of: 3) ? 0xb87f27 : 0x588464
            let r = 0.61 + 0.48 * cos(seed * 14)
            cg.setFillColor(color(ink, 0.69 * weight))
            cg.fillEllipse(in: CGRect(x: p.x - r, y: p.y - r, width: 2 * r, height: 2 * r))
        }
    }

    private func drawImage(_ projection: Printing.Projection) {
        cg.saveGState()
        cg.translateBy(x: 0, y: projection.bounds.midY * 2)
        cg.scaleBy(x: 1, y: -1)
        cg.interpolationQuality = .high
        cg.draw(projection.image, in: projection.bounds)
        cg.restoreGState()
    }

    func draw(size: CGSize, motion: BindingMotion) {
        let scale = min(size.width / 440, size.height / 174)
        guard scale > 0 else { return }
        cg.saveGState()
        defer { cg.restoreGState() }
        cg.translateBy(x: size.width / 2, y: (size.height - 174 * scale) / 2)
        cg.scaleBy(x: scale, y: scale)
        cg.setLineJoin(.round)
        drawCurrent(motion)
        for right in [false, true] {
            cg.saveGState()
            if !right { cg.scaleBy(x: -1, y: 1) }
            cg.concatenate(Self.focusTransform(motion.focus))
            drawImage(Self.pages[motion.plate(right: right)])
            cg.restoreGState()
        }
        let leaves = motion.leaves.map(VortexPage.init)
        for leaf in leaves {
            cg.saveGState()
            cg.setAlpha(leaf.opacity)
            cg.concatenate(leaf.transform)
            let approach = ease((leaf.phase - 0.955) / 0.045)
            let screenScale = hypot(cg.ctm.a, cg.ctm.b)
            let drop = (2 + 5 * ease((leaf.phase - 0.77) / 0.16)) * (1 - approach) * screenScale
            cg.setShadow(offset: CGSize(width: 0, height: drop), blur: (5 - 4 * approach) * screenScale,
                         color: color(0x263628, 0.31 * (1 - approach)))
            fill(leaf.paper.outline, color(0xf6edd8, 0.65))
            cg.setShadow(offset: .zero, blur: 0, color: nil)
            let resolution = leaf.phase < 0.86 ? 1 : (leaf.phase < 0.965 ? 2 : 3)
            page(leaf.paper, projection: Printing.project(leaf.paper, index: leaf.plate, scale: resolution))
            cg.restoreGState()
        }
        if motion.ribbon > 0 { bookmark(motion) }
    }

    private func volume(cover: Int) {
        func layer(_ amount: Double) -> CGPath {
            PaperSurface(layer: amount).outline
        }
        let board = layer(1)
        shadow(board, drop: 4, blur: 7, opacity: 0.22)
        fill(board, color(cover))
        stroke(board, color(cover), width: 3.4)
        stroke(board, color(0x171612, 0.32), width: 0.7)
        for i in (1...9).reversed() {
            let f = Double(i) / 10
            let edge = layer(f)
            fill(edge, color(i.isMultiple(of: 3) ? 0xc3b69b : 0xe7d9bf))
            stroke(edge, color(0x635133, 0.42), width: 0.32)
        }
    }

    private func page(_ sheet: PaperSurface, projection: Printing.Projection) {
        cg.saveGState()
        defer { cg.restoreGState() }
        let path = sheet.outline
        cg.addPath(path)
        cg.clip()
        drawImage(projection)
        stroke(path, color(0x5b4633, 0.34), width: 0.65)
    }

    private func fill(_ shape: CGPath, _ ink: CGColor) {
        cg.setFillColor(ink)
        cg.addPath(shape)
        cg.fillPath()
    }

    private func stroke(_ path: CGPath, _ ink: CGColor, width: Double) {
        cg.addPath(path)
        cg.setStrokeColor(ink)
        cg.setLineWidth(width)
        cg.strokePath()
    }

    private func shadow(_ shape: CGPath, drop: Double, blur: Double, opacity: Double) {
        cg.saveGState()
        let scale = hypot(cg.ctm.a, cg.ctm.b)
        cg.setShadow(offset: CGSize(width: 0, height: (bitmap ? -drop : drop) * scale), blur: blur * scale,
                     color: color(0x162a23, opacity))
        fill(shape, color(0xf6edd8))
        cg.restoreGState()
    }

    static func focusTransform(_ zoom: Double) -> CGAffineTransform {
        let scale = bookScale + 0.56 * zoom
        let offset = 139 - 57 * zoom - gutterCentreY * scale
        return CGAffineTransform(translationX: 0, y: offset).scaledBy(x: scale, y: scale)
    }

    private func bookmark(_ motion: BindingMotion) {
        let t = motion.ribbon
        let transform = Self.focusTransform(motion.focus)
        let y = Self.spread.top[0].applying(transform).y
        let length = (Self.spread.bottom[0].applying(transform).y - y + 23) * t
        let end = 7 + 10 * sin(1.42 * .pi * t) * (1 - ease((t - 0.50) / 0.50))
        let path = CGMutablePath()
        path.move(to: CGPoint(x: -1, y: y))
        path.addQuadCurve(to: CGPoint(x: end - 4, y: y + length), control: CGPoint(x: -1, y: y + length * 0.80))
        path.addLine(to: CGPoint(x: end, y: y + length - 4 * t))
        path.addLine(to: CGPoint(x: end + 4, y: y + length))
        path.addQuadCurve(to: CGPoint(x: 4, y: y), control: CGPoint(x: 6, y: y + length * 0.75))
        path.closeSubpath()
        shadow(path, drop: 1, blur: 2, opacity: 0.3)
        fill(path, color(0x953931))
        stroke(path, color(0x461e13, 0.48), width: 0.5)
    }
}
