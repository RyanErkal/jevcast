import SwiftUI

/// The panel never changes size. Only its drawing contracts, leaving room around the rim for the glow.
struct DictationPill: View {
    static let size = CGSize(width: 132, height: 62)
    static let gatherDuration = 0.24
    static let closeDuration = 0.53

    enum Phase {
        case starting
        case recording
        case processing
        case completed

        var label: String {
            switch self {
            case .starting: return "Starting microphone"
            case .recording: return "Listening"
            case .processing: return "Transcribing"
            case .completed: return "Text inserted"
            }
        }
    }

    let phase: Phase
    let elapsed: TimeInterval
    var levels: [Double] = []
    var waveTime: TimeInterval = 0
    var reducedMotion = false

    var body: some View {
        Canvas { context, size in
            context.translateBy(x: size.width / 2, y: size.height / 2)
            let drawing = Drawing(context: context)
            if phase == .completed && !reducedMotion {
                drawing.close(at: elapsed)
                return
            }
            drawing.shell()
            switch phase {
            case .starting:
                drawing.start(at: reducedMotion ? 0.12 : elapsed)
            case .recording:
                drawing.wave(levels, at: reducedMotion ? 0 : waveTime)
            case .processing:
                if reducedMotion { drawing.star(radius: 6) }
                else {
                    if elapsed < Self.gatherDuration { drawing.wave(levels, at: waveTime, release: elapsed) }
                    drawing.gather(at: elapsed)
                }
            case .completed:
                drawing.star(radius: 9)
            }
        }
        .frame(width: Self.size.width, height: Self.size.height)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(phase.label)
    }

    struct Drawing {
        var context: GraphicsContext
        static let blue = Color(red: 0.32, green: 0.49, blue: 1)
        static let azure = Color(red: 0.30, green: 0.73, blue: 1)
        static let ice = Color(red: 0.53, green: 0.96, blue: 1)
        static let frost = Color(red: 0.85, green: 0.99, blue: 1)
        static let shellFill = Gradient(colors: [
            Color(red: 0.078, green: 0.094, blue: 0.137),
            Color(red: 0.027, green: 0.035, blue: 0.063),
            Color(red: 0.012, green: 0.016, blue: 0.031)
        ])
        static let rim = Gradient(stops: [
            .init(color: .white.opacity(0.53), location: 0),
            .init(color: .white.opacity(0.21), location: 0.24),
            .init(color: .white.opacity(0.10), location: 0.75),
            .init(color: .white.opacity(0.27), location: 1)
        ])

        func shell(width: Double = 104, height: Double = 34, opacity: Double = 1, glow: Double = 0) {
            guard height >= 0.25 else { return }
            let rect = CGRect(x: -width / 2, y: -height / 2, width: width, height: height)
            let path = Path(roundedRect: rect, cornerRadius: height / 2)
            let top = CGPoint(x: 0, y: rect.minY), bottom = CGPoint(x: 0, y: rect.maxY)
            var fill = context
            fill.opacity = opacity
            fill.addFilter(.shadow(color: .black.opacity(0.46), radius: 5, y: 3))
            fill.fill(path, with: .linearGradient(Self.shellFill, startPoint: top, endPoint: bottom))
            var rim = context
            rim.opacity = opacity
            rim.stroke(path, with: .linearGradient(Self.rim, startPoint: top, endPoint: bottom), lineWidth: 0.55)
            if glow > 0.01 {
                rim.stroke(path, with: .color(Self.ice.opacity(glow)), lineWidth: 0.65)
                rim.fill(path, with: .color(Self.azure.opacity(glow * 0.20)))
            }
        }

        func pixel(_ x: Double, _ y: Double, _ color: Color, _ opacity: Double, size: Double = 2) {
            guard opacity > 0.01 else { return }
            let rect = CGRect(x: x - size / 2, y: y - size / 2, width: size, height: size)
            context.fill(Path(rect), with: .color(color.opacity(min(1, opacity))))
        }

        func glow(_ color: Color, _ opacity: Double, _ width: Double, _ height: Double) {
            guard width > 0.1, height > 0.1, opacity > 0.01 else { return }
            var layer = context
            layer.scaleBy(x: width, y: height)
            let gradient = Gradient(colors: [color.opacity(opacity), color.opacity(0)])
            layer.fill(Path(CGRect(x: -1, y: -1, width: 2, height: 2)),
                       with: .radialGradient(gradient, center: .zero, startRadius: 0, endRadius: 1))
        }

        func star(radius: Double, opacity: Double = 1, flare: Double = 0) {
            guard radius > 0.1 else { return }
            glow(Self.azure, 0.42 * opacity, radius * 2.4, radius * 2.1)
            glow(Self.ice, 0.34 * opacity, radius * 1.15, radius * 1.1)
            glow(Self.frost, flare * 0.68, radius * 3.3, 2)
            // Fill the four arms first, then the stepped shoulders of the Jevcast star.
            for y in -6...6 {
                for x in -6...6 {
                    let near = min(abs(x), abs(y)), far = max(abs(x), abs(y))
                    guard near < 3 else { continue }
                    let distance = Double(far) + (near == 0 ? 0 : near == 1 ? 2.6 : 3.7)
                    let light = min(1, radius / 2 - distance + 0.55)
                    let color: Color = far < 2 ? .white : far < 3 ? Self.frost : far < 5 ? Self.ice : Self.azure
                    pixel(Double(x * 2), Double(y * 2), color, light * opacity)
                }
            }
        }
    }
}
