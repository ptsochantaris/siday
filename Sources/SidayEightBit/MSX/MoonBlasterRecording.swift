// Copyright (C) 2026 Paul Tsochantaris
// SPDX-License-Identifier: GPL-2.0-or-later

import SidayFoundation

/// A MoonBlaster song as a VGM recording of what its replayer writes, and when: the kit put into the
/// Y8950's memory, and then each tick's writes to the YM2413, the Y8950 and the PSG, a tick apart. The
/// VGM player plays it (`VGMRenderer`), as a recording of the same is played.
///
/// A song that goes round is recorded until it comes round to where it goes back to as it was the time
/// before, the replayer's every setting and every register it has written alike: from there it plays
/// the same for ever, and the recording goes round there. A song that changes a sound by a step each
/// time round (a brightness that is turned up, say) is never quite as it was the time before, and
/// would change for ever as the replayer plays it; one that has not come round alike by the fourth time
/// it comes to where it goes back to is recorded to there, and the recording goes round the last time
/// round. (Every other song of the collection comes round alike by then.) Whichever part the recording
/// goes round, the song's length and turns are its own: to where it first goes back, and from there
/// on each time round, as a module's are. One that does not go round is recorded to its end.
struct MoonBlasterRecording {
    /// The recording.
    let vgm: [UInt8]
    /// Which of the chips the song plays: those it only sets up are left out of the recording.
    let usesOPLL: Bool, usesY8950: Bool, usesPSG: Bool
    /// True if it starts samples, which a kit is wanted for.
    let startsSamples: Bool
    /// What could not be played as the song asks (see `MoonBlasterPlayer.damage`).
    let damage: Set<String>
    /// True if the song goes round.
    let loops: Bool
    /// For one that goes round, when it first goes back, and how long each time round is, in
    /// 44,100ths of a second.
    let round: (first: Int, pass: Int)?

    /// The MSX's clock, which both FM chips have, and its PSG's, half of it.
    static let clock = 3_579_545.0
    /// The ticks of the MSX's vertical interrupt: its video chip's frame, of 228 of the clock's cycles
    /// a line, 262 lines on a Japanese machine (59.92 a second) and 313 on a European one (50.16).
    static func tickRate(european: Bool) -> Double { clock / (228 * (european ? 313 : 262)) }

    /// The longest a song is recorded for while looking for where it goes round: an hour.
    private static let longest = 3600.0

