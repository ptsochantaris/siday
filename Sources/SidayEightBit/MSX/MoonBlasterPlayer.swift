// Copyright (C) 2026 Paul Tsochantaris
// SPDX-License-Identifier: GPL-2.0-or-later

// MoonBlaster 1.4's replayer, as Moonsoft's own driver plays a song: see MoonBlasterSong.swift. The
// numbers in the notes are the driver's addresses, where what is done there was read.

/// Where a MoonBlaster song's writes go: the MSX-MUSIC's YM2413, the MSX-AUDIO's Y8950 and the MSX's
/// own PSG, an AY-3-8910, which plays some of the drums.
protocol MoonBlasterChips: AnyObject {
    func opll(_ register: UInt8, _ value: UInt8)
    func y8950(_ register: UInt8, _ value: UInt8)
    func psg(_ register: UInt8, _ value: UInt8)
}

/// What MoonBlaster's replayer keeps for each of a song's nine channels (its 25-byte record).
private struct MoonBlasterChannel: Equatable {
    /// The MSX-AUDIO's note number, and what its frequency registers ($A0 and $B0 and the channel's)
    /// were last set to.
    var oplNote: UInt8 = 0, oplLow: UInt8 = 0, oplHigh: UInt8 = 0
    /// The same of the MSX-MUSIC's ($10 and $20 and the channel's).
    var opllLow: UInt8 = 0, opllHigh: UInt8 = 0, opllNote: UInt8 = 0
    /// What moves the frequency at every tick: nothing (0), a bend (1), or the vibrato and its place
    /// in its round (2 to 11).
    var mode: UInt8 = 0
    /// The detune, a signed number.
    var detune: UInt8 = 0
    /// The MSX-AUDIO voice and the MSX-MUSIC instrument it plays (1 to 16).
    var oplVoice: UInt8 = 0, instrument: UInt8 = 0
    /// How far a bend moves the frequency at each tick, a signed 16-bit number.
    var bend: UInt16 = 0
    /// The next note's frequency registers, worked out a tick before it is played: the MSX-AUDIO's
    /// ($B0, $A0) and the MSX-MUSIC's ($20, $10).
    var oplNextHigh: UInt8 = 0, oplNextLow: UInt8 = 0, opllNextHigh: UInt8 = 0, opllNextLow: UInt8 = 0
    /// The MSX-AUDIO modulator's level and the MSX-MUSIC custom instrument's (their "brightness"), the
    /// MSX-AUDIO carrier's level, and the MSX-MUSIC volume, from 0 to 63.
    var oplModulatorLevel: UInt8 = 0, opllCustomLevel: UInt8 = 0, oplCarrierLevel: UInt8 = 0, opllVolume: UInt8 = 0
    /// The MSX-AUDIO voice's feedback and connection.
    var oplConnection: UInt8 = 0
}

/// Plays a MoonBlaster song, a tick at a time, writing to the chips as Moonsoft's replayer does: the
/// same writes in the same order at every tick.
final class MoonBlasterPlayer {
    private let song: MoonBlasterSong
    private unowned let chips: any MoonBlasterChips
    /// True to write the PSG's drums two steps quieter, as the replayer did on an MSX turbo R (and does
    /// under libkss, whose MSX looks like one to it).
    private let turboR: Bool
    /// The kit's table of where each sample is in the Y8950's memory.
    private let kit: [UInt8]

    private var channels = InlineArray<9, MoonBlasterChannel>(repeating: MoonBlasterChannel())
    /// The chip each channel plays on, and then the column of samples and drums: bit 0 the MSX-AUDIO,
    /// bit 1 the MSX-MUSIC.
    private var chipSet = InlineArray<10, UInt8>(repeating: 0)
    /// True while the song plays; false once it has ended.
    private(set) var playing = true
    /// The position in the order of patterns, and the row of the pattern.
    private(set) var position: UInt8 = 0xFF
    private(set) var step: UInt8 = 0x0F
    /// Ticks to a row, and how many of them have gone.
    private var speed: UInt8 = 0, counter: UInt8 = 0
    /// True if the next tick plays a row (read at the tick before).
    var aboutToPlayRow: Bool { counter &+ 1 == speed }
    /// Added to every note: 0x30 is nothing.
    private var transpose: UInt8 = 0x30
    /// The loudest the samples are let be.
    private var adpcmCeiling: UInt8 = 0xFF
    /// The row being played, its thirteen cells, and where the next is read from.
    private var row = InlineArray<13, UInt8>(repeating: 0)
    private var pointer = 0
    /// The PSG's drum: ticks left, its level, and the level it is let reach.
    private var psgTicks: UInt8 = 0, psgLevel: UInt8 = 0, psgMaster: UInt8 = 0x0F
    /// What could not be played as the song asks, which only a damaged song does: said of it.
    private(set) var damage: Set<String> = []

