import CoreGraphics

/// Logo geometry on a 1024-unit canvas, shared by `LogoMark` and `tools/icon`.
struct LogoGeometry {
    static let canvas: CGFloat = 1024

    var pageEdge: CGFloat = 500
    var sheetSteps: [CGFloat] = [15, 13, 11]
    var words: [(x: CGFloat, y: CGFloat, width: CGFloat)] = [(88, 368, 168), (288, 368, 132), (88, 496, 104), (224, 496, 220)]
    var lineStart: CGFloat = 88
    var baseline: CGFloat = 624
    var top: CGFloat = 368
    var stems: (CGFloat, CGFloat, CGFloat) = (592, 709, 826)
    var slant: CGFloat = 6
    var line: CGFloat = 64, light: CGFloat = 54, heavy: CGFloat = 65

    static let regular = LogoGeometry()
    /// Simplified geometry for sizes under 24pt.
    static let small = LogoGeometry(
        pageEdge: 480, sheetSteps: [], words: [(96, 336, 236), (96, 484, 300)], lineStart: 96, baseline: 632, top: 330,
        stems: (580, 718, 856), slant: 4, line: 80, light: 72, heavy: 80)

    struct Pen {
        var points: [CGPoint]
        var widths: [CGFloat]
    }

    var pens: [Pen] {
        let (a, b, c) = stems
        let radius = (b - a) / 2, turn = radius * 1.12, k = turn * 0.5523, shoulder = top + turn, entry: CGFloat = 96, half = line / 2

        func arch(from x: CGFloat, to end: CGFloat) -> [(CGPoint, CGPoint, CGPoint)] {
            let middle = CGPoint(x: (x + end) / 2, y: top), reach = radius * 0.5523
            return [(CGPoint(x: x, y: shoulder - k), CGPoint(x: middle.x - reach, y: top), middle),
                    (CGPoint(x: middle.x + reach, y: top), CGPoint(x: end, y: shoulder - k), CGPoint(x: end, y: shoulder))]
        }
        func straight(_ from: CGPoint, _ to: CGPoint) -> (CGPoint, CGPoint, CGPoint) {
            (CGPoint(x: from.x + (to.x - from.x) / 3, y: from.y + (to.y - from.y) / 3), CGPoint(x: from.x + (to.x - from.x) * 2 / 3, y: from.y + (to.y - from.y) * 2 / 3), to)
        }

        let start = CGPoint(x: lineStart + half, y: baseline), bend = CGPoint(x: a - entry, y: baseline), climb = CGPoint(x: a, y: baseline - entry * 1.12)
        let first = [straight(start, bend),
                     (CGPoint(x: a - entry * 0.40, y: baseline), CGPoint(x: a, y: baseline - entry * 0.46), climb),
                     straight(climb, CGPoint(x: a, y: shoulder))]
            + arch(from: a, to: b) + [straight(CGPoint(x: b, y: shoulder), CGPoint(x: b, y: baseline))]

        let rise = CGPoint(x: b, y: baseline - 60), drop = CGPoint(x: c, y: baseline - 108)
        let second = [straight(rise, CGPoint(x: b, y: shoulder))] + arch(from: b, to: c) + [
            straight(CGPoint(x: c, y: shoulder), drop),
            (CGPoint(x: c, y: baseline - 44), CGPoint(x: c + 20, y: baseline + 1), CGPoint(x: c + 55, y: baseline + 1)),
            (CGPoint(x: c + 79, y: baseline + 1), CGPoint(x: c + 94, y: baseline - 21), CGPoint(x: c + 103, y: baseline - 52))]

        let flat = (bend.x - start.x) / (bend.x - start.x + 640)
        return [pen(from: start, first, widths: [(0, line), (flat, line), (flat + 0.20, light), (0.74, (light + heavy) / 2), (0.86, heavy), (1, heavy)]),
                pen(from: rise, second, widths: [(0, heavy), (0.24, heavy), (0.36, light + 2), (0.52, heavy), (0.76, heavy), (0.88, light), (1, light * 0.78)])]
    }

