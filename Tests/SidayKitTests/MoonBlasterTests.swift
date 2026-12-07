// Copyright (C) 2026 Paul Tsochantaris
// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
@testable import SidayEightBit
@testable import SidayFoundation
@testable import SidayKit
import Testing

// MoonBlaster's replayer is to write what Moonsoft's own driver writes, in the same order at every
// tick. The driver's writes come from libkss running it, logged by a harness of the project's own
// (kept outside the package): a folder for each song, with the song, its kit and `log.txt`, of lines
// "M rr vv" for the YM2413, "A rr vv" for the Y8950, "P rr vv" for the PSG and "T" for each tick, the
// kit's loading and the song's start first:
//
//     SIDAY_MBM_ORACLE=/path/to/folders swift test --filter moonBlasterWritesWhatItsDriverWrites

/// The writes, as the harness logs them.
private final class LoggedWrites: MoonBlasterChips {
    var lines: [String] = []
    func opll(_ register: UInt8, _ value: UInt8) { lines.append(String(format: "M %02X %02X", register, value)) }
    func y8950(_ register: UInt8, _ value: UInt8) { lines.append(String(format: "A %02X %02X", register, value)) }
    func psg(_ register: UInt8, _ value: UInt8) { lines.append(String(format: "P %02X %02X", register, value)) }
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["SIDAY_MBM_ORACLE"] != nil))
func moonBlasterWritesWhatItsDriverWrites() throws {
    let root = URL(fileURLWithPath: ProcessInfo.processInfo.environment["SIDAY_MBM_ORACLE"]!)
    var same = 0, songs = 0
    for folder in try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil).sorted(by: { $0.path < $1.path }) {
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        guard let songFile = files.first(where: { $0.pathExtension.lowercased() == "mbm" }),
              let logText = try? String(contentsOf: folder.appendingPathComponent("log.txt"), encoding: .utf8) else { continue }
        songs += 1
        let song = try MoonBlasterSong([UInt8](Data(contentsOf: songFile)))
        // The kit as libkss finds it: of the song's own name, then of the name the song gives.
        func kit(_ name: String) -> URL? { files.first { $0.lastPathComponent.uppercased() == name.uppercased() + ".MBK" } }
        let kitFile = kit(songFile.deletingPathExtension().lastPathComponent) ?? kit(song.kitName)
        let table = try kitFile.flatMap { MoonBlasterKit([UInt8](try Data(contentsOf: $0)))?.table } ?? MoonBlasterKit.empty

        var log = logText.split(separator: "\n").map(String.init).filter { $0 != "S" }
        // (From the song's start, after the kit's loading.)
        guard let start = log.firstIndex(where: { $0.hasPrefix("A 20 ") }) else { continue }
        log.removeFirst(start)
        let ticks = log.count { $0 == "T" }

        let writes = LoggedWrites()
        let player = MoonBlasterPlayer(song, kit: table, turboR: true, chips: writes)
        player.start()
        for _ in 0 ..< ticks where player.playing {
            writes.lines.append("T")
            player.tick()
        }
        let count = min(log.count, writes.lines.count)
        if let first = (0 ..< count).first(where: { log[$0] != writes.lines[$0] }) {
            let tick = log[..<first].count { $0 == "T" }
            Issue.record("\(folder.lastPathComponent): at line \(first), tick \(tick): the driver wrote \(log[first]), siday \(writes.lines[first])")
        } else {
            same += 1
        }
    }
    print("MoonBlaster: \(same) of \(songs) songs write what the driver writes")
    #expect(songs > 0)
}

// Songs made here, for what can be checked without the driver.