    // The registers of the MSX-AUDIO's channels, in the order a voice's nine bytes are written (0x4EDB).
    private static let oplRegisters: [UInt8] = [
        0x20, 0x23, 0x40, 0x43, 0x60, 0x63, 0x80, 0x83, 0xC0, 0x21, 0x24, 0x41, 0x44, 0x61, 0x64, 0x81, 0x84, 0xC1,
        0x22, 0x25, 0x42, 0x45, 0x62, 0x65, 0x82, 0x85, 0xC2, 0x28, 0x2B, 0x48, 0x4B, 0x68, 0x6B, 0x88, 0x8B, 0xC3,
        0x29, 0x2C, 0x49, 0x4C, 0x69, 0x6C, 0x89, 0x8C, 0xC4, 0x2A, 0x2D, 0x4A, 0x4D, 0x6A, 0x6D, 0x8A, 0x8D, 0xC5,
        0x30, 0x33, 0x50, 0x53, 0x70, 0x73, 0x90, 0x93, 0xC6, 0x31, 0x34, 0x51, 0x54, 0x71, 0x74, 0x91, 0x94, 0xC7,
        0x32, 0x35, 0x52, 0x55, 0x72, 0x75, 0x92, 0x95, 0xC8,
    ]
    /// Each channel's MSX-AUDIO carrier level register.
    private static let oplCarrier: [UInt8] = [0x43, 0x44, 0x45, 0x4B, 0x4C, 0x4D, 0x53, 0x54, 0x55]

    /// The notes' frequencies: for note n (1 to 96, from the C of 16.4 Hz), the MSX-MUSIC's block and
    /// F-number as register $20 (its low bits) and $10 have them; and for the n of nought, what is there
    /// (0x4F6C).
    private static let frequencies: [UInt16] = [0x0819] + (0 ..< 8).flatMap { octave -> [UInt16] in
        [0x0AD, 0x0B7, 0x0C2, 0x0CD, 0x0D9, 0x0E6, 0x0F4, 0x103, 0x112, 0x122, 0x134, 0x146].map { UInt16(octave) << 9 | $0 }
    }

    /// The rate a sample is played at, by its pitch (1 to 60): the Y8950's DELTA-N, as $11 and $10 have
    /// it, twelve to an octave (0x4E63).
    private static let adpcmRates: [UInt16] = [
        0x0522, 0x056A, 0x05BA, 0x0612, 0x0673, 0x06D3, 0x073B, 0x07AB, 0x081B, 0x089C, 0x0924, 0x09AC,
        0x0A3D, 0x0AD5, 0x0B7D, 0x0C2D, 0x0CE6, 0x0DA6, 0x0E7F, 0x0F57, 0x103F, 0x1138, 0x1240, 0x1351,
        0x147A, 0x15AA, 0x16FB, 0x185B, 0x19C4, 0x1B4D, 0x1CFE, 0x1EB6, 0x2077, 0x2270, 0x2481, 0x26AA,
        0x28FC, 0x2B5D, 0x2DF6, 0x30AF, 0x3389, 0x36A2, 0x39F4, 0x3D66, 0x40F7, 0x44E1, 0x490B, 0x4D4D,
        0x51F0, 0x56B2, 0x5BEC, 0x615F, 0x671A, 0x6D45, 0x73E8, 0x7ACB, 0x81F0, 0x89C4, 0x9218, 0x9AA4,
    ]

    /// How the vibrato moves the MSX-MUSIC's frequency at each tick of its round of ten (0x5041): the
    /// MSX-AUDIO's by twice as much.
    private static let vibrato: [Int8] = [1, 2, 2, -2, -2, -1, -2, -2, 2, 2]

