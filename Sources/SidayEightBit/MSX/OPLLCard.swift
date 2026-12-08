// Copyright (C) 2026 Paul Tsochantaris
// SPDX-License-Identifier: GPL-2.0-or-later

import SidayChips
import SidayFoundation

/// The YM2413 playing by itself, as on an MSX's FM-PAC or a Master System's FM unit: the chip, its
/// writes spaced as the chip needs them, and the step from the chip's rate to the player's.
///
/// As with `OPLCard`, a player works in ticks and sets the chip's registers on each, and the card is
/// told how many of the chip's samples there are until the next tick.
final class OPLLCard {
    private let chip: UnsafeMutablePointer<OPLLChip>
    private let kind: OPLLChip.Kind
    /// The chip's last sixteen samples, filtered.
    private let window: UnsafeMutablePointer<Float>
    private let sinc: UnsafeMutablePointer<Float>
    /// Where the next of the player's samples lies among the chip's, in 2^-32s of one of them.
    private var position: UInt64 = 1 << 32
    private let step: UInt64
    /// The filter that takes out what is steady, as on `OPLCard`: the chip puts out a little above
    /// nought for silence.
    private let b1: Float, a0: Float
    private var steady: Float = 0

    /// How many of the chip's samples are still to be made before the next tick.
    var samplesLeft = 0
    /// The chip's rate: its clock over 72.
    let rate: Double

    /// Writes waiting their turn, as a register and a value, and how far the one under way has got:
    /// the chip takes an address, then after three of its steps the data, then after twenty-one more
    /// the next address. (A program waited as long between its writes.)
    private var queue: [(register: UInt8, value: UInt8)] = []
    private var queueFirst = 0
    private var writePhase = 0, writeWait = 0, writeValue: UInt8 = 0
    private static let addressSteps = 3, dataSteps = 21

    /// What each channel put out in the sample last made, melody and drums added up.
    private var heard = InlineArray<9, Int32>(repeating: 0)
    /// Whose sound each step puts out (`OPLLChip.melodyChannel` and `drumChannel`), kept here: read
    /// from the chip's type, each read was a call that checked the table had been made.
    private let melodyChannel = OPLLChip.melodyChannel, drumChannel = OPLLChip.drumChannel
    private var lows = InlineArray<9, Int32>(repeating: .max), highs = InlineArray<9, Int32>(repeating: .min)
    /// The channels left out of the sound, a bit for each; a reset does not undo it.
    private var muted: UInt32 = 0
    /// The keys down, as they were last written, and those that have gone down since the notes were
    /// last asked for: a bit for each channel, and, from the tenth bit, for each drum.
    private var keysDown: UInt32 = 0, keysStruck: UInt32 = 0

    private var waves: ChannelWaves?
    private var wavesFrom = 0, wavesChannels = 0, wavesMade = 0

    /// - Parameter clock: the chip's clock: 3,579,545 Hz on an MSX and on a Master System in America
    ///   and Japan.
    init(clock: Double = 3_579_545, kind: OPLLChip.Kind = .ym2413) {
        self.kind = kind
        rate = clock / 72
        chip = .allocate(capacity: 1)
        chip.initialize(to: OPLLChip(kind))
        window = .allocate(capacity: 16)
        window.initialize(repeating: 0, count: 16)
        sinc = .allocate(capacity: st3Sinc.count)
        for i in 0 ..< st3Sinc.count { sinc[i] = st3Sinc[i] }
        step = UInt64((4_294_967_296.0 * (rate / Double(outputSampleRate))).rounded())
        b1 = Float(exp(-2.0 * Double.pi * 3.18309886184 / rate))
        a0 = 1.0 - b1
    }

    deinit {
        chip.deinitialize(count: 1)
        chip.deallocate()
        window.deallocate()
        sinc.deallocate()
    }

    /// The card as it is when the machine is switched on.
    func reset() {
        chip.pointee = OPLLChip(kind)
        window.update(repeating: 0, count: 16)
        position = 1 << 32
        steady = 0
        samplesLeft = 0
        queue.removeAll(keepingCapacity: true)
        queueFirst = 0
        writePhase = 0
        writeWait = 0
        keysDown = 0
        keysStruck = 0
    }

