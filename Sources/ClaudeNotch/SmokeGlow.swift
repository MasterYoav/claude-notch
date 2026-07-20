//
//  SmokeGlow.swift
//  Claude Notch
//
//  The light that lives around the notch. Replaces the rotating AngularGradient the overlay started
//  with — a hard spectrum sweeping at a fixed rate reads as a loading spinner, and the notch should
//  read as something breathing, not something buffering.
//
//  Instead: a few big soft blobs drifting over the notch on slow, INCOMMENSURATE periods (23s, 29s,
//  31s… — pairwise coprime, so the whole field never returns to a previous arrangement and the eye
//  can't find the loop). They're composited additively over a dim base wash, then masked down to the
//  notch's perimeter, so what you actually see is milky light welling up and fading along the edge.
//
//  Cheap on purpose: the softness is the radial gradients' own falloff, NOT a blur filter, and the
//  whole field is ONE Canvas pass rather than a stack of blurred views. This draws continuously the
//  entire time Claude is working, so it has to cost nearly nothing.
//

import SwiftUI

struct SmokeGlow: View {
    var stops: [Color]
    var reduceMotion: Bool = false

    /// px/py: seconds per drift cycle on each axis — all pairwise coprime, and slow enough (23–53s)
    /// to read as smoke rather than motion. phx/phy: starting phase, so they don't launch in a row.
    /// scale: relative blob size, varied so the field never looks like a repeating pattern.
    /// pr: seconds per size-pulse cycle — each blob billows as well as drifts, which is what separates
    /// smoke from lights sliding past each other.
    private static let blobs: [(px: Double, py: Double, phx: Double, phy: Double, scale: Double, pr: Double)] = [
        (px: 29, py: 37, phx: 0.0, phy: 1.7, scale: 1.00, pr: 19),
        (px: 41, py: 23, phx: 2.1, phy: 0.4, scale: 0.78, pr: 27),
        (px: 53, py: 31, phx: 4.0, phy: 3.3, scale: 1.15, pr: 17),
        (px: 23, py: 43, phx: 1.2, phy: 5.1, scale: 0.66, pr: 31),
        (px: 37, py: 47, phx: 5.4, phy: 2.2, scale: 0.88, pr: 13),
        (px: 47, py: 29, phx: 3.7, phy: 4.6, scale: 0.92, pr: 23),
        (px: 31, py: 53, phx: 0.8, phy: 2.9, scale: 0.72, pr: 29),
    ]

    var body: some View {
        TimelineView(.animation(minimumInterval: reduceMotion ? 1 : 1.0 / 30.0)) { context in
            // Reduced motion gets the same field, frozen — the colour and depth survive, the drift
            // doesn't. A still frame at t=0 would bunch the blobs, so pick an arbitrary settled time.
            let t = reduceMotion ? 12.0 : context.date.timeIntervalSinceReferenceDate

            Canvas { gc, size in
                // Base wash: guarantees the whole rim stays lit. Without it the drift would open real
                // gaps and the notch would look like it was flickering out rather than breathing.
                gc.fill(Path(CGRect(origin: .zero, size: size)),
                        with: .color(mid.opacity(0.34)))

                // Additive so overlaps well up brighter — that's what makes it read as depth in the
                // smoke rather than flat shapes sliding past each other. Per-blob alpha stays low so
                // a pile-up brightens toward pale colour instead of clipping to white.
                gc.blendMode = .plusLighter

                for (i, b) in Self.blobs.enumerated() {
                    let colour = stops[i % stops.count]
                    // Drift mostly SIDEWAYS: the notch's perimeter is overwhelmingly the long top and
                    // bottom runs, so horizontal travel is what actually varies the light along the
                    // edge. Vertical travel carries a blob out through the rim, fading that stretch.
                    let x = size.width  * (0.5 + 0.62 * sin(2 * .pi * t / b.px + b.phx))
                    let y = size.height * (0.5 + 0.95 * cos(2 * .pi * t / b.py + b.phy))
                    // Sized so several span the width — big enough to always overlap a neighbour (an
                    // unbroken field, not travelling dots), small enough that the rim is never all one
                    // brightness. The pulse makes each one billow as it drifts.
                    let billow = 1 + 0.22 * sin(2 * .pi * t / b.pr + b.phx)
                    let r = max(size.width * 0.17 * b.scale * billow, size.height * 0.95)
                    let centre = CGPoint(x: x, y: y)
                    gc.fill(
                        Path(ellipseIn: CGRect(x: x - r, y: y - r, width: r * 2, height: r * 2)),
                        with: .radialGradient(
                            Gradient(stops: [
                                .init(color: colour.opacity(0.72), location: 0.0),
                                .init(color: colour.opacity(0.44), location: 0.45),
                                .init(color: colour.opacity(0.0),  location: 1.0),
                            ]),
                            center: centre, startRadius: 0, endRadius: r))
                }
            }
        }
    }

    /// The palette's middle stop — the colour the rim falls back to between blobs.
    private var mid: Color { stops[stops.count / 2] }
}
