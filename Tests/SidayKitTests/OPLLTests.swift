// Copyright (C) 2026 Paul Tsochantaris
// SPDX-License-Identifier: GPL-2.0-or-later

@testable import SidayChips
import Testing

// The OPLL is a port of Nuked-OPLL, and is to give the numbers that gives.

/// The chip, step by step, while registers picked at random are set to values picked at random,
/// spaced as a driver spaces its writes (an address, a few steps, the data, twenty-odd steps), and a
/// hash of what it puts out.
/// - Parameters:
///   - steps: how many steps of the chip to take.
///   - often: a write is begun, when none is under way, before one step in this many, less one.
///   - kind: which of the chips.
private func fuzzed(steps: Int, often: UInt32, kind: OPLLChip.Kind) -> (hash: UInt64, loud: Int) {
    var seed: UInt32 = 0x51DA4
    func next() -> UInt32 {
        seed = seed &* 1_664_525 &+ 1_013_904_223
        return seed >> 8
    }
    var chip = OPLLChip(kind)
    var hash: UInt64 = 0xCBF2_9CE4_8422_2325
    var loud = 0
    var phase = 0, wait: UInt32 = 0
    var value: UInt8 = 0
    for _ in 0 ..< steps {
        if phase == 0 {
            if next() & often == 0 {
                let r = next()
                // Half to any register, half to the drums' or the last channel's key.
                let reg = r & 0x100 != 0 ? UInt8(r & 0x3F) : UInt8(0x0E + ((r >> 9) & 1) * 0x22)
                value = UInt8(truncatingIfNeeded: next())
                chip.OPLL_Write(0, reg)
                phase = 1
                wait = 2 + (next() & 3)
            }
        } else {
            wait -= 1
            if wait == 0 {
                if phase == 1 {
                    chip.OPLL_Write(1, value)
                    phase = 2
                    wait = 20 + (next() & 7)
                } else {
                    phase = 0
                }
            }
        }
        let made = chip.OPLL_Clock()
        for sample in [made.m, made.r] {
            hash = (hash ^ UInt64(UInt8(truncatingIfNeeded: sample))) &* 0x100_0000_01B3
            hash = (hash ^ UInt64(UInt8(truncatingIfNeeded: sample >> 8))) &* 0x100_0000_01B3
            if sample > 64 || sample < -64 { loud += 1 }
        }
    }
    return (hash, loud)
}

/// The instruments built in and the listener's own, the drums, the vibrato and tremolo, and three of
/// the chips come up in these. The hashes are of what Nuked-OPLL 1.0.2 itself puts out, given the
/// same writes at the same steps.
@Test func opllChipPlaysWhatNukedOPLLPlays() {
    // Writes thick and fast.
    let busy = fuzzed(steps: 3_600_000, often: 63, kind: .ym2413)
    #expect(busy.loud == 109_377)
    #expect(busy.hash == 0x183B_23BE_4E90_34E0)
    // Fewer, so that notes last and envelopes run their course.
    let slow = fuzzed(steps: 3_600_000, often: 1023, kind: .ym2413)
    #expect(slow.loud == 285_659)
    #expect(slow.hash == 0xDD28_FD02_F752_B5CC)
    // Konami's VRC VII, whose drums are always on and which has only the melody's output, and the
    // YM2413B, which puts its sound out without the YM2413's offset.
    let vrc7 = fuzzed(steps: 1_800_000, often: 255, kind: .ds1001)
    #expect(vrc7.loud == 56455)
    #expect(vrc7.hash == 0x978B_D4F2_8E28_F1BF)
    let b = fuzzed(steps: 1_800_000, often: 255, kind: .ym2413b)
    #expect(b.loud == 49895)
    #expect(b.hash == 0x3D71_985E_0E92_611A)
}
