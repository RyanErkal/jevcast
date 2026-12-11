import SwiftUI

extension DictationPill.Drawing {
    private func smooth(_ t: Double, _ from: Double, _ to: Double) -> Double {
        let u = min(1, max(0, (t - from) / (to - from)))
        return u * u * (3 - 2 * u)
    }

    private func pulse(_ x: Double) -> Double { exp(-x * x) }

    func start(at time: Double) {
        let edge = 2 + min(1, time / 0.155) * 8
        for i in -10...10 where Double(abs(i)) <= edge {
            let light = 0.2 + 0.65 * pulse((Double(abs(i)) - edge + 1) / 2)
            pixel(Double(i) * 3.5, 0, Self.azure, light, size: 2.5)
        }
    }

    func wave(_ levels: [Double], at time: Double, release: Double = 0) {
        guard levels.count == 23 else { return }
        glow(Self.blue, (0.09 + 0.16 * levels[11]) * (1 - smooth(release, 0, 0.225)), 46, 14)
        for i in -11...11 {
            let column = Double(i), x = column * 3.5, distance = abs(column) / 11
            let level = levels[i + 11]
            let signal = pow(level, 0.95) * (1 - 0.93 * distance * distance)
            let remaining = 1 - smooth(release, 0.025 * (1 - distance), 0.245 - 0.14 * distance)
            let height = signal * (2.75 + 0.92 * cos(column * 1.93 + time * 3) + 0.38 * sin(column * 0.9 - time * 4))
            let alpha = (0.44 + 0.54 * level) * (1 - 0.42 * distance * distance)
            pixel(x, 0, signal > 0.55 ? .white : Self.ice, alpha * remaining, size: 2.5)
            for row in 1...3 {
                let intensity = min(1, (height * remaining + 0.55 - Double(row)) * 2.2)
                let color = row == 1 ? Self.frost : row == 2 ? Self.ice : Self.azure
                let y = Double(row) * 3.5
                pixel(x, y, color, intensity * remaining, size: 2.5)
                pixel(x, -y, color, intensity * remaining, size: 2.5)
            }
        }
    }

    /// The last spoken wave draws inward. The two trails can orbit for as long as delivery takes.
    func gather(at time: Double) {
        let pull = smooth(time, 0, DictationPill.gatherDuration), edge = 1 - pull
        for side in [-1.0, 1.0] {
            if edge > 0 {
                for i in 1...12 {
                    let light = pulse((Double(i) - edge * 12) / 2)
                    let x = Double(i) * 3.5 * side
                    pixel(x, 0, Self.frost, light * smooth(time, 0, 0.05), size: 2.5)
                    let trail = light * 0.85 * edge * smooth(time, 0, 0.08)
                    pixel(x, 3.5, Self.azure, trail)
                    pixel(x, -3.5, Self.azure, trail)
                }
            }
            for i in 0..<6 {
                let angle = (time - 0.2) * 2 * .pi / 0.64 - Double(i) * 0.14
                let x = side * (10 + 6 * cos(angle)).rounded() * 2
                let y = side * (1.9 * sin(angle)).rounded() * 2
                pixel(x, y, Self.ice, (0.83 - Double(i) * 0.14) * pull, size: 1.5)
            }
        }
        star(radius: pull * (5.6 + 1.3 * cos((time - 0.23) * 2 * .pi / 0.76)), opacity: pull)
    }

    /// Only a successful delivery contracts the capsule, lights its rim and extinguishes the star.
    func close(at time: Double) {
        let close = smooth(time, 0.015, 0.235)
        let settle = pulse((time - 0.257) / 0.052)
        let off = smooth(time, 0.335, 0.525)
        let diameter = 34 - 3.5 * settle
        shell(width: (104 - (104 - diameter) * close) * (1 - off), height: diameter * (1 - off),
              opacity: 1 - off * 0.85, glow: 0.61 * settle)
        for side in [-1.0, 1.0] {
            for i in 0..<5 {
                let x = side * (42 * (1 - close) + Double(i) * 2.5)
                pixel(x, 0, i == 0 ? Self.frost : Self.azure, sin(.pi * close) * (1 - Double(i) * 0.2),
                      size: 2 - Double(i) * 0.125)
            }
        }
        let flash = 5 * pulse((time - 0.231) / 0.071) + 1.1 * pulse((time - 0.327) / 0.065)
        star(radius: (4.95 + 1.6 * close + flash) * (1 - off), opacity: 1 - smooth(time, 0.46, 0.53), flare: settle)
    }
}
