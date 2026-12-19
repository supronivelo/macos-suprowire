import AppKit
import SwiftUI

/// The plugin's palette. The darker variants are for light panels.
enum Theme {
    static func dynamic(light: UInt32, dark: UInt32) -> NSColor {
        NSColor(name: nil) { appearance in
            let isDark = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            return rgb(isDark ? dark : light)
        }
    }

    static func rgb(_ value: UInt32) -> NSColor {
        NSColor(srgbRed: CGFloat((value >> 16) & 0xff) / 255, green: CGFloat((value >> 8) & 0xff) / 255,
                blue: CGFloat(value & 0xff) / 255, alpha: 1)
    }

    static let wireBlueNS = dynamic(light: 0x265cfa, dark: 0x709bff)
    static let wireMintNS = dynamic(light: 0x00765f, dark: 0x5deec6)
    static let badgeTextNS = dynamic(light: 0xffffff, dark: 0x10233a)

    static let wireBlue = Color(nsColor: wireBlueNS)
    static let wireMint = Color(nsColor: wireMintNS)
    static let badgeText = Color(nsColor: badgeTextNS)
    static let sleeping = Color(nsColor: dynamic(light: 0x6748ad, dark: 0xc0adff))
    // Theme warning colors can be too pale for small text on a light panel.
    static let warning = Color(nsColor: dynamic(light: 0x8a5a00, dark: 0xffc35a))
    static let urgent = Color(nsColor: dynamic(light: 0xc0262d, dark: 0xff7a7a))
    static let ink = Color.primary
    static let muted = Color.primary.opacity(0.77)
    static let accent = Color.accentColor
    static let hover = Color.primary.opacity(0.08)

    static func activity(_ activity: String) -> Color {
        switch activity {
        case "working": return wireBlue
        case "idle": return wireMint
        case "sleeping": return sleeping
        case "waiting": return warning
        default: return urgent
        }
    }

    /// The app icon, from the app bundle or from the package resources.
    @MainActor static let mark: NSImage = {
        if let url = Bundle.main.url(forResource: "suprowire", withExtension: "png"),
           let image = NSImage(contentsOf: url) { return image }
        #if SWIFT_PACKAGE
        if let url = Bundle.module.url(forResource: "suprowire", withExtension: "png"),
           let image = NSImage(contentsOf: url) { return image }
        #endif
        return NSImage(size: NSSize(width: 32, height: 32))
    }()
}

/// A small parser for the plugin's SVG icon paths (M, L, H, V, A, Z in
/// absolute and relative form). Coordinates are in a 24 × 24 box.
struct SVGPath: Shape {
    let data: String

    func path(in rect: CGRect) -> Path {
        let scale = min(rect.width, rect.height) / 24
        var path = SVGPath.parse(data)
        path = path.applying(CGAffineTransform(scaleX: scale, y: scale))
        return path.offsetBy(dx: rect.minX, dy: rect.minY)
    }

    static func parse(_ data: String) -> Path {
        var tokens: [String] = []
        var number = ""
        func flush() {
            if !number.isEmpty { tokens.append(number); number = "" }
        }
        for ch in data {
            if ch.isLetter && ch != "e" {
                flush()
                tokens.append(String(ch))
            } else if ch == "-" && !number.isEmpty && !number.hasSuffix("e") {
                flush()
                number = "-"
            } else if ch == "." && number.contains(".") {
                flush()
                number = "."
            } else if ch == " " || ch == "," {
                flush()
            } else {
                number.append(ch)
            }
        }
        flush()

        var path = Path()
        var index = 0
        var command: Character = "M"
        var current = CGPoint.zero
        var start = CGPoint.zero
        func next() -> CGFloat {
            defer { index += 1 }
            return index < tokens.count ? CGFloat(Double(tokens[index]) ?? 0) : 0
        }
        while index < tokens.count {
            if let first = tokens[index].first, first.isLetter {
                command = first
                index += 1
                if command == "Z" || command == "z" {
                    path.closeSubpath()
                    current = start
                    continue
                }
            }
            let relative = command.isLowercase
            let base = relative ? current : .zero
            switch command.uppercased() {
            case "M":
                current = CGPoint(x: base.x + next(), y: base.y + next())
                start = current
                path.move(to: current)
                command = relative ? "l" : "L"
            case "L":
                current = CGPoint(x: base.x + next(), y: base.y + next())
                path.addLine(to: current)
            case "H":
                current = CGPoint(x: (relative ? current.x : 0) + next(), y: current.y)
                path.addLine(to: current)
            case "V":
                current = CGPoint(x: current.x, y: (relative ? current.y : 0) + next())
                path.addLine(to: current)
            case "A":
                let rx = next(), ry = next(), rotation = next(), large = next() != 0, sweep = next() != 0
                let end = CGPoint(x: base.x + next(), y: base.y + next())
                addArc(&path, from: current, to: end, rx: rx, ry: ry, rotation: rotation, large: large, sweep: sweep)
                current = end
            default:
                index += 1
            }
        }
        return path
    }