    /// The PSG's seven drums, by the top three bits of a drum's set-up byte (0x4E4B): how many ticks
    /// it lasts, what is written to the PSG, and how loud it starts.
    private static let psgDrums: [(ticks: UInt8, writes: [(UInt8, UInt8)], level: UInt8)] = [
        (5, [(0x00, 0xB3), (0x01, 0x06), (0x07, 0xFE)], 0x11),
        (6, [(0x06, 0x13), (0x07, 0xF7)], 0x0F),
        (6, [(0x06, 0x09), (0x07, 0xF7)], 0x0F),
        (4, [(0x00, 0xAD), (0x01, 0x01), (0x07, 0xFE)], 0x0F),
        (4, [(0x00, 0x48), (0x01, 0x00), (0x07, 0xFE)], 0x0F),
        (5, [(0x06, 0x06), (0x07, 0xF7)], 0x0F),
        (5, [(0x06, 0x01), (0x07, 0xF7)], 0x0E),
    ]

    /// The MSX-MUSIC registers of the drums' volumes and frequencies, in the order they are written
    /// (0x502E).
    private static let drumRegisters: [UInt8] = [0x36, 0x37, 0x38, 0x16, 0x26, 0x17, 0x27, 0x18, 0x28]

    /// - Parameters:
    ///   - kit: the table of the kit loaded (`MoonBlasterKit.table`), or the replayer's own.
    ///   - turboR: see `turboR`.
    init(_ song: MoonBlasterSong, kit: [UInt8] = MoonBlasterKit.empty, turboR: Bool = false, chips: any MoonBlasterChips) {
        self.song = song
        self.kit = kit
        self.turboR = turboR
        self.chips = chips
    }

    private func header(_ offset: Int) -> UInt8 { song.data[offset] }

    /// The frequency word of a note, as the replayer finds it, high byte at 0x4F6D + 2n: past the end of
    /// its table (an index of more than 96, in a damaged song), whatever follows it.
    private func frequency(_ note: UInt8) -> UInt16 {
        let address = 0x4F6D + ((2 * Int(note)) & 0xFF)
        return UInt16(memory(address)) << 8 | UInt16(memory(address - 1))
    }

    /// A byte of the replayer's tables, by its address, as it reads them: a damaged song can ask for
    /// one past the end of a table, which is whatever comes next. Those that come next are other
    /// tables, the kit's, and what the replayer is keeping of the song; a scratch byte the replayer
    /// leaves as it happens to be is taken as nought, and said of the song.
    private func memory(_ address: Int) -> UInt8 {
        switch address {
        case 0x4E63 ... 0x4EDA:
            let rate = Self.adpcmRates[(address - 0x4E63) / 2]
            return (address - 0x4E63) % 2 == 0 ? UInt8(rate >> 8) : UInt8(truncatingIfNeeded: rate)
        case 0x4EDB ... 0x4F2B: return Self.oplRegisters[address - 0x4EDB]
        case 0x4F2C ... 0x4F63: return kit[address - 0x4F2C]
        case 0x4F64 ... 0x4F6B: return [0x10, 0xF0, 0x11, 0x51, 0x12, 0xFF, 0x18, 0x08][address - 0x4F64]
        case 0x4F6C ... 0x502D:
            let word = Self.frequencies[(address - 0x4F6C) / 2]
            return (address - 0x4F6C) % 2 == 0 ? UInt8(truncatingIfNeeded: word) : UInt8(word >> 8)
        case 0x502E ... 0x5036: return Self.drumRegisters[address - 0x502E]
        case 0x5037 ... 0x5040: return chipSet[address - 0x5037]
        case 0x5041 ... 0x5054:
            let step = UInt16(bitPattern: Int16(Self.vibrato[(address - 0x5041) / 2]))
            return (address - 0x5041) % 2 == 0 ? UInt8(truncatingIfNeeded: step) : UInt8(step >> 8)
        case 0x5056: return transpose
        case 0x5057: return speed
        case 0x5058: return counter
        case 0x5060: return adpcmCeiling
        default:
            damage.insert("Some of its notes or samples are asked for past the end of the replayer's tables, where what it read is not known, and are played otherwise.")
            return 0
        }
    }

    /// An MSX-MUSIC instrument's pair, as the replayer finds it (an instrument byte and a volume) from
    /// the address the song's copy of its list is at: for instrument i, 0x52CF + 2i.
    private func fmPair(at address: Int) -> (instrument: UInt8, volume: UInt8) {
        (song.copied(address), song.copied(address + 1))
    }

    // MARK: Start (0x419D)