    /// Sets one of the chip's registers, once the writes before it have been made.
    func write(_ register: Int, _ value: UInt8) {
        queue.append((UInt8(truncatingIfNeeded: register), value))
        // (A key that goes down is a note struck, for what is shown of the voices.)
        var keys = keysDown
        if (0x20 ... 0x28).contains(register) {
            let bit: UInt32 = 1 << UInt32(register - 0x20)
            keys = value & 0x10 != 0 ? keys | bit : keys & ~bit
        } else if register == 0x0E {
            keys = (keys & 0x1FF) | (value & 0x20 != 0 ? UInt32(value & 0x1F) << 9 : 0)
        }
        keysStruck |= keys & ~keysDown
        keysDown = keys
    }

    /// One step of the chip, and the next of the writes waiting, if it is time for it.
    @inline(__always) private func clock() -> (m: Int16, r: Int16) {
        if writeWait > 0 {
            writeWait -= 1
        } else if writePhase == 1 {
            chip.pointee.OPLL_Write(1, writeValue)
            writePhase = 2
            writeWait = Self.dataSteps - 1
        } else if queueFirst < queue.count {
            let next = queue[queueFirst]
            queueFirst += 1
            if queueFirst == queue.count {
                queue.removeAll(keepingCapacity: true)
                queueFirst = 0
            }
            chip.pointee.OPLL_Write(0, next.register)
            writeValue = next.value
            writePhase = 1
            writeWait = Self.addressSteps - 1
        } else {
            writePhase = 0
        }
        return chip.pointee.OPLL_Clock()
    }

    /// One sample at the chip's rate: what its eighteen steps put out, added up, less what the
    /// channels left out of the sound put out. (The chip puts each step out in turn, for a moment,
    /// and what is heard is what they come to together.)
    @inline(__always) private func sample() -> Int32 {
        for channel in 0 ..< 9 { heard[channel] = 0 }
        var sum: Int32 = 0
        // (A step is a voice's only while it is: the drums' while they are on, and the last three
        // channels' melody while they are not. Otherwise what it puts out is only the chip's offset.)
        let drums = chip.pointee.rhythm & 0x20 != 0
        for _ in 0 ..< OPLLChip.stepsPerSample {
            let at = chip.pointee.cycles
            let made = clock()
            let m = Int32(made.m), r = Int32(made.r)
            sum += m + r
            let melody = Int(melodyChannel[at])
            if melody >= 0, !drums || melody < 6 { heard[melody] += m }
            let drum = Int(drumChannel[at])
            if drum >= 0, drums { heard[drum] += r }
        }
        for channel in 0 ..< 9 {
            let level = heard[channel]
            lows[channel] = min(lows[channel], level)
            highs[channel] = max(highs[channel], level)
            if muted & (1 << UInt32(channel)) != 0 { sum -= level }
        }
        if let waves {
            for channel in 0 ..< wavesChannels { waves.store(wavesFrom + channel, at: wavesMade, Float(heard[channel])) }
            wavesMade += 1
        }
        return sum
    }

