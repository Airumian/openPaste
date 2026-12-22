import SwiftUI

// Measure from a fixed point on the glass, never from the moving button.
@Observable
final class OrbMagnet {
    static let origin = CGPoint(x: 30, y: 30)
    private(set) var offset = CGSize.zero

    func track(_ pointer: CGPoint?) {
        let next = pointer.map(Self.pull) ?? .zero
        if next != offset { offset = next }
    }

    static func pull(_ pointer: CGPoint) -> CGSize {
        let dx = pointer.x - origin.x
        let dy = pointer.y - origin.y
        let distance = hypot(dx, dy)
        guard distance < 112 else { return .zero }
        // Ease in at the perimeter and follow closely near the centre, without overshooting it.
        let u = max(0, (distance - 22) / 90)
        let falloff = 1 - u * u * (3 - 2 * u)
        let strength = 4.5 * falloff / hypot(20, distance)
        return CGSize(width: dx * strength, height: dy * strength)
    }
}

struct OrbTracking: ViewModifier {
    let magnet: OrbMagnet?

    func body(content: Content) -> some View {
        if let magnet {
            content.onContinuousHover { phase in
                switch phase {
                case .active(let point): magnet.track(point)
                case .ended: magnet.track(nil)
                }
            }
        } else {
            content
        }
    }
}

struct AmberOrb: View {
    let magnet: OrbMagnet
    let selected: Bool
    let busy: Bool
    let action: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduced
    @State private var hovered = false

    var body: some View {
        let pull = reduced ? CGSize.zero : magnet.offset
        let energetic = hovered || busy || pull != .zero
        Button(action: action) {
            TimelineView(.animation(minimumInterval: 1.0 / (energetic ? 60 : 30), paused: reduced))
            { time in
                let phase = reduced ? 0 : time.date.timeIntervalSinceReferenceDate
                let energy = hovered || busy ? 1.0 : selected ? 0.45 : 0
                let pulse = sin(phase * 1.55)
                AmberSurface(time: phase, energy: reduced ? 0 : energy, pulse: pulse)
                    .frame(width: 34, height: 34)
                    .scaleEffect(reduced ? 1 : hovered ? 1.36 : selected ? 1.18 : 1)
                    .brightness(hovered && reduced ? 0.14 : 0)
                    .background(alignment: .topLeading) {
                        // The 34 pt hit area begins 13 pt from both edges of the glass.
                        AmberReflection(
                            time: phase, energy: energy, pulse: pulse,
                            spread: hovered && !reduced ? 1 : 0, pull: pull
                        )
                        .frame(width: 344, height: 156)
                        .offset(x: -13 - pull.width, y: -13 - pull.height)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                    }
                    .animation(reduced ? nil : .spring(duration: 0.5, bounce: 0.2), value: hovered)
                    .animation(reduced ? nil : .easeOut(duration: 0.15), value: busy)
                    .animation(reduced ? nil : .easeOut(duration: 0.15), value: selected)
            }
            .accessibilityAddTraits(selected ? .isSelected : [])
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focusable(false)
        .onHover { hovered = $0 }
        .offset(pull)
        .animation(reduced ? nil : .spring(response: 0.85, dampingFraction: 1), value: pull)
        .accessibilityLabel(selected ? "Вернуться к истории" : "Подсказки для вставки")
        .help(
            selected
                ? "Вернуться к истории"
                : "Подобрать карточки для активного окна")
    }
}

// Both flow speeds run on the same clock. Blending their amplitudes avoids a phase jump on hover.
struct AmberSurface: View, Animatable {
    let time: Double
    var energy: Double
    let pulse: Double
    var animatableData: Double {
        get { energy }
        set { energy = newValue }
    }

