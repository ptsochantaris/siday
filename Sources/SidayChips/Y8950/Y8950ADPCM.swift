// Swift port Copyright (C) 2026 Paul Tsochantaris
// SPDX-License-Identifier: GPL-2.0-or-later
//
// A Swift port of emu8950's ADPCM (emuadpcm.c), Copyright (c) 2014 Mitsutaka Okazaki, under the MIT
// licence (see THIRD-PARTY.md). Its table of how the step grows is from ymdeltat.c, by Tatsuyuki
// Satoh. The names are the original's, as in the other ports here.

/// The sample player of Yamaha's Y8950, the MSX-AUDIO: the OPL's FM, with this beside it, which
/// plays sounds recorded as 4-bit ADPCM from a memory of its own of up to 256 KB. The memory is
/// written through the chip's registers, a byte at a time, and is played from at a rate set in them,
/// a step of up to 65,535/65,536 of a byte's half for each of the chip's samples.
///
/// It makes a sample whenever the FM does, at the same rate (`OPL_ADPCM_calc`). What it puts out lies
/// between the last two values decoded, as far along as the player is to the next, as in MAME's
/// YM-DELTA-T and in ymfm; emu8950 put out the two halves of each, which is duller (6 dB less at 6 to
/// 8 kHz than libvgm, which plays MAME's).
package struct Y8950ADPCM {
    private static let DMAX: UInt32 = 0x5FFF, DMIN: UInt32 = 0x7F, DDEF: UInt32 = 0x7F
    private static let DECODE_MAX: Int32 = 32767, DECODE_MIN: Int32 = -32768

    // Bits of register $07.
    private static let R07_RESET: UInt8 = 1, R07_SP_OFF: UInt8 = 8, R07_REPEAT: UInt8 = 16
    private static let R07_MEMORY_DATA: UInt8 = 32, R07_REC: UInt8 = 64, R07_START: UInt8 = 128
    // Bits of register $08.
    private static let R08_ROM: UInt8 = 1, R08_64K: UInt8 = 2
    // Bits of the status.
    private static let STATUS_PCM_BSY: UInt8 = 1, STATUS_BUF_RDY: UInt8 = 8, STATUS_EOS: UInt8 = 16

    package static let RAM_SIZE = 256 * 1024
    private static let ROM_SIZE = 256 * 1024

    private static let DELTA_ADDR_MAX: UInt32 = 1 << 16
    private static let DELTA_ADDR_MASK = DELTA_ADDR_MAX - 1

    /// This table's values are from ymdeltat.c by Tatsuyuki Satoh.
    private static let F: InlineArray<8, UInt32> = [57, 57, 57, 57, 77, 102, 128, 153]

    private(set) var reg = InlineArray<0x20, UInt8>(repeating: 0)
    /// The chip's memory: [0] RAM, [1] ROM.
    private var memory: (ram: [UInt8], rom: [UInt8])
    /// Which of the two `wave` reads from: true for the ROM.
    private var waveIsROM = false
    private var status: UInt8 = 0

    private var start_addr: UInt32 = 0
    private var stop_addr: UInt32 = 0
    /// The current play address, times two.
    private var play_addr: UInt32 = 0
    /// A sixteen-bit fraction of an address.
    private var delta_addr: UInt32 = 0
    private var delta_n: UInt32 = 0
    private var play_addr_mask: UInt32 = (1 << 19) - 1

    private(set) var play_start = false

    /// The last value decoded and the one before it. (Read by the tests, which check emu8950's own
    /// output, the two halves of these.)
    private(set) var output: (Int32, Int32) = (0, 0)
    private var diff: UInt32 = 0

    /// The player as it is after a reset (`OPL_ADPCM_new`), its memory blank.
    package init() {
        memory = ([UInt8](repeating: 0, count: Self.RAM_SIZE), [UInt8](repeating: 0, count: Self.ROM_SIZE))
        OPL_ADPCM_reset()
    }

    package mutating func OPL_ADPCM_reset() {
        reg = InlineArray(repeating: 0)
        play_start = false
        status = 0
        play_addr = 0
        start_addr = 0
        stop_addr = 0
        delta_addr = 0
        delta_n = 0
        waveIsROM = false
        play_addr_mask = reg[0x08] & Self.R08_64K != 0 ? (1 << 17) - 1 : (1 << 19) - 1
        output = (0, 0)
    }

    @inline(__always) private func wave(_ at: UInt32) -> UInt8 {
        waveIsROM ? memory.rom[Int(at)] : memory.ram[Int(at)]
    }

    /// Updates the ADPCM data stage (register $0F).
    @inline(__always) private mutating func update_stage() -> Bool {
        delta_addr &+= delta_n

        guard delta_addr & Self.DELTA_ADDR_MAX != 0 else { return false }
        delta_addr &= Self.DELTA_ADDR_MASK
        play_addr = (play_addr &+ 1) & play_addr_mask

        if play_addr == stop_addr & play_addr_mask {
            if reg[0x07] & Self.R07_REPEAT != 0 {
                play_addr = start_addr & play_addr_mask
            } else {
                play_start = false
                status |= Self.STATUS_EOS
            }
        } else {
            reg[0x0F] = wave(play_addr >> 1)
        }
        return true
    }

    @inline(__always) private mutating func update_output(_ val: UInt32) {
        output.1 = output.0

        let change = Int32(bitPattern: (diff &* ((val & 7) * 2 + 1)) >> 3)
        if val & 8 != 0 {
            output.0 -= change
        } else {
            output.0 += change
        }

        output.0 = min(max(Self.DECODE_MIN, output.0), Self.DECODE_MAX)
        diff = min(max(Self.DMIN, (diff &* Self.F[Int(val & 7)]) >> 6), Self.DMAX)
    }

    @inline(__always) private mutating func calc() -> Int32 {
        if play_start, update_stage() {
            let val: UInt32 = play_addr & 1 != 0 ? UInt32(reg[0x0F] & 0x0F) : UInt32(reg[0x0F] >> 4)
            update_output(val)
        }
        // (Between the last two values decoded, as far along as the player is to the next, as MAME's
        // YM-DELTA-T and ymfm have it; emu8950 took the two halves of each.)
        let along = Int64(delta_addr & Self.DELTA_ADDR_MASK)
        let between = (Int64(output.1) * (Int64(Self.DELTA_ADDR_MAX) - along) + Int64(output.0) * along) >> 16
        return Int32((between * Int64(reg[0x12])) >> 12)
    }

    /// The next sample.
    package mutating func OPL_ADPCM_calc() -> Int16 {
        if reg[0x07] & Self.R07_SP_OFF != 0 { return 0 }
        if !play_start { return 0 }
        return Int16(truncatingIfNeeded: calc())
    }

    /// Where an address in the registers is in the memory. Mode 0 is 256 KB of RAM, 1 the ROM, 2
    /// 64 KB of RAM.
    private static func decode_start_address(_ mode: UInt8, _ l: UInt8, _ h: UInt8) -> UInt32 {
        mode == 0 ? (UInt32(h) << 8 | UInt32(l)) << 2 : (UInt32(h) << 8 | UInt32(l)) << 5
    }

    private static func decode_stop_address(_ mode: UInt8, _ l: UInt8, _ h: UInt8) -> UInt32 {
        mode == 0 ? ((UInt32(h) << 8 | UInt32(l)) << 2) | 3 : ((UInt32(h) << 8 | UInt32(l)) << 5) | 31
    }

    /// Writes one of the registers that are the player's: $07 to $12 of the chip's.
    package mutating func OPL_ADPCM_writeReg(_ adr: Int, _ value: UInt8) {
        let adr = adr & 0x1F
        let data = value

        switch adr {
        case 0x07: // START/REC/MEM DATA/REPEAT/SP-OFF/RESET
            // On a real Y8950, PCM BSY follows the START bit as written, also with RESET and after
            // the end of a sample (as openMSX has it).
            if data & Self.R07_START != 0 {
                status |= Self.STATUS_PCM_BSY
            } else {
                status &= ~Self.STATUS_PCM_BSY
            }
            if data & Self.R07_RESET != 0 {
                play_start = false
                break
            }
            if data & Self.R07_START != 0 {
                play_start = true
                play_addr = start_addr & play_addr_mask
                delta_addr = 0
                output = (0, 0)
                diff = Self.DDEF
            } else {
                play_start = false
            }
            reg[0x07] = data
        case 0x08: // CSM/KEY BOARD SPLIT/SAMPLE/DA AD/64K/ROM
            reg[0x08] = data
            waveIsROM = reg[0x08] & Self.R08_ROM != 0
            play_addr_mask = reg[0x08] & Self.R08_64K != 0 ? (1 << 17) - 1 : (1 << 19) - 1
        case 0x09, 0x0A: // START ADDRESS (L, H)
            reg[adr] = data
            start_addr = Self.decode_start_address(reg[0x08] & 3, reg[0x09], reg[0x0A]) << 1
        case 0x0B, 0x0C: // STOP ADDRESS (L, H)
            reg[adr] = data
            stop_addr = Self.decode_stop_address(reg[0x08] & 3, reg[0x0B], reg[0x0C]) << 1
        case 0x0D, 0x0E: // PRESCALE (L, H)
            reg[adr] = data
        case 0x0F: // ADPCM DATA
            reg[0x0F] = data
            if reg[0x07] & Self.R07_REC != 0, reg[0x07] & Self.R07_MEMORY_DATA != 0 {
                let at = Int(play_addr >> 1)
                if waveIsROM { memory.rom[at] = data } else { memory.ram[at] = data }
                play_addr = (play_addr &+ 2) & play_addr_mask
            }
        case 0x10, 0x11: // DELTA-N (L, H)
            reg[adr] = data
            delta_n = UInt32(reg[0x11]) << 8 | UInt32(reg[0x10])
        case 0x12: // ENVELOPE CONTROL
            reg[0x12] = data
        default:
            break
        }
    }

    /// Its part of the chip's status: PCM BSY, BUF RDY, which is always set (as in the original:
    /// "not accurate but practically okay"), and EOS. (The IRQ bit is not in the original.)
    package var OPL_ADPCM_status: UInt8 { status | Self.STATUS_BUF_RDY }

    package mutating func OPL_ADPCM_resetStatus() {
        status = 0
    }

    /// Puts sound into the RAM, directly.
    package mutating func OPL_ADPCM_writeRAM(_ start: Int, _ data: [UInt8]) {
        guard start < Self.RAM_SIZE else { return }
        let length = min(data.count, Self.RAM_SIZE - start)
        memory.ram.replaceSubrange(start ..< start + length, with: data[0 ..< length])
    }

    /// Puts sound into the ROM, directly.
    package mutating func OPL_ADPCM_writeROM(_ start: Int, _ data: [UInt8]) {
        guard start < Self.ROM_SIZE else { return }
        let length = min(data.count, Self.ROM_SIZE - start)
        memory.rom.replaceSubrange(start ..< start + length, with: data[0 ..< length])
    }
}