/// A MoonBlaster song of one position, a pattern of one row and then its end, as `rows` (thirteen
/// cells each, uncrunched), with its channels on `chipSet` and its instruments the first of each
/// chip's; going round to its start if `loops`.
private func moonBlasterSong(_ rows: [[UInt8]], chipSet: [UInt8] = [2, 2, 2, 2, 2, 2, 2, 2, 2, 3], speed: UInt8 = 6,
                             loops: Bool = true, title: String = "Test tune", kit: String = "TESTKIT") -> [UInt8] {
    var header = [UInt8](repeating: 0, count: 0x178)
    header[0x000] = 0 // one position
    // MSX-AUDIO voice 1: a plain sine, the modulator silent, the carrier at full level.
    header.replaceSubrange(0x003 ..< 0x00C, with: [0x21, 0x21, 0x3F, 0x00, 0xF0, 0xF0, 0x0F, 0x0F, 0x01])
    // MSX-MUSIC instrument 1: the chip's own first instrument, at full volume.
    header[0x0A3] = 0x01
    header[0x0A4] = 0x00
    header.replaceSubrange(0x0C3 ..< 0x0CD, with: chipSet)
    header[0x0CD] = speed
    header[0x0CE] = 0x00
    // (The name padded with spaces to its forty letters, as MoonBlaster keeps it.)
    let name = Array((Array(title.utf8) + [UInt8](repeating: 0x20, count: 40)).prefix(40))
    header.replaceSubrange(0x0CF ..< 0x0CF + name.count, with: name)
    // (After the name's forty letters, a byte that is not of it, as most songs have it.)
    header[0x0F7] = 2
    for ch in 0 ..< 9 {
        header[0x0F8 + ch] = 1
        header[0x101 + ch] = 1
    }
    var kitName = Array(kit.utf8) + [UInt8](repeating: 0x20, count: 8)
    kitName = Array(kitName.prefix(8))
    header.replaceSubrange(0x140 ..< 0x148, with: kitName)
    header[0x177] = loops ? 0 : 0xFF
    let end: [UInt8] = [UInt8](repeating: 0, count: 12) + [0x18]
    let pattern: [UInt8] = rows.flatMap { $0 } + end
    let start = 0x178 + 1 + 2
    let order: [UInt8] = [1, UInt8(start & 0xFF), UInt8(start >> 8)]
    return header + order + pattern
}

/// A row with a note on the first channel (A of the fourth octave, 58, the A at 440 Hz) and nothing else.
private let aNote: [UInt8] = [58] + [UInt8](repeating: 0, count: 12)

private func sound(_ renderer: any Renderer, seconds: Double) -> [Float] {
    let frames = Int(seconds * Double(outputSampleRate))
    var buffer = [Float](repeating: 0, count: frames * 2)
    buffer.withUnsafeMutableBufferPointer { renderer.render(into: $0.baseAddress!, frames: frames) }
    return stride(from: 0, to: buffer.count, by: 2).map { buffer[$0] }
}

@Test func moonBlasterSongPlaysItsNoteOnItsChip() throws {
    let renderer = try TuneLoader.load(moonBlasterSong([aNote]), format: .mbm, path: "music/Test.mbm")
    #expect(renderer.info.format == "MBM")
    #expect(renderer.info.title == "Test tune")
    #expect(renderer.info.chips == [.ym2413])
    #expect(renderer.info.detail == "MoonBlaster 1.4, MSX-MUSIC, 60 Hz")
    #expect(renderer.endsByLooping)
    let heard = sound(renderer, seconds: 1)
    #expect(heard[24000...].map { $0 * $0 }.reduce(0, +) > 1)
    var pitches = [Float](repeating: 0, count: renderer.channelCount), struck = [Bool](repeating: false, count: renderer.channelCount)
    renderer.takeChannelNotes(pitches: &pitches, struck: &struck)
    #expect(abs(pitches[0] - 69) < 0.1)
}

@Test func moonBlasterSongOnBothChipsAndToItsEnd() throws {
    let renderer = try TuneLoader.load(moonBlasterSong([aNote], chipSet: [3, 3, 3, 3, 3, 3, 3, 3, 3, 3], loops: false),
                                       format: .mbm, path: "music/Test [50Hz].mbm")
    #expect(renderer.info.chips == [.y8950, .ym2413])
    #expect(renderer.info.detail == "MoonBlaster 1.4, MSX-AUDIO and MSX-MUSIC, 50 Hz")
    // Or the song's own name saying so, as some composers wrote it.
    let named = try TuneLoader.load(moonBlasterSong([aNote], title: "Test tune 50Hz"), format: .mbm, path: "music/Test.mbm")
    #expect(named.info.detail == "MoonBlaster 1.4, MSX-MUSIC, 50 Hz")
    #expect(!renderer.endsByLooping)
    // Its two rows, of six ticks at 50.16 a second, and the six more the replayer takes to read on to
    // the next position and find there is none, and a second for its last notes to die away.
    #expect(abs(renderer.knownLength! - (18.0 / 50.16 + 1)) < 0.03)
}

@Test func moonBlasterSongTakesTheKitItNamesFromThoseBesideIt() throws {
    var memory = [UInt8](repeating: 0x77, count: 0x8000)
    memory[0] = 0xFF
    let table = [UInt8](repeating: 0, count: 0x38)
    let kits = CompanionFolder.pack([("OTHER.MBK", table + [UInt8](repeating: 0, count: 0x8000)), ("testkit.mbk", table + memory)])
    let song = try MoonBlasterSong(moonBlasterSong([aNote]))
    #expect(song.kitName == "TESTKIT")
    #expect(MoonBlasterKit.named(song.kitName, orSong: "Test.mbm", in: kits)?.memory.first == 0xFF)
    // One of the song's own name, if none is of the name it gives.
    #expect(MoonBlasterKit.named("NOSUCH", orSong: "OTHER.mbm", in: kits)?.memory.first == 0)
    #expect(MoonBlasterKit.named("NOSUCH", orSong: "Test.mbm", in: kits) == nil)
}