    /// Sets the song going: its instruments set on both chips. (Its kit is put in the Y8950's memory by
    /// whoever plays it, before this.)
    func start() {
        speed = 0
        counter = 0
        position = 0xFF
        playing = true
        let set = song.chipSet
        for index in 0 ..< 10 { chipSet[index] = set[index] }
        for ch in 0 ..< 9 {
            channels[ch].mode = 0
            channels[ch].detune = header(0x16E + 8 - ch)
            channels[ch].oplVoice = header(0xF8 + ch)
            channels[ch].instrument = header(0x101 + ch)
        }
        // The MSX-AUDIO's voices (0x42A3).
        for ch in 0 ..< 9 {
            let voice = Int(header(0xF8 + ch))
            let base = 0x5228 + 9 * (voice == 0 ? 256 : voice)
            channels[ch].oplModulatorLevel = song.copied(base + 2)
            channels[ch].oplCarrierLevel = song.copied(base + 3)
            channels[ch].oplConnection = song.copied(base + 8)
            for index in 0 ..< 9 { chips.y8950(Self.oplRegisters[9 * ch + index], song.copied(base + index)) }
        }
        for (register, value) in [(0x10, 0xF0), (0x11, 0x51), (0x12, 0xFF), (0x18, 0x08), (0x19, 0x08)] as [(UInt8, UInt8)] {
            chips.y8950(register, value)
        }
        adpcmCeiling = 0xFF
        chips.y8950(0xBD, header(0x0CE) & 0xC0)
        // The MSX-MUSIC's instruments (0x4305).
        let melodic = song.drums ? 6 : 9
        for ch in 0 ..< melodic {
            let instrument = Int(header(0x101 + ch))
            var (a, volume) = fmPair(at: 0x52CF + ((2 * instrument) & 0xFF))
            if a >= 0x10 {
                // (Here the place is worked out in 16 bits; for an instrument's event, in 8: 0x48BB.)
                let base = 0x5307 + 8 * ((Int(a) - 15) & 0xFF)
                channels[ch].opllCustomLevel = song.copied(base + 2)
                programCustom(at: base)
                a = 0
            }
            channels[ch].opllVolume = volume &<< 2
            chips.opll(0x30 + UInt8(ch), (a &<< 4) &+ volume)
        }
        chips.opll(0x0E, 0)
        if song.drums {
            for index in 0 ..< 9 { chips.opll(Self.drumRegisters[index], header(0x157 + index)) }
            channels[6].opllVolume = (header(0x157) & 0x0F) << 2
            channels[7].opllVolume = (header(0x158) & 0xF0) >> 2
            channels[8].opllVolume = (header(0x159) & 0x0F) << 2
        }
        speed = header(0x0CD)
        step = 0x0F
        psgMaster = 0x0F
        transpose = 0x30
    }

    /// Writes one of the song's six custom MSX-MUSIC instruments, from where the song's copy of it is,
    /// to the chip's registers $00 to $07.
    private func programCustom(at base: Int) {
        for index in 0 ..< 8 { chips.opll(UInt8(index), song.copied(base + index)) }
    }

    // MARK: The tick (0x43E6)

    /// One tick, of the MSX's vertical interrupt: 50 a second on a European machine, 60 on a Japanese.
    func tick() {
        guard playing else { return }
        // (The order of patterns ran out at the last tick, with no loop.)
        if endsAfterThisTick {
            stop()
            return
        }
        psgDrumTick()
        effects()
        counter &+= 1
        if counter == speed {
            counter = 0
            playRow()
        } else if counter == speed &- 1 {
            prepareRow()
        }
    }

    /// The song is over: both chips silenced, as the replayer's stop does (0x4CA1).
    func stop() {
        for ch in 0 ..< 9 {
            let b = 9 - ch
            if !(song.drums && b < 4) {
                chips.opll(0x10 + UInt8(ch), 0)
                chips.opll(0x20 + UInt8(ch), 0)
            }
            chips.y8950(0xA0 + UInt8(ch), 0)
            chips.y8950(0xB0 + UInt8(ch), 0)
        }
        playing = false
        chips.psg(7, 0xFF)
        chips.psg(8, 0)
    }

    /// The position after this one, and where its first row is (0x463E).
    private func nextPattern() -> Int {
        var a: UInt8
        if position == UInt8(song.last) {
            let loop = header(0x177)
            if loop == 0xFF {
                // The end: the next tick stops.
                endsAfterThisTick = true
                a = 0xFF
            } else {
                a = loop &- 1
            }
        } else {
            a = position
        }
        position = a &+ 1
        let pattern = Int(song.data[song.positions + Int(position)])
        let place = song.patterns + ((2 * (pattern - 1)) & 0xFF)
        return Int(song.data[place]) | Int(song.data[place + 1]) << 8
    }

