// Copyright (C) 2026 Paul Tsochantaris
// SPDX-License-Identifier: GPL-2.0-or-later

@testable import SidayChips
import Testing

// The Y8950's sample player is a port of emu8950's, and is to give the numbers that gives.

/// The player while its registers are written at random, more often in the ways a player writes
/// them (sound put into its memory through register $0F, and played, repeated and stopped through
/// $07), and a hash of what it makes and of its status.
private func fuzzed(samples: Int, often: UInt32) -> (hash: UInt64, loud: Int) {
    var seed: UInt32 = 0xADC4
    func next() -> UInt32 {
        seed = seed &* 1_664_525 &+ 1_013_904_223
        return seed >> 8
    }
    let controls: [UInt8] = [0x80, 0x90, 0x60, 0x01, 0x00, 0x88, 0xA0, 0x70]
    var adpcm = Y8950ADPCM()
    var hash: UInt64 = 0xCBF2_9CE4_8422_2325
    var loud = 0
    for _ in 0 ..< samples {
        if next() & often == 0 {
            let r = next(), kind = r & 7
            var value = UInt8(truncatingIfNeeded: next())
            let reg: Int
            if kind == 0 {
                reg = 0x07
                value = controls[Int((r >> 3) & 7)]
            } else if kind <= 3 {
                reg = 0x0F
            } else if kind == 4 {
                reg = 0x08
                value &= 0x03
            } else {
                reg = 0x09 + Int((r >> 3) % 10)
                if reg == 0x0B || reg == 0x0C { value |= 0x10 }
            }
            adpcm.OPL_ADPCM_writeReg(reg, value)
        }
        let sample = adpcm.OPL_ADPCM_calc()
        hash = (hash ^ UInt64(UInt8(truncatingIfNeeded: sample))) &* 0x100_0000_01B3
        hash = (hash ^ UInt64(UInt8(truncatingIfNeeded: sample >> 8))) &* 0x100_0000_01B3
        hash = (hash ^ UInt64(adpcm.OPL_ADPCM_status)) &* 0x100_0000_01B3
        if sample > 64 || sample < -64 { loud += 1 }
    }
    return (hash, loud)
}

/// The hashes are of what emu8950's ADPCM itself makes, given the same writes.
@Test func y8950SamplesPlayAsEmu8950PlaysThem() {
    let busy = fuzzed(samples: 2_000_000, often: 15)
    #expect(busy.loud == 114_995)
    #expect(busy.hash == 0x9B84_8F1F_4245_215C)
    let steady = fuzzed(samples: 4_000_000, often: 255)
    #expect(steady.loud == 354_181)
    #expect(steady.hash == 0xDC9F_ABB0_9F9E_C4F9)
    let slow = fuzzed(samples: 4_000_000, often: 4095)
    #expect(slow.loud == 981_441)
    #expect(slow.hash == 0x174D_CCE4_584E_8A67)
}
