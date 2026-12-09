// Copyright (C) 2026 Paul Tsochantaris
// SPDX-License-Identifier: GPL-2.0-or-later

@testable import SidayChips
import Testing

// The Y8950's sample player is a port of emu8950's, and is to decode as that decodes. What it puts
// out is not emu8950's (the two halves of the last two values decoded) but between them, as far along
// as the player is to the next, as MAME's YM-DELTA-T has it: the tests make emu8950's from the values
// decoded, to check those against emu8950 itself, and keep a hash of siday's own as well.

/// The player while its registers are written at random, more often in the ways a player writes
/// them (sound put into its memory through register $0F, and played, repeated and stopped through
/// $07), and a hash of what emu8950 would make from the values it decodes and of its status, and one
/// of what it makes itself.
private func fuzzed(samples: Int, often: UInt32) -> (hash: UInt64, loud: Int, own: UInt64) {
    var seed: UInt32 = 0xADC4
    func next() -> UInt32 {
        seed = seed &* 1_664_525 &+ 1_013_904_223
        return seed >> 8
    }
    let controls: [UInt8] = [0x80, 0x90, 0x60, 0x01, 0x00, 0x88, 0xA0, 0x70]
    var adpcm = Y8950ADPCM()
    var hash: UInt64 = 0xCBF2_9CE4_8422_2325, own: UInt64 = 0xCBF2_9CE4_8422_2325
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
        let playing = adpcm.play_start && adpcm.reg[0x07] & 0x08 == 0
        let made = adpcm.OPL_ADPCM_calc()
        own = (own ^ UInt64(UInt16(bitPattern: made))) &* 0x100_0000_01B3
        let sample = playing ? Int16(truncatingIfNeeded: ((adpcm.output.0 + adpcm.output.1) * Int32(adpcm.reg[0x12])) >> 13) : 0
        hash = (hash ^ UInt64(UInt8(truncatingIfNeeded: sample))) &* 0x100_0000_01B3
        hash = (hash ^ UInt64(UInt8(truncatingIfNeeded: sample >> 8))) &* 0x100_0000_01B3
        hash = (hash ^ UInt64(adpcm.OPL_ADPCM_status)) &* 0x100_0000_01B3
        if sample > 64 || sample < -64 { loud += 1 }
    }
    return (hash, loud, own)
}

/// The first hashes are of what emu8950's ADPCM itself makes, given the same writes; `own` pins siday's.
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
    #expect(busy.own == 0xFE2C_04B6_55D7_858C)
    #expect(steady.own == 0xBEF1_53FA_B454_4FB7)
    #expect(slow.own == 0x1638_552D_767A_E278)
}