    /// SVG endpoint arc to center form (SVG 1.1, appendix F.6.5).
    static func addArc(_ path: inout Path, from p0: CGPoint, to p1: CGPoint, rx: CGFloat, ry: CGFloat,
                       rotation: CGFloat, large: Bool, sweep: Bool) {
        var rx = abs(rx), ry = abs(ry)
        if rx == 0 || ry == 0 || p0 == p1 {
            path.addLine(to: p1)
            return
        }
        let phi = rotation * .pi / 180
        let cosPhi = cos(phi), sinPhi = sin(phi)
        let dx = (p0.x - p1.x) / 2, dy = (p0.y - p1.y) / 2
        let x1 = cosPhi * dx + sinPhi * dy
        let y1 = -sinPhi * dx + cosPhi * dy
        let lambda = (x1 * x1) / (rx * rx) + (y1 * y1) / (ry * ry)
        if lambda > 1 {
            rx *= lambda.squareRoot()
            ry *= lambda.squareRoot()
        }
        let numerator = rx * rx * ry * ry - rx * rx * y1 * y1 - ry * ry * x1 * x1
        let denominator = rx * rx * y1 * y1 + ry * ry * x1 * x1
        var factor = (max(0, numerator) / denominator).squareRoot()
        if large == sweep { factor = -factor }
        let cx1 = factor * rx * y1 / ry
        let cy1 = -factor * ry * x1 / rx
        let cx = cosPhi * cx1 - sinPhi * cy1 + (p0.x + p1.x) / 2
        let cy = sinPhi * cx1 + cosPhi * cy1 + (p0.y + p1.y) / 2
        func angle(_ ux: CGFloat, _ uy: CGFloat, _ vx: CGFloat, _ vy: CGFloat) -> CGFloat {
            let a = atan2(ux * vy - uy * vx, ux * vx + uy * vy)
            return a
        }
        let theta = angle(1, 0, (x1 - cx1) / rx, (y1 - cy1) / ry)
        var delta = angle((x1 - cx1) / rx, (y1 - cy1) / ry, (-x1 - cx1) / rx, (-y1 - cy1) / ry)
        if !sweep && delta > 0 { delta -= 2 * .pi }
        if sweep && delta < 0 { delta += 2 * .pi }
        let segments = max(1, Int(ceil(abs(delta) / (.pi / 8))))
        for i in 1...segments {
            let t = theta + delta * CGFloat(i) / CGFloat(segments)
            let x = cx + rx * cos(t) * cosPhi - ry * sin(t) * sinPhi
            let y = cy + rx * cos(t) * sinPhi + ry * sin(t) * cosPhi
            path.addLine(to: CGPoint(x: x, y: y))
        }
    }
}

/// The stroked icons of `ActivityBadge.qml` and `GroupIcon.qml`, and the
/// client icons from Codicons (see `NOTICE`).
enum Icons {
    /// Template images for `Model.clientIcon`, from the app bundle or the package resources.
    @MainActor static let clients: [String: NSImage] = {
        var found: [String: NSImage] = [:]
        for name in ["openai", "claude"] {
            var url = Bundle.main.url(forResource: name, withExtension: "svg", subdirectory: "icons")
            #if SWIFT_PACKAGE
            if url == nil { url = Bundle.module.url(forResource: name, withExtension: "svg", subdirectory: "icons") }
            #endif
            guard let url, let image = NSImage(contentsOf: url) else { continue }
            image.isTemplate = true
            found[name] = image
        }
        return found
    }()

    static func activity(_ activity: String) -> String {
        switch activity {
        case "working": return "M2 12h5l3-9 4 18 3-9h5"
        case "idle": return "M4 13l5 5L20 6"
        case "sleeping": return "M20.9 13A9 9 0 0 1 11 3.1 9 9 0 1 0 20.9 13Z"
        case "waiting": return "M3 4h18v13H11l-5 4v-4H3z M12 8v2 M12 13v.1"
        default: return "M12 3L22 20H2z M12 9v4 M12 16.5v.1"
        }
    }

    static func group(_ section: String) -> String {
        switch section {
        case "local": return "M4 5h16v12H4z M2 20h20"
        case "other": return "M2 4h20v13H2z M12 17v4 M8 21h8"
        case "team": return "M16 8a4 4 0 1 1-8 0 4 4 0 1 1 8 0 M4 21v-2a5 5 0 0 1 5-5h6a5 5 0 0 1 5 5v2"
        default: return "M4 7h16v13H4z M12 3v4 M2 12v4 M22 12v4 M9 12v2 M15 12v2"
        }
    }
}

struct StrokeIcon: View {
    let path: String
    let color: Color
    var width: CGFloat = 2.2
    var size: CGFloat = 13

    var body: some View {
        SVGPath(data: path)
            .stroke(color, style: StrokeStyle(lineWidth: width * size / 24, lineCap: .round, lineJoin: .round))
            .frame(width: size, height: size)
    }
}