    var body: some View {
        Canvas { context, size in
            let t = time
            let e = energy
            let center = CGPoint(x: size.width / 2, y: size.height / 2)
            let radius = size.width * 0.314 * (1 + pulse * (0.038 + 0.016 * e))
            let gold = Color(red: 1, green: 0.67, blue: 0.12)
            let amber = Color(red: 1, green: 0.38, blue: 0.045)
            let honey = Color(red: 1, green: 0.85, blue: 0.39)
            let copper = Color(red: 0.64, green: 0.21, blue: 0.045)
            let glint = Color(red: 1, green: 0.96, blue: 0.82)
            func point(_ angle: Double, _ scale: Double) -> CGPoint {
                CGPoint(
                    x: center.x + radius * scale * cos(angle),
                    y: center.y + radius * scale * sin(angle))
            }
            func membrane(_ scale: Double, _ phase: Double) -> Path {
                var path = Path()
                for i in 0..<72 {
                    let a = Double(i) * .pi / 36
                    let slow = 0.036 * sin(3 * a + 1.55 * t + phase) + 0.023 * cos(4 * a - 1.2 * t)
                    let fast = 0.052 * sin(4 * a - 4.4 * t + phase) + 0.032 * cos(5 * a + 3.8 * t)
                    let p = point(a, scale + slow + fast * e + 0.014 * sin(t * 2.1 + a * 2))
                    if i == 0 { path.move(to: p) } else { path.addLine(to: p) }
                }
                path.closeSubpath()
                return path
            }
            let shell = membrane(1, 0)
            let halo = Gradient(colors: [
                gold.opacity(0.37 + 0.13 * e + pulse * 0.07), amber.opacity(0.10 + pulse * 0.025),
                .clear,
            ])
            context.fill(
                Path(CGRect(origin: .zero, size: size)),
                with: .radialGradient(
                    halo, center: center, startRadius: radius * 0.8, endRadius: radius * 1.32))
            let light = point(1.25 + 0.34 * sin(t), 0.67)
            context.fill(shell, with: .radialGradient(
                Gradient(colors: [honey, gold, amber, copper, gold]),
                center: light, startRadius: 0, endRadius: radius * 1.83))
            context.clip(to: shell)

            // Broad transmitted light and broken specular reflections move at different depths.
            let drift = sin(1.55 * t) * 0.21 + e * sin(3.4 * t) * 0.13
            func reflection(_ path: Path, _ colors: [Color], angle: Double,
                            width: Double, blur: Double) {
                let paint = GraphicsContext.Shading.conicGradient(
                    Gradient(colors: colors), center: center, angle: .radians(angle))
                context.drawLayer { layer in
                    layer.addFilter(.blur(radius: blur))
                    layer.stroke(path, with: paint, lineWidth: radius * width)
                }
            }
            reflection(membrane(0.61, 2.2),
                [amber.opacity(0), copper.opacity(0.75), gold, honey, gold.opacity(0.1),
                 amber, honey.opacity(0.76), amber.opacity(0)],
                angle: t * 0.54 + drift, width: 0.39, blur: 1.45)
            reflection(membrane(0.88, 0.45),
                [gold, glint, amber, copper, gold, honey, amber, copper, gold],
                angle: 0.76 + drift, width: 0.20, blur: 0.62)
            let clear = glint.opacity(0)
            reflection(membrane(0.78, 1.5),
                [clear, glint.opacity(0.38), glint, clear, clear, clear, clear, clear,
                 glint.opacity(0.72), clear, clear, clear, clear, clear, clear, clear, clear],
                angle: -2.63 + drift, width: 0.15, blur: 0.44)
            reflection(membrane(0.93, 0),
                [clear, honey, clear, clear, clear, clear, glint.opacity(0.9), clear,
                 clear, clear, clear, honey.opacity(0.7), clear, clear, clear],
                angle: 0.62 - drift, width: 0.085, blur: 0.28)
        }
    }
}

// A diffuse pool under the orb and a narrow reflection along the curved glass edge.
struct AmberReflection: View, Animatable {
    let time: Double
    var energy: Double
    let pulse: Double
    var spread: Double
    var pull: CGSize
    var animatableData: AnimatablePair<AnimatablePair<Double, Double>, CGSize.AnimatableData> {
        get { AnimatablePair(AnimatablePair(energy, spread), pull.animatableData) }
        set {
            energy = newValue.first.first
            spread = newValue.first.second
            pull.animatableData = newValue.second
        }
    }

    var body: some View {
        Canvas { context, size in
            let e = energy
            let wave = cos(time * 1.7) + 0.6 * e * sin(time * 4)
            let light = CGPoint(
                x: OrbMagnet.origin.x + pull.width + wave * 3,
                y: OrbMagnet.origin.y + pull.height + pulse * 2)
            let gold = Color(red: 1, green: 0.65, blue: 0.31)
            let amber = Color(red: 1, green: 0.51, blue: 0.17)
            let glass = RoundedRectangle(cornerRadius: 28, style: .continuous)
                .path(in: CGRect(x: 0, y: 0, width: size.width + 80, height: size.height + 80))
            context.clip(to: glass)
            let power = (0.058 + 0.084 * e) * (1 + pulse * 0.22)
            // Stretch mostly along the header so the first card keeps its contrast.
            let stretch = 1.3 + 0.88 * spread
            let reach = (82 + 26 * e) * (1 + pulse * 0.13)
            var pool = context
            pool.scaleBy(x: stretch, y: 0.86)
            pool.fill(
                Path(CGRect(x: 0, y: 0, width: size.width, height: size.height * 2)),
                with: .radialGradient(
                    Gradient(colors: [
                        gold.opacity(power), amber.opacity(power * 0.56),
                        gold.opacity(power * (0.17 + spread * 0.08)), gold.opacity(0),
                    ]), center: CGPoint(x: light.x / stretch, y: light.y / 0.86),
                    startRadius: 6, endRadius: reach))
            context.opacity = 0.83 + pulse * 0.17
            let rim = GraphicsContext.Shading.radialGradient(
                Gradient(colors: [
                    gold.opacity(0.36 + e * 0.16), amber.opacity(0.15 + e * 0.08),
                    amber.opacity(0),
                ]),
                center: CGPoint(
                    x: 15 + pull.width * 0.7 + wave * 7, y: 14 + pull.height * 0.7 - wave * 6),
                startRadius: 2, endRadius: (108 + e * 10 + spread * 12) * (1 + pulse * 0.09))
            context.drawLayer { edge in
                edge.addFilter(.blur(radius: 7))
                edge.stroke(glass, with: rim, lineWidth: 14)
            }
            context.opacity *= 0.56
            context.stroke(glass, with: rim, lineWidth: 1.5)
        }
    }
}