    /// Makes sound at the player's rate, both sides alike (the chip has one output), until `frames`
    /// are made or the chip has made all of `samplesLeft`, whichever is first.
    /// - Parameters:
    ///   - fade: if not nought, the sound is turned down over the last so many of `samplesLeft` and
    ///     `after`, to nothing at the last.
    ///   - after: how many of the chip's samples the fade has still to run after `samplesLeft`.
    /// - Returns: how many frames were made.
    func render(into buffer: UnsafeMutablePointer<Float>, frames: Int, gain: Float, fade: Int = 0, after: Int = 0) -> Int {
        var made = 0
        var position = position
        while made < frames {
            if position >= 1 << 32 {
                if samplesLeft == 0 { break }
                samplesLeft -= 1
                position -= 1 << 32
                for i in 0 ..< 15 { window[i] = window[i + 1] }
                // (A channel at its loudest swings 255 either side of nothing, where an OPL's swings
                // about 4,000: so that the two are heard alike.)
                var sample = Float(sample()) * (16.0 / 32768.0)
                steady = (sample * a0) + (steady * b1)
                sample -= steady
                window[15] = sample
                continue
            }
            let low = UInt32(truncatingIfNeeded: position)
            let phase = Int(low >> 24)
            let between = Float(Int32(low & 0xFF_FFFF)) * (1.0 / 16_777_216.0)
            let sinc1 = sinc + (phase << 4), sinc2 = sinc + ((phase + 1) << 4)
            var sum: Float = 0
            for i in 0 ..< 16 {
                let y1 = sinc1[i], y2 = sinc2[i]
                sum += window[i] * (y1 + ((y2 - y1) * between))
            }
            let remaining = samplesLeft + after
            sum *= remaining < fade ? gain * Float(remaining) / Float(fade) : gain
            buffer[made * 2] = sum
            buffer[made * 2 + 1] = sum
            made += 1
            position += step
        }
        self.position = position
        if let waves, wavesMade > 0 {
            for channel in 0 ..< wavesChannels { waves.advance(wavesFrom + channel, by: wavesMade) }
            wavesMade = 0
        }
        return made
    }

    /// Leaves channels out of the sound, or brings them back: a mark for each of the nine, the first
    /// first (in the drum mode, the last three are the drums).
    func setMuted(_ muted: [Bool]) {
        var channels: UInt32 = 0
        for channel in 0 ..< min(9, muted.count) where muted[channel] { channels |= 1 << UInt32(channel) }
        self.muted = channels
    }

    /// How far each of the first so many channels has swung since this was last asked, where 1 is as
    /// far as a channel at its loudest goes either side of nothing.
    func takeLevels(into levels: UnsafeMutablePointer<Float>, voices: Int) {
        for channel in 0 ..< min(9, voices) {
            let low = lows[channel], high = highs[channel]
            levels[channel] = high > low ? min(1, Float(high - low) / 510) : 0
            lows[channel] = .max
            highs[channel] = .min
        }
    }

    /// What each of them is playing: its pitch, and whether its key, or one of its drums', has gone
    /// down since this was last asked. The drums have no pitch to speak of but the bass drum's and
    /// the tom's.
    func takeNotes(pitches: UnsafeMutablePointer<Float>, struck: UnsafeMutablePointer<Bool>, voices: Int) {
        let drums = chip.pointee.rhythm & 0x20 != 0
        for channel in 0 ..< min(9, voices) {
            let note = chip.pointee.note(channel)
            // The hi-hat and snare (the eighth) and the cymbal (the ninth's other half) are noise.
            let pitched = !drums || channel == 6 || channel == 8
            let hz = Double(note.fnum) * rate / Double(1 << (19 - Int(note.block)))
            pitches[channel] = note.fnum > 0 && pitched ? ChannelPitch.note(ofHz: hz) : 0
            // A drum's key belongs to its channel: the bass drum the seventh's, the snare and hi-hat
            // the eighth's, the tom and cymbal the ninth's.
            var mask: UInt32 = 1 << UInt32(channel)
            if drums {
                switch channel {
                case 6: mask = 1 << (9 + 4)
                case 7: mask = (1 << (9 + 3)) | (1 << 9)
                case 8: mask = (1 << (9 + 2)) | (1 << (9 + 1))
                default: break
                }
            }
            struck[channel] = keysStruck & mask != 0
        }
        keysStruck = 0
    }

    /// Keeps each of the first `channels` channels' sound for its scope, in `waves` as the voices from
    /// `first` on, at the chip's rate.
    func keepWaves(in waves: ChannelWaves, first: Int, channels: Int) {
        self.waves = waves
        wavesFrom = first
        wavesChannels = min(9, channels)
        // (Drums put out twice what a melody's channel does.)
        for voice in first ..< first + wavesChannels { waves.setVoice(voice, rate: rate, fullSwing: 255) }
    }

    /// One sample as the chip makes it, at the chip's own rate, before anything else is done to it:
    /// for comparing with a reference player.
    func raw() -> Int32 {
        samplesLeft -= 1
        return sample()
    }
}
