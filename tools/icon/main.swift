// Generates App/Shared/AppIcon.icon and flat SVGs. Invoke via tools/icon/build.sh.
import CoreGraphics
import Foundation

let root = URL(fileURLWithPath: CommandLine.arguments[1])
let logo = LogoGeometry.regular

// MARK: - Shapes

func svg(_ path: CGPath) -> String {
    func f(_ p: CGPoint) -> String { String(format: "%.2f %.2f", p.x, p.y) }
    var d = ""
    path.applyWithBlock { e in
        let p = e.pointee.points
        switch e.pointee.type {
        case .moveToPoint: d += "M" + f(p[0])
        case .addLineToPoint: d += "L" + f(p[0])
        case .addQuadCurveToPoint: d += "Q" + f(p[0]) + " " + f(p[1])
        case .addCurveToPoint: d += "C" + f(p[0]) + " " + f(p[1]) + " " + f(p[2])
        case .closeSubpath: d += "Z"
        @unknown default: break
        }
    }
    return d
}
func file(_ body: String) -> String { "<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"1024\" height=\"1024\" viewBox=\"0 0 1024 1024\">\(body)</svg>\n" }
func shape(_ path: CGPath, _ fill: String = "#000") -> String { "<path d=\"\(svg(path))\" fill=\"\(fill)\"/>" }

let pens = logo.pens.map { LogoGeometry.outline($0) }
let stroke = pens[0].union(pens[1])
// Extend ink past pageEdge (+126) so it tucks under the handwriting layer without a seam.
let ink = stroke.intersection(CGPath(rect: CGRect(x: -100, y: -100, width: logo.pageEdge + 126, height: 1300), transform: nil))
let hand = stroke.intersection(CGPath(rect: CGRect(x: logo.pageEdge, y: -100, width: 1300, height: 1300), transform: nil))
func sheet(_ edge: CGFloat) -> CGPath { CGPath(rect: CGRect(x: -60, y: -60, width: edge + 60, height: 1144), transform: nil) }

// MARK: - Icon Composer

func color(_ hex: UInt32, _ alpha: Double = 1) -> String {
    "srgb:" + [hex >> 16 & 255, hex >> 8 & 255, hex & 255].map { String(format: "%.5f", Double($0) / 255) }.joined(separator: ",") + String(format: ",%.5f", alpha)
}
func gradient(_ top: UInt32, _ bottom: UInt32, _ alpha: Double = 1, _ alphaBottom: Double? = nil) -> [String: Any] {
    ["linear-gradient": [color(top, alpha), color(bottom, alphaBottom ?? alpha)]]
}
func fill(_ light: [String: Any], dark: [String: Any], tinted: [String: Any]? = nil) -> [[String: Any]] {
    [["value": light], ["appearance": "dark", "value": dark]] + (tinted.map { [["appearance": "tinted", "value": $0]] } ?? [])
}
let icon = root.appending(path: "App/Shared/AppIcon.icon"), assets = icon.appending(path: "Assets")
try? FileManager.default.removeItem(at: icon)
try FileManager.default.createDirectory(at: assets, withIntermediateDirectories: true)

func layer(_ name: String, _ path: CGPath, _ fills: [[String: Any]], glass: Bool = true) throws -> [String: Any] {
    try file(shape(path)).write(to: assets.appending(path: name + ".svg"), atomically: true, encoding: .utf8)
    return ["name": name, "image-name": name + ".svg", "glass": glass, "fill-specializations": fills]
}
func varying(_ layer: [String: Any], hiddenOutsideLight: Bool = false, elsewhere: (name: String, path: CGPath)? = nil) throws -> [String: Any] {
    var layer = layer
    if hiddenOutsideLight {
        layer["hidden-specializations"] = [["value": false], ["appearance": "dark", "value": true], ["appearance": "tinted", "value": true]]
    }
    if let elsewhere, let usual = layer.removeValue(forKey: "image-name") {
        try file(shape(elsewhere.path)).write(to: assets.appending(path: elsewhere.name + ".svg"), atomically: true, encoding: .utf8)
        layer["image-name-specializations"] = [["value": usual], ["appearance": "dark", "value": elsewhere.name + ".svg"], ["appearance": "tinted", "value": elsewhere.name + ".svg"]]
    }
    return layer
}
func group(_ name: String, shadow: Double, _ layers: [[String: Any]]) -> [String: Any] {
    ["name": name, "layers": layers, "shadow": ["kind": shadow > 0 ? "neutral" : "none", "opacity": shadow], "translucency": ["enabled": false, "value": 0.5]]
}

