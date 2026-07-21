//
//  ClaudeMark.swift
//  Claude Notch
//
//  The mark on the left of the notch — Claude's sunburst, and the button that takes you to the
//  session (`onTap`). Replaces Sentient's spinning ring; the layering trick is theirs (one additive
//  bloom pass under a sharp fill, over OLED black) because it's what makes something this small read
//  as LIT rather than drawn.
//
//  It turns while Claude works. The spin is wall-clock off a TimelineView — never per-frame @State —
//  and re-anchors on a speed change so the arms never jump. `.transaction { animation = nil }` is
//  load-bearing: without it the notch's morph spring interpolates the rotation and briefly spins the
//  mark BACKWARDS every time a phase changes.
//

import SwiftUI

/// Claude's sunburst: tapered arms radiating from a common centre, alternating long and short.
struct SunburstShape: Shape {
    var arms: Int = 12
    /// Half-width of an arm at the centre, as a fraction of the radius.
    var thickness: CGFloat = 0.16
    /// How far the short arms reach compared to the long ones.
    var shortRatio: CGFloat = 0.62

    func path(in rect: CGRect) -> Path {
        let c = CGPoint(x: rect.midX, y: rect.midY)
        let r = min(rect.width, rect.height) / 2
        var p = Path()
        for i in 0..<arms {
            let angle = (Double(i) / Double(arms)) * 2 * .pi
            let length = r * (i.isMultiple(of: 2) ? 1 : shortRatio)
            let hw = r * thickness
            let dir = CGPoint(x: cos(angle), y: sin(angle))
            let perp = CGPoint(x: -dir.y, y: dir.x)

            let tip  = CGPoint(x: c.x + dir.x * length, y: c.y + dir.y * length)
            let base = CGPoint(x: c.x - dir.x * hw * 0.4, y: c.y - dir.y * hw * 0.4)
            let left  = CGPoint(x: base.x + perp.x * hw, y: base.y + perp.y * hw)
            let right = CGPoint(x: base.x - perp.x * hw, y: base.y - perp.y * hw)

            // Taper to a soft point: the sides converge on the tip through a shallow curve, so the
            // arm reads as a brush stroke rather than a triangle.
            p.move(to: left)
            p.addQuadCurve(to: tip, control: CGPoint(x: left.x + dir.x * length * 0.7,
                                                     y: left.y + dir.y * length * 0.7))
            p.addQuadCurve(to: right, control: CGPoint(x: right.x + dir.x * length * 0.7,
                                                       y: right.y + dir.y * length * 0.7))
            p.closeSubpath()
        }
        return p
    }
}

struct ClaudeMark: View {
    var size: CGFloat = 17
    var phase: NotchPhase = .hidden
    var onTap: () -> Void = {}
    var onDoubleTap: () -> Void = {}

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var anchorAngle: Double = 0
    @State private var anchorTime: Double = Date().timeIntervalSinceReferenceDate

    /// Seconds per revolution. Still when idle — a mark that spins with nothing running is a lie.
    private func period(_ phase: NotchPhase) -> Double {
        switch phase {
        case .working: return 3.4
        case .blocked: return 9      // barely turning: stalled, not stopped
        case .done:    return 6
        default:       return .infinity
        }
    }

    private var tint: [Color] { Glow.stops(for: phase) }

    var body: some View {
        TimelineView(.animation(minimumInterval: reduceMotion ? 1 : 1.0 / 60.0)) { ctx in
            let t = ctx.date.timeIntervalSinceReferenceDate
            let p = period(phase)
            let angle = p.isFinite && !reduceMotion
                ? anchorAngle + (t - anchorTime) / p * 360
                : anchorAngle
            let fill = AngularGradient(colors: tint + [tint[0]], center: .center)

            ZStack {
                // ONE additive bloom pass. Stacking more blows the light stops past white and the
                // mark turns into a bright smudge at notch size.
                SunburstShape()
                    .fill(fill)
                    .blur(radius: size * 0.13)
                    .blendMode(.plusLighter)
                    .opacity(0.85)
                SunburstShape()
                    .fill(fill)
                // A small warm core so the arms look joined, not like separate slivers.
                Circle()
                    .fill(.white.opacity(0.9))
                    .frame(width: size * 0.14, height: size * 0.14)
                    .blur(radius: size * 0.03)
            }
            .frame(width: size, height: size)
            .rotationEffect(.degrees(angle))
        }
        .transaction { $0.animation = nil }
        .onChange(of: phase) { old, _ in
            // Re-base the spin so a speed change never snaps the arms to a new angle.
            let t = Date().timeIntervalSinceReferenceDate
            let p = period(old)
            if p.isFinite { anchorAngle += (t - anchorTime) / p * 360 }
            anchorTime = t
        }
        .contentShape(Rectangle())
        // Double-tap must be registered BEFORE the single so SwiftUI waits it out; the single fires
        // only once the double window lapses.
        .onTapGesture(count: 2, perform: onDoubleTap)
        .onTapGesture(perform: onTap)
        .help("Settings — double-click to open this session")
    }
}