    /// - Parameters:
    ///   - kit: the kit the song plays, if it was found.
    ///   - european: true to tick at a European MSX's rate.
    ///   - turboR: see `MoonBlasterPlayer.turboR`.
    init(_ song: MoonBlasterSong, kit: MoonBlasterKit?, european: Bool, turboR: Bool = false) {
        let writes = Writes()
        let player = MoonBlasterPlayer(song, kit: kit?.table ?? MoonBlasterKit.empty, turboR: turboR, chips: writes)
        player.start()

        // Each tick's writes, kept apart, and the replayer as it was at the start of the ticks that play
        // the first row of the position it goes back to.
        let loopPosition = song.data[0x177]
        var ticks: [[(chip: UInt8, register: UInt8, value: UInt8)]] = [writes.take()]
        var marks: [(tick: Int, state: MoonBlasterPlayer.State, registers: [UInt8])] = []
        // (And the ticks at which it comes to that row, every time.)
        var arrivals: [Int] = []
        var loopFrom: Int?
        let rate = Self.tickRate(european: european)
        let most = Int(Self.longest * rate)
        while player.playing, ticks.count < most {
            if loopPosition != 0xFF, player.position == loopPosition, player.step == 0, player.aboutToPlayRow {
                arrivals.append(ticks.count)
                let mark = (ticks.count, player.state, writes.registers)
                if let earlier = marks.last(where: { $0.state == mark.1 && $0.registers == mark.2 }) {
                    loopFrom = earlier.tick
                    break
                }
                // (The fourth time, and not alike: round the last time round.)
                if marks.count == 3 {
                    loopFrom = marks[2].tick
                    break
                }
                marks.append(mark)
            }
            player.tick()
            ticks.append(writes.take())
        }

        // Without its kit there is nothing in the Y8950's memory to play, and its sample player is left
        // out: started, it would play what is there, which is only noughts, and is heard as a click.
        let hasKit = kit.map { !$0.memory.isEmpty } ?? false
        usesOPLL = writes.opllKeyed
        usesY8950 = writes.y8950Keyed || hasKit && writes.samplesStarted
        usesPSG = writes.psgHeard
        startsSamples = writes.samplesStarted
        damage = player.damage
        loops = loopFrom != nil

        // The recording: its header, the kit, and the ticks, each a wait apart.
        var commands: [UInt8] = []
        if usesY8950, hasKit, let kit {
            let size = 8 + kit.memory.count
            commands += [0x67, 0x66, 0x88] + Self.long(size) + Self.long(0x40000) + Self.long(0) + kit.memory
        }
        var loopOffset: Int?
        var samples = 0.0, waited = 0, loopSamples = 0
        var arrived: [Int] = []
        for (index, tick) in ticks.enumerated() {
            if index == loopFrom {
                loopOffset = commands.count
                loopSamples = waited
            }
            if arrivals.prefix(2).contains(index) { arrived.append(waited) }
            for write in tick {
                switch write.chip {
                case 0 where usesOPLL: commands += [0x51, write.register, write.value]
                // (Its sample player's registers are $07 and $09 to $12; $08 is also the FM's.)
                case 1 where usesY8950 && (hasKit || !(0x07 ... 0x12).contains(write.register) || write.register == 0x08):
                    commands += [0x5C, write.register, write.value]
                case 2 where usesPSG: commands += [0xA0, write.register, write.value]
                default: break
                }
            }
            // (The setting up is at the start of the first tick.)
            if index == 0 { continue }
            samples += 44100 / rate
            let wait = Int(samples.rounded(.down)) - waited
            var left = wait
            while left > 0 {
                let part = min(left, 0xFFFF)
                commands += [0x61] + Self.word(part)
                left -= part
            }
            waited += wait
        }
        commands.append(0x66)
        // (The last time it came to where it goes back to is where the recording ends.)
        if arrivals.count > arrived.count, arrived.count < 2 { arrived.append(waited) }
        round = loops && arrived.count == 2 ? (arrived[1], arrived[1] - arrived[0]) : nil

        var header = [UInt8](repeating: 0, count: 0x100)
        func put(_ at: Int, _ bytes: [UInt8]) { header.replaceSubrange(at ..< at + bytes.count, with: bytes) }
        put(0x00, Array("Vgm ".utf8))
        put(0x04, Self.long(0x100 + commands.count - 0x04))
        put(0x08, Self.long(0x171))
        if usesOPLL { put(0x10, Self.long(Int(Self.clock))) }
        put(0x18, Self.long(waited))
        if let loopOffset {
            put(0x1C, Self.long(0x100 + loopOffset - 0x1C))
            put(0x20, Self.long(waited - loopSamples))
        }
        put(0x34, Self.long(0x100 - 0x34))
        // As loud as tunes of other kinds, by the middle of them: 2^(-22/32), 4.1 dB down. (Levelled,
        // the middle of 200 songs of the collection would have been turned down 5.1 dB, and is now
        // turned down 0.9, as forty of each of VGM, SAP and SID are 0.7, 2.1 and about nought;
        // measured 2026-12-06.)
        put(0x7C, [UInt8(0x100 - 22)])
        if usesY8950 { put(0x58, Self.long(Int(Self.clock))) }
        if usesPSG {
            put(0x74, Self.long(Int(Self.clock / 2)))
            // The PSG as loud beside the FM chips as libkss has it, which is 5.2 dB under what the VGM
            // player gives it (measured, 2026-12-06): in the extra header, at 0xC0, its list of the
            // chips' volumes, the PSG's at 141/256 of its own.
            put(0xBC, Self.long(0xC0 - 0xBC))
            put(0xC0, Self.long(12) + Self.long(0) + Self.long(0xCC - 0xC8))
            put(0xCC, [1, 0x12, 0x00] + Self.word(0x8000 | 141))
        }
        vgm = header + commands
    }

    private static func word(_ value: Int) -> [UInt8] { [UInt8(value & 0xFF), UInt8(value >> 8 & 0xFF)] }
    private static func long(_ value: Int) -> [UInt8] { word(value & 0xFFFF) + word(value >> 16 & 0xFFFF) }

    /// The replayer's writes, kept by tick, and what each register of each chip was last set to.
    private final class Writes: MoonBlasterChips {
        private var pending: [(chip: UInt8, register: UInt8, value: UInt8)] = []
        /// The YM2413's registers, the Y8950's and the PSG's, one after the other.
        private(set) var registers = [UInt8](repeating: 0, count: 0x40 + 0x100 + 0x10)
        /// Whether each chip was heard: the YM2413, the Y8950's FM (`samplesStarted` for its samples),
        /// and the PSG.
        var opllKeyed = false, y8950Keyed = false, psgHeard = false, samplesStarted = false

