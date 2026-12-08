// Swift port Copyright (C) 2026 Paul Tsochantaris
// SPDX-License-Identifier: GPL-2.0-or-later
//
// A Swift port of Nuked-OPLL 1.0.2, Copyright (C) 2019-2023 Nuke.YKT, which is free software under
// the GNU General Public License, version 2 or any later version (see THIRD-PARTY.md). Its own
// thanks:
//
//      siliconpr0n.org (digshadow, John McMaster):
//          VRC VII decap and die shot.
//
// The names are the original's, as in the other ports here.

/// Yamaha's YM2413, the OPLL: the FM chip of the MSX's FM-PAC and MSX-MUSIC, and of the Sega Master
/// System's FM unit, and its kin (Konami's VRC VII, and Yamaha's YM2413B, YMF281, YM2420 and YM2423).
///
/// It is an OPL2 made small: nine channels of two operators, three of which can be turned into five
/// drums, playing fifteen instruments built into the chip and one more of the listener's own. A
/// channel is given an instrument, a volume and a note, and the chip does the rest. This is a model
/// of the chip itself, step by step, made by its author from the die, and gives the numbers the chip
/// gives.
///
/// The chip works in eighteen steps, `OPLL_Clock`, each of four ticks of its clock, and in each it
/// puts out one operator's sound, the melody's and the drums' apart: a sample is what the eighteen
/// put out, added up, which is a sample for every 72 ticks of its clock (49,716 a second for the
/// MSX's 3.58 MHz). Bringing that to another rate is left to whoever uses it. A write takes effect
/// only once the chip has come round to it: an address wants three steps before the data that
/// follows it, and the data twenty-one before the next address.
package struct OPLLChip {
    /// The steps the chip takes for each sample.
    package static let stepsPerSample = 18

    /// The kinds of chip, as Nuked-OPLL numbers them.
    package enum Kind: UInt32, Sendable {
        case ym2413 = 0, ds1001, ym2413b, ymf281, ymf281b, ym2420, ym2423
    }

    /// An instrument, built in or the listener's own.
    package struct Patch: Sendable {
        var tl: UInt8 = 0, dc: UInt8 = 0, dm: UInt8 = 0, fb: UInt8 = 0
        var am = InlineArray<2, UInt8>(repeating: 0), vib = InlineArray<2, UInt8>(repeating: 0)
        var et = InlineArray<2, UInt8>(repeating: 0), ksr = InlineArray<2, UInt8>(repeating: 0)
        var multi = InlineArray<2, UInt8>(repeating: 0), ksl = InlineArray<2, UInt8>(repeating: 0)
        var ar = InlineArray<2, UInt8>(repeating: 0), dr = InlineArray<2, UInt8>(repeating: 0)
        var sl = InlineArray<2, UInt8>(repeating: 0), rr = InlineArray<2, UInt8>(repeating: 0)

        init() {}

        /// From the original's table, a row of its numbers in their order.
        init(_ row: [UInt8]) {
            tl = row[0]; dc = row[1]; dm = row[2]; fb = row[3]
            am = [row[4], row[5]]; vib = [row[6], row[7]]; et = [row[8], row[9]]; ksr = [row[10], row[11]]
            multi = [row[12], row[13]]; ksl = [row[14], row[15]]; ar = [row[16], row[17]]
            dr = [row[18], row[19]]; sl = [row[20], row[21]]; rr = [row[22], row[23]]
        }
    }

    private static let eg_num_attack: UInt8 = 0, eg_num_decay: UInt8 = 1, eg_num_sustain: UInt8 = 2, eg_num_release: UInt8 = 3
    private static let rm_num_bd0: UInt32 = 0, rm_num_hh: UInt32 = 1, rm_num_tom: UInt32 = 2, rm_num_bd1: UInt32 = 3
    private static let rm_num_sd: UInt32 = 4, rm_num_tc: UInt32 = 5
    private static let opll_patch_1 = 0, opll_patch_drum_0 = 15

    private static let ch_offset: InlineArray<18, Int> = [1, 2, 0, 1, 2, 3, 4, 5, 3, 4, 5, 6, 7, 8, 6, 7, 8, 0]
    private static let pg_multi: InlineArray<16, UInt32> = [1, 2, 4, 6, 8, 10, 12, 14, 16, 18, 20, 20, 24, 24, 30, 30]
    private static let eg_stephi: InlineArray<16, UInt8> = [0, 0, 0, 0, 1, 0, 0, 0, 1, 0, 1, 0, 1, 1, 1, 0]
    private static let eg_ksltable: InlineArray<16, Int32> = [0, 32, 40, 45, 48, 51, 53, 55, 56, 58, 59, 60, 61, 62, 63, 64]

    private let chip_type: Kind
    /// The step the next `OPLL_Clock` will take, from 0 to 17. (Stored, and read where it is kept: a
    /// property worked out from it would be read from a copy of the whole chip, made for each read.)
    package private(set) var cycles = 0
    /// The chip's instruments, and its tables of a quarter of a sine (as logarithms) and of powers of
    /// two: the chip's own, kept in it. (Read from a global array, each read was a call that checked
    /// the array was made, for every operator at every step.)
    private let patchrom: InlineArray<21, Patch>
    private let logSinROM: InlineArray<256, UInt16>
    private let expROM: InlineArray<256, UInt16>
    /* IO */
    private var write_data: UInt8 = 0
    private var write_a: UInt8 = 0, write_d: UInt8 = 0
    private var write_a_en: UInt8 = 0, write_d_en: UInt8 = 0
    private var write_fm_address: UInt8 = 0, write_fm_data: UInt8 = 0
    private var write_mode_address: UInt8 = 0
    private var address: UInt8 = 0, data: UInt8 = 0
    /* Envelope generator */
    private var eg_counter_state: UInt8 = 0, eg_counter_state_prev: UInt8 = 0
    private var eg_timer: UInt32 = 0
    private var eg_timer_low_lock: UInt8 = 0, eg_timer_carry: UInt8 = 0
    private var eg_timer_shift: UInt8 = 0, eg_timer_shift_lock: UInt8 = 0, eg_timer_shift_stop: UInt8 = 0
    private var eg_state = InlineArray<18, UInt8>(repeating: OPLLChip.eg_num_release)
    private var eg_level = InlineArray<18, UInt8>(repeating: 0x7F)
    private var eg_kon: UInt8 = 0
    private var eg_dokon: UInt32 = 0
    private var eg_off: UInt8 = 0, eg_rate: UInt8 = 0, eg_maxrate: UInt8 = 0, eg_zerorate: UInt8 = 0
    private var eg_inc_lo: UInt8 = 0, eg_inc_hi: UInt8 = 0, eg_rate_hi: UInt8 = 0
    private var eg_sl: UInt16 = 0, eg_ksltl: UInt16 = 0
    private var eg_out: UInt8 = 0x7F, eg_silent: UInt8 = 0
    /* Phase generator */
    private var pg_out: UInt16 = 0
    private var pg_inc: UInt32 = 0
    private var pg_phase = InlineArray<18, UInt32>(repeating: 0)
    private var pg_phase_next: UInt32 = 0
    /* Operator */
    private var op_fb1 = InlineArray<9, Int16>(repeating: 0), op_fb2 = InlineArray<9, Int16>(repeating: 0)
    private var op_fbsum: Int16 = 0, op_mod: Int16 = 0
    private var op_neg: UInt8 = 0
    private var op_logsin: UInt16 = 0, op_exp_m: UInt16 = 0, op_exp_s: UInt16 = 0
    /* Channel */
    private var ch_out: Int16 = 0
    private var ch_out_hh: Int16 = 0, ch_out_tm: Int16 = 0, ch_out_bd: Int16 = 0, ch_out_sd: Int16 = 0, ch_out_tc: Int16 = 0
    /* LFO */
    private var lfo_counter: UInt16 = 0
    private var lfo_vib_counter: UInt8 = 0
    private var lfo_am_counter: UInt16 = 0
    private var lfo_am_step: UInt8 = 0, lfo_am_dir: UInt8 = 0, lfo_am_car: UInt8 = 0, lfo_am_out: UInt8 = 0
    /* Register set */
    private var fnum = InlineArray<9, UInt16>(repeating: 0)
    private var block = InlineArray<9, UInt8>(repeating: 0)
    private var kon = InlineArray<9, UInt8>(repeating: 0), son = InlineArray<9, UInt8>(repeating: 0)
    private var vol = InlineArray<9, UInt8>(repeating: 0), inst = InlineArray<9, UInt8>(repeating: 0)
    /// The rhythm register, whose bit 5 makes the last three channels the five drums.
    package private(set) var rhythm: UInt8 = 0
    private var testmode: UInt8 = 0
    private var patch = Patch()
    private var c_tl: UInt8 = 0, c_dc: UInt8 = 0, c_dm: UInt8 = 0, c_fb: UInt8 = 0, c_am: UInt8 = 0, c_vib: UInt8 = 0
    private var c_et: UInt8 = 0, c_ksr: UInt8 = 0, c_ksr_freq: UInt8 = 0, c_ksl_freq: UInt8 = 0, c_ksl_block: UInt8 = 0
    private var c_multi: UInt8 = 0, c_ksl: UInt8 = 0
    private var c_adrr = InlineArray<3, UInt8>(repeating: 0)
    private var c_sl: UInt8 = 0
    private var c_fnum: UInt16 = 0, c_block: UInt16 = 0
    /* Rhythm mode */
    /// The original's `int8_t`, kept as its bits: it is shifted as a signed number (`rm_enableShift`).
    private var rm_enable: UInt8 = 0
    private var rm_noise: UInt32 = 0
    private var rm_select: UInt32 = OPLLChip.rm_num_tc + 1
    private var rm_hh_bit2: UInt8 = 0, rm_hh_bit3: UInt8 = 0, rm_hh_bit7: UInt8 = 0, rm_hh_bit8: UInt8 = 0
    private var rm_tc_bit3: UInt8 = 0, rm_tc_bit5: UInt8 = 0

    private var output_m: Int16 = 0, output_r: Int16 = 0

    /// The chip as it is after a reset (`OPLL_Reset`).
    package init(_ kind: Kind = .ym2413) {
        chip_type = kind
        if kind == .ds1001 {
            // Rhythm mode is always on.
            rhythm = 0x20
            rm_enable = 0x80
        }
        let patches = switch kind {
        case .ds1001: opllPatchesDS1001
        case .ymf281, .ymf281b: opllPatchesYMF281
        case .ym2423: opllPatchesYM2423
        case .ym2413, .ym2413b, .ym2420: opllPatchesYM2413
        }
        patchrom = InlineArray { patches[$0] }
        logSinROM = InlineArray { opllLogSinROM[$0] }
        expROM = InlineArray { opllExpROM[$0] }
    }

    @inline(always) private mutating func OPLL_DoIO() {
        // Write signal check.
        write_a_en = write_a & 0x03 == 0x01 ? 1 : 0
        write_d_en = write_d & 0x03 == 0x01 ? 1 : 0
        write_a <<= 1
        write_d <<= 1
    }

    @inline(always) private mutating func OPLL_DoModeWrite() {
        guard write_mode_address & 0x10 != 0, write_d_en != 0 else { return }
        let slot = Int(write_mode_address & 0x01)
        switch write_mode_address & 0x0F {
        case 0x00, 0x01:
            patch.multi[slot] = write_data & 0x0F
            patch.ksr[slot] = (write_data >> 4) & 0x01
            patch.et[slot] = (write_data >> 5) & 0x01
            patch.vib[slot] = (write_data >> 6) & 0x01
            patch.am[slot] = (write_data >> 7) & 0x01
        case 0x02:
            patch.ksl[0] = (write_data >> 6) & 0x03
            patch.tl = write_data & 0x3F
        case 0x03:
            patch.ksl[1] = (write_data >> 6) & 0x03
            patch.dc = (write_data >> 4) & 0x01
            patch.dm = (write_data >> 3) & 0x01
            patch.fb = write_data & 0x07
        case 0x04, 0x05:
            patch.dr[slot] = write_data & 0x0F
            patch.ar[slot] = (write_data >> 4) & 0x0F
        case 0x06, 0x07:
            patch.rr[slot] = write_data & 0x0F
            patch.sl[slot] = (write_data >> 4) & 0x0F
        case 0x0E:
            rhythm = write_data & 0x3F
            if chip_type == .ds1001 { rhythm |= 0x20 }
            rm_enable = (rm_enable & 0x7F) | ((rhythm << 2) & 0x80)
        case 0x0F:
            testmode = write_data & 0x0F
        default:
            break
        }
    }

    @inline(always) private mutating func OPLL_DoRegWrite(_ cycles: Int) {
        // Address.
        if write_a_en != 0 {
            if write_data & 0xC0 == 0x00 {
                // FM write.
                write_fm_address = 1
                address = write_data
            } else {
                write_fm_address = 0
            }
        }
        // Data.
        if write_fm_address != 0, write_d_en != 0 {
            data = write_data
        }

        // Update registers.
        if write_fm_data != 0, write_a_en == 0 {
            if Int(address & 0x0F) == cycles, cycles < 16 {
                let channel = cycles % 9
                switch address & 0xF0 {
                case 0x10:
                    if chip_type == .ym2420 {
                        fnum[channel] = (fnum[channel] & 0x0F) | (UInt16(data & 0x1F) << 4)
                        block[channel] = (data >> 5) & 0x07
                    } else {
                        fnum[channel] = (fnum[channel] & 0x100) | UInt16(data)
                    }
                case 0x20:
                    if chip_type == .ym2420 {
                        fnum[channel] = (fnum[channel] & 0x1F0) | UInt16(data & 0x0F)
                    } else {
                        fnum[channel] = (fnum[channel] & 0xFF) | (UInt16(data & 0x01) << 8)
                        block[channel] = (data >> 1) & 0x07
                    }
                    kon[channel] = (data >> 4) & 0x01
                    son[channel] = (data >> 5) & 0x01
                case 0x30:
                    vol[channel] = data & 0x0F
                    inst[channel] = (data >> 4) & 0x0F
                default:
                    break
                }
            }
        }

        if write_a_en != 0 {
            write_fm_data = 0
        }
        if write_fm_address != 0, write_d_en != 0 {
            write_fm_data = 1
        }
        if write_a_en != 0 {
            if write_data & 0xF0 == 0x00 {
                write_mode_address = 0x10 | (write_data & 0x0F)
            } else {
                write_mode_address = 0x00
            }
        }
    }

    /// The instrument for the operator of the step, as the chip picks it. (`mutating`, though it
    /// changes nothing: read from a borrowed chip, its table of instruments was copied whole.)
    @inline(always) private mutating func patchForStep(_ instr: UInt8) -> Patch {
        if rm_select <= Self.rm_num_tc {
            return patchrom[Self.opll_patch_drum_0 + Int(rm_select)]
        }
        if instr > 0 {
            return patchrom[Self.opll_patch_1 + Int(instr) - 1]
        }
        return patch
    }

    @inline(always) private mutating func OPLL_PreparePatch1(_ cycles: Int) {
        let mcsel = ((cycles + 1) / 3) & 0x01
        let ch = Self.ch_offset[cycles]
        let patch = patchForStep(inst[ch])
        if rm_select == Self.rm_num_hh || rm_select == Self.rm_num_tom {
            c_tl = inst[ch] << 2
        } else if mcsel == 1 {
            c_tl = vol[ch] << 2
        } else {
            c_tl = patch.tl
        }

        c_adrr[0] = patch.ar[mcsel]
        c_adrr[1] = patch.dr[mcsel]
        c_adrr[2] = patch.rr[mcsel]
        c_et = patch.et[mcsel]
        c_ksr = patch.ksr[mcsel]
        c_ksl = patch.ksl[mcsel]
        c_ksr_freq = (block[ch] << 1) | UInt8(fnum[ch] >> 8)
        c_ksl_freq = UInt8(truncatingIfNeeded: fnum[ch] >> 5)
        c_ksl_block = block[ch]
    }

    @inline(always) private mutating func OPLL_PreparePatch2(_ cycles: Int) {
        let mcsel = ((cycles + 1) / 3) & 0x01
        let ch = Self.ch_offset[cycles]
        let patch = patchForStep(inst[ch])

        c_fnum = fnum[ch]
        c_block = UInt16(block[ch])

        c_multi = patch.multi[mcsel]
        c_sl = patch.sl[mcsel]
        c_fb = patch.fb
        c_vib = patch.vib[mcsel]
        c_am = patch.am[mcsel]
        c_dc <<= 1
        c_dm <<= 1
        c_dc |= patch.dc
        c_dm |= patch.dm
    }

    @inline(always) private mutating func OPLL_PhaseGenerate(_ cycles: Int) {
        pg_phase[(cycles + 17) % 18] = pg_phase_next &+ pg_inc

        let ismod: Bool
        if rm_enable & 0x40 != 0, cycles == 13 || cycles == 14 {
            ismod = false
        } else {
            ismod = ((cycles + 3) / 3) & 1 != 0
        }
        let phase = pg_phase[cycles]
        // Key-on event check.
        if testmode & 0x04 != 0 || (ismod && eg_dokon & 0x8000 != 0) || (!ismod && eg_dokon & 0x01 != 0) {
            pg_phase_next = 0
        } else {
            pg_phase_next = phase
        }
        // Rhythm mode.
        if cycles == 13 {
            rm_hh_bit2 = UInt8((phase >> (2 + 9)) & 1)
            rm_hh_bit3 = UInt8((phase >> (3 + 9)) & 1)
            rm_hh_bit7 = UInt8((phase >> (7 + 9)) & 1)
            rm_hh_bit8 = UInt8((phase >> (8 + 9)) & 1)
        } else if cycles == 17, rm_enable & 0x80 != 0 {
            rm_tc_bit3 = UInt8((phase >> (3 + 9)) & 1)
            rm_tc_bit5 = UInt8((phase >> (5 + 9)) & 1)
        }
        var out: UInt16
        if rm_enable & 0x80 != 0 {
            switch cycles {
            case 13:
                // HH
                let rm_bit = (rm_hh_bit2 ^ rm_hh_bit7) | (rm_hh_bit3 ^ rm_tc_bit5) | (rm_tc_bit3 ^ rm_tc_bit5)
                out = UInt16(rm_bit) << 9
                if (UInt32(rm_bit) ^ (rm_noise & 1)) != 0 {
                    out |= 0xD0
                } else {
                    out |= 0x34
                }
            case 16:
                // SD
                out = (UInt16(rm_hh_bit8) << 9) | (UInt16(UInt32(rm_hh_bit8) ^ (rm_noise & 1)) << 8)
            case 17:
                // TC
                let rm_bit = (rm_hh_bit2 ^ rm_hh_bit7) | (rm_hh_bit3 ^ rm_tc_bit5) | (rm_tc_bit3 ^ rm_tc_bit5)
                out = (UInt16(rm_bit) << 9) | 0x100
            default:
                out = UInt16(truncatingIfNeeded: phase >> 9)
            }
        } else {
            out = UInt16(truncatingIfNeeded: phase >> 9)
        }
        pg_out = out
    }

    @inline(always) private mutating func OPLL_PhaseCalcIncrement() {
        var freq = UInt32(c_fnum) << 1
        let block = UInt32(c_block)
        // Apply vibrato.
        if c_vib != 0 {
            switch lfo_vib_counter {
            case 1, 3: freq &+= freq >> 8
            case 2: freq &+= freq >> 7
            case 5, 7: freq &-= freq >> 8
            case 6: freq &-= freq >> 7
            default: break
            }
        }
        // Apply block.
        freq = (freq << block) >> 1

        pg_inc = (freq &* Self.pg_multi[Int(c_multi)]) >> 1
    }

    @inline(always) private mutating func OPLL_EnvelopeKSLTL() {
        var ksl = Self.eg_ksltable[Int(c_ksl_freq)] - ((8 - Int32(c_ksl_block)) << 3)
        if ksl < 0 { ksl = 0 }
        ksl <<= 1
        if c_ksl != 0 {
            ksl >>= 3 - Int32(c_ksl)
        } else {
            ksl = 0
        }
        eg_ksltl = UInt16(truncatingIfNeeded: ksl + (Int32(c_tl) << 1))
    }

    @inline(always) private mutating func OPLL_EnvelopeOutput(_ cycles: Int) {
        var level = Int32(eg_level[(cycles + 17) % 18])
        level += Int32(eg_ksltl)
        if c_am != 0 {
            level += Int32(lfo_am_out)
        }
        if level >= 128 { level = 127 }
        if testmode & 0x01 != 0 { level = 0 }
        eg_out = UInt8(truncatingIfNeeded: level)
    }

    @inline(always) private mutating func OPLL_EnvelopeGenerate(_ cycles: Int) {
        let mcsel = ((cycles + 1) / 3) & 0x01

        // EG timer.
        let timer_inc: UInt8
        if eg_counter_state & 3 != 3 {
            timer_inc = 0
        } else if cycles == 0 {
            timer_inc = 1
        } else {
            timer_inc = eg_timer_carry
        }
        let timer_low = UInt8(eg_timer & 3)
        var timer_bit = UInt8(eg_timer & 1)
        timer_bit &+= timer_inc
        eg_timer_carry = timer_bit >> 1
        eg_timer = (UInt32(timer_bit & 1) << 17) | (eg_timer >> 1)
        if testmode & 0x08 != 0 {
            eg_timer &= 0x2FFFF
            eg_timer |= (UInt32(write_data) << (16 - 2)) & 0x10000
        }
        if eg_timer_shift_stop == 0, (eg_timer >> 16) & 1 != 0 {
            eg_timer_shift = UInt8(cycles)
        }
        if cycles == 0, eg_counter_state_prev & 1 == 1 {
            eg_timer_low_lock = timer_low
            eg_timer_shift_lock = eg_timer_shift
            if eg_timer_shift_lock > 13 { eg_timer_shift_lock = 0 }
            eg_timer_shift = 0
        }
        eg_timer_shift_stop |= UInt8((eg_timer >> 16) & 1)
        if cycles == 0 {
            eg_timer_shift_stop = 0
        }
        eg_counter_state_prev = eg_counter_state
        if cycles == 17 {
            eg_counter_state &+= 1
        }

        let here = (cycles + 16) % 18
        let level = Int32(eg_level[here])
        var next_level = level
        let zero = level == 0
        eg_silent = level == 0x7F ? 1 : 0

        if eg_state[here] != Self.eg_num_attack, eg_off & 2 != 0, eg_dokon & 2 == 0 {
            next_level = 0x7F
        }
        if eg_maxrate != 0, eg_dokon & 2 != 0 {
            next_level = 0x00
        }

        let state = eg_state[here]
        var next_state = Self.eg_num_attack
        var step: Int32 = 0
        let sl = Int32(eg_sl)

        /// The step of a decay, a sustain or a release.
        func falling() -> Int32 {
            let i0 = eg_rate_hi == 15 || (eg_rate_hi == 14 && eg_inc_hi != 0)
            let i1 = (eg_rate_hi == 14 && eg_inc_hi == 0) || (eg_rate_hi == 13 && eg_inc_hi != 0)
                || (eg_rate_hi == 13 && eg_inc_hi == 0 && eg_counter_state_prev & 1 != 0)
                || (eg_rate_hi == 12 && eg_inc_hi != 0 && eg_counter_state_prev & 1 != 0)
                || (eg_rate_hi == 12 && eg_inc_hi == 0 && eg_counter_state_prev & 3 == 3)
                || (eg_inc_lo != 0 && eg_counter_state_prev & 3 == 3)
            return (i0 ? 2 : 0) | (i1 ? 1 : 0)
        }

        switch state {
        case Self.eg_num_attack:
            if eg_maxrate == 0, eg_kon & 2 != 0, !zero {
                let shift: Int32 = eg_rate_hi < 12 ? Int32(eg_inc_lo) : Int32(eg_rate_hi) - 11 + Int32(eg_inc_hi)
                if shift > 0 {
                    step = ~level >> (5 - shift)
                }
            }
            next_state = zero ? Self.eg_num_decay : Self.eg_num_attack
        case Self.eg_num_decay:
            if eg_off & 2 == 0, eg_dokon & 2 == 0, level >> 3 != sl {
                step = falling()
            }
            next_state = level >> 3 == sl ? Self.eg_num_sustain : Self.eg_num_decay
        default:
            // Sustain and release.
            if eg_off & 2 == 0, eg_dokon & 2 == 0 {
                step = falling()
            }
            next_state = state
        }

        if eg_kon & 2 == 0 {
            next_state = Self.eg_num_release
        }
        if eg_dokon & 2 != 0 {
            next_state = Self.eg_num_attack
        }

        eg_level[here] = UInt8(truncatingIfNeeded: next_level + step)
        eg_state[here] = next_state

        let rate_hi = eg_rate >> 2
        let rate_lo = eg_rate & 3
        eg_inc_hi = Self.eg_stephi[Int(rate_lo) * 4 + Int(eg_timer_low_lock)]
        let sum = (eg_timer_shift_lock &+ rate_hi) & 0x0F
        eg_inc_lo = 0
        if rate_hi < 12, eg_zerorate == 0 {
            switch sum {
            case 12: eg_inc_lo = 1
            case 13: eg_inc_lo = (rate_lo >> 1) & 1
            case 14: eg_inc_lo = rate_lo & 1
            default: break
            }
        }
        eg_maxrate = rate_hi == 0x0F ? 1 : 0

        eg_rate_hi = rate_hi

        let ch = Self.ch_offset[cycles]
        eg_kon <<= 1
        eg_kon |= kon[ch]
        eg_off <<= 1
        eg_off |= eg_level[cycles] >> 2 == 0x1F ? 1 : 0
        switch rm_select {
        case Self.rm_num_bd0, Self.rm_num_bd1: eg_kon |= (rhythm >> 4) & 1
        case Self.rm_num_sd: eg_kon |= (rhythm >> 3) & 1
        case Self.rm_num_tom: eg_kon |= (rhythm >> 2) & 1
        case Self.rm_num_tc: eg_kon |= (rhythm >> 1) & 1
        case Self.rm_num_hh: eg_kon |= rhythm & 1
        default: break
        }

        // Calculate rate.
        var rate: UInt8 = 0
        eg_dokon <<= 1
        var state_rate = eg_state[cycles]
        if state_rate == Self.eg_num_release, eg_kon & 1 != 0, eg_off & 1 != 0 {
            state_rate = Self.eg_num_attack
            eg_dokon |= 1
        }
        switch state_rate {
        case Self.eg_num_attack: rate = c_adrr[0]
        case Self.eg_num_decay: rate = c_adrr[1]
        case Self.eg_num_sustain: if c_et == 0 { rate = c_adrr[2] }
        default: rate = son[ch] != 0 ? 5 : c_adrr[2]
        }
        if eg_kon & 1 == 0, mcsel == 0, rm_select != Self.rm_num_tom, rm_select != Self.rm_num_hh {
            rate = 0
        }
        if eg_kon & 1 != 0, eg_state[cycles] == Self.eg_num_release, eg_off & 1 == 0 {
            rate = 12
        }
        if eg_kon & 1 == 0, son[ch] == 0, mcsel == 1, c_et == 0 {
            rate = 7
        }
        eg_zerorate = rate == 0 ? 1 : 0
        var ksr = c_ksr_freq
        if c_ksr == 0 { ksr >>= 2 }
        eg_rate = (rate << 2) &+ ksr
        if eg_rate & 0x40 != 0 {
            eg_rate = 0x3C | (ksr & 3)
        }
        eg_sl = UInt16(c_sl)
    }

    @inline(always) private mutating func OPLL_Channel(_ cycles: Int) {
        var ch_out = self.ch_out
        let ismod = (cycles / 3) & 1 != 0
        let mute_m = ismod || (rm_enable & 0x40 != 0 && (cycles + 15) % 18 >= 12)
        if chip_type == .ds1001 {
            output_m = ch_out
            if output_m >= 0 { output_m += 1 }
            if mute_m { output_m = 0 }
            output_r = 0
            return
        }
        var mute_r = true
        // (The original's own note: "This might be incorrect".)
        if rm_enable & 0x40 != 0 {
            switch cycles {
            case 16, 17, 0, 1, 2, 3, 4, 5, 9, 10: mute_r = false
            default: break
            }
        }
        if chip_type == .ym2413b || chip_type == .ymf281b {
            output_m = mute_m ? 0 : ch_out
            output_r = mute_r ? 0 : ch_out
        } else {
            var sign = ch_out >> 8
            if ch_out >= 0 {
                ch_out += 1
                sign += 1
            }
            output_m = mute_m ? sign : ch_out
            output_r = mute_r ? sign : ch_out
        }
    }

    @inline(always) private mutating func OPLL_Operator(_ cycles: Int) {
        let ismod1: Bool, ismod2: Bool, ismod3: Bool
        if rm_enable & 0x80 != 0, cycles == 15 || cycles == 16 {
            ismod1 = false
        } else {
            ismod1 = ((cycles + 1) / 3) & 1 != 0
        }
        if rm_enable & 0x40 != 0, cycles == 13 || cycles == 14 {
            ismod2 = false
        } else {
            ismod2 = ((cycles + 3) / 3) & 1 != 0
        }
        if rm_enable & 0x40 != 0, cycles == 16 || cycles == 17 {
            ismod3 = false
        } else {
            ismod3 = (cycles / 3) & 1 != 0
        }

        var op_mod: UInt32 = 0
        if ismod3 {
            op_mod |= UInt32(bitPattern: Int32(self.op_mod) << 1)
        }
        if ismod2, c_fb != 0 {
            op_mod |= UInt32(bitPattern: Int32(op_fbsum) >> (7 - Int32(c_fb)))
        }

        var exp_shift = op_exp_s
        if eg_silent != 0 || (op_neg & 2 != 0 && (ismod1 ? c_dm & 4 : c_dc & 4) != 0) {
            exp_shift |= 12
        }

        var output = Int16(op_exp_m >> exp_shift)
        if eg_silent == 0, op_neg & 2 != 0 {
            output = ~output
        }

        var level = UInt32(op_logsin) + (UInt32(eg_out) << 4)
        if level >= 4096 { level = 4095 }

        op_exp_m = expROM[Int(level & 0xFF)]
        op_exp_s = UInt16(level >> 8)

        var phase = (op_mod &+ UInt32(pg_out)) & 0x3FF
        if phase & 0x100 != 0 {
            phase ^= 0xFF
        }
        op_logsin = logSinROM[Int(phase & 0xFF)]
        op_neg <<= 1
        op_neg |= UInt8(phase >> 9)
        op_fbsum = Int16((Int32(op_fb1[(cycles + 3) % 9]) + Int32(op_fb2[(cycles + 3) % 9])) >> 1)

        if ismod1 {
            op_fb2[cycles % 9] = op_fb1[cycles % 9]
            op_fb1[cycles % 9] = output
        }
        self.op_mod = output & 0x1FF

        var routput: Int16
        if chip_type == .ds1001 {
            routput = 0
        } else {
            switch cycles {
            case 2: routput = ch_out_hh
            case 3: routput = ch_out_tm
            case 4: routput = ch_out_bd
            case 8: routput = ch_out_sd
            case 9: routput = ch_out_tc
            default: routput = 0 // (The original's own note: "Not quite true".)
            }
            switch cycles {
            case 15: ch_out_hh = output >> 3
            case 16: ch_out_tm = output >> 3
            case 17: ch_out_bd = output >> 3
            case 0: ch_out_sd = output >> 3
            case 1: ch_out_tc = output >> 3
            default: break
            }
        }

        if rm_enable & 0x80 == 0 {
            routput = 0
        }

        ch_out = ismod1 ? routput : output >> 3
    }

    @inline(always) private mutating func OPLL_DoRhythm() {
        // Noise.
        var nbit = (rm_noise ^ (rm_noise >> 14)) & 0x01
        nbit |= (rm_noise == 0x00 ? 1 : 0) | UInt32((testmode >> 1) & 0x01)
        rm_noise = (nbit << 22) | (rm_noise >> 1)
    }

    @inline(always) private mutating func OPLL_DoLFO(_ cycles: Int) {
        var am_inc: UInt8 = 0

        // Update counter.
        if cycles == 17 {
            var vib_step = UInt8(((lfo_counter & 0x3FF) + 1) >> 10)
            lfo_am_step = UInt8(((lfo_counter & 0x3F) + 1) >> 6)
            vib_step |= (testmode >> 3) & 0x01
            lfo_vib_counter &+= vib_step
            lfo_vib_counter &= 0x07
            lfo_counter &+= 1
        }

        // LFO AM.
        if lfo_am_step != 0 || testmode & 0x08 != 0, cycles < 9 {
            am_inc = lfo_am_dir | (cycles == 0 ? 1 : 0)
        }

        if cycles >= 9 {
            lfo_am_car = 0
        }

        if cycles == 0 {
            if lfo_am_dir != 0, lfo_am_counter & 0x7F == 0 {
                lfo_am_dir = 0
            } else if lfo_am_dir == 0, lfo_am_counter & 0x69 == 0x69 {
                lfo_am_dir = 1
            }
        }

        var am_bit = UInt8(lfo_am_counter & 0x01)
        am_bit &+= am_inc &+ lfo_am_car
        lfo_am_car = am_bit >> 1
        am_bit &= 0x01
        lfo_am_counter = (UInt16(am_bit) << 8) | (lfo_am_counter >> 1)

        // Reset LFO.
        if testmode & 0x02 != 0 {
            lfo_vib_counter = 0
            lfo_counter = 0
            lfo_am_dir = 0
            lfo_am_counter &= 0xFF
        }
    }

    /// One step of the chip, and what it put out in the step before: the melody's sound and the
    /// drums'.
    ///
    /// (Each of the eighteen steps is made by a copy of `OPLL_Step` of its own, for which the number
    /// of the step is a constant: which channel and operator the step is for, and what the drums do
    /// there, are then known as the program is made, rather than worked out at every step. Nothing it
    /// does is changed by it, and it is three times as fast.)
    package mutating func OPLL_Clock() -> (m: Int16, r: Int16) {
        switch cycles {
        case 0: OPLL_Step(0)
        case 1: OPLL_Step(1)
        case 2: OPLL_Step(2)
        case 3: OPLL_Step(3)
        case 4: OPLL_Step(4)
        case 5: OPLL_Step(5)
        case 6: OPLL_Step(6)
        case 7: OPLL_Step(7)
        case 8: OPLL_Step(8)
        case 9: OPLL_Step(9)
        case 10: OPLL_Step(10)
        case 11: OPLL_Step(11)
        case 12: OPLL_Step(12)
        case 13: OPLL_Step(13)
        case 14: OPLL_Step(14)
        case 15: OPLL_Step(15)
        case 16: OPLL_Step(16)
        default: OPLL_Step(17)
        }
    }

    /// The step `cycles`, which `cycles` is.
    @inline(always) private mutating func OPLL_Step(_ cycles: Int) -> (m: Int16, r: Int16) {
        let made = (m: output_m, r: output_r)
        if cycles == 0 {
            lfo_am_out = UInt8((lfo_am_counter >> 3) & 0x0F)
        }
        // (`rm_enable >>= 1`, of an `int8_t`: its top bit stays.)
        rm_enable = (rm_enable >> 1) | (rm_enable & 0x80)
        OPLL_DoModeWrite()
        rm_select += 1
        if rm_select > Self.rm_num_tc {
            rm_select = Self.rm_num_tc + 1
        }
        if cycles == 11, rm_enable & 0x80 == 0x80 {
            rm_select = Self.rm_num_bd0
        }
        OPLL_PreparePatch1(cycles)

        OPLL_Channel(cycles)

        OPLL_PhaseGenerate(cycles)

        OPLL_Operator(cycles)

        OPLL_PhaseCalcIncrement()

        OPLL_EnvelopeOutput(cycles)
        OPLL_EnvelopeKSLTL()
        OPLL_EnvelopeGenerate(cycles)

        OPLL_DoLFO(cycles)
        OPLL_DoRhythm()
        OPLL_PreparePatch2(cycles)
        OPLL_DoRegWrite(cycles)
        OPLL_DoIO()
        self.cycles = (cycles + 1) % 18
        return made
    }

    /// Writes to one of the chip's two ports: the address, port 0, or the data, port 1.
    package mutating func OPLL_Write(_ port: Int, _ data: UInt8) {
        write_data = data
        if port & 1 != 0 {
            // Data.
            write_d |= 1
        } else {
            // Address.
            write_a |= 1
        }
    }
}

