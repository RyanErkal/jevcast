import SwiftUI

extension DictationPill.Drawing {
    private static let ice = Color(red: 0.68, green: 0.91, blue: 1)

    /// The shape changes only when audio changes. A steady sound stays still.
    func wave(_ levels: [Double], opacity: Double = 1, scale: Double = 1) {
        for i in -11...11 {
            let level = levels.count == 23 ? levels[i + 11] : 0
            let distance = Double(abs(i)) / 11
            let taper = 1 - 0.86 * distance * distance
            let height = 2.5 + 20 * level * taper * scale
            let x = Double(i) * 3.5 * scale
            let bar = CGRect(x: x - 1.25, y: -height / 2, width: 2.5, height: height)
            let color = Color(red: 0.30 + 0.38 * level, green: 0.69 + 0.22 * level, blue: 1)
            context.fill(Path(roundedRect: bar, cornerRadius: 1.25),
                         with: .color(color.opacity(opacity * (0.44 + level * 0.56) * (1 - 0.3 * distance))))
        }
    }

    func star(opacity: Double) {
        var path = Path()
        path.move(to: CGPoint(x: 0, y: -8))
        for (x, y) in [(8.0, 0.0), (0, 8), (-8, 0), (0, -8)] {
            path.addQuadCurve(to: CGPoint(x: x, y: y), control: .zero)
        }
        path.closeSubpath()
        context.fill(path, with: .color(Self.ice.opacity(opacity)))
    }
}