    /// Set when the order of patterns has run out with no loop: the replayer stops at the next tick.
    private var endsAfterThisTick = false

    /// Reads the next row and works out its notes' frequencies, a tick before it is played (0x4499).
    private func prepareRow() {
        step = (step &+ 1) & 0x0F
        if step == 0 { pointer = nextPattern() }
        var cell = 0
        while cell < 13 {
            let value = song.data[min(pointer, song.data.count - 1)]
            if value < 0xF3 {
                row[cell] = value
                cell += 1
            } else {
                // A run of empty cells. (One that runs past the row, which only a damaged song has, is
                // cut at the row's end.)
                let run = Int(value) - 0xF2
                if cell + run > 13 { damage.insert("Some of its rows are damaged, and are played as far as they go.") }
                for _ in 0 ..< min(run, 13 - cell) {
                    row[cell] = 0
                    cell += 1
                }
            }
            pointer += 1
        }
        for ch in 0 ..< 9 {
            let event = row[ch]
            guard event != 0, event < 0x61 else { continue }
            channels[ch].mode = 0
            var a = transpose &+ event
            if a >= 0x91 { a &-= 0x60 } else if a < 0x31 { a &+= 0x60 }
            let n = a &- 0x30
            if chipSet[ch] & 2 != 0 {
                channels[ch].opllNote = n
                let w = frequency(n)
                channels[ch].opllNextHigh = UInt8(w >> 8)
                channels[ch].opllNextLow = UInt8(truncatingIfNeeded: w) &+ channels[ch].detune
            }
            if chipSet[ch] & 1 != 0 {
                channels[ch].oplNote = n
                var w = frequency(n) &* 2
                w = (w & 0xFF00) | UInt16(UInt8(truncatingIfNeeded: w) &+ (channels[ch].detune &* 2))
                w &-= 1
                channels[ch].oplNextHigh = UInt8(w >> 8)
                channels[ch].oplNextLow = UInt8(truncatingIfNeeded: w)
            }
        }
    }

    /// Plays the row read at the tick before (0x440F).
    private func playRow() {
        for ch in 0 ..< 9 where row[ch] != 0 {
            event(ch, row[ch])
        }
        if chipSet[9] & 1 != 0 { adpcmColumn() }
        if chipSet[9] & 2 != 0 { drumColumn() }
        command(row[12])
    }

    // MARK: Events (0x441D)