// What the player shows of the chip: not in the original, and changing no number.
extension OPLLChip {
    /// Whose sound `OPLL_Clock` returns, by the `step` it was called at: in the melody, the channel's
    /// (-1 for none, or for a channel that is drums); and in the drums, the channel the drum belongs to
    /// (the bass drum the seventh's, the hi-hat and snare the eighth's, the tom and cymbal the ninth's),
    /// each drum on two steps. (Found by playing each alone.)
    package static let melodyChannel: InlineArray<18, Int8> = [-1, 6, 7, 8, -1, -1, -1, 0, 1, 2, -1, -1, -1, 3, 4, 5, -1, -1]
    package static let drumChannel: InlineArray<18, Int8> = [8, 6, 7, 8, 7, 8, 6, -1, -1, -1, 7, 8, -1, -1, -1, -1, -1, 7]

    /// True while the last three channels are the five drums.
    package var drums: Bool { rhythm & 0x20 != 0 }

    /// A channel's note as its registers have it: its frequency number, its block, and whether its
    /// key is down.
    package func note(_ channel: Int) -> (fnum: UInt16, block: UInt8, key: Bool) {
        (fnum[channel], block[channel], kon[channel] != 0)
    }

    /// The drums whose keys are down, a bit for each as register $0E has them: the hi-hat lowest, then
    /// the cymbal, the tom, the snare and the bass drum.
    package var drumKeys: UInt8 { rhythm & 0x1F }
}
