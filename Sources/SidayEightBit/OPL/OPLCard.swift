// Copyright (C) 2026 Paul Tsochantaris
// SPDX-License-Identifier: GPL-2.0-or-later

import SidayChips
import SidayFoundation

/// An AdLib or Sound Blaster card playing by itself: the FM chip, the filter on the card's board
/// that kept what came out of it centred, and the step from the chip's rate to the player's.
///
/// A player of FM music works in ticks of the PC's timer, and sets the chip's registers on each.
/// So the card is told how many of the chip's samples there are until the next tick, and makes
/// sound until it has made them all.
final class OPLCard {
    private let chip: UnsafeMutablePointer<OPL3Chip>
    /// The chip's last sixteen samples, filtered: of its left side, or of the one side it is heard
    /// from; and of its right, for a card heard in stereo (`renderStereo`).
    private let window: UnsafeMutablePointer<Float>
    private let windowRight: UnsafeMutablePointer<Float>
    private let sinc: UnsafeMutablePointer<Float>
    /// Where the next of the player's samples lies among the chip's, in 2^-32s of one of them:
    /// at 2^32 and beyond, the chip has another to make first.
    private var position: UInt64 = 1 << 32
    private let step: UInt64
    // The filter that takes out what is steady: 3.18 Hz, from the parts on a Sound Blaster's board.
    private let b1: Float, a0: Float
    private var steady: Float = 0, steadyRight: Float = 0

    /// How many of the chip's samples are still to be made before the next tick.
    var samplesLeft = 0
    /// Where each channel's output is kept for its scope, at the chip's own rate, if it is wanted:
    /// `wavesChannels` of the chip's channels, as voices from `wavesFrom` on (see `keepWaves`).
    private var waves: ChannelWaves?
    private var wavesFrom = 0, wavesChannels = 0
    /// The chip's rate.
    let rate: Double

    /// For an MSX-AUDIO, the Y8950: the sample player beside the FM, which makes a sample whenever
    /// the FM does. Its voice is the tenth.
    private let adpcm: UnsafeMutablePointer<Y8950ADPCM>?
    private var adpcmMuted = false
    /// What it made last, its lowest and highest since its level was last asked, and whether it has
    /// been set playing since its note was last asked.
    private var adpcmLast: Int16 = 0, adpcmLow: Int16 = .max, adpcmHigh: Int16 = .min
    private var adpcmStruck = false

    /// Keeps the output of the first `channels` of the chip's channels for their scopes, in `waves`
    /// as the voices from `first` on, at the chip's rate.
    func keepWaves(in waves: ChannelWaves, first: Int, channels: Int) {
        self.waves = waves
        wavesFrom = first
        wavesChannels = channels
        for voice in first ..< first + channels {
            // (An MSX-AUDIO's sample player, the tenth voice, swings as far as one of emu8950's channels.)
            waves.setVoice(voice, rate: rate, fullSwing: adpcm != nil && voice - first == 9 ? 2040 : 4000)
        }
    }

    /// How many of the chip's samples have been kept since the voices were last moved on past them.
    private var wavesMade = 0

    @inline(__always) private func keepWaves() {
        guard let waves else { return }
        if let voiceOf {
            // Each channel added to the voice it is playing for.
            for voice in 0 ..< wavesChannels { voiceSums[voice] = 0 }
            for ii in 0 ..< 18 where voiceOf[ii] >= 0 && voiceOf[ii] < wavesChannels {
                voiceSums[voiceOf[ii]] += Float(chip.pointee.channelOutput(ii))
            }
            for voice in 0 ..< wavesChannels { waves.store(wavesFrom + voice, at: wavesMade, voiceSums[voice]) }
        } else {
            for ii in 0 ..< wavesChannels {
                // (An MSX-AUDIO's tenth voice is its sample player.)
                let made = adpcm != nil && ii == 9 ? adpcmLast : chip.pointee.channelOutput(ii)
                waves.store(wavesFrom + ii, at: wavesMade, Float(made))
            }
        }
        wavesMade += 1
    }

    /// For a tune whose voices are not the chip's channels but take them as they need them: which
    /// voice each of the eighteen channels is playing for now, -1 for none, kept by the player.
    private var voiceOf: UnsafeMutablePointer<Int>?
    private var voiceSums: [Float] = []

    /// Keeps each of so many voices' sound for its scope, in `waves` from `first` on, at the chip's
    /// rate: the sum of the channels `voiceOf` says are playing for it.
    func keepWaves(in waves: ChannelWaves, first: Int, voices: Int, voiceOf: UnsafeMutablePointer<Int>) {
        self.voiceOf = voiceOf
        voiceSums = Array(repeating: 0, count: voices)
        keepWaves(in: waves, first: first, channels: voices)
    }