    private func event(_ ch: Int, _ e: UInt8) {
        let cs = chipSet[ch]
        let b = 9 - ch
        switch e {
        case 0x01 ... 0x60:
            if cs & 2 != 0 { opllNoteOn(ch) }
            if cs & 1 != 0 { oplNoteOn(ch) }
        case 0x61:
            channels[ch].mode = 0
            if cs & 2 != 0 { opllNoteOff(ch, sustain: 0) }
            if cs & 1 != 0 { oplNoteOff(ch) }
        case 0x62 ... 0x71:
            channels[ch].mode = 0
            if cs & 2 != 0 { opllInstrument(ch, e - 0x61) }
            if cs & 1 != 0 { oplVoice(ch, e - 0x61) }
        case 0x72 ... 0xB0:
            if cs & 2 != 0 { opllVolume(ch, e - 0x72) }
            if cs & 1 != 0 { oplVolume(ch, e - 0x72) }
        case 0xB1 ... 0xB3:
            // Which chips the channel plays on: those it no longer does are silenced.
            channels[ch].mode = 0
            let v = e - 0xB0
            chipSet[ch] = v
            if v & 1 == 0 {
                chips.y8950(0xA0 + UInt8(ch), 0)
                chips.y8950(0xB0 + UInt8(ch), 0)
            }
            if v & 2 == 0, !(song.drums && b < 4) {
                chips.opll(0x10 + UInt8(ch), 0)
                chips.opll(0x20 + UInt8(ch), 0)
            }
        case 0xB4 ... 0xC6:
            // Legato: to another note without striking it again.
            let d = e &- 0xBD
            if cs & 2 != 0 { opllLink(ch, d) }
            if cs & 1 != 0 { oplLink(ch, d) }
        case 0xC7 ... 0xD9:
            // A bend, up or down, at every tick from now.
            let a = e &- 0xD0
            channels[ch].mode = 1
            channels[ch].bend = UInt16(a) | (a & 0x80 != 0 ? 0xFF00 : 0)
            if a & 0x80 != 0 {
                if cs & 2 != 0, channels[ch].opllHigh & 1 == 0 {
                    channels[ch].opllHigh &-= 1
                    channels[ch].opllLow = channels[ch].opllLow &* 2
                }
                if cs & 1 != 0 {
                    let h = channels[ch].oplHigh
                    if h & 2 == 0 {
                        let high = (h & 0xFC) &- 4
                        let x = (UInt16(h & 0xDF) << 8 | UInt16(channels[ch].oplLow)) &* 2
                        channels[ch].oplLow = UInt8(truncatingIfNeeded: x)
                        channels[ch].oplHigh = high | UInt8(x >> 8) & 3
                    }
                }
            }
        case 0xDA ... 0xDF, 0xE7 ... 0xEC:
            // Brightness: the modulator's level, down or up.
            let d = e < 0xE0 ? e &- 0xE0 : e &- 0xE6
            if cs & 2 != 0 {
                let instrument = Int(channels[ch].instrument)
                if song.copied(0x52D1 + ((2 * (instrument - 1)) & 0xFF)) >= 0x10 {
                    let v = channels[ch].opllCustomLevel
                    channels[ch].opllCustomLevel = (v & 0x3F) &+ d &+ (v & 0xC0)
                    chips.opll(2, channels[ch].opllCustomLevel)
                }
            }
            if cs & 1 != 0 {
                let v = channels[ch].oplModulatorLevel
                channels[ch].oplModulatorLevel = (v & 0x3F) &+ d &+ (v & 0xC0)
                chips.y8950(Self.oplCarrier[ch] &- 3, channels[ch].oplModulatorLevel)
            }
        case 0xE0 ... 0xE6:
            channels[ch].detune = e &- 0xE3
        case 0xED:
            // Sustain: the key let go, the note left to ring.
            channels[ch].mode = 0
            if cs & 2 != 0 { opllNoteOff(ch, sustain: 0x20) }
            if cs & 1 != 0 { oplNoteOff(ch) }
        default:
            // 0xEE to 0xF2: vibrato.
            channels[ch].mode = 2
        }
    }

    private func opllNoteOn(_ ch: Int) {
        let register = 0x10 + UInt8(ch)
        chips.opll(register, channels[ch].opllNextLow)
        channels[ch].opllLow = channels[ch].opllNextLow
        chips.opll(register + 0x10, channels[ch].opllNextHigh)
        channels[ch].opllHigh = channels[ch].opllNextHigh | 0x10
        chips.opll(register + 0x10, channels[ch].opllHigh)
    }

    private func oplNoteOn(_ ch: Int) {
        let register = 0xA0 + UInt8(ch)
        chips.y8950(register, channels[ch].oplNextLow)
        channels[ch].oplLow = channels[ch].oplNextLow
        chips.y8950(register | 0x10, channels[ch].oplNextHigh)
        channels[ch].oplHigh = channels[ch].oplNextHigh | 0x20
        chips.y8950(register | 0x10, channels[ch].oplHigh)
    }

    private func opllNoteOff(_ ch: Int, sustain: UInt8) {
        let register = 0x10 + UInt8(ch)
        chips.opll(register, channels[ch].opllLow)
        channels[ch].opllHigh = (channels[ch].opllHigh & 0xEF) | sustain
        chips.opll(register + 0x10, channels[ch].opllHigh)
    }

    private func oplNoteOff(_ ch: Int) {
        let register = 0xA0 + UInt8(ch)
        chips.y8950(register, channels[ch].oplLow)
        channels[ch].oplHigh &= 0xDF
        chips.y8950(register | 0x10, channels[ch].oplHigh)
    }

    private func opllInstrument(_ ch: Int, _ c: UInt8) {
        channels[ch].instrument = c
        var (a, volume) = fmPair(at: 0x52D1 + 2 * (Int(c) - 1))
        if a >= 0x10 {
            let base = 0x5307 + ((8 * (Int(a) - 15)) & 0xFF)
            channels[ch].opllCustomLevel = song.copied(base + 2)
            programCustom(at: base)
            a = 0
        } else {
            a = a &<< 4
        }
        chips.opll(0x30 + UInt8(ch), a &+ volume)
        channels[ch].opllVolume = volume &<< 2
    }

