//
//  Glow.swift
//  Claude Notch
//
//  The palette. Sentient's notch spins a full rainbow; ours speaks in ONE colour at a time, because
//  the colour IS the message — orange means working, red means Claude needs you, green means done.
//  Each phase gets a small band of neighbouring hues rather than a flat fill, so the ring still
//  FLOWS as it rotates instead of reading as a static outline. The first and last stop of every band
//  are identical: that's the wrap seam, and a mismatch there shows up as a hard edge sweeping round.
//

import SwiftUI

enum Glow {
    /// Claude's signature orange (#D97757) — the anchor the working band is built around.
    static let claude = Color(red: 0.851, green: 0.467, blue: 0.341)

    /// Working: amber → Claude orange → deep terracotta, and back. Warm the whole way round.
    static let working: [Color] = [
        Color(red: 0.949, green: 0.702, blue: 0.537),
        claude,
        Color(red: 0.769, green: 0.349, blue: 0.227),
        Color(red: 0.902, green: 0.565, blue: 0.400),
        Color(red: 0.949, green: 0.702, blue: 0.537),
    ]

    /// Blocked: Claude is stuck on you. Red, but a warm one — it belongs to the same family as the
    /// working glow, so the change reads as the SAME object changing mood, not a different alert.
    static let blocked: [Color] = [
        Color(red: 0.949, green: 0.545, blue: 0.545),
        Color(red: 0.886, green: 0.290, blue: 0.290),
        Color(red: 0.722, green: 0.196, blue: 0.196),
        Color(red: 0.925, green: 0.416, blue: 0.400),
        Color(red: 0.949, green: 0.545, blue: 0.545),
    ]

    /// Done: a calm green that doesn't shout. It only lives for two seconds.
    static let done: [Color] = [
        Color(red: 0.561, green: 0.851, blue: 0.659),
        Color(red: 0.247, green: 0.749, blue: 0.435),
        Color(red: 0.180, green: 0.580, blue: 0.333),
        Color(red: 0.404, green: 0.804, blue: 0.545),
        Color(red: 0.561, green: 0.851, blue: 0.659),
    ]

    static func stops(for phase: NotchPhase) -> [Color] {
        switch phase {
        case .blocked: return blocked
        case .done:    return done
        default:       return working   // working + typing both wear Claude orange
        }
    }
}