    /// Moves the voices on past what has been kept of them, once a render is done.
    private func moveWavesOn() {
        guard let waves, wavesMade > 0 else { return }
        for ii in 0 ..< wavesChannels { waves.advance(wavesFrom + ii, by: wavesMade) }
        wavesMade = 0
    }
    /// The chip's channels left out of the sound, a bit for each: kept here, since a reset makes the
    /// chip anew.
    private var muted: UInt32 = 0

    /// - Parameters:
    ///   - rate: how many samples a second the chip makes, which is what its clock makes it: an OPL2's
    ///     clock over 72, an OPL3's over 288. The usual clocks make the same.
    ///   - samples: true for a Y8950, the MSX-AUDIO, which plays samples beside its FM.
    init(rate: Double = OPL3Chip.rate, samples: Bool = false) {
        self.rate = rate
        if samples {
            adpcm = .allocate(capacity: 1)
            adpcm?.initialize(to: Y8950ADPCM())
        } else {
            adpcm = nil
        }
        chip = .allocate(capacity: 1)
        chip.initialize(to: OPL3Chip())
        window = .allocate(capacity: 16)
        window.initialize(repeating: 0, count: 16)
        windowRight = .allocate(capacity: 16)
        windowRight.initialize(repeating: 0, count: 16)
        sinc = .allocate(capacity: st3Sinc.count)
        for i in 0 ..< st3Sinc.count { sinc[i] = st3Sinc[i] }
        step = UInt64((4_294_967_296.0 * (rate / Double(outputSampleRate))).rounded())
        b1 = Float(exp(-2.0 * Double.pi * 3.18309886184 / rate))
        a0 = 1.0 - b1
    }

    deinit {
        chip.deinitialize(count: 1)
        chip.deallocate()
        adpcm?.deinitialize(count: 1)
        adpcm?.deallocate()
        window.deallocate()
        windowRight.deallocate()
        sinc.deallocate()
    }

    /// The card as it is when the PC is switched on.
    func reset() {
        chip.deinitialize(count: 1)
        chip.initialize(to: OPL3Chip())
        chip.pointee.setMuted(muted)
        adpcm?.pointee = Y8950ADPCM()
        adpcmLast = 0
        window.update(repeating: 0, count: 16)
        windowRight.update(repeating: 0, count: 16)
        position = 1 << 32
        steady = 0
        steadyRight = 0
        samplesLeft = 0
    }

    /// Sets one of the chip's registers. A program could not set two at once: each took the chip a
    /// moment, and so each here lands a little after the one before.
    @inline(__always) func write(_ register: Int, _ value: UInt8) {
        chip.pointee.OPL3_WriteRegBuffered(UInt16(register & 0xFF), value)
    }

    /// Sets one of a Y8950's registers: $07 to $12 are its sample player's ($08 is also the FM's, for its
    /// choice of how notes are split for their keys), and the FM has no choice of waves.
    func writeY8950(_ register: Int, _ value: UInt8) {
        let register = register & 0xFF
        if (0x07 ... 0x12).contains(register), let adpcm {
            adpcm.pointee.OPL_ADPCM_writeReg(register, value)
            if register == 0x07, value & 0x81 == 0x80 { adpcmStruck = true }
            if register != 0x08 { return }
        }
        if register >= 0xE0 { return }
        write(register, value)
    }

    /// Puts sound into a Y8950's memory of samples directly, as a VGM file's blocks of it do: into its
    /// RAM and its ROM alike, since a file does not say which of the two the tune plays from.
    func loadY8950Memory(at start: Int, _ bytes: [UInt8]) {
        adpcm?.pointee.OPL_ADPCM_writeRAM(start, bytes)
        adpcm?.pointee.OPL_ADPCM_writeROM(start, bytes)
    }

    /// The sample player's next sample, and what is heard of it: twice what it makes, as Nuked OPL3's
    /// channels are twice emu8950's, against which its level is set.
    @inline(__always) private func adpcmSample() -> Float {
        guard let adpcm else { return 0 }
        let made = adpcm.pointee.OPL_ADPCM_calc()
        adpcmLast = made
        adpcmLow = min(adpcmLow, made)
        adpcmHigh = max(adpcmHigh, made)
        return adpcmMuted ? 0 : Float(made) * (2.0 / 32768.0)
    }

    /// Sets one of an OPL3's registers, of either of its two sets: the ninth bit of the number chooses
    /// the second.
    @inline(__always) func writeEither(_ register: Int, _ value: UInt8) {
        chip.pointee.OPL3_WriteRegBuffered(UInt16(register & 0x1FF), value)
    }