    private func oplVoice(_ ch: Int, _ c: UInt8) {
        channels[ch].oplVoice = c
        let base = 0x5228 + 9 * Int(c)
        channels[ch].oplModulatorLevel = song.copied(base + 2)
        for index in 0 ..< 9 { chips.y8950(Self.oplRegisters[9 * ch + index], song.copied(base + index)) }
        channels[ch].oplConnection = song.copied(base + 8)
        channels[ch].oplCarrierLevel = song.copied(base + 3)
    }

    private func opllVolume(_ ch: Int, _ c: UInt8) {
        var a = fmPair(at: 0x52CF + ((2 * Int(channels[ch].instrument)) & 0xFF)).instrument
        if a >= 0x10 { a = 0 }
        chips.opll(0x30 + UInt8(ch), (c >> 2) ^ (a &<< 4))
        channels[ch].opllVolume = c
    }

    /// (The voice's key-scaling bits are lost here, as the replayer loses them: 0x4714.)
    private func oplVolume(_ ch: Int, _ c: UInt8) {
        chips.y8950(Self.oplCarrier[ch], c)
        channels[ch].oplCarrierLevel = c
    }

    private func opllLink(_ ch: Int, _ d: UInt8) {
        channels[ch].opllNote &+= d
        let w = frequency(channels[ch].opllNote)
        let low = UInt8(truncatingIfNeeded: w) &+ channels[ch].detune
        channels[ch].opllLow = low
        chips.opll(0x10 + UInt8(ch), low)
        channels[ch].opllHigh = UInt8(w >> 8) | 0x10
        channels[ch].mode = 0
        chips.opll(0x20 + UInt8(ch), channels[ch].opllHigh)
    }

    private func oplLink(_ ch: Int, _ d: UInt8) {
        channels[ch].oplNote &+= d
        let w = frequency(channels[ch].oplNote) &* 2 &- 1
        let low = UInt8(truncatingIfNeeded: w) &+ (channels[ch].detune &* 2)
        channels[ch].oplLow = low
        chips.y8950(0xA0 + UInt8(ch), low)
        channels[ch].oplHigh = UInt8(w >> 8) | 0x20
        channels[ch].mode = 0
        chips.y8950(0xB0 + UInt8(ch), channels[ch].oplHigh)
    }

    // MARK: Every tick (0x4B4C)

    /// The bends and vibratos, before the row.
    private func effects() {
        for ch in 0 ..< 9 {
            let mode = channels[ch].mode
            guard mode != 0 else { continue }
            let cs = chipSet[ch]
            let bend = channels[ch].bend
            let h = Int(mode) - 1
            if cs & 1 != 0 {
                let fr = UInt16(channels[ch].oplLow) | UInt16(channels[ch].oplHigh) << 8
                var x: UInt16, keep: UInt8
                if mode == 1 {
                    x = bend &* 2 &+ fr
                    if bend & 0x8000 == 0 {
                        keep = channels[ch].oplHigh & 0x02
                    } else {
                        keep = 0
                        if x & 0x200 == 0 { x &-= 0x200 }
                    }
                } else {
                    channels[ch].mode = h + 2 == 12 ? 2 : UInt8(h + 2)
                    let d = UInt16(bitPattern: Int16(Self.vibrato[h - 1]))
                    x = fr &+ ((d & 0xFF00) | ((d &<< 1) & 0xFF))
                    keep = 0
                }
                channels[ch].oplLow = UInt8(truncatingIfNeeded: x)
                chips.y8950(0xA0 + UInt8(ch), channels[ch].oplLow)
                channels[ch].oplHigh = UInt8(x >> 8) | keep
                chips.y8950(0xB0 + UInt8(ch), channels[ch].oplHigh)
            }
            if cs & 2 != 0 {
                let fr = UInt16(channels[ch].opllLow) | UInt16(channels[ch].opllHigh) << 8
                var x: UInt16, keep: UInt8
                if mode == 1 {
                    x = bend &+ fr
                    if bend & 0x8000 == 0 {
                        keep = channels[ch].opllHigh & 0x01
                    } else {
                        keep = 0
                        if x & 0x100 == 0 { x &-= 0x100 }
                    }
                } else {
                    if cs == 2 { channels[ch].mode = h + 2 == 12 ? 2 : UInt8(h + 2) }
                    x = fr &+ UInt16(bitPattern: Int16(Self.vibrato[h - 1]))
                    keep = 0
                }
                channels[ch].opllLow = UInt8(truncatingIfNeeded: x)
                chips.opll(0x10 + UInt8(ch), channels[ch].opllLow)
                channels[ch].opllHigh = UInt8(x >> 8) | keep
                chips.opll(0x20 + UInt8(ch), channels[ch].opllHigh)
            }
        }
    }