let white: UInt32 = 0xFFFFFF, edge = logo.pageEdge
let below = logo.sheetSteps.indices.map { edge + logo.sheetSteps[0...$0].reduce(0, +) }
let document: [String: Any] = [
    // Background (margin)
    "fill-specializations": fill(gradient(0xEC4237, 0xB01A1A), dark: gradient(0xC9332B, 0x7E1212)),
    "groups": [
        group("Handwriting", shadow: 0.35, [
            // Dark/tinted share one color across line and handwriting, so use the combined stroke.
            try varying(layer("5-hand", hand, fill(gradient(white, white), dark: gradient(white, 0xF4F4F5), tinted: gradient(white, white))), elsewhere: ("5-stroke", stroke)),
        ]),
        group("Text", shadow: 0, [
            try varying(layer("4-line", ink, fill(gradient(0x3A3A40, 0x141416), dark: gradient(white, 0xEDEDF0))), hiddenOutsideLight: true),
            try layer("3-words", logo.text, fill(gradient(0xC8C7C1, 0xBDBCB5), dark: gradient(0x66666E, 0x55555C), tinted: gradient(white, white, 0.5)), glass: false),
        ]),
        group("Page", shadow: 0.5, [
            try layer("2-page", sheet(edge), fill(gradient(white, 0xF4F3EE), dark: gradient(0x2A2A2F, 0x18181B), tinted: gradient(white, white, 0.20, 0.12))),
        ]),
        // Non-glass so only the top page catches specular highlights.
        group("Pages Below", shadow: 0.3, [
            try layer("1c-sheet", sheet(below[0]), fill(gradient(0xFAF1EE, 0xEBDAD5), dark: gradient(0x4A4A51, 0x34343A), tinted: gradient(0x787878, 0x666666)), glass: false),
            try layer("1b-sheet", sheet(below[1]), fill(gradient(0xEBD3CE, 0xD5B1AB), dark: gradient(0x38383E, 0x28282D), tinted: gradient(0x5C5C5C, 0x4E4E4E)), glass: false),
            try layer("1a-sheet", sheet(below[2]), fill(gradient(0xD3A49D, 0xB27E77), dark: gradient(0x28282D, 0x1C1C20), tinted: gradient(0x444444, 0x3A3A3A)), glass: false),
        ]),
    ],
    "supported-platforms": ["squares": "shared"],
]
try JSONSerialization.data(withJSONObject: document, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]).write(to: icon.appending(path: "icon.json"))

// MARK: - Flat SVGs

let corner = CGPath(roundedRect: CGRect(x: 0, y: 0, width: 1024, height: 1024), cornerWidth: 230, cornerHeight: 230, transform: nil)
for (name, page, line, words, margin, stack) in [
    ("mark-light", "#FFFFFF", "#141416", "#C4C3BD", "#C4231F", ["#F3E6E2", "#E0C2BC", "#C2918A"]),
    ("mark-dark", "#1C1C20", "#F4F4F5", "#5C5C64", "#A81E1B", ["#3F3F45", "#303036", "#232327"]),
] {
    let paper = zip(below, stack).reversed().map { shape(corner.intersection(sheet($0)), $1) }
    let all = [shape(corner, margin)] + paper + [shape(corner.intersection(sheet(edge)), page), shape(logo.text, words), shape(ink, line), shape(hand, "#FFFFFF")]
    try file(all.joined()).write(to: root.appending(path: "tools/icon/\(name).svg"), atomically: true, encoding: .utf8)
}
print("Wrote \(icon.path)")
