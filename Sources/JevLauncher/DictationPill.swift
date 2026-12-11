import SwiftUI

/// The panel never changes size. Only its drawing contracts, leaving room for a soft shadow.
struct DictationPill: View {
    static let size = CGSize(width: 132, height: 62)
    static let gatherDuration = 0.125
    static let closeDuration = 0.145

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
    var reducedMotion = false

    var body: some View {
        Canvas { context, size in
            context.translateBy(x: size.width / 2, y: size.height / 2)
            let close = phase == .completed ? Self.ease(elapsed / Self.closeDuration) : 0
            let fold = phase == .processing ? Self.ease(elapsed / Self.gatherDuration) : (phase == .completed ? 1.0 : 0.0)
            context.opacity = 1 - close
            if !reducedMotion {
                let scale = 1 - 0.16 * close
                context.scaleBy(x: scale, y: scale)
            }
            let drawing = Drawing(context: context)
            drawing.shell(width: reducedMotion ? 104 : 104 - 70 * fold)
            switch phase {
            case .starting:
                drawing.wave([], opacity: 0.5)
            case .recording:
                drawing.wave(levels)
            case .processing:
                if fold < 0.65 && !reducedMotion {
                    drawing.wave(levels, opacity: 1 - fold / 0.65, scale: 1 - fold)
                }
                let pulse = reducedMotion ? 1 : 0.8 + 0.2 * cos(elapsed * 8)
                drawing.star(opacity: reducedMotion ? 1 : Self.ease((fold - 0.4) / 0.6) * pulse)
            case .completed:
                drawing.star(opacity: 1)
            }
        }
        .frame(width: Self.size.width, height: Self.size.height)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(phase.label)
    }

    private static func ease(_ t: Double) -> Double {
        let u = min(1, max(0, t))
        return u * u * (3 - 2 * u)
    }

    struct Drawing {
        let context: GraphicsContext

        func shell(width: Double) {
            let rect = CGRect(x: -width / 2, y: -17, width: width, height: 34)
            var layer = context
            layer.addFilter(.shadow(color: .black.opacity(0.24), radius: 4, y: 2))
            layer.fill(Path(roundedRect: rect, cornerRadius: 17), with: .color(.black.opacity(0.88)))
        }
    }
}
