// Copyright (C) 2026 Paul Tsochantaris
// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
@testable import SidayEightBit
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