    // MARK: Samples and drums

    /// The column of the MSX-AUDIO's samples: a pitch, a volume and a sample to start (0x47C1).
    private func adpcmColumn() {
        let pitch = Int(row[9])
        if pitch != 0 {
            // (A pitch over 60, which only a damaged song asks for, reads on past the table.)
            let address = 0x4E61 + 2 * pitch
            chips.y8950(0x11, memory(address))
            chips.y8950(0x10, memory(address + 1))
        }
        let volume = row[10]
        if volume != 0 {
            chips.y8950(0x12, min((volume &<< 1) | 1, adpcmCeiling))
        }
        let sample = Int(row[11] >> 4)
        if sample != 0 {
            // Sample 15 is not the kit's: the replayer's table has no room for it, and reads on into
            // what follows it, which is the same in every song.
            let place: [UInt8] = sample <= 14 ? Array(kit[4 * (sample - 1) ..< 4 * sample]) : [0x10, 0xF0, 0x11, 0x51]
            for index in 0 ..< 4 { chips.y8950(0x09 + UInt8(index), place[index]) }
            chips.y8950(0x07, 0x01)
            chips.y8950(0x07, 0xA0)
        }
    }

    /// The column of the drums: the MSX-MUSIC's, and the PSG's (0x4992).
    private func drumColumn() {
        let drum = Int(row[11] & 0x0F)
        guard drum != 0 else { return }
        let x = header(0x148 + drum - 1)
        if x >= 0x20 {
            // One of the PSG's (0x49BA).
            let psgDrum = Self.psgDrums[Int(x >> 5) - 1]
            psgTicks = psgDrum.ticks
            for (register, value) in psgDrum.writes { chips.psg(register, value) }
            psgLevel = min(psgDrum.level, psgMaster)
            psgDecay()
        }
        if song.drums {
            chips.opll(0x0E, x & 0x1F)
            chips.opll(0x0E, (x & 0x1F) | 0x20)
        }
    }

    /// The PSG's drum dying away by a step (0x4B25).
    private func psgDecay() {
        let v = max(psgLevel, 4) - 2
        psgLevel = v
        chips.psg(8, turboR ? v &- 2 : v)
    }

    /// The PSG's drum at each tick: a step quieter, or over (0x4B1A).
    private func psgDrumTick() {
        guard psgTicks != 0 else { return }
        psgTicks -= 1
        if psgTicks == 0 {
            chips.psg(7, 0xFF)
            chips.psg(8, 0)
        } else {
            psgDecay()
        }
    }

    // MARK: Commands (0x4472)

    private func command(_ c: UInt8) {
        switch c {
        case 0x00:
            break
        case 0x01 ... 0x17:
            speed = 0x19 - c
        case 0x18:
            // The end of the pattern.
            step = 0x0F
        case 0x19 ... 0x1B:
            // One of the song's three sets of the drums' frequencies.
            let base = 0x15A + 6 * Int(c - 0x19)
            for index in 0 ..< 6 { chips.opll(Self.drumRegisters[3 + index], header(base + index)) }
        case 0x1C ... 0x1E:
            // A mark for the program playing the song, which the replayer does nothing with.
            break
        default:
            transpose = c &- 7
        }
    }

    // MARK: Going round

    /// What the replayer holds that decides what it does from here: when it is the same at two moments,
    /// the song plays the same from both.
    struct State: Equatable {
        fileprivate var channels: [MoonBlasterChannel]
        var chipSet: [UInt8]
        var position: UInt8, step: UInt8, speed: UInt8, counter: UInt8, transpose: UInt8
        var row: [UInt8]
        var pointer: Int
        var psgTicks: UInt8, psgLevel: UInt8
    }

    var state: State {
        State(channels: (0 ..< 9).map { channels[$0] }, chipSet: (0 ..< 10).map { chipSet[$0] }, position: position, step: step,
              speed: speed, counter: counter, transpose: transpose, row: (0 ..< 13).map { row[$0] }, pointer: pointer,
              psgTicks: psgTicks, psgLevel: psgLevel)
    }
}