@Test func moonBlasterSongWithoutItsKitSaysSo() throws {
    // A note, a sample started, and no kit.
    let row: [UInt8] = [58, 0, 0, 0, 0, 0, 0, 0, 0, 20, 0x40, 0x10, 0]
    let renderer = try TuneLoader.load(moonBlasterSong([row]), format: .mbm, path: "music/Test.mbm")
    #expect(renderer.info.shortfalls.contains { $0.contains("TESTKIT.MBK, which was not found") })
    // And the samples are not heard: started with nothing in the Y8950's memory, they would click.
    #expect(renderer.info.chips == [.ym2413])
    let unsampled = try TuneLoader.load(moonBlasterSong([aNote]), format: .mbm, path: "music/Test.mbm")
    #expect(sound(renderer, seconds: 1) == sound(unsampled, seconds: 1))
    // One saved with no kit says that.
    let none = try TuneLoader.load(moonBlasterSong([row], kit: "NONE"), format: .mbm, path: "music/Test.mbm")
    #expect(none.info.shortfalls.contains { $0.contains("saved with no kit") })
    // One that plays only samples has nothing to be heard without its kit.
    let only = moonBlasterSong([[0] + row.dropFirst()], chipSet: [1, 1, 1, 1, 1, 1, 1, 1, 1, 1])
    let refused = #expect(throws: TuneError.self) { try TuneLoader.load(only, format: .mbm, path: "music/Test.mbm") }
    #expect(refused?.description == "its samples are kept in a kit of their own, TESTKIT.MBK, which was not found")
}

/// A song of one position and one pattern, as `moonBlasterSong` makes it, saved in edit mode: 0xFF, the
/// header, all 200 positions (those past the first as the editor leaves them, each its own number), the
/// last position again, the places of all 76 patterns (the unused ones where the used one ends), and
/// the pattern.
private func editModeSong(_ user: [UInt8]) -> [UInt8] {
    let pattern = Array(user[(0x178 + 1 + 2)...])
    var song = Array(user[..<0x178]) + [user[0x178]] + (1 ..< 200).map { UInt8($0) } + [user[0]]
    let end = 0x2D9 + pattern.count
    song += [0xD9, 0x02] + (1 ..< 76).flatMap { _ in [UInt8(end & 0xFF), UInt8(end >> 8)] }
    return [0xFF] + song + pattern + [0]
}

@Test func moonBlasterSongSavedInEditModeIsPlayedAsItWouldBeInUserMode() throws {
    let user = moonBlasterSong([aNote, aNote])
    let edit = editModeSong(user)
    #expect(try Array(MoonBlasterSong(edit).data.prefix(user.count + 1)) == user + [0])
    let renderer = try TuneLoader.load(edit, format: .mbm, path: "music/Test.mbm")
    #expect(renderer.info.title == "Test tune")
    // One that is not as the editor saves it is refused.
    #expect(throws: TuneError.self) { try MoonBlasterSong(Array(edit.prefix(0x200))) }
    var wrong = edit
    wrong[1 + 0x241] = 0x10
    #expect(throws: TuneError.self) { try MoonBlasterSong(wrong) }
}

@Test func moonBlasterSongThatChangesEachTimeRoundGoesRoundAsAModuleDoes() throws {
    // A note, and then the MSX-AUDIO's sound made a step brighter, every time round: never the same twice.
    let brighter: [UInt8] = [0xE7] + [UInt8](repeating: 0, count: 12)
    let renderer = try TuneLoader.load(moonBlasterSong([aNote, brighter], chipSet: [1, 1, 1, 1, 1, 1, 1, 1, 1, 3]),
                                       format: .mbm, path: "music/Test.mbm")
    #expect(renderer.endsByLooping)
    // Its length is to where it first goes back: the six ticks (at 59.92 a second) before its first row
    // and its three rows of six. Each time round after that is the three rows.
    let first = 24.0 / 59.92, pass = 18.0 / 59.92
    #expect(abs(renderer.knownLength! - first) < 0.03)
    #expect(abs(renderer.loopLength! - pass) < 0.03)
    // It goes round, and is counted going round, past the end of what was recorded of it.
    _ = sound(renderer, seconds: first + 9.5 * pass)
    #expect((10 ... 11).contains(renderer.loopCount))
}