    /// Makes sound at the player's rate, both sides alike, until `frames` are made or the chip has
    /// made all of `samplesLeft`, whichever is first.
    /// - Parameter fade: if not nought, the sound is turned down over the last so many of
    ///   `samplesLeft`, to nothing at the last.
    /// - Returns: how many frames were made.
    func render(into buffer: UnsafeMutablePointer<Float>, frames: Int, gain: Float, fade: Int = 0) -> Int {
        var made = 0
        var position = position
        while made < frames {
            if position >= 1 << 32 {
                if samplesLeft == 0 { break }
                samplesLeft -= 1
                position -= 1 << 32
                for i in 0 ..< 15 { window[i] = window[i + 1] }
                var sample = Float(chip.pointee.OPL3_Generate().left) * (1.0 / 32768.0) + adpcmSample()
                keepWaves()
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
            sum *= samplesLeft < fade ? gain * Float(samplesLeft) / Float(fade) : gain
            buffer[made * 2] = sum
            buffer[made * 2 + 1] = sum
            made += 1
            position += step
        }
        self.position = position
        moveWavesOn()
        return made
    }

    /// The same, with the chip's two sides each on its own side: for an OPL3, which puts each channel
    /// on the left, the right or both, as it is told. An OPL2 has both sides alike.
    /// - Parameter after: how many of the chip's samples the fade has still to run after
    ///   `samplesLeft`, for a fade longer than what the card is given at once.
    func renderStereo(into buffer: UnsafeMutablePointer<Float>, frames: Int, gain: Float, fade: Int = 0, after: Int = 0) -> Int {
        var made = 0
        var position = position
        while made < frames {
            if position >= 1 << 32 {
                if samplesLeft == 0 { break }
                samplesLeft -= 1
                position -= 1 << 32
                for i in 0 ..< 15 {
                    window[i] = window[i + 1]
                    windowRight[i] = windowRight[i + 1]
                }
                let both = chip.pointee.OPL3_Generate()
                let samples = adpcmSample()
                keepWaves()
                var left = Float(both.left) * (1.0 / 32768.0) + samples, right = Float(both.right) * (1.0 / 32768.0) + samples
                steady = (left * a0) + (steady * b1)
                steadyRight = (right * a0) + (steadyRight * b1)
                left -= steady
                right -= steadyRight
                window[15] = left
                windowRight[15] = right
                continue
            }
            let low = UInt32(truncatingIfNeeded: position)
            let phase = Int(low >> 24)
            let between = Float(Int32(low & 0xFF_FFFF)) * (1.0 / 16_777_216.0)
            let sinc1 = sinc + (phase << 4), sinc2 = sinc + ((phase + 1) << 4)
            var left: Float = 0, right: Float = 0
            for i in 0 ..< 16 {
                let y1 = sinc1[i], y2 = sinc2[i]
                let weight = y1 + ((y2 - y1) * between)
                left += window[i] * weight
                right += windowRight[i] * weight
            }
            let remaining = samplesLeft + after
            let level = remaining < fade ? gain * Float(remaining) / Float(fade) : gain
            buffer[made * 2] = left * level
            buffer[made * 2 + 1] = right * level
            made += 1
            position += step
        }
        self.position = position
        moveWavesOn()
        return made
    }

    /// Leaves voices out of the sound, or brings them back: see `Renderer.setMuted`. A mark for each
    /// of the chip's channels, the first first; a reset does not undo it.
    func setMuted(_ muted: [Bool]) {
        var channels: UInt32 = 0
        for voice in 0 ..< min(18, muted.count) where muted[voice] { channels |= 1 << UInt32(voice) }
        self.muted = channels
        chip.pointee.setMuted(channels)
        adpcmMuted = adpcm != nil && muted.count > 9 && muted[9]
    }

    /// How loud each of the first so many of the chip's nine voices has been since this was last asked.
    func takeLevels(into levels: UnsafeMutablePointer<Float>, voices: Int) {
        guard adpcm != nil, voices > 9 else {
            chip.pointee.takeLevels(into: levels, count: voices)
            return
        }
        chip.pointee.takeLevels(into: levels, count: 9)
        // (Its loudest is about as loud as a channel's: see `adpcmSample`.)
        levels[9] = adpcmHigh > adpcmLow ? min(1, Float(Int32(adpcmHigh) - Int32(adpcmLow)) / 2042) : 0
        adpcmLow = .max
        adpcmHigh = .min
    }

    /// What each of them is playing.
    func takeNotes(pitches: UnsafeMutablePointer<Float>, struck: UnsafeMutablePointer<Bool>, voices: Int) {
        guard adpcm != nil, voices > 9 else {
            chip.pointee.takeNotes(pitches: pitches, struck: struck, count: voices)
            return
        }
        chip.pointee.takeNotes(pitches: pitches, struck: struck, count: 9)
        // (A sample has no pitch the chip knows of.)
        pitches[9] = 0
        struck[9] = adpcmStruck
        adpcmStruck = false
    }

    /// One sample as the chip makes it, at the chip's own rate and before anything else is done to
    /// it: for comparing with a reference player.
    func raw() -> Int16 {
        samplesLeft -= 1
        return chip.pointee.OPL3_Generate().left
    }

    /// The same, both sides.
    func rawStereo() -> (left: Int16, right: Int16) {
        samplesLeft -= 1
        return chip.pointee.OPL3_Generate()
    }
}