    private func pen(from start: CGPoint, _ curves: [(CGPoint, CGPoint, CGPoint)], widths stops: [(CGFloat, CGFloat)]) -> Pen {
        var dense = [start], from = start
        for (c1, c2, end) in curves {
            for i in 1...32 {
                let t = CGFloat(i) / 32, u = 1 - t, w0 = u * u * u, w1 = 3 * u * u * t, w2 = 3 * u * t * t, w3 = t * t * t
                dense.append(CGPoint(x: w0 * from.x + w1 * c1.x + w2 * c2.x + w3 * end.x, y: w0 * from.y + w1 * c1.y + w2 * c2.y + w3 * end.y))
            }
            from = end
        }
        // Fade slant in past the page edge so only the handwritten part leans.
        let lean = tan(slant * .pi / 180)
        dense = dense.map { p in
            let t = min(1, max(0, (p.x - pageEdge) / 60))
            return CGPoint(x: p.x - (p.y - baseline) * lean * t * t * (3 - 2 * t), y: p.y)
        }
        // Resample at uniform arc-length steps for a smooth outline.
        var lengths: [CGFloat] = [0]
        for i in 1..<dense.count { lengths.append(lengths[i - 1] + hypot(dense[i].x - dense[i - 1].x, dense[i].y - dense[i - 1].y)) }
        let total = lengths.last!, count = Int(total / 11)
        var result = Pen(points: [], widths: []), j = 1
        for i in 0...count {
            let s = total * CGFloat(i) / CGFloat(count)
            while j < dense.count - 1, lengths[j] < s { j += 1 }
            let f = (s - lengths[j - 1]) / max(0.001, lengths[j] - lengths[j - 1])
            result.points.append(CGPoint(x: dense[j - 1].x + (dense[j].x - dense[j - 1].x) * f, y: dense[j - 1].y + (dense[j].y - dense[j - 1].y) * f))
            let at = s / total, n = stops.lastIndex { $0.0 <= at } ?? 0, next = min(n + 1, stops.count - 1)
            let raw = next == n ? 0 : (at - stops[n].0) / (stops[next].0 - stops[n].0), ease = raw * raw * (3 - 2 * raw)
            result.widths.append(stops[n].1 + (stops[next].1 - stops[n].1) * ease)
        }
        return result
    }

    static func outline(_ pen: Pen, amount: CGFloat = 1) -> CGPath {
        let path = CGMutablePath(), reach = CGFloat(pen.points.count - 1) * min(1, max(0, amount)), whole = Int(reach)
        guard amount > 0, reach > 0 else { return path }
        var points = Array(pen.points[0...whole]), widths = Array(pen.widths[0...whole])
        if whole < pen.points.count - 1, reach - CGFloat(whole) > 0.05 {
            let f = reach - CGFloat(whole), p = pen.points[whole], q = pen.points[whole + 1]
            points.append(CGPoint(x: p.x + (q.x - p.x) * f, y: p.y + (q.y - p.y) * f)); widths.append(pen.widths[whole])
        }
        guard points.count > 1 else { return path }
        let angles = points.indices.map { i in
            let p = points[max(0, i - 1)], q = points[min(points.count - 1, i + 1)]
            return atan2(q.y - p.y, q.x - p.x)
        }
        func side(_ i: Int, _ sign: CGFloat) -> CGPoint {
            CGPoint(x: points[i].x - sin(angles[i]) * widths[i] / 2 * sign, y: points[i].y + cos(angles[i]) * widths[i] / 2 * sign)
        }
        func smooth(_ list: [CGPoint]) {
            for i in 0..<list.count - 1 {
                let p0 = list[max(0, i - 1)], p1 = list[i], p2 = list[i + 1], p3 = list[min(list.count - 1, i + 2)]
                path.addCurve(to: p2, control1: CGPoint(x: p1.x + (p2.x - p0.x) / 6, y: p1.y + (p2.y - p0.y) / 6),
                              control2: CGPoint(x: p2.x - (p3.x - p1.x) / 6, y: p2.y - (p3.y - p1.y) / 6))
            }
        }
        let last = points.count - 1
        path.move(to: side(0, 1))
        smooth(points.indices.map { side($0, 1) })
        path.addArc(center: points[last], radius: widths[last] / 2, startAngle: angles[last] + .pi / 2, endAngle: angles[last] - .pi / 2, clockwise: true)
        smooth(points.indices.reversed().map { side($0, -1) })
        path.addArc(center: points[0], radius: widths[0] / 2, startAngle: angles[0] - .pi / 2, endAngle: angles[0] - .pi * 1.5, clockwise: true)
        path.closeSubpath()
        return path
    }

    var text: CGPath {
        let path = CGMutablePath()
        for word in words { path.addRoundedRect(in: CGRect(x: word.x, y: word.y - line / 2, width: word.width, height: line), cornerWidth: line / 2, cornerHeight: line / 2) }
        return path
    }
}