        func take() -> [(chip: UInt8, register: UInt8, value: UInt8)] {
            defer { pending.removeAll(keepingCapacity: true) }
            return pending
        }

        func opll(_ register: UInt8, _ value: UInt8) {
            pending.append((0, register, value))
            registers[Int(register & 0x3F)] = value
            if (0x20 ... 0x28).contains(register), value & 0x10 != 0 { opllKeyed = true }
            if register == 0x0E, value & 0x3F > 0x20 { opllKeyed = true }
        }

        func y8950(_ register: UInt8, _ value: UInt8) {
            pending.append((1, register, value))
            registers[0x40 + Int(register)] = value
            if (0xB0 ... 0xB8).contains(register), value & 0x20 != 0 { y8950Keyed = true }
            if register == 0x07, value & 0x80 != 0 { samplesStarted = true }
        }

        func psg(_ register: UInt8, _ value: UInt8) {
            pending.append((2, register, value))
            registers[0x140 + Int(register & 0x0F)] = value
            if register == 8, value != 0 { psgHeard = true }
        }
    }
}

extension MoonBlasterRecording {
    /// A player of a MoonBlaster song: its recording, played as a VGM file is.
    /// - Parameters:
    ///   - path: the song's file, whose name says whether it was written on a European MSX (as the
    ///     collections mark those, "[50Hz]"), if the song's own name does not.
    ///   - kits: the kits beside it, packed (`Companions.wanted` for the format).
    static func renderer(_ data: [UInt8], path: String?, options: LoadOptions, kits: [UInt8]?) throws(TuneError) -> any Renderer {
        let song = try MoonBlasterSong(data)
        let fileName = Companions.fileName(path)
        let kit = kits.flatMap { MoonBlasterKit.named(song.kitName, orSong: fileName, in: $0) }
        // Written on a European MSX if the file's name is marked so, or the song's own name says so
        // (as some composers put it in, "50Hz"). (Looked for byte by byte: a string's search for a
        // string is not in Embedded Swift.)
        func has(_ text: String, _ mark: String) -> Bool {
            let text = Array(text.lowercased().utf8), mark = Array(mark.utf8)
            return text.count >= mark.count
                && (0 ... text.count - mark.count).contains { text[$0 ..< $0 + mark.count].elementsEqual(mark) }
        }
        let european = has(fileName, "[50hz]") || has(song.title, "50hz") || has(song.title, "50 hz")
        let recording = MoonBlasterRecording(song, kit: kit, european: european)
        // One that plays only samples has nothing to be heard without its kit.
        if !recording.usesOPLL, !recording.usesY8950, !recording.usesPSG, recording.startsSamples {
            throw song.kitName == "NONE" ? .unsupported("a MoonBlaster song that plays only samples, saved with no kit of them")
                : .missingCompanion("its samples are kept in a kit of their own, \(song.kitName).MBK, which was not found")
        }
        let renderer = try VGMRenderer(recording.vgm, options: options)
        if let round = recording.round { renderer.goesRound(after: round.first, every: round.pass) }
        renderer.describe { info in
            info.format = "MBM"
            info.title = song.title
            info.comment = ""
            var chips: [String] = []
            if recording.usesY8950 { chips.append("MSX-AUDIO") }
            if recording.usesOPLL { chips.append("MSX-MUSIC") }
            if recording.usesPSG { chips.append("the PSG's drums") }
            info.detail = "MoonBlaster 1.4, " + chips.joined(separator: " and ") + (european ? ", 50 Hz" : ", 60 Hz")
            info.chips = (recording.usesY8950 ? [SoundChip.y8950] : []) + (recording.usesOPLL ? [.ym2413] : []) + (recording.usesPSG ? [.ay8910] : [])
            if recording.startsSamples, kit == nil {
                // (A song saved with no kit is given the name "NONE" for one: it played what was in the
                // MSX-AUDIO's memory when it was played, and which kit that was is not known.)
                info.shortfalls.append(song.kitName == "NONE"
                    ? "It plays samples, but was saved with no kit of them, and they are not heard."
                    : "Its samples are in a kit of their own, \(song.kitName).MBK, which was not found beside it, and are not heard.")
            }
            info.shortfalls += recording.damage.sorted()
        }
        return renderer
    }
}
